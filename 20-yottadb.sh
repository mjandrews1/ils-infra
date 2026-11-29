#!/usr/bin/env bash
source "$(dirname "$0")/common.sh"; require_root
YDB_INSTALLER="ydbinstall.sh" # TODO-verify: fetch current from docs.yottadb.com
YDB_VER="r2.04"               # TODO-verify latest r2.x on provisioning day
ILS_CT="ils"; YDBDIR="/opt/yottadb"
execute_in_ils() { lxc exec "$ILS_CT" -- bash -c "$*"; }
# Found live Nov 29 2026: the hardcoded "test -x /opt/yottadb/ydb" drifted
# even though YottaDB r2.04 UTF-8 was installed - this check had NEVER run
# before (pre-trap sweeps always died at an earlier script). ydbinstall's
# installdir is not guaranteed to be /opt/yottadb: resolve the real one via
# the /usr/local/bin symlinks ydbinstall creates, then known installdirs.
ydb_installed() { lxc exec "$ILS_CT" -- bash -c 'p=$(readlink -f "$(command -v mumps 2>/dev/null)"); test -n "$p" && test -x "$(dirname "$p")/ydb" && exit 0; for d in /opt/yottadb /opt/yottadb/* /usr/local/lib/yottadb/*; do test -x "$d/ydb" && exit 0; done; exit 1'; }
if [[ "$MODE" == "apply" ]] && ! ydb_installed 2>/dev/null; then
    lxc exec "$ILS_CT" -- bash -c "curl -fsSLO https://download.yottadb.com/$YDB_INSTALLER" # canonical URL per yottadb.com Get Started (the gitlab raw path 404s; found live Nov 29 2026)
    lxc exec "$ILS_CT" -- bash -c "sudo bash ./$YDB_INSTALLER --utf8 --verbose $YDB_VER" \
    | tee /tmp/ydbinstall.log # TODO-verify installer flags
fi
do_ "yottadb installed" ydb_installed
# --- region layout: one region per global family, per the schema annex ---
cat > /tmp/region_layout.gde << 'EOF'
! /tmp/region_layout.gde - GDE script: schema-per-region layout
change -segment DEFAULT -file="$ydb_dir/ydb.dat" -access_method=BG -block=4096
change -region DEFAULT -record=4080 -key=255 -journal=enable -nnull_subscripts=false
add -name %ydb* -region=DEFAULT
add -region ENTITY -dyn_segment=ENTITY -record=4080 -key=1019 -journal=enable
add -segment ENTITY -file="$ydb_dir/ols/entity.dat" -block=16384
add -name ^entity -region=ENTITY
add -region MESH -dyn_segment=MESH -record=4080 -key=1019 -journal=enable
add -segment MESH -file="$ydb_dir/ols/mesh.dat" -block=16384
add -name ^mesh -region=MESH
add -region LINK -dyn_segment=LINK -record=4080 -key=1019 -journal=enable
add -segment LINK -file="$ydb_dir/ols/link.dat" -block=16384
add -name ^link* -region=LINK ! ^link, ^linkIdx, ^meshEdge
add -region ZCHG -dyn_segment=ZCHG -record=1019 -key=1019 -journal=enable
add -segment ZCHG -file="$ydb_dir/ols/zchg.dat" -block=4096
add -name ^zchg* -region=ZCHG ! ^zchg AND ^zchgSeq: the change log and its
! sequence counter are ONE unit for the sync daemon and the crash-recovery
! drill - same region, same journal. (Cross-layer fix, Nov 27 2026.)
add -region CIRC -dyn_segment=CIRC -record=4080 -key=1019 -journal=enable
add -segment CIRC -file="$ydb_dir/ols/circ.dat" -block=8192
add -name ^loan* -region=CIRC ! ^loan, ^loanSeq - written by CIRC.m
add -name ^item* -region=CIRC ! item status/loan pointers
add -name ^patron* -region=CIRC ! PII boundary: patron data lives ONLY here
add -region ERM -dyn_segment=ERM -record=4080 -key=1019 -journal=enable
add -segment ERM -file="$ydb_dir/ols/erm.dat" -block=8192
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
if [[ "$MODE" == "apply" && "${ILS_ANNEX:-" == "1" ]]; then
    lxc file push /tmp/region_layout.gde "$ILS_CT/tmp/"
    execute_in_ils 'export ydb_dir=$ydb_dir && $ydb_dist/mumps -run GDE < /tmp/region_layout.gde' # TODO-verify GDE invocation
    execute_in_ils 'cd $ydb_dir && $ydb_dist/mupip create -region=*' # creates .dat files
    execute_in_ils 'find $ydb_dir -name "*.dat" -exec $ydb_dist/mupip set -journal=enable,nobefore,file={}.mjl {} \;' # TODO-verify filter syntax
fi
# Check mode probes REALITY regardless of the gate: drift honestly reports
# "annex not built yet" until Phase 1, and passes from the moment it lands.
# Apply mode without the opt-in logs a SKIP, not a drift.
if [[ "$MODE" == "check" || "${ILS_ANNEX:-" == "1" ]]; then
    do_ "entity region exists" lxc exec "$ILS_CT" -- ls -l /opt/yottadb/ols/entity.dat
    do_ "journaling on all regions" lxc exec "$ILS_CT" -- ls /opt/yottadb/ols/*.mjl
else
    log "region annex: skipped (Phase 1 gate; apply with ILS_ANNEX=1 when Phase 1 begins)"
    log "journaling: skipped (Phase 1 gate)"
fi
finish
