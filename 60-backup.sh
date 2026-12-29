#!/usr/bin/env bash
source "$(dirname "$0")/common.sh"; require_root
ILS_CT="ils"
# Cron lines carry LOG REDIRECTS (found live Nov 30 2026): the first backup
# cron run died on its unbound $ydb_dist and left ZERO trace - the guest has
# no MTA (/var/mail/root does not exist) and the line had no redirect, so
# cron's only record was the syslog CMD line. A silent-failure-class job
# must never vanish; output lands in /var/log/ils/*.log (the perf-cron
# pattern). The drill's own success line still goes to
# /var/log/ils/restore-drill.log; the cron redirect captures the rest.
CRON_LINE="30 2 * * * root /usr/local/sbin/ils-backup.sh >> /var/log/ils/backup.log 2>&1"
DRILL_LINE="30 3 * * 0 root /usr/local/sbin/ils-restore-drill.sh >> /var/log/ils/restore-drill-cron.log 2>&1"
TEXTFILE_DIR="/var/lib/prometheus-node-exporter/textfile"
# GATE (decision Nov 29 2026): the backup + restore-drill crons stay UNARMED
# until the Phase 1 GDE schema annex exists (regions ENTITY/MESH/LINK/ZCHG/
# CIRC/ERM, files under /var/lib/yottadb/ols - the LUKS data root; the
# installdir is /usr/local/lib/yottadb/<ver>, /opt/yottadb never existed).
# Marker: entity.dat. Sweeps SAY "gated", they never silently skip; when
# the annex lands, the next apply run arms both crons (grep-guarded, no
# dupes).
schema_annex_ready() { lxc exec "$ILS_CT" -- test -f /var/lib/yottadb/ols/entity.dat 2>/dev/null; }
# --- secrets pre-staged before any backup can exist (belt-and-suspenders,
# Nov 27 2026: the alert rules in the code drafts (BackupAge,
# ResticSnapshotAge, RestoreDrillFailed) are "silent failure would be
# catastrophic" class - they can only fire if the emitters below exist,
# and the emitters can only be honest if the secrets are gated first) ---
do_ "restic password file staged, mode 600" \
    lxc exec "$ILS_CT" -- bash -c 'test -f /etc/ils/restic.passwd && [ "$(stat -c %a /etc/ils/restic.passwd)" = "600" ]'
do_ "storage ssh key staged" lxc exec "$ILS_CT" -- test -f /etc/ils/storage_key
if [[ "$MODE" == "apply" ]]; then
    # jq: the drill parses `restic snapshots --json` with it; without jq the
    # drill fails blind (the first automatic drill run's exit-1 evidence
    # could not distinguish "no snapshots" from "no jq").
    lxc exec "$ILS_CT" -- apt-get install -y restic jq
    lxc exec "$ILS_CT" -- mkdir -p "$TEXTFILE_DIR" /var/log/ils
    # One-time legacy cleanup (Dec 10 2026): the failed Dec 10 02:30 run
    # left ~15G of staging stranded on the OLD tmpfs path; free /tmp for
    # transient work again (rm -rf on a missing dir is a no-op, exit 0).
    lxc exec "$ILS_CT" -- rm -rf /tmp/ils-backup-snapshot
    echo "apply: legacy /tmp/ils-backup-snapshot staging removed (if present)"
    cat > /tmp/ils-backup.sh << 'BACKUP_EOF'
