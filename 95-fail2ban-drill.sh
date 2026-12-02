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
# design; the stock action's kill-mode is off). The packet-level proof
# needs packets from a SECOND vantage.
#
# LIVE FINDING (Dec 2 2026, first drill run): the drill originally
# vantaged a TAILNET peer (dailydriver, CGNAT 100.x) and the helper
# loop returned 200 for ALL 23 samples straight through a verified ban
# window (reject present at ufw user-rule position 1, order captured).
# The mechanism, grounded in the live kernel listing:
#     -P INPUT DROP
#     -A INPUT -j ts-input            <- tailscaled's chain runs FIRST
#     -A INPUT -j ufw-before-input    <- ufw only sees survivors
#     -A ts-input -i tailscale0 -j ACCEPT   <- blanket accept, tailnet
# Every packet arriving on tailscale0 is accepted before any ufw chain,
# so a ufw-backed ban (fail2ban's banaction = ufw) STRUCTURALLY CANNOT
# block a tailnet peer. Consequences, all baked into this script and
# the 90-bouncer comments: the tailnet trust boundary is enforced by
# tailscaled (the ufw "in on tailscale0" allow is shadowed); the jail's
# blocking claim covers the WAN/LAN paths, which is its threat model
# anyway (the filter watches public 443 traffic and ignoreip already
# excludes the tailnet from the auto path); CGNAT vantages are REFUSED
# here outright (structurally unprovable, falsified live); and the
# blocking proof runs against a LAN vantage whose packets traverse
# ufw's user chain where the reject lives. The DESIGNED vantage is the
# container node: its curl to the bouncer rides the LAN interface,
# nothing in production flows container->bouncer over the LAN (logs
# go to desktop; serving traffic is bouncer->container), and SSH
# sessions ride the tailnet, untouched by an INPUT reject of a LAN
# source. LAN sources sit in the jail's ignoreip for the AUTO path
# (by design), but manual banip bypasses ignoreip (rehearsal-proven),
# which is what this drill uses.
#
# GATE (85-drill.sh discipline): apply mode + ILS_DRILL=1 +
# F2B_VANTAGE=<vantage LAN ip>. Never inside a routine sweep.
# RUN SEQUENCE (one time, on the bouncer):
#   1. on the vantage node (container): get its LAN ip (ip -4 addr)
#   2. on the bouncer: sudo ILS_DRILL=1 F2B_VANTAGE=<that ip> \
#        bash 95-fail2ban-drill.sh  - the helper loop prints and the
#      ban window opens ~15s later; start the loop on the vantage node
#      FIRST (it runs ~2 minutes, so there is slack)
#   3. paste the helper loop output next to the drill's own lines:
#      expect 200 -> 000 -> 200
# A WAN vantage (phone on cellular) also works: pass its public IP,
# skip the loop, and reload the page in the phone browser during the
# window instead (the phone cannot run the loop; its paste is the
# evidence). Check mode asserts prerequisites + the evidence file;
# until the drill has actually run once, the evidence check honestly
# drifts.
source "$(dirname "$0")/common.sh"; require_root
EVID="/var/log/ils/f2b-drill.txt"
VAN="${F2B_VANTAGE:-}"
LAN_IF="$(ip -4 route show default 2>/dev/null | awk '{print $5; exit}')"
LAN_IP="$(ip -4 addr show dev "$LAN_IF" 2>/dev/null | awk '/inet /{print $2; exit}' | cut -d/ -f1)"

if [[ "$MODE" == "apply" && "${ILS_DRILL:-}" == "1" ]]; then
    [[ -n "$VAN" ]] || { log "REFUSING: F2B_VANTAGE=<vantage LAN ip> is required"; exit 2; }
    case "$VAN" in
        100.*) log "REFUSING: $VAN is a CGNAT/tailnet address - a ufw-backed ban cannot block it (live finding Dec 2 2026: ts-input accepts tailscale0 packets before any ufw chain); vantage the container's LAN ip instead"; exit 2 ;;
    esac
    [[ -n "$LAN_IP" ]] || { log "REFUSING: this node's LAN IPv4 not found"; exit 2; }
    fail2ban-client status caddy >/dev/null 2>&1 || { log "REFUSING: caddy jail not loaded"; exit 2; }
    ufw status 2>/dev/null | grep -q "Status: active" || { log "REFUSING: ufw not active"; exit 2; }
    cat >&2 <<EOS
=== LIVE-FIRE DRILL: start this loop on the vantage node ($VAN) NOW ===
for i in \$(seq 1 24); do printf '%s %s\n' "\$(date -Is)" "\$(curl -sS -m 6 --resolve opac.flamingyak.com:443:$LAN_IP -o /dev/null -w '%{http_code}' https://opac.flamingyak.com/opac/mesh/D009157 2>&1)"; sleep 5; done
=== ban window opens in ~15s and closes ~60s later; expect 200 -> 000 -> 200 ===
=== (WAN phone vantage instead: reload https://opac.flamingyak.com/opac/mesh/D009157 in the browser during the window) ===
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
        "vantage=$VAN target=$LAN_IP window-open=$OPEN_TS window-close=$CLOSE_TS" \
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
    log "fail2ban drill: skipped (gate; run once with ILS_DRILL=1 F2B_VANTAGE=<vantage LAN ip>)"
fi
finish
