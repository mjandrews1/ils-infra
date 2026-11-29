#!/usr/bin/env bash
# RUNS ON desktop - the one script in this set whose target is NOT container.
# Design placement: Tang on the observability node (always-on obligation, no
# WAN exposure, tailnet-only). Tang stores no keys; desktop compromise does
# not leak unlock material by itself.
source "$(dirname "$0")/common.sh"; require_root
TANG_PORT="8060" # NOT 80/443: never on bouncer's public surface
[[ "$MODE" == "apply" ]] && apt-get install -y tang || true
do_ "tang installed" dpkg -s tang >/dev/null
if [[ "$MODE" == "apply" ]]; then
    # Bind tangd to port 8060 on the tailscale interface ONLY (ufw also
    # gates: allow in on tailscale0 to tangd). Direct drop-in, NOT
    # systemctl edit: that spawns an editor and cannot run non-interactively
    # (TODO-verify resolved: found live on desktop, Nov 29 2026).
    mkdir -p /etc/systemd/system/tangd.socket.d
    printf '%s\n' '[Socket]' 'ListenStream=' "ListenStream=$(tailscale ip -4):$TANG_PORT" \
        > /etc/systemd/system/tangd.socket.d/tailscale-only.conf
    systemctl daemon-reload
    systemctl enable --now tangd.socket
    systemctl restart tangd.socket
fi
do_ "tang port bound to tailscale only" bash -c 'systemctl cat tangd.socket 2>/dev/null | grep -q "$0"' "$TANG_PORT"
# ufw is NOT preinstalled on desktop's minimized image (hygiene flag from
# the Nov 24 2026 CGNAT test; found live Nov 29 2026 when the loghost apply
# aborted at "ufw: command not found"). Install it here so tang stands
# alone, and the || true is gone: a masked failure here is the silent-failure
# class the harness exists to catch. `ufw show added` reads the rule whether
# the firewall is active or not (ufw status prints only "Status: inactive"
# when disabled - the old check could never pass before an enable).
[[ "$MODE" == "apply" ]] && apt-get install -y ufw
do_ "ufw installed" dpkg -s ufw
[[ "$MODE" == "apply" ]] && ufw allow in on tailscale0 to any port "$TANG_PORT" proto tcp comment 'tang for container'
do_ "ufw allows tangd only from container" bash -c 'ufw show added | grep -q "tailscale0.*port $0"' "$TANG_PORT"
do_ "tangd answering" curl -sf "http://$(tailscale ip -4):$TANG_PORT/adv" >/dev/null
finish
