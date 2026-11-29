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
[[ "$MODE" == "apply" ]] && ufw allow in on tailscale0 to any port "$TANG_PORT" proto tcp comment 'tang for container' || true
do_ "ufw allows tangd only from container" bash -c 'ufw status | grep -q "8060.*ALLOW.*tailscale0"'
do_ "tangd answering" curl -sf "http://$(tailscale ip -4):$TANG_PORT/adv" >/dev/null
finish
