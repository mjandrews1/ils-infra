#!/usr/bin/env bash
source "$(dirname "$0")/common.sh"; require_root
YDB_INSTALLER="ydbinstall.sh" # TODO-verify: fetch current from docs.yottadb.com
YDB_VER="r2.04"               # TODO-verify latest r2.x on provisioning day
ILS_CT="ils"
# Data root (NOT the installdir): the GDE annex files live on the LUKS
# passthrough the LXD profile maps into the guest at /var/lib/yottadb
# (host /var/lib/ils/ydb). Found live Nov 29 2026: ydbinstall put r2.04 at
# /usr/local/lib/yottadb/r204 and /opt/yottadb never existed - the draft's
# /opt/yottadb path was a transcription assumption, and data there would
# have MISSED the LUKS volume entirely.
YDBDIR="/var/lib/yottadb"
execute_in_ils() { lxc exec "$ILS_CT" -- bash -c "$*"; }
# Resolve the installdir via the /usr/local/bin symlinks ydbinstall creates
# (the old hardcoded "test -x /opt/yottadb/ydb" drifted on a correctly
# installed system - found live Nov 29 2026).
ydb_installed() { lxc exec "$ILS_CT" -- bash -c 'p=$(readlink -f "$(command -v mumps 2>/dev/null)"); test -n "$p" && test -x "$(dirname "$p")/ydb" && exit 0; for d in /opt/yottadb /opt/yottadb/* /usr/local/lib/yottadb/*; do test -x "$d/ydb" && exit 0; done; exit 1'; }
if [[ "$MODE" == "apply" ]] && ! ydb_installed 2>/dev/null; then
    lxc exec "$ILS_CT" -- bash -c "curl -fsSLO https://download.yottadb.com/$YDB_INSTALLER" # canonical URL per yottadb.com Get Started (the gitlab raw path 404s; found live Nov 29 2026)
    lxc exec "$ILS_CT" -- bash -c "sudo bash ./$YDB_INSTALLER --utf8 --verbose $YDB_VER" \
    | tee /tmp/ydbinstall.log # TODO-verify installer flags
