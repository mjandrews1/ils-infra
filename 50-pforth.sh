#!/usr/bin/env bash
source "$(dirname "$0")/common.sh"; require_root
ILS_CT="ils"
# pForth is built from the meshgraph-ils repo (build-time ABI freeze; read-only
# words only - no ydb_set binding exists anywhere in the extension).
# The binary lands at /opt/pforth/build/pforth_standalone per the repo's
# ils/probes/build_pforth.sh (cross-layer fix, Nov 27 2026 - the build script
# is the authority on its own output path).
#
# RECORDED FALLBACK TRIGGER (decision, Nov 27 2026, design doc "Language-count
# decisions"): Forth is kept because read-only-by-construction mechanically
# enforces "globals are truth" at the probe layer. IF the pForth
# extension-mechanism TODO-verify turns ugly on current master at Phase 1,
# the probe layer folds into Python (yottadb binding, already present for the
# sync daemon) and read-only becomes discipline. If that happens: write the
# decision down with its reason, retire this script's build step, and move
# the probe words to Python - do not half-patch both.
PFORTH_BIN=/opt/pforth/build/pforth_standalone
if [[ "$MODE" == "apply" ]]; then
    # git may be absent in a fresh guest (the silent clone failure is what
    # the "repo cloned" DRIFT was showing); the build script installs the
    # rest of its own deps, but the clone happens before it runs.
    lxc exec "$ILS_CT" -- bash -c 'command -v git >/dev/null 2>&1 || { apt-get update -qq && DEBIAN_FRONTEND=noninteractive apt-get install -y -qq --no-install-recommends git; }'
    lxc exec "$ILS_CT" -- git clone https://github.com/mjandrews1/meshgraph-ils.git /opt/meshgraph-ils 2>/dev/null || true
fi
do_ "repo cloned" lxc exec "$ILS_CT" -- test -d /opt/meshgraph-ils
if [[ "$MODE" == "apply" ]]; then
    # pForth clone + build: bindings live at ils/probes/pforth_custom.c,
    # replacing csrc/pfcustom.c (the documented pForth extension point) in a
    # pinned philburk/pforth tree (e5617638c3a397c644fe82c6301711867a0ca1bf,
    # studied and written against exactly that commit). Read-only ABI:
    # YDB.GET YDB.DATA YDB.NEXT YDB.PREV YDB.NODE.NEXT YDB.BUF YDB.BUFLEN -
    # no ydb_set/delete/incr/lock binding anywhere in the extension.
    # Invoked with bash, never ./ - the GitHub connector lands repo files
    # 100644, so an exec-bit dependency here is a standing land mine (found
    # live Nov 29 2026: "Permission denied / Command not executable" with
    # the build never starting).
    lxc exec "$ILS_CT" -- bash -c "cd /opt/meshgraph-ils && bash ./ils/probes/build_pforth.sh"
fi
do_ "pforth binary present" lxc exec "$ILS_CT" -- test -x "$PFORTH_BIN"
# ILS-words probe: a real read-only round trip against the live entity
# region. Contract settled Nov 29 2026 against real r2.04 with live
# data in sandbox: the varname MUST carry the caret ("^entity" = the
# global; bare "entity" is a LOCAL that never touches the region);
# YDB.DATA returns a datacode (>= 0, 0 = undefined node) on any healthy
# region; YDB.NEXT ($O(^entity(""))) returns 0 with the first subscript
# when data exists and NODEEND (-151027922) at the end of the walk -
# NODEEND is what an EMPTY healthy region yields and is NOT an error
# (treating any nonzero as failure is what made attempts 4-5 fail).
# TODO-verify settled Nov 29 2026, against the pinned pForth tree: the
# CLI has NO -e option (pf_main.c parses only -i, -q, -d and an optional
# source FILE). Probes run as source files; the verdict rides BYE-CODE
# (pForth >= V2.0.0) - honored ONLY on clean EOF exit. Never end a probe
# file with BYE: THROW_BYE from inside an included source unwinds through
# the include machinery and the process exit code becomes 0, masking the
# verdict (seen live, attempt 4). So the file ends with plain "probe" and
# stdin </dev/null forces the EOF exit.
do_ "pforth binary with ILS words" lxc exec "$ILS_CT" -- bash -c 'd=""; for x in /usr/local/lib/yottadb/* /opt/yottadb /opt/yottadb/*; do test -x "$x/ydb" && d="$x" && break; done; test -n "$d" || exit 1; export ydb_dist="$d" ydb_gbldir=/var/lib/yottadb/ols/ils.gld; printf "%s\n" "-151027922 constant YDB.NODEEND" ": probe" "    s\" ^entity\" 0 0 YDB.DATA 0<" "    IF  .\" YDB-PROBE-FAIL data-status-negative\" CR  -1 BYE-CODE !" "    ELSE" "        s\" ^entity\" 0 0 YDB.NEXT" "        dup 0=      IF  drop .\" YDB-PROBE-OK first-subscript\" CR" "        ELSE dup YDB.NODEEND =" "                     IF  drop .\" YDB-PROBE-OK empty-walk-end\" CR" "        ELSE .\" YDB-PROBE-FAIL next-status \" . CR  -1 BYE-CODE !" "        THEN THEN" "    THEN" ";" "probe" > /tmp/ils-probe.4th; /opt/pforth/build/pforth_standalone -q /tmp/ils-probe.4th < /dev/null'
finish
