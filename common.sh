#!/usr/bin/env bash
# Shared harness: every script sources this. --check flips global MODE.
set -euo pipefail
MODE="apply"; CHECKS_Passed=0; CHECKS_Failed=0
FINISHED=""
[[ "${1:-}" == "--check" ]] && MODE="check"
log() { printf '%s [%s] %s\n' "$(date -Is)" "${MODE}" "$*" >&2; }
ok() { CHECKS_Passed=$((CHECKS_Passed+1)); log "PASS: $*"; }
drift() { CHECKS_Failed=$((CHECKS_Failed+1)); log "DRIFT: $*"; }
require_root() { [[ $EUID -eq 0 ]] || { log "must run as root"; exit 2; }; }
# do_ <description> <command...> - runs in apply mode; verifies by exit code in --check.
# Nov 29 2026 fix: a failing do_ in apply mode died via set -e with NO FAIL
# line and NO summary (live cost: storage.sh run on the wrong host aborted
# invisibly mid-script). Apply-mode failures now log a loud FAIL line,
# count in the summary, and return nonzero; unguarded calls still abort
# through set -e, and the EXIT trap guarantees a final ABORT summary
# either way. Guarded "do_ ... || drift" keeps working (drift explains).
do_() {
    local desc="$1"; shift
    local rc=0
    if [[ "$MODE" == "check" ]]; then
        if "$@" >/dev/null 2>&1; then ok "$desc"; else drift "$desc"; fi
    else
        log "APPLY: $desc"
        "$@" || rc=$?
        if [[ $rc -ne 0 ]]; then
            CHECKS_Failed=$((CHECKS_Failed+1))
            log "FAIL: $desc (exit $rc)"
            return $rc
        fi
    fi
}
# file_contains <file> <needle> - idempotent config-append guard
file_contains() { grep -qF -- "$2" "$1" 2>/dev/null; }
finish() {
    FINISHED=1
    log "summary: ${CHECKS_Passed} passed, ${CHECKS_Failed} failed"
    [[ $CHECKS_Failed -eq 0 ]] || exit 1
}
trap '[[ -n "${FINISHED:-}" ]] || log "ABORT: summary: ${CHECKS_Passed} passed, ${CHECKS_Failed} failed (exit $?)"' EXIT