fi
do_ "yottadb installed" ydb_installed
# --- region layout: one region per global family, per the schema annex ---
# Segment files use EXPLICIT paths under the LUKS data root: the draft's
# "export ydb_dir=$ydb_dir" exported an empty value (TODO-verify on GDE
# env-var expansion), and explicit paths leave no ambiguity about where
# the .dat files land.
cat > /tmp/region_layout.gde << 'EOF'
! /tmp/region_layout.gde - GDE script: schema-per-region layout
change -segment DEFAULT -file="/var/lib/yottadb/ydb.dat" -access_method=BG -block=4096
change -region DEFAULT -record=4080 -key=255 -journal=enable -nnull_subscripts=false
add -name %ydb* -region=DEFAULT
add -region ENTITY -dyn_segment=ENTITY -record=4080 -key=1019 -journal=enable
add -segment ENTITY -file="/var/lib/yottadb/ols/entity.dat" -block=16384
add -name ^entity -region=ENTITY
add -region MESH -dyn_segment=MESH -record=4080 -key=1019 -journal=enable
add -segment MESH -file="/var/lib/yottadb/ols/mesh.dat" -block=16384
add -name ^mesh -region=MESH
add -region LINK -dyn_segment=LINK -record=4080 -key=1019 -journal=enable
add -segment LINK -file="/var/lib/yottadb/ols/link.dat" -block=16384
add -name ^link* -region=LINK ! ^link, ^linkIdx, ^meshEdge
add -region ZCHG -dyn_segment=ZCHG -record=1019 -key=1019 -journal=enable
add -segment ZCHG -file="/var/lib/yottadb/ols/zchg.dat" -block=4096
add -name ^zchg* -region=ZCHG ! ^zchg AND ^zchgSeq: the change log and its
! sequence counter are ONE unit for the sync daemon and the crash-recovery
! drill - same region, same journal. (Cross-layer fix, Nov 27 2026.)
add -region CIRC -dyn_segment=CIRC -record=4080 -key=1019 -journal=enable
add -segment CIRC -file="/var/lib/yottadb/ols/circ.dat" -block=8192
add -name ^loan* -region=CIRC ! ^loan, ^loanSeq - written by CIRC.m
add -name ^item* -region=CIRC ! item status/loan pointers
add -name ^patron* -region=CIRC ! PII boundary: patron data lives ONLY here
add -region ERM -dyn_segment=ERM -record=4080 -key=1019 -journal=enable
add -segment ERM -file="/var/lib/yottadb/ols/erm.dat" -block=8192
add -name ^erm -region=ERM
add -name ^isn -region=ERM ! ^isn (issn-issnl) rides ERM/serial identity
show -name
exit
EOF
# GATE (decision Nov 29 2026): the GDE schema annex below is PHASE-1 work.
# 20-yottadb verifies the installation here and now; region creation runs
# only on an explicit opt-in (ILS_ANNEX=1) so a routine apply sweep can
# never half-land the annex (the GDE/mupip invocations still carry Phase-1
# TODO-verify items, and 60-backup arms its crons the moment entity.dat
# appears - the annex must land deliberately, all at once).
if [[ "$MODE" == "apply" && "${ILS_ANNEX:-}" == "1" ]]; then
    lxc file push /tmp/region_layout.gde "$ILS_CT/tmp/"
    # Installdir resolution: PROBE known paths (same set as ydb_installed),
    # never command -v/readlink chains. Found live Nov 29 2026: inside
    # `lxc exec` the command -v chain resolved to an empty installdir and
    # the GDE step tried to execute "//mumps" (exit 127, which lxc surfaces
    # as "Error: Command not found"; the annex aborted before any region
    # landed). ydb_dist + ydb_gbldir are exported so GDE, mupip create and
    # mupip set all read the SAME layout; the gld lives on the LUKS volume
    # beside the data it describes (/var/lib/yottadb/ols/ils.gld).
    # One chained command, so the annex lands all-at-once or not at all,
    # per the gate's own rule. TODO-verify settles live on the next run:
    # GDE honoring $ydb_gbldir, bare `mupip create` reading it, journal
    # argument form. Journal files take the <name>.mjl convention (the
    # --check probe below greps ols/*.mjl).
    # Gap-audit item 5 (predicted Nov 25, found live Nov 29 2026): the
    # passthrough volume is owned by host root (uid 0), which is UNMAPPED
    # in the unprivileged guest - guest root's mkdir died "Permission
    # denied". Hand the volume to the uid the guest's root is actually
    # mapped to (default 100000), read from the guest's own uid_map/gid_map
    # so nothing is hardcoded; in a privileged container the same lines
    # resolve to 0:0 and are a harmless no-op. Host keeps read paths
    # (restic, auditd) either way. Idempotent: re-apply re-owns nothing new.
    YDB_UID="$(lxc exec "$ILS_CT" -- awk 'NR==1{print $2}' /proc/self/uid_map)"
    YDB_GID="$(lxc exec "$ILS_CT" -- awk 'NR==1{print $2}' /proc/self/gid_map)"
    chown -R "$YDB_UID:$YDB_GID" /var/lib/ils/ydb
    YDB_PROBE='d=""; for x in /usr/local/lib/yottadb/* /opt/yottadb /opt/yottadb/*; do test -x "$x/ydb" && d="$x" && break; done; test -n "$d" || { echo "ydb installdir not found" >&2; exit 1; }; export ydb_dist="$d" ydb_gbldir=/var/lib/yottadb/ols/ils.gld'
    execute_in_ils "$YDB_PROBE"'
        mkdir -p /var/lib/yottadb/ols && cd /var/lib/yottadb &&
        "$d/mumps" -run GDE < /tmp/region_layout.gde &&
        "$d/mupip" create &&
        for f in /var/lib/yottadb/ydb.dat /var/lib/yottadb/ols/*.dat; do
            test -e "$f" || { echo "mupip create did not produce $f" >&2; exit 1; }
            "$d/mupip" set -journal="enable,nobefore,file=${f%.dat}.mjl" "$f" || exit 1
        done' # TODO-verify: gld at $ydb_gbldir, bare mupip create, journal args
fi
# Check mode probes REALITY regardless of the gate: drift honestly reports
# "annex not built yet" until Phase 1, and passes from the moment it lands.
# Apply mode without the opt-in logs a SKIP, not a drift.
if [[ "$MODE" == "check" || "${ILS_ANNEX:-}" == "1" ]]; then
    do_ "entity region exists" lxc exec "$ILS_CT" -- ls -l "$YDBDIR/ols/entity.dat"
    # Glob must expand INSIDE the guest: unquoted, the HOST shell expands
    # $YDBDIR/ols/*.mjl against the host tree, where /var/lib/yottadb does
    # not exist (host path is /var/lib/ils/ydb), so the literal "*"
    # survives to `lxc exec`, which runs no shell, and guest ls looks for
    # a file literally named "*". Found live Nov 29 2026 with all 7 .mjl
    # present. bash -c keeps expansion in the guest.
    do_ "journaling on all regions" lxc exec "$ILS_CT" -- bash -c "ls $YDBDIR/ols/*.mjl"
else
    log "region annex: skipped (Phase 1 gate; apply with ILS_ANNEX=1 when Phase 1 begins)"
    log "journaling: skipped (Phase 1 gate)"
fi
finish
