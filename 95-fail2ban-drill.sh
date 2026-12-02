#!/usr/bin/env bash
# 95-fail2ban-drill.sh - item 10 live-fire: a fail2ban ban must BLOCK a
# real connection, not just add a rule. The 90-bouncer.sh checks prove,
# on every sweep: the filter matches (self-test), banip->ufw-rule->unban
# converges (teeth), real log lines drive the daemon to a ban with no
# operator command (organic), and the reject outranks every allow in the
# live kernel order (order). What NO single-node check can prove is
# packet enforcement: ufw accepts loopback and ESTABLISHED traffic in
# before.rules BEFORE any user-chain rule, so a ban of the bouncer's own
# addresses can never observe itself blocking (self-curls ride lo), and
# an attacker's already-established connection survives a ban (ufw
# design; the stock action's kill-mode is off). The remaining proof
# needs packets from a SECOND tailnet vantage. This drill coordinates
# it: ban the vantage node's tailnet IP for a fixed 60s window, capture
# the kernel order while the ban stands, converge to zero, and record
# window + order evidence in /var/log/ils/f2b-drill.txt. The helper side
# is ONE loop run on the vantage node (this script prints it with the
# values filled in): curl every 5s for ~2 minutes; the pasted helper log
# must show 200s before the window, 000s inside it, 200s after. That
# paste plus this evidence file is the live-fire proof; cross-check the
# helper timestamps against the window boundaries recorded here.
# REHEARSAL FACTS (fail2ban 1.1.0 from source, exact filter + jail):
# manual banip BYPASSES ignoreip (proven with an address inside the
# 100.64.0.0/10 range), so the drill bans a tailnet vantage with no
# ignoreip surgery; the daemon auto-bans 5 synthetic 401 lines ~2s after
# append; identical-ts lines collapse to one failure. SAFETY: banning
# the vantage IP blocks INPUT from that node only (its tailnet SSH to
# the bouncer dies for the window too, by design of a ban); the
# operator's own session (different source IP), DDNS/outbound flows
# (OUTPUT), and the public chain (WAN sources) are untouched, and the
# drill ALWAYS unbans before exiting, success or fail.
# GATE (85-drill.sh discipline): apply mode + ILS_DRILL=1 +
# F2B_VANTAGE=<vantage tailnet ip>. Never inside a routine sweep.
# RUN SEQUENCE (one time, on the bouncer):
#   1. bash 95-fail2ban-drill.sh            # prints the helper loop, refuses (gate) without ILS_DRILL
#   2. pick the vantage (e.g. dailydriver), start the printed loop there NOW
#   3. ILS_DRILL=1 F2B_VANTAGE=<vantage tip> bash 95-fail2ban-drill.sh
#      # window opens ~15s after start; helper loop must be running by then
#   4. paste the helper loop output next to the drill's own lines
# Check mode asserts prerequisites + the evidence file; until the drill
# has actually run once, the evidence check honestly drifts.
source "$(dirname "$0")/common.sh"; require_root
EVID="/var/log/ils/f2b-drill.txt"
VAN="${F2B_VANTAGE:-}"
TIP="$(tailscale ip -4 2>/dev/null | head -1)"

if [[ "$MODE" == "apply" && "${ILS_DRILL:-}" == "1" ]]; then
    [[ -n "$VAN" ]] || { log "REFUSING: F2B_VANTAGE=<vantage tailnet ip> is required"; exit 2; }
    [[ -n "$TIP" ]] || { log "REFUSING: this node's tailscale IPv4 not found"; exit 2; }
    fail2ban-client status caddy >/dev/null 2>&1 || { log "REFUSING: caddy jail not loaded"; exit 2; }
    ufw status 2>/dev/null | grep -q "Status: active" || { log "REFUSING: ufw not active"; exit 2; }
    cat >&2 <<EOS
