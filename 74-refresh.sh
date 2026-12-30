#!/usr/bin/env bash
# 74-refresh.sh - per-source data refresh automation (item 12, Dec 2
# 2026; extended Dec 9 2026 by the issue-3 refresh-scheduling slice).
# The refresh POLICY lives in meshgraph-ils docs/data-sources.md; this
# script is the automation: a guest wrapper (ils-refresh.sh, the
# ils-backup.sh / ils-watch.sh / ils-perf.sh pattern) plus the guest
# crons that own the cadence:
#   pubmed           weekly  Tue 03:10 UTC (E-utilities re-run, churn-gated)
#   pubmed-supplement weekly Tue 03:20 UTC (Option A, the
#                    pubmednotmedline[sb] second term - zero code
#                    change, the Dec 8 ruling)
#   ctis             weekly  Tue 03:40 UTC (walk-compare refresh + load)
#   coverage         weekly  Tue 04:30 UTC (the coverage-ledger check,
#                    after every refresh leg drained)
#   marc             monthly 2nd 03:40 UTC (lease monthlies wget + load + join)
# Slots chosen to avoid the existing guest crons: backup daily 02:30,
# restore drill Sunday 03:30, perf Sunday 04:30 (the perf crons and
# this one never collide: Tue vs Sun). The 2nd-of-month-on-a-Tuesday
# marc/ctis same-minute collision is ACCEPTED AND RECORDED (rare;
# concurrent loaders are engine-safe; those days' zchg observability
# reads as two bursts - the single-burst ideal is already broken
# monthly by marc itself on those days).
# The wrapper's EXIT trap records meshgraph_refresh_success{source} and
# meshgraph_refresh_last_success{source} per SOURCE ARG (the label IS
# the arg: pubmed, pubmed-supplement, ctis, coverage, marc - one .prom
# file each, so one source's success can never mask another's failure)
# for the RefreshStale / RefreshFailed alerts and the Grafana freshness
# panel (the drill's trap pattern: evidence lands whatever the exit
# code). The .prom file is written even on failure (success 0,
# timestamp untouched), so a failed run is RefreshFailed immediately
# and a DEAD cron is RefreshStale via the old timestamp (the
# timer-death lesson). RefreshFailed is label-generic by construction;
# the per-label RefreshStale rules for the three new labels ride the
# next observability apply (queued; the coverage ledger's own STALE
# verdict is the interim dead-cron alarm).
source "$(dirname "$0")/common.sh"; require_root
ILS_CT="ils"
TEXTFILE_DIR="/var/lib/prometheus-node-exporter/textfile"
PUBMED_CRON="10 3 * * 2 root /usr/local/sbin/ils-refresh.sh pubmed >> /var/log/ils/refresh.log 2>&1"
SUPP_CRON='20 3 * * 2 root /usr/local/sbin/ils-refresh.sh pubmed-supplement --term "myasthenia gravis AND pubmednotmedline[sb]" >> /var/log/ils/refresh.log 2>&1'
CTIS_CRON="40 3 * * 2 root /usr/local/sbin/ils-refresh.sh ctis >> /var/log/ils/refresh.log 2>&1"
COVERAGE_CRON="30 4 * * 2 root /usr/local/sbin/ils-refresh.sh coverage >> /var/log/ils/refresh.log 2>&1"
MARC_CRON="40 3 2 * * root /usr/local/sbin/ils-refresh.sh marc >> /var/log/ils/refresh.log 2>&1"
CTIS_JSONL=/var/lib/ils/data/ctis/ctis_baseline.jsonl
if [[ "$MODE" == "apply" ]]; then
    lxc exec "$ILS_CT" -- mkdir -p "$TEXTFILE_DIR" /var/log/ils /var/lib/ils/data/marc /var/lib/ils/data/pubmed /var/lib/ils/data/ctis
    cat > /tmp/ils-refresh.sh << 'REFRESH_EOF'
