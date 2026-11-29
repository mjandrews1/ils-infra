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
! Syntax live-verified against YottaDB r2.04 (sandbox rehearsal, Nov 29
! 2026, same release binary the guest runs): names are BARE (entity, not
! ^entity); add -region takes -DYNAMIC= (not -dyn_segment=); journals are
! -JOURNAL=(nobefore_image) (ENABLE is not a GDE keyword); -FILE= must be
! the LAST qualifier on a segment line (it swallows everything after it -
! found live when mupip create emitted a file literally named
! "entity.dat -block=16384"); -nnull_subscripts is not a valid qualifier
! here (template default already covers it). Comments on their own lines.
change -segment DEFAULT -access_method=BG -block=4096 -file=/var/lib/yottadb/ydb.dat
change -region DEFAULT -record=4080 -key=255 -journal=(nobefore_image)
add -name %ydb* -region=DEFAULT
add -region ENTITY -dynamic=ENTITY -record=4080 -key=1019 -journal=(nobefore_image)
add -segment ENTITY -block=16384 -file=/var/lib/yottadb/ols/entity.dat
add -name entity -region=ENTITY
add -region MESH -dynamic=MESH -record=4080 -key=1019 -journal=(nobefore_image)
add -segment MESH -block=16384 -file=/var/lib/yottadb/ols/mesh.dat
add -name mesh -region=MESH
add -region LINK -dynamic=LINK -record=4080 -key=1019 -journal=(nobefore_image)
add -segment LINK -block=16384 -file=/var/lib/yottadb/ols/link.dat
! ^link, ^linkIdx, ^meshEdge ride LINK
add -name link* -region=LINK
add -region ZCHG -dynamic=ZCHG -record=1019 -key=1019 -journal=(nobefore_image)
add -segment ZCHG -block=4096 -file=/var/lib/yottadb/ols/zchg.dat
! ^zchg AND ^zchgSeq: the change log and its sequence counter are ONE
! unit for the sync daemon and the crash-recovery drill - same region,
! same journal. (Cross-layer fix, Nov 27 2026.)
add -name zchg* -region=ZCHG
add -region CIRC -dynamic=CIRC -record=4080 -key=1019 -journal=(nobefore_image)
add -segment CIRC -block=8192 -file=/var/lib/yottadb/ols/circ.dat
! ^loan, ^loanSeq - written by CIRC.m; item status/loan pointers;
! PII boundary: patron data lives ONLY here
add -name loan* -region=CIRC
add -name item* -region=CIRC
add -name patron* -region=CIRC
add -region ERM -dynamic=ERM -record=4080 -key=1019 -journal=(nobefore_image)
add -segment ERM -block=8192 -file=/var/lib/yottadb/ols/erm.dat
! ^erm; ^isn (issn-issnl) rides ERM/serial identity
add -name erm -region=ERM
add -name isn -region=ERM
show -name
exit
EOF
# GATE (decision Nov 29 2026): the GDE schema annex below is PHASE-1 work.
# 20-yottadb verifies the installation here and now; region creation runs
# only on an explicit opt-in (ILS_ANNEX=1) so a routine apply sweep can
# never half-land the annex (60-backup arms its crons the moment entity.dat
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
    # The annex chain below is live-verified end-to-end in a YottaDB r2.04
    # sandbox rehearsal (Nov 29 2026) with the same release binary:
    #  - GDE + bare `mupip create` honor $ydb_gbldir and emit exactly the
    #    seven .dat files with the intended names.
    #  - journaling does NOT auto-start from the GDE -journal= qualifier
    #    alone (no .mjl appears on first open): the explicit mupip set loop
    #    is what arms it. The positional-FILE form (mupip set
    #    -journal=... FILE) is CLIERR in r2.04; the verified form is
    #    -region=<R> -journal="enable,nobefore,file=<path>".
    #  - Idempotency, tested live: GDE `add` errors OBJDUP and mupip
    #    create errors DBOPNERR once the files exist, so the chain skips
    #    both when ols/entity.dat is already there; `mupip set -journal`
    #    is safe to re-run (an existing .mjl is rotated to
    #    <name>.mjl_<timestamp>, history preserved), so the loop always
    #    runs and reconciles journal state after any partial landing.
    #  - Journal files take the <name>.mjl convention (the --check probe
    #    below greps ols/*.mjl); DEFAULT's journal lives at the data root.
    YDB_PROBE='d=""; for x in /usr/local/lib/yottadb/* /opt/yottadb /opt/yottadb/*; do test -x "$x/ydb" && d="$x" && break; done; test -n "$d" || { echo "ydb installdir not found" >&2; exit 1; }; export ydb_dist="$d" ydb_gbldir=/var/lib/yottadb/ols/ils.gld'
    execute_in_ils "$YDB_PROBE"'
        mkdir -p /var/lib/yottadb/ols && cd /var/lib/yottadb &&
        if [ ! -e ols/entity.dat ]; then
            "$d/mumps" -run GDE < /tmp/region_layout.gde &&
            "$d/mupip" create || exit 1
        else
            echo "annex layout already present; reconciling journals only"
        fi &&
        for f in ydb.dat ols/entity.dat ols/mesh.dat ols/link.dat ols/zchg.dat ols/circ.dat ols/erm.dat; do
            test -e "$f" || { echo "annex did not produce $f" >&2; exit 1; }
        done &&
        for r in DEFAULT ENTITY MESH LINK ZCHG CIRC ERM; do
            if [ "$r" = DEFAULT ]; then j=/var/lib/yottadb/ydb.mjl; else j=/var/lib/yottadb/ols/${r,,}.mjl; fi
            "$d/mupip" set -region="$r" -journal="enable,nobefore,file=$j" || exit 1
        done'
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