#!/usr/bin/env bash
# Nightly coordinated backup: online mupip backup of EVERY region, then
# restic over the tailnet to storage. ARGS LIVE-GROUNDED against YottaDB
# r2.04 (Nov 30 2026 sandbox rehearsal, same release binary the guest
# runs): `mupip backup -online "*" <dir>` backs up all seven regions
# (including DEFAULT's ydb.dat) into <dir> under their BASE names and
# exits 0 with %YDB-I-BACKUPSUCCESS; the target dir must exist.
# NO journal extract, by decision: the nightly backup is the designed RPO
# posture (BackupAge fires at 26h); restic's client-side dedup makes an
# incremental second copy of the .mjl redundant at this scale, and
# point-in-time replay past the backup stays the crash-drill's in-machine
# path (journals share the LUKS volume, so they cannot outlive the disk
# anyway).
# Emits the timestamps the alert rules watch (BackupAge /
# ResticSnapshotAge). A run that cannot emit its own timestamp is a run
# that silently died: on ANY bail-out nothing is written, the previous
# timestamp goes stale and BackupAge fires within 26h - the honest
# failure contract. BackupMissing (absent()) clears on the FIRST success.
set -euo pipefail
# Installdir: PROBE known paths, never command -v/readlink chains (the
# lxc-exec PATH lesson, Nov 29 2026); $ydb_dist is exported so mupip runs.
d=""
for x in /usr/local/lib/yottadb/* /opt/yottadb /opt/yottadb/*; do test -x "$x/ydb" && d="$x" && break; done
test -n "$d" || { echo "ils-backup: ydb installdir not found" >&2; exit 1; }
export ydb_dist="$d" ydb_gbldir=/var/lib/yottadb/ols/ils.gld
export RESTIC_REPOSITORY="sftp:ils@storage:/srv/ils-restic"
export RESTIC_PASSWORD_FILE="/etc/ils/restic.passwd" # chmod 600, root-only (secret file, not in repo)
TEXTFILE=/var/lib/prometheus-node-exporter/textfile
SNAP=/var/tmp/ils-backup-snapshot
mkdir -p "$TEXTFILE" "$SNAP"
rm -rf "$SNAP"/*
# SPACE GATE (added Dec 10 2026): the Dec 10 02:30 run died live at the
# zchg.dat staging copy - "cp: error writing ... No space left on device"
# (backup.log): the corpus (entity.dat 19.44GB apparent + zchg.dat 1.32GB)
# outgrew the 16G tmpfs at /tmp, so staging now lives on DISK (/var/tmp;
# same pre/post cleanup, prom + restic semantics unchanged). The gate
# measures allocated need (du) + 10% against df avail and bails LOUDLY
# before mupip touches anything; per the honest failure contract nothing
# is written on bail, so BackupAge still fires at 26h.
DB_ROOT=/var/lib/yottadb/ols
YDB_AUX=/var/lib/yottadb
need=$(du -csB1 "$DB_ROOT"/*.dat "$YDB_AUX"/ydb.dat "$YDB_AUX"/%ydb*.dat 2>/dev/null | tail -1 | cut -f1 || true)
avail=$(df -B1 --output=avail /var/tmp | tail -1)
if [ -z "$need" ] || [ -z "$avail" ] || [ "$avail" -lt $((need + need / 10)) ]; then
    echo "ils-backup: space gate: need=${need:-0}B avail=${avail:-0}B on /var/tmp - bailing before mupip" >&2
    exit 1
fi
echo "ils-backup: space gate ok: need=${need}B avail=${avail}B on /var/tmp"
echo "ils-backup: mupip backup -online '*' -> $SNAP"
"$ydb_dist/mupip" backup -online "*" "$SNAP"
# The gld rides along: the one non-regenerable map of the region layout.
# (/opt/meshgraph-ils/etc from the old placeholder DOES NOT EXIST in the
# repo tree - found Nov 30 2026 - and would have failed `restic backup`
# on a nonexistent path; the repo clone is re-cloneable from git, the
# secrets are deliberately NOT backed up into the repo they unlock, so
# the non-regenerable set is exactly: region files + gld.)
cp /var/lib/yottadb/ols/ils.gld "$SNAP/"
echo "ils-backup: restic backup -> $RESTIC_REPOSITORY"
restic backup "$SNAP"
restic forget --keep-daily 7 --keep-weekly 4 --keep-monthly 12
rm -rf "$SNAP"
# Timestamps for the alert rules (atomic .tmp+mv: the textfile collector
# must never read a half-written .prom).
ts=$(date +%s)
snap_list=$(restic snapshots --json latest 2>/dev/null || echo '[]')
snap=$(echo "$snap_list" | jq -r '.[0].time' 2>/dev/null || echo 0)
snap_ep=$(date -d "$snap" +%s 2>/dev/null || echo "$ts")
printf 'meshgraph_mupip_backup_ts %s\nmeshgraph_restic_last_snapshot_ts %s\n' "$ts" "$snap_ep" \
    > "$TEXTFILE/ils_backup.prom.tmp"
mv "$TEXTFILE/ils_backup.prom.tmp" "$TEXTFILE/ils_backup.prom"
echo "ils-backup: OK backup_ts=$ts"
# Stale journal sweep (folded in Dec 3 2026; was a manual evidence-first
# purge protocol after the Dec 1 23:50 journal switch left ~1.9GB of
# timestamped .mjl_* residue): those files are crash-replay leftovers
# from journal switches; after THIS run's restic-verified backup they
# are redundant - the nightly backup is the designed RPO posture (see
# the NO-journal-extract decision above). LIVE FACT (first armed run,
# Dec 3 18:07 UTC): mupip backup -online switches the journal of EVERY
# journaled region (9 FILERENAME/JNLCREATE pairs per run), so each
# nightly backup CREATES 9 fresh .mjl_* generations - 6 under ols/
# plus ydb.mjl, %ydbaim.mjl and %ydbocto.mjl in /var/lib/yottadb/
# itself; the sweep root is therefore the WHOLE /var/lib/yottadb tree
# (an ols/-only root was the live-caught gap: the aux regions' residue
# would accumulate unbounded). Guards, in order:
#   1. placement: runs only AFTER the success evidence above; any
#      earlier failure (mupip, restic) bails before the sweep exists.
#   2. pattern: only *.mjl_* (switched-away generations); the ACTIVE
#      journals are plain *.mjl and cannot match.
#   3. age: -mmin +1440 (24h) so a same-run journal switch artifact is
#      never touched - proven live: the first run's own 9 fresh
#      artifacts survived it; steady state is ~2 generations live.
#   4. non-fatal: disk hygiene must not poison an already-emitted
#      success - a sweep problem logs a warning, the run stays OK.
sweep=$(find /var/lib/yottadb -name '*.mjl_*' -mmin +1440 -print 2>/dev/null || true)
if [ -n "$sweep" ]; then
    n=$(printf '%s\n' $sweep | wc -l)
    bytes=$(du -cb -- $sweep 2>/dev/null | tail -1 | cut -f1)
    rm -f -- $sweep
    echo "ils-backup: journal sweep removed $n stale journal file(s), ${bytes:-0} bytes freed"
else
    echo "ils-backup: journal sweep: nothing stale"
fi
BACKUP_EOF
    lxc file push /tmp/ils-backup.sh "$ILS_CT/usr/local/sbin/ils-backup.sh"
    lxc exec "$ILS_CT" -- chmod +x /usr/local/sbin/ils-backup.sh
    cat > /tmp/ils-restore-drill.sh << 'DRILL_EOF'
#!/usr/bin/env bash
# Weekly restore drill (Sundays 03:30 UTC): restic-restore the LATEST
# snapshot into scratch, verify integrity with YottaDB's own tooling
# (mupip integ -file, args live-grounded Nov 30 2026), compare the
# ^entity LEAF count with live, DISCARD, and record the exit code for
# the RestoreDrillFailed alert whatever happens (the EXIT trap fires on
# set -e bail-outs too). Read-only against the live db: the only live
# touch is the count walk; everything else happens on the restored copy.
set -euo pipefail
d=""
for x in /usr/local/lib/yottadb/* /opt/yottadb /opt/yottadb/*; do test -x "$x/ydb" && d="$x" && break; done
test -n "$d" || { echo "ils-restore-drill: ydb installdir not found" >&2; exit 1; }
export ydb_dist="$d" ydb_gbldir=/var/lib/yottadb/ols/ils.gld
export RESTIC_REPOSITORY="sftp:ils@storage:/srv/ils-restic"
export RESTIC_PASSWORD_FILE="/etc/ils/restic.passwd"
TEXTFILE=/var/lib/prometheus-node-exporter/textfile
SCRATCH=/var/tmp/restore-drill
rm -rf "$SCRATCH"; mkdir -p "$SCRATCH" "$TEXTFILE"
# SPACE GATE (added Dec 10 2026): the drill restores the full snapshot
# into SCRATCH; at the measured corpus size (~17.4GB of .dat) it no longer
# fits the 16G tmpfs either (the Dec 6 drill fit; entity.dat has grown
# since). Same disk-backed scratch + measured gate as ils-backup.sh. On
# bail the EXIT trap still records the failure -> RestoreDrillFailed.
DB_ROOT=/var/lib/yottadb/ols
YDB_AUX=/var/lib/yottadb
need=$(du -csB1 "$DB_ROOT"/*.dat "$YDB_AUX"/ydb.dat "$YDB_AUX"/%ydb*.dat 2>/dev/null | tail -1 | cut -f1 || true)
avail=$(df -B1 --output=avail /var/tmp | tail -1)
if [ -z "$need" ] || [ -z "$avail" ] || [ "$avail" -lt $((need + need / 10)) ]; then
    echo "ils-restore-drill: space gate: need=${need:-0}B avail=${avail:-0}B on /var/tmp - bailing before restore" >&2
    exit 1
fi
echo "ils-restore-drill: space gate ok: need=${need}B avail=${avail}B on /var/tmp"
drill_finish() {
    ec=$?
    printf 'meshgraph_restore_drill_exit %s\n' "$ec" \
        > "$TEXTFILE/ils_drill.prom.tmp"
    mv "$TEXTFILE/ils_drill.prom.tmp" "$TEXTFILE/ils_drill.prom"
    rm -rf "$SCRATCH"
}
trap drill_finish EXIT
# Zero snapshots is an HONEST failure: there is nothing to drill until
# ils-backup.sh has produced the first real backup (this exact case fired
# the first automatic drill run, Sunday Nov 29 03:30 UTC, exit 1).
snap_list=$(restic snapshots --json latest 2>/dev/null || echo '[]')
nsnap=$(echo "$snap_list" | jq 'length')
if [ "${nsnap:-0}" -lt 1 ]; then
    echo "ils-restore-drill: no restic snapshots - run ils-backup.sh first"
    exit 1
fi
snap=$(echo "$snap_list" | jq -r '.[0].short_id')
echo "ils-restore-drill: drilling snapshot $snap"
restic restore "$snap" --target "$SCRATCH"
# Locate the restored .dat set (restic recreates absolute backup paths
# under the target; find is robust to that layout).
ent=$(find "$SCRATCH" -name entity.dat | head -1)
test -n "$ent" || { echo "ils-restore-drill: entity.dat not in restored snapshot" >&2; exit 1; }
datdir=$(dirname "$ent")
# Integrity: restic verified the ciphertext; YottaDB verifies the data.
for f in "$datdir"/*.dat; do
    echo "ils-restore-drill: mupip integ $(basename "$f")"
    "$ydb_dist/mupip" integ -file "$f" > /dev/null
done
# Live count: LEAF-level walk of ^entity. A single-level $order counts
# FAMILIES, not records (grounded live Nov 30 2026: it printed count=1
# over 2000 records; the two-level walk prints 2000).
live=$("$ydb_dist/mumps" -direct 2>/dev/null << 'MUMPS_EOF' | grep -o 'count=[0-9]*' | head -1 | cut -d= -f2
set c=0,n="" f  s n=$o(^entity(n)) q:n=""  s m="" f  s m=$o(^entity(n,m)) q:m=""  s c=c+1
write "count=",c,!
halt
MUMPS_EOF
)
# Restored count: generate a scratch gld mapping the annex regions onto
# the RESTORED files (live-grounded Nov 30 2026: GDE honors variable-
# expanded -file= paths; -file= stays the LAST qualifier on segment
# lines), then walk the same leaves through it.
ydb_gbldir="$SCRATCH/drill.gld" "$ydb_dist/mumps" -run GDE > /dev/null << GDE_EOF
change -segment DEFAULT -access_method=BG -block=4096 -file=${datdir}/ydb.dat
change -region DEFAULT -record=4080 -key=255
add -region ENTITY -dynamic=ENTITY -record=4080 -key=1019
add -segment ENTITY -block=16384 -file=${datdir}/entity.dat
add -name entity -region=ENTITY
add -region MESH -dynamic=MESH -record=4080 -key=1019
add -segment MESH -block=16384 -file=${datdir}/mesh.dat
add -name mesh -region=MESH
add -region LINK -dynamic=LINK -record=4080 -key=1019
add -segment LINK -block=16384 -file=${datdir}/link.dat
add -name link* -region=LINK
add -region ZCHG -dynamic=ZCHG -record=1019 -key=1019
add -segment ZCHG -block=4096 -file=${datdir}/zchg.dat
add -name zchg* -region=ZCHG
add -region CIRC -dynamic=CIRC -record=4080 -key=1019
add -segment CIRC -block=8192 -file=${datdir}/circ.dat
add -name loan* -region=CIRC
add -name item* -region=CIRC
add -name patron* -region=CIRC
add -region ERM -dynamic=ERM -record=4080 -key=1019
add -segment ERM -block=8192 -file=${datdir}/erm.dat
add -name erm -region=ERM
add -name isn -region=ERM
exit
GDE_EOF
restored=$(ydb_gbldir="$SCRATCH/drill.gld" "$ydb_dist/mumps" -direct 2>/dev/null << 'MUMPS_EOF' | grep -o 'count=[0-9]*' | head -1 | cut -d= -f2
set c=0,n="" f  s n=$o(^entity(n)) q:n=""  s m="" f  s m=$o(^entity(n,m)) q:m=""  s c=c+1
write "count=",c,!
halt
MUMPS_EOF
)
test -n "$live" && test -n "$restored" || {
    echo "ils-restore-drill: count extraction failed live='$live' restored='$restored'" >&2
    exit 1
}
echo "ils-restore-drill: live=$live restored=$restored snap=$snap"
if [ "$live" != "$restored" ]; then
    echo "ils-restore-drill: MISMATCH live=$live restored=$restored" >&2
    exit 1
fi
echo "ils-restore-drill: MATCH $live=$restored"
mkdir -p /var/log/ils
echo "drill OK $(date -Is) snap=$snap live=$live restored=$restored" >> /var/log/ils/restore-drill.log
DRILL_EOF
    lxc file push /tmp/ils-restore-drill.sh "$ILS_CT/usr/local/sbin/ils-restore-drill.sh"
    lxc exec "$ILS_CT" -- chmod +x /usr/local/sbin/ils-restore-drill.sh
    # --- PHASE C CONVERSION (Dec 30 2026, the 97 precedent): the
    # backup AND the weekly restore drill move off cron onto the
    # supervised timer class - journal-carried (journalctl -u
    # ils-backup / ils-restore-drill), Persistent (missed runs fire at
    # next boot), Restart=on-failure on both services. No immediate
    # service start here: both are minutes-class jobs that ran via
    # cron last night; the timer's armed state is the evidence. ---
    if schema_annex_ready; then
        printf '%s\n' '[Unit]' \
'Description=ILS nightly engine backup (one-shot, started by ils-backup.timer)' \
'' '[Service]' 'Type=oneshot' \
'ExecStart=/usr/local/sbin/ils-backup.sh' \
'Restart=on-failure' 'RestartSec=10' \
            | lxc exec "$ILS_CT" -- tee /etc/systemd/system/ils-backup.service >/dev/null
        printf '%s\n' '[Unit]' \
'Description=ILS nightly backup timer (daily 02:30 UTC; Persistent)' \
'' '[Timer]' 'OnCalendar=*-*-* 02:30:00 UTC' 'Persistent=true' \
'' '[Install]' 'WantedBy=timers.target' \
            | lxc exec "$ILS_CT" -- tee /etc/systemd/system/ils-backup.timer >/dev/null
        printf '%s\n' '[Unit]' \
'Description=ILS weekly restore drill (one-shot, started by ils-restore-drill.timer)' \
'' '[Service]' 'Type=oneshot' \
'ExecStart=/usr/local/sbin/ils-restore-drill.sh' \
'Restart=on-failure' 'RestartSec=10' \
            | lxc exec "$ILS_CT" -- tee /etc/systemd/system/ils-restore-drill.service >/dev/null
        printf '%s\n' '[Unit]' \
'Description=ILS weekly restore-drill timer (Sun 03:30 UTC; Persistent)' \
'' '[Timer]' 'OnCalendar=Sun *-*-* 03:30:00 UTC' 'Persistent=true' \
'' '[Install]' 'WantedBy=timers.target' \
            | lxc exec "$ILS_CT" -- tee /etc/systemd/system/ils-restore-drill.timer >/dev/null
        lxc exec "$ILS_CT" -- systemctl daemon-reload
        lxc exec "$ILS_CT" -- systemctl enable --now ils-backup.timer
        lxc exec "$ILS_CT" -- systemctl enable --now ils-restore-drill.timer
    fi
    # THE CONVERSION'S R1 LINE: the cron.d file dies here (both lines,
    # backup AND drill, lived in it).
    lxc exec "$ILS_CT" -- rm -f /etc/cron.d/ils-backup
fi
do_ "restic installed" lxc exec "$ILS_CT" -- restic version
do_ "jq installed (drill JSON parse)" lxc exec "$ILS_CT" -- jq --version
if schema_annex_ready; then
    do_ "backup timer enabled (daily 02:30 UTC, Persistent)" lxc exec "$ILS_CT" -- systemctl is-enabled ils-backup.timer
    do_ "backup timer active" lxc exec "$ILS_CT" -- systemctl is-active ils-backup.timer
    do_ "backup service carries crash supervision" lxc exec "$ILS_CT" -- grep -q "Restart=on-failure" /etc/systemd/system/ils-backup.service
else
    drift "backup timers gated until Phase 1 schema annex (/var/lib/yottadb/ols/entity.dat absent)"
fi
do_ "THE CONVERSION: the backup cron.d is GONE (Phase C R1)" lxc exec "$ILS_CT" -- test ! -e /etc/cron.d/ils-backup
# Scheduled restore drill (weekly Sunday 03:30 UTC, to /var/tmp inside the
# guest, verify + discard). Existence guard INSIDE the guest: the disarm
# above may have just removed the cron file, and lxc exec relays the
# guest's stderr to the terminal (found live Nov 29 2026).
if schema_annex_ready; then
    do_ "restore-drill timer enabled (Sun 03:30 UTC, Persistent)" lxc exec "$ILS_CT" -- systemctl is-enabled ils-restore-drill.timer
    do_ "restore-drill timer active" lxc exec "$ILS_CT" -- systemctl is-active ils-restore-drill.timer
    do_ "drill service carries crash supervision" lxc exec "$ILS_CT" -- grep -q "Restart=on-failure" /etc/systemd/system/ils-restore-drill.service
else
    drift "restore-drill timers gated until Phase 1 schema annex (/var/lib/yottadb/ols/entity.dat absent)"
fi
# The staged backup script must carry the stale journal sweep (the
# find/mjl_* needle catches it; a guest-side edit that removed it is
# honest drift, not a silent pass).
if schema_annex_ready; then
    do_ "journal sweep staged in ils-backup.sh" lxc exec "$ILS_CT" -- grep -qF 'mjl_*' /usr/local/sbin/ils-backup.sh
fi
# Immediate evidence (the watch/perf pattern): with the annex present an
# apply runs the REAL backup and then the REAL drill once, so the first
# restic snapshot, the first BackupMissing clear and the first drill MATCH
# all land NOW instead of at the next cron slot; a failure aborts apply
# loudly (set -e).
if [[ "$MODE" == "apply" ]] && schema_annex_ready; then
    lxc exec "$ILS_CT" -- /usr/local/sbin/ils-backup.sh
    lxc exec "$ILS_CT" -- /usr/local/sbin/ils-restore-drill.sh
fi
finish