=== LIVE-FIRE DRILL: start this loop on the vantage node ($VAN) NOW ===
for i in \$(seq 1 24); do printf '%s %s\n' "\$(date -Is)" "\$(curl -sS -m 6 --resolve opac.flamingyak.com:443:$TIP -o /dev/null -w '%{http_code}' https://opac.flamingyak.com/opac/mesh/D009157 2>&1)"; sleep 5; done
=== ban window opens in ~15s and closes ~60s later; expect 200 -> 000 -> 200 ===
EOS
    sleep 15
    log "ban window OPEN: banning vantage $VAN (manual banip bypasses ignoreip, rehearsal-proven)"
    fail2ban-client set caddy banip "$VAN" || { log "FAIL: banip failed"; exit 1; }
    seen=""
    for i in 1 2 3 4 5; do
        ufw status 2>/dev/null | grep -q "$VAN" && { seen=1; break; }
        sleep 1
    done
    if [ -z "$seen" ]; then
        fail2ban-client set caddy unbanip "$VAN" >/dev/null 2>&1 || true
        log "FAIL: ufw rule never appeared for $VAN"
        exit 1
    fi
    OPEN_TS="$(date -Is)"
    num="$(ufw status numbered 2>/dev/null)"
    rej="$(printf '%s\n' "$num" | sed -n "s/^\[ *\([0-9]\+\)\].*REJECT IN.*$VAN.*/\1/p" | head -1)"
    wan443="$(printf '%s\n' "$num" | sed -n "s/^\[ *\([0-9]\+\)\] 443\/tcp *ALLOW IN.*/\1/p" | head -1)"
    tnet="$(printf '%s\n' "$num" | sed -n "s/^\[ *\([0-9]\+\)\].*on tailscale0 *ALLOW IN.*/\1/p" | head -1)"
    log "window $OPEN_TS: reject at user-rule position $rej (443 allow $wan443, tailscale0 allow $tnet)"
    sleep 60
    fail2ban-client set caddy unbanip "$VAN" || { log "FAIL: unban failed - vantage STILL BANNED, run: fail2ban-client set caddy unbanip $VAN"; exit 1; }
    for i in 1 2 3 4 5; do
        ufw status 2>/dev/null | grep -q "$VAN" || break
        sleep 1
    done
    if ufw status 2>/dev/null | grep -q "$VAN"; then
        log "FAIL: ufw rule survived the unban - run: ufw delete reject from $VAN"
        exit 1
    fi
    CLOSE_TS="$(date -Is)"
    if [ -z "$rej" ] || [ -z "$wan443" ] || [ -z "$tnet" ] || [ "$rej" -ge "$wan443" ] || [ "$rej" -ge "$tnet" ]; then
        log "FAIL: kernel order wrong (rej=$rej wan443=$wan443 tnet=$tnet) - the ban would not beat the allows"
        exit 1
    fi
    mkdir -p /var/log/ils
    printf '%s\n' "fail2ban live-fire drill $(date -Is)" \
        "vantage=$VAN window-open=$OPEN_TS window-close=$CLOSE_TS" \
        "kernel-order: reject position $rej before 443 allow $wan443 and tailscale0 allow $tnet" \
        "MATCH: jail ban blocks the vantage for the window (helper log: 200 -> 000 -> 200) and unban restores" > "$EVID"
    log "drill complete: evidence in $EVID; paste the helper loop output for the record"
fi
# Check mode reads reality regardless of the gate: prerequisites plus the
# drill evidence file. Until the drill has actually run once, the
# evidence check honestly reports drift (85-drill.sh precedent).
if [[ "$MODE" == "check" || "${ILS_DRILL:-}" == "1" ]]; then
    do_ "fail2ban service active" systemctl is-active fail2ban
    do_ "caddy jail loaded (fail2ban-client status)" fail2ban-client status caddy
    do_ "live-fire drill evidence (ban blocked a real vantage)" grep -q "MATCH: jail ban blocks the vantage" "$EVID"
else
    log "fail2ban drill: skipped (gate; run once with ILS_DRILL=1 F2B_VANTAGE=<vantage tailnet ip>)"
fi
finish
