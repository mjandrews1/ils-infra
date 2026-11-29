#!/usr/bin/env bash
# 85-drill.sh - §7.1 crash-recovery drill: kill -9 mid-load, restore from
# backup, replay the journal, compare $order(^entity(""),-1). The journal
# promise this proves: restore + after-image journal replay reproduces
# the post-crash committed state EXACTLY.
#
# Rehearsed end-to-end against real YottaDB r2.04 (Nov 29 2026, sandbox
# with the same release binary): kill -9 at ~3s lands mid-load (~2800 of
# 200000 keys), journal header flips to Crash TRUE, first post-crash open
# reads intact with no manual action, restore+replay reproduces the
# post-crash key exactly (MATCH). Facts baked into the guest script:
#  - mupip journal -recover -forward takes the JOURNAL file, not the .dat
#    (a .dat arg errors JNLBADLABEL "Found GDSDYNUN").
#  - On an intact post-crash db the explicit recover is a no-op error
#    (JNLDBTNNOMATCH, db already current) - the meaningful recovery is
#    restore-from-backup + replay, which is what this drill does.
#  - Recovery leaves journaling OFF on the recovered db: the script
#    re-arms it (verified JNLCREATE fresh + JNLSTATE ON).
#  - Forward recovery needs the restored db EXACTLY at the journal's
#    beginning transaction (rehearsal run 2 errored JNLDBTNNOMATCH with
#    the db 2 txns past it): the script resets the journal at drill start
#    so the backup always sits at that point, on every run.
#  - mupip set -journal=off does NOT rename or recreate the journal file
#    (verified live); renames to <name>_<timestamp> happen at re-arm over
#    an existing file.
#  - h inside a for body is HALT, not hang: the load loop keeps halt on
#    its own line or the "crash" lands on an already-clean writer
#    (drill bug found in rehearsal).
#
# GATE: the drill ends with `kill ^entity` - it can NEVER run inside a
# routine apply sweep. Explicit opt-in only (same discipline as the
# ILS_ANNEX gate in 20-yottadb.sh), plus a guest-side refusal if ^entity
# holds ANY data, so the drill is safe to keep in the repo permanently.
source "$(dirname "$0")/common.sh"; require_root
ILS_CT="ils"

if [[ "$MODE" == "apply" && "${ILS_DRILL:-}" == "1" ]]; then
    cat > /tmp/85-drill-guest.sh << 'EOF'
