#!/usr/bin/env bash
# RUNS ON storage - the Tang twin, authored Dec 21 2026 for the Christmas-
# window retirement of desktop (the last fleet role desktop held: Tang
# server for container's YDB volume, the fleet's ONE clevis client).
# Design placement unchanged from the desktop original: Tang on the
# observability node (always-on obligation, no WAN exposure, tailnet-only).
# Tang stores no keys; storage compromise does not leak unlock material by
# itself. Window order (recorded Dec 16 2026): this twin applies -> LUKS
# header backup (VERIFIED PRESENT Dec 20) -> slot-3 bind on container ->
# clevis-luks-report verify -> container reboot proof (AFTER the COCI walk
# exits; header-only steps are safe during it) -> unbind slot 2 (desktop's
# binding) -> fresh header backup -> retire desktop's copies + wipe + return.
# The dual-Tang soak between this apply and the unbind is deliberate.
source "$(dirname "$0")/common.sh"; require_root
[[ "$(hostname)" == "storage" ]] || { log "REFUSING: this host is $(hostname), not storage"; exit 2; }
TANG_PORT="8060" # NOT 80/443: never on bouncer's public surface
[[ "$MODE" == "apply" ]] && apt-get install -y tang || true
do_ "tang installed" dpkg -s tang >/dev/null
if [[ "$MODE" == "apply" ]]; then
    # Bind tangd to port 8060 on the tailscale interface ONLY (ufw also
    # gates: allow in on tailscale0 to tangd). Direct drop-in, NOT
    # systemctl edit: that spawns an editor and cannot run
    # non-interactively. Inherited verbatim from the desktop original
    # (TODO-verify resolved live there Nov 29 2026; same answer here).
    mkdir -p /etc/systemd/system/tangd.socket.d
    printf '%s\n' '[Socket]' 'ListenStream=' "ListenStream=$(tailscale ip -4):$TANG_PORT" \
        > /etc/systemd/system/tangd.socket.d/tailscale-only.conf
    systemctl daemon-reload
    systemctl enable --now tangd.socket
    systemctl restart tangd.socket
fi
do_ "tang port bound to tailscale only" bash -c 'systemctl cat tangd.socket 2>/dev/null | grep -q "$0"' "$TANG_PORT"
# UNLIKE the desktop original: ufw is NOT installed here. Desktop's
# minimized image lacked ufw (found live Nov 29 2026); storage's firewall
# is installed, live, and rule-staged by the loghost/observability twins.
# This twin only stages its own 8060 rule - the port the Dec 16 audit
# reserved for the window (storage ufw additions: 19532/9090/9093/3000
# then, 8060 now).
[[ "$MODE" == "apply" ]] && ufw allow in on tailscale0 to any port "$TANG_PORT" proto tcp comment 'tang for container'
do_ "ufw allows tangd only from container" bash -c 'ufw show added | grep -q "tailscale0.*port $0"' "$TANG_PORT"
do_ "tangd answering" curl -sf "http://$(tailscale ip -4):$TANG_PORT/adv" >/dev/null
finish