#!/usr/bin/env bash
# ils-refresh.sh - per-source refresh wrapper (/etc/cron.d/ils-refresh).
# Staged by 74-refresh.sh apply. The prom LABEL is always the first
# argument (one .prom file per source, no masking). Sources:
#   pubmed:    pubmed_loader.py self-fetches the Myasthenia
#              Gravis[MeSH Terms] subset over E-utilities
#              (year-bucketed under the 9,999 cap, PMID-deduped) and
#              applies churn-gated; a re-run over unchanged upstream
#              data writes nothing.
#   pubmed-supplement: the same loader with --term "myasthenia
#              gravis AND pubmednotmedline[sb]" (Option A, the Dec 8
#              ruling: the 2,625 mention-records that the baseline
#              query never covers; disjoint by construction, so
#              stratum migration is covered by the pair of queries).
#   ctis:      ctis_baseline.py refresh (the weekly walk-compare:
#              re-walk the corpus, diff per-row lastUpdated, retrieve
#              new+changed, rewrite the staged JSONL in place) then
#              the plain full load under the skip-unchanged gates.
#              Expect minutes-class weekly (130 walk pages + the
#              changed cohort ~1024 retrieves measured off the RSS
#              window + a 53s-class load).
#   coverage:  coverage_ledger.py - walks ^load bookkeeping against
#              the in-repo schedule; exit 1 on any MISSING/STALE/
#              UNKNOWN (RefreshFailed fires via this wrapper's trap).
#   marc:      wget the current month's lease monthlies (date +%Y%m01
#              naming, -nc idempotent: a file already on disk is not
#              re-fetched), then serline load of serfile, catline load
#              of catplus, then the --join-only pass under the item-11
#              policy (direct key > redirect, globals-only). IDXDEL
#              notifications in the monthlies feed the tombstone
#              ledger (first sighting, repeat churn nothing, deferred
#              for never-loaded records, revival clears).
# NO silent failure: the EXIT trap writes the metrics file on every
# path including set -e bail-outs; cron output lands in
# /var/log/ils/refresh.log (the guest has no MTA - the Nov 30 lesson).
set -euo pipefail
SRC=${1:?usage: ils-refresh.sh pubmed|pubmed-supplement [--term ...]|ctis|coverage|marc}
shift
TEXTFILE=/var/lib/prometheus-node-exporter/textfile
OUT="$TEXTFILE/ils_refresh_$SRC.prom"
VENV_PY=/opt/meshgraph-ils/.venv/bin/python
# Installdir by known-paths probe (NOT command -v/readlink chains,
# unreliable under lxc exec - found live Nov 29 2026).
d=""
for x in /usr/local/lib/yottadb/* /opt/yottadb /opt/yottadb/*; do
    test -x "$x/ydb" && d="$x" && break
done
test -n "$d" || { echo "ils-refresh: ydb installdir not found" >&2; exit 1; }
test -x "$VENV_PY" || { echo "ils-refresh: guest venv python missing" >&2; exit 1; }
refresh_finish() {
    ec=$?
    printf '# HELP meshgraph_refresh_success 1 when the last refresh run for this source completed.\n# TYPE meshgraph_refresh_success gauge\nmeshgraph_refresh_success{source="%s"} %s\n' \
        "$SRC" "$([ "$ec" -eq 0 ] && echo 1 || echo 0)" > "$OUT.tmp"
    printf '# HELP meshgraph_refresh_last_success Unix seconds of the last COMPLETED refresh per source (only written on success, so a dead cron reads stale).\n# TYPE meshgraph_refresh_last_success gauge\n' >> "$OUT.tmp"
    if [ "$ec" -eq 0 ]; then
        printf 'meshgraph_refresh_last_success{source="%s"} %s\n' "$SRC" "$(date +%s)" >> "$OUT.tmp"
    fi
    mv "$OUT.tmp" "$OUT"
}
trap refresh_finish EXIT
export ydb_dist="$d" ydb_gbldir=/var/lib/yottadb/ols/ils.gld
export ydb_routines="$d $d/utf8 ."
case "$SRC" in
    pubmed)
        echo "ils-refresh: pubmed weekly re-run $(date -Is)"
        "$VENV_PY" /opt/meshgraph-ils/ils/load/pubmed_loader.py
        ;;
    pubmed-supplement)
        echo "ils-refresh: pubmed supplement re-run $(date -Is) args: $*"
        "$VENV_PY" /opt/meshgraph-ils/ils/load/pubmed_loader.py "$@"
        ;;
    ctis)
        echo "ils-refresh: ctis weekly refresh $(date -Is)"
        "$VENV_PY" /opt/meshgraph-ils/ils/load/ctis_baseline.py \
            refresh --jsonl /var/lib/ils/data/ctis/ctis_baseline.jsonl
        "$VENV_PY" /opt/meshgraph-ils/ils/load/ctis_baseline.py \
            load --jsonl /var/lib/ils/data/ctis/ctis_baseline.jsonl
        ;;
    coverage)
        echo "ils-refresh: coverage ledger check $(date -Is)"
        "$VENV_PY" /opt/meshgraph-ils/ils/tools/coverage_ledger.py
        ;;
    marc)
        m=$(date +%Y%m01)
        MARC=/var/lib/ils/data/marc
        echo "ils-refresh: marc monthlies $m $(date -Is)"
        wget -nc -q -P "$MARC" \
            "https://ftp.nlm.nih.gov/projects/serfilelease/serfile.$m.marcxml.xml"
        wget -nc -q -P "$MARC" \
            "https://ftp.nlm.nih.gov/projects/catpluslease/catplus.$m.marcxml.xml"
        "$VENV_PY" /opt/meshgraph-ils/ils/load/marc_loader.py \
            --source serline --file "$MARC/serfile.$m.marcxml.xml"
        "$VENV_PY" /opt/meshgraph-ils/ils/load/marc_loader.py \
            --source catline --file "$MARC/catplus.$m.marcxml.xml"
        "$VENV_PY" /opt/meshgraph-ils/ils/load/marc_loader.py --join-only
        ;;
    *)
        echo "ils-refresh: unknown source '$SRC'" >&2
        exit 1
        ;;
esac
echo "ils-refresh: OK $SRC $(date -Is)"
REFRESH_EOF
    lxc file push /tmp/ils-refresh.sh "$ILS_CT/usr/local/sbin/ils-refresh.sh"
    lxc exec "$ILS_CT" -- chmod +x /usr/local/sbin/ils-refresh.sh
    # --- PHASE C CONVERSION (Dec 30 2026, the 97 precedent): the five
    # legs move OFF cron onto the supervised timer class - each leg its
    # own service (oneshot, Restart=on-failure) + timer (Persistent=true;
    # a missed run while the host is down fires at next boot, which cron
    # never offered). Logs ride the JOURNAL now (journalctl -u
    # ils-refresh-<leg>), not refresh.log - the census habit follows.
    # Schedules are FAITHFUL to the cron stagger; the family-schedule
    # design (coci/icite cadences) remains its own open thread. ---
    # CATCH #29 (found live Dec 30 2026): the FIRST version of this
    # conversion used `while read ... done << LEGS` - and the loop
    # body's lxc exec commands INHERITED THE HEREDOC as stdin: the
    # first iteration's unsuffixed lxc exec consumed the remaining
    # LEGS lines, iteration 2's read hit EOF, and only ONE leg
    # (pubmed) ever staged while the script marched on silently (all
    # five legs ran, four timers never existed - the R1 gate caught
    # it). THE FIX IS STRUCTURAL: an explicit array (no loop stdin
    # exists at all), and </dev/null on every non-piped lxc exec so
    # nothing in the body can ever read the scheduler's own data.
    CONV_LEGS=(
        'pubmed|Tue *-*-* 03:10:00 UTC|pubmed'
        'supplement|Tue *-*-* 03:20:00 UTC|pubmed-supplement --term "myasthenia gravis AND pubmednotmedline[sb]"'
        'ctis|Tue *-*-* 03:40:00 UTC|ctis'
        'coverage|Tue *-*-* 04:30:00 UTC|coverage'
        'marc|*-*-02 03:40:00 UTC|marc'
    )
    for spec in "${CONV_LEGS[@]}"; do
        leg=${spec%%|*}
        rest=${spec#*|}
        cal=${rest%%|*}
        args=${rest#*|}
        printf '%s\n' '[Unit]' \
"Description=ILS refresh leg: $leg (one-shot, started by ils-refresh-$leg.timer)" \
'' '[Service]' 'Type=oneshot' \
"ExecStart=/usr/local/sbin/ils-refresh.sh $args" \
'Restart=on-failure' 'RestartSec=10' \
            | lxc exec "$ILS_CT" -- tee "/etc/systemd/system/ils-refresh-$leg.service" >/dev/null
        printf '%s\n' '[Unit]' \
"Description=ILS refresh timer: $leg ($cal; Persistent - missed runs fire at next boot)" \
'' '[Timer]' "OnCalendar=$cal" 'Persistent=true' \
'' '[Install]' 'WantedBy=timers.target' \
            | lxc exec "$ILS_CT" -- tee "/etc/systemd/system/ils-refresh-$leg.timer" >/dev/null
        lxc exec "$ILS_CT" -- systemctl daemon-reload </dev/null
        lxc exec "$ILS_CT" -- systemctl enable --now "ils-refresh-$leg.timer" </dev/null
    done
    # THE CONVERSION'S R1 LINE: the cron.d file dies here - the five
    # timers own the schedule now; leaving it would double-fire.
    lxc exec "$ILS_CT" -- rm -f /etc/cron.d/ils-refresh
    # Immediate evidence (the 60-backup pattern): apply runs the REAL
    # refresh once per source NOW instead of at the next cron slot, so
    # the first metrics land, churn gates prove idempotence, and a
    # broken wrapper aborts the apply loudly. The ctis leg is the one
    # live first-refresh (walk + changed-cohort retrieves + load,
    # minutes-to-tens-of-minutes class at the measured rates).
    lxc exec "$ILS_CT" -- /usr/local/sbin/ils-refresh.sh pubmed
    lxc exec "$ILS_CT" -- /usr/local/sbin/ils-refresh.sh \
        pubmed-supplement --term "myasthenia gravis AND pubmednotmedline[sb]"
    lxc exec "$ILS_CT" -- /usr/local/sbin/ils-refresh.sh marc
    lxc exec "$ILS_CT" -- /usr/local/sbin/ils-refresh.sh ctis
    lxc exec "$ILS_CT" -- /usr/local/sbin/ils-refresh.sh coverage
fi
do_ "refresh wrapper present" lxc exec "$ILS_CT" -- test -x /usr/local/sbin/ils-refresh.sh
for s in pubmed supplement ctis coverage marc; do
    do_ "$s refresh timer enabled (Persistent)" lxc exec "$ILS_CT" -- systemctl is-enabled "ils-refresh-$s.timer"
    do_ "$s refresh timer active" lxc exec "$ILS_CT" -- systemctl is-active "ils-refresh-$s.timer"
    do_ "$s refresh service carries crash supervision" lxc exec "$ILS_CT" -- grep -q "Restart=on-failure" "/etc/systemd/system/ils-refresh-$s.service"
done
do_ "THE CONVERSION: the refresh cron.d is GONE (Phase C R1)" lxc exec "$ILS_CT" -- test ! -e /etc/cron.d/ils-refresh
do_ "pubmed loader present (app repo)" lxc exec "$ILS_CT" -- test -f /opt/meshgraph-ils/ils/load/pubmed_loader.py
do_ "ctis loader present (app repo, refresh mode)" lxc exec "$ILS_CT" -- test -f /opt/meshgraph-ils/ils/load/ctis_baseline.py
do_ "coverage ledger present (app repo)" lxc exec "$ILS_CT" -- test -f /opt/meshgraph-ils/ils/tools/coverage_ledger.py
do_ "marc loader present (app repo)" lxc exec "$ILS_CT" -- test -f /opt/meshgraph-ils/ils/load/marc_loader.py
do_ "ctis staged jsonl present" lxc exec "$ILS_CT" -- test -s "$CTIS_JSONL"
for s in pubmed pubmed-supplement ctis coverage marc; do
    do_ "$s metrics file present" lxc exec "$ILS_CT" -- test -s "$TEXTFILE_DIR/ils_refresh_$s.prom"
    # The metrics must carry BOTH series on the success path (success 1
    # AND a timestamp): a wrapper that cannot reach its own EXIT trap
    # leaves a stale or absent timestamp and RefreshStale fires - the
    # honest failure contract, verified green here per source.
    do_ "$s metrics carry success and timestamp" lxc exec "$ILS_CT" -- bash -c "grep -q 'meshgraph_refresh_success{source=\\\"$s\\\"} 1' $TEXTFILE_DIR/ils_refresh_$s.prom && grep -q 'meshgraph_refresh_last_success{source=\\\"$s\\\"}' $TEXTFILE_DIR/ils_refresh_$s.prom"
done
finish