#!/usr/bin/env bash
# §7.1 crash drill, guest side. Runs as guest root inside the ils guest.
set -u
d=""
for x in /usr/local/lib/yottadb/* /opt/yottadb /opt/yottadb/*; do test -x "$x/ydb" && d="$x" && break; done
test -n "$d" || { echo "ydb installdir not found" >&2; exit 1; }
export ydb_dist="$d" ydb_gbldir=/var/lib/yottadb/ols/ils.gld
G=/var/lib/yottadb/ols/entity.dat
J=/var/lib/yottadb/ols/entity.mjl
BK=/var/lib/yottadb/ols/entity-backup.dat
EV=/var/lib/yottadb/ols/drill-last.txt
# Post-crash first-open needs no manual recovery (verified in rehearsal),
# but recover/set need EXCLUSIVE access: make sure no writer survives.
lastkey() { printf 'w "LAST[",$order(^entity(""),-1),"]",! h' | "$d/mumps" -direct 2>/dev/null | grep -o 'LAST\[[^]]*\]' | head -1; }

# SAFETY: the drill wipes ^entity at the end. Refuse on any real data.
k=$(lastkey); [ "$k" = "LAST[]" ] || { echo "REFUSING: ^entity is not empty ($k) - the drill would destroy data" >&2; exit 3; }
echo "safety: region empty, proceeding"

# 0. Fresh journal so the backup sits EXACTLY at the journal's beginning
#    transaction: forward recovery replays a journal onto a db at that
#    exact point (found live in rehearsal run 2: a backup even 2 txns past
#    the journal start -> JNLDBTNNOMATCH/MUNOACTION and no replay). This
#    makes every drill run, not just the first one on a fresh annex,
#    deterministic. Region is empty and drill journals carry no history.
"$d/mupip" set -region=ENTITY -journal="off" > /dev/null 2>&1 || { echo "journal off failed" >&2; exit 1; }
rm -f "$J" "$J"_*
"$d/mupip" set -region=ENTITY -journal="enable,nobefore,file=$J" > /dev/null 2>&1 || { echo "journal arm failed" >&2; exit 1; }
echo "journal reset: fresh $J at the current transaction"

# 1. Backup point (simulates the restic snapshot 60-backup takes).
cp "$G" "$BK" || { echo "backup copy failed" >&2; exit 1; }
echo "backup point taken: $BK"

# 2. Load with halt on its OWN line (h inside the for body = HALT), then
#    kill -9 the exact writer PID mid-load.
printf 'for i=1:1:200000 set ^entity(i)="drill" hang .001\nh\n' > /tmp/load.m
"$d/mumps" -direct < /tmp/load.m > /dev/null 2>&1 &
LOADPID=$!
sleep 3
MID=$(lastkey); echo "mid-load last key: $MID"
kill -9 $LOADPID; sleep 1

# 3. The kill must have landed mid-load: the journal header records the
#    crash. A clean TRUE here is what makes the drill meaningful.
"$d/mupip" journal -show -forward "$J" 2>&1 | grep -E "Crash +TRUE" > /dev/null \
    || { echo "journal header did not record Crash TRUE - kill did not land mid-load?" >&2; exit 5; }
echo "journal header: Crash TRUE"
POST=$(lastkey); echo "post-crash last key: $POST"

# 4. Restore-from-backup + journal replay (the §7.1 promise).
"$d/mupip" set -region=ENTITY -journal="off" > /dev/null 2>&1 || { echo "journal off failed" >&2; exit 1; }
cp "$BK" "$G" || { echo "restore from backup failed" >&2; exit 1; }
"$d/mupip" journal -recover -forward "$J" > /tmp/recover.log 2>&1 \
    || { cat /tmp/recover.log >&2; exit 6; }
grep -q "JNLSUCCESS" /tmp/recover.log || { echo "recover did not report success" >&2; cat /tmp/recover.log >&2; exit 6; }
REPLAY=$(lastkey); echo "after restore+replay last key: $REPLAY"

# 5. THE comparison line.
[ "$POST" = "$REPLAY" ] || { echo "MISMATCH: post-crash $POST vs replay $REPLAY" >&2; exit 4; }

# 6. Recovery leaves journaling OFF: re-arm (fresh JNLCREATE + ON).
"$d/mupip" set -region=ENTITY -journal="enable,nobefore,file=$J" 2>&1 | grep -E "JNLSTATE" > /dev/null \
    || { echo "journaling re-arm failed" >&2; exit 1; }

# 7. Evidence + cleanup: leave the region exactly as found (empty, armed).
printf '%s\n' "section 7.1 crash drill $(date -Is)" \
    "mid-load=$MID post-crash=$POST after-restore+replay=$REPLAY" \
    "MATCH: restore+journal-replay reproduces the post-crash state" > "$EV"
printf 'kill ^entity h' | "$d/mumps" -direct
k2=$(lastkey); [ "$k2" = "LAST[]" ] || { echo "drill data not cleaned: $k2" >&2; exit 7; }
rm -f "$BK"
echo "drill complete: region clean, journaling re-armed, evidence in ols/drill-last.txt"
EOF
    lxc file push /tmp/85-drill-guest.sh "$ILS_CT/tmp/"
    # One guest command, all-at-once or not at all (same rule as the annex).
    do_ "§7.1 crash drill (kill -9 mid-load; restore+journal replay)" lxc exec "$ILS_CT" -- bash /tmp/85-drill-guest.sh
fi
# Check mode reads reality regardless of the gate: prerequisites plus the
# drill evidence file the guest script writes on a MATCH. Until the drill
# has actually run once, "crash drill evidence" honestly reports drift.
if [[ "$MODE" == "check" || "${ILS_DRILL:-}" == "1" ]]; then
    do_ "entity region exists" lxc exec "$ILS_CT" -- ls -l /var/lib/yottadb/ols/entity.dat
    # Glob expands inside the guest (host has no /var/lib/yottadb; the
    # lesson from 20-yottadb.sh, found live Nov 29 2026).
    do_ "journaling armed" lxc exec "$ILS_CT" -- bash -c "ls /var/lib/yottadb/ols/*.mjl"
    do_ "crash drill evidence" lxc exec "$ILS_CT" -- grep -q "MATCH: restore+journal-replay reproduces the post-crash state" /var/lib/yottadb/ols/drill-last.txt
else
    log "crash drill: skipped (gate; run with ILS_DRILL=1 while ^entity is empty)"
fi
finish
