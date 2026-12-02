#!/usr/bin/env bash
# 75-opac-expose.sh - expose the ils guest OPAC (ils-opac, port 8080) to
# the tailnet through an LXD proxy device, mirroring the proven
# 70-monitoring exporter pattern: tailnet clients -> container:8080
# (the container host's TAILNET address) -> guest:8080. The bouncer's
# Caddy (90-bouncer.sh) reverse-proxies /opac/* to this address over
# the tailnet; that upstream resolution looks for the "container" peer,
# NOT an "ils" peer.
#
# Networking facts (found live Dec 2 2026): the ils guest is NOT a
# tailnet peer; its only interfaces are lo + eth0 (lxdbr0). Outbound it
# rides the host NAT (guest -> host NAT -> tailscale0, the proven restic
# chain); inbound tailnet traffic must come through an LXD proxy device
# listening on the host's tailscale address. The guest ufw is
# default-deny incoming (40-security) and its "allow in on tailscale0"
# rule is inert in the guest (no such interface there), so inbound 8080
# needs explicit allows, same two source classes as the exporter: the
# lxdbr0 subnet (classic forkproxy: the connection originates at the
# bridge gateway) AND 100.64.0.0/10 (NAT-mode proxies preserve the
# tailnet client source; the CGNAT range covers all tailnet IPs).
# Nothing here opens the OPAC to the LAN: the proxy listens on the
# tailnet address only.
source "$(dirname "$0")/common.sh"; require_root
ILS_CT="ils"
OPAC_PORT=8080
TIP="$(tailscale ip -4)"
GUEST_IP="$(lxc list "$ILS_CT" --format csv -c 4 | cut -d' ' -f1)"
BRIDGE_NET="$(lxc network get lxdbr0 ipv4.address)"
[[ -n "$TIP" && -n "$GUEST_IP" && -n "$BRIDGE_NET" ]] || { log "cannot resolve tailscale IP / guest IP / bridge subnet"; exit 2; }
if [[ "$MODE" == "apply" ]]; then
    # e2e probe below needs curl on the container host (absent on
    # minimized images; guarded so check mode never installs).
    command -v curl >/dev/null 2>&1 || apt-get install -y --no-install-recommends curl
    # Refresh, not blind add (the 70-monitoring lesson): a guest DHCP
    # change or a tailscale IP change would otherwise leave a stale
    # listen=/connect= and a silently dead OPAC; the --check probes
    # below turn either into drift. Both sides are asserted, and a
    # mismatch re-creates the device.
    if [[ "$(lxc config device get "$ILS_CT" opac listen 2>/dev/null || true)" != "tcp:${TIP}:${OPAC_PORT}" \
       || "$(lxc config device get "$ILS_CT" opac connect 2>/dev/null || true)" != "tcp:${GUEST_IP}:${OPAC_PORT}" ]]; then
        lxc config device remove "$ILS_CT" opac 2>/dev/null || true
        lxc config device add "$ILS_CT" opac proxy listen=tcp:"${TIP}":8080 connect=tcp:"${GUEST_IP}":8080
    fi
    lxc exec "$ILS_CT" -- ufw allow from "$BRIDGE_NET" to any port 8080 proto tcp comment 'ILS opac, LXD proxy' || true
    lxc exec "$ILS_CT" -- ufw allow from 100.64.0.0/10 to any port 8080 proto tcp comment 'ILS opac, tailnet only' || true
    # Host side: allow the proxy port on the tailnet where a host
    # firewall exists (the container host currently has none - the
    # honest branch below is fine, same as 70-monitoring).
    command -v ufw >/dev/null 2>&1 && ufw allow in on tailscale0 to any port 8080 proto tcp comment 'ILS guest opac proxy, tailnet only' || true
fi
do_ "opac proxy device present (listen on the tailnet address)" bash -c '[[ "$(lxc config device get "$0" opac listen 2>/dev/null || true)" == "tcp:$1:8080" ]]' "$ILS_CT" "$TIP"
do_ "proxy connect matches current guest IP" bash -c '[[ "$(lxc config device get "$0" opac connect 2>/dev/null || true)" == "tcp:$1:8080" ]]' "$ILS_CT" "$GUEST_IP"
# ufw show added prints rule COMMAND SYNTAX ("ufw allow from ... to any
# port 8080 proto tcp"), not iptables-style "8080/tcp" - the Nov 29
# 2026 lesson; the apply-line substring is the needle.
do_ "guest ufw allows opac (bridge + tailnet)" bash -c '[[ $(lxc exec "$0" -- ufw show added 2>/dev/null | grep -c "to any port 8080 proto tcp") -ge 2 ]]' "$ILS_CT"
if command -v ufw >/dev/null 2>&1; then
    do_ "host firewall allows proxy port on tailnet" bash -c 'ufw show added | grep -q "tailscale0.*8080"'
else
    do_ "no host firewall present (ok)" true
fi
# End-to-end: the OPAC must answer THROUGH the proxy from this host via
# the tailnet address right now (browse route, no token needed). This
# honestly drifts if the guest app is down or not yet deployed - the
# opac is load-bearing edge infrastructure now, not an optional extra.
do_ "opac answers through the tailnet proxy" bash -c "curl -sf -o /dev/null -w '%{http_code}' http://$TIP:8080/opac/mesh/D000001 | grep -q 200"
finish
