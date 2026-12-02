#!/usr/bin/env bash
# 74-refresh.sh - per-source data refresh automation (item 12, Dec 2 2026).
# The refresh POLICY lives in meshgraph-ils docs/data-sources.md; this
# script is the automation: a guest wrapper (ils-refresh.sh, the
# ils-backup.sh / ils-watch.sh / ils-perf.sh pattern) plus two guest
# crons that own the cadence:
#   pubmed  weekly  Tue 03:10 UTC (E-utilities re-run, churn-gated)
#   marc    monthly 2nd  03:40 UTC (lease monthlies wget + load + join)
# Slots chosen to avoid the existing guest crons: backup daily 02:30,
# restore drill Sunday 03:30, perf Sunday 04:30 (the perf crons and
# this one never collide: Tue vs Sun).
# The wrapper's EXIT trap records meshgraph_refresh_success{source} and
# meshgraph_refresh_last_success{source} for the RefreshStale /
# RefreshFailed alerts and the Grafana freshness panel (the drill's
# trap pattern: evidence lands whatever the exit code). The .prom file
# is written even on failure (success 0, timestamp untouched), so a
# failed run is RefreshFailed immediately and a DEAD cron is RefreshStale
# via the old timestamp (the timer-death lesson).
source "$(dirname "$0")/common.sh"; require_root
ILS_CT="ils"
TEXTFILE_DIR="/var/lib/prometheus-node-exporter/textfile"
PUBMED_CRON="10 3 * * 2 root /usr/local/sbin/ils-refresh.sh pubmed >> /var/log/ils/refresh.log 2>&1"
MARC_CRON="40 3 2 * * root /usr/local/sbin/ils-refresh.sh marc >> /var/log/ils/refresh.log 2>&1"
if [[ "$MODE" == "apply" ]]; then
    lxc exec "$ILS_CT" -- mkdir -p "$TEXTFILE_DIR" /var/log/ils /var/lib/ils/data/marc /var/lib/ils/data/pubmed
    cat > /tmp/ils-refresh.sh << 'REFRESH_EOF'
#!/usr/bin/env bash
# ils-refresh.sh - per-source refresh wrapper (/etc/cron.d/ils-refresh).
# Staged by 74-refresh.sh apply. Sources:
#   pubmed: pubmed_loader.py self-fetches the Myasthenia Gravis[MeSH
#           Terms] subset over E-utilities (year-bucketed under the
#           9,999 cap, PMID-deduped) and applies churn-gated; a re-run
#           over unchanged upstream data writes nothing.
#   marc:   wget the current month's lease monthlies (date +%Y%m01
#           naming, -nc idempotent: a file already on disk is not
#           re-fetched), then serline load of serfile, catline load of
#           catplus, then the --join-only pass under the item-11
#           policy (direct key > redirect, globals-only). IDXDEL
#           notifications in the monthlies feed the tombstone ledger
#           (first sighting, repeat churn nothing, deferred for
#           never-loaded records, revival clears).
# NO silent failure: the EXIT trap writes the metrics file on every
# path including set -e bail-outs; cron output lands in
# /var/log/ils/refresh.log (the guest has no MTA - the Nov 30 lesson).
set -euo pipefail
SRC=${1:?usage: ils-refresh.sh pubmed|marc}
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
    printf '%s\n%s\n' "$PUBMED_CRON" "$MARC_CRON" \
        | lxc exec "$ILS_CT" -- tee /etc/cron.d/ils-refresh >/dev/null
    # Immediate evidence (the 60-backup pattern): apply runs the REAL
    # refresh once per source NOW instead of at the next cron slot, so
    # the first metrics land, churn gates prove idempotence, and a
    # broken wrapper aborts the apply loudly.
    lxc exec "$ILS_CT" -- /usr/local/sbin/ils-refresh.sh pubmed
    lxc exec "$ILS_CT" -- /usr/local/sbin/ils-refresh.sh marc
fi
do_ "refresh wrapper present" lxc exec "$ILS_CT" -- test -x /usr/local/sbin/ils-refresh.sh
do_ "pubmed cron present (weekly Tue 03:10 UTC)" lxc exec "$ILS_CT" -- grep -qF "$PUBMED_CRON" /etc/cron.d/ils-refresh
do_ "marc cron present (monthly 2nd 03:40 UTC)" lxc exec "$ILS_CT" -- grep -qF "$MARC_CRON" /etc/cron.d/ils-refresh
do_ "pubmed loader present (app repo)" lxc exec "$ILS_CT" -- test -f /opt/meshgraph-ils/ils/load/pubmed_loader.py
do_ "marc loader present (app repo)" lxc exec "$ILS_CT" -- test -f /opt/meshgraph-ils/ils/load/marc_loader.py
do_ "pubmed metrics file present" lxc exec "$ILS_CT" -- test -s "$TEXTFILE_DIR/ils_refresh_pubmed.prom"
do_ "marc metrics file present" lxc exec "$ILS_CT" -- test -s "$TEXTFILE_DIR/ils_refresh_marc.prom"
# The metrics must carry BOTH series on the success path (success 1
# AND a timestamp): a wrapper that cannot reach its own EXIT trap
# leaves a stale or absent timestamp and RefreshStale fires - the
# honest failure contract, verified green here.
do_ "pubmed metrics carry success and timestamp" lxc exec "$ILS_CT" -- bash -c "grep -q 'meshgraph_refresh_success{source=\"pubmed\"} 1' $TEXTFILE_DIR/ils_refresh_pubmed.prom && grep -q 'meshgraph_refresh_last_success{source=\"pubmed\"}' $TEXTFILE_DIR/ils_refresh_pubmed.prom"
do_ "marc metrics carry success and timestamp" lxc exec "$ILS_CT" -- bash -c "grep -q 'meshgraph_refresh_success{source=\"marc\"} 1' $TEXTFILE_DIR/ils_refresh_marc.prom && grep -q 'meshgraph_refresh_last_success{source=\"marc\"}' $TEXTFILE_DIR/ils_refresh_marc.prom"
finish
