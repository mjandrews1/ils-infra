#!/usr/bin/env bash
# RUNS ON desktop - node-hardening slice: the deferred ufw ENABLE, with the
# port review loghost-desktop.sh deferred to this day (Nov 30 2026).
#
# Port review (every desktop listener, from the owning slices):
#   22     sshd            rule BELOW (Mark's access path is tailnet-only,
#                          decision Nov 30 2026)
#   8060   tangd           tang-desktop.sh (listener tailnet-bound)
#   9100   node_exporter   72-nodeexporter.sh (binds all; the rule is the gate)
#   9090   prometheus      observability-desktop.sh (tailnet-bound)
#   9093   alertmanager    observability-desktop.sh (tailnet-bound)
#   3000   grafana         observability-desktop.sh (tailnet-bound)
#   19532  journal-remote  loghost-desktop.sh (tailnet-bound)
#   41641/udp tailscale    NOT a service: tailscale DIRECT connections. With
#                          default-deny and no rule, every fleet direct
#                          connection silently degrades to DERP relays (all
#                          nodes share the LAN, so direct is the common
#                          case). The port carries WireGuard's own auth;
#                          standard exposure for any firewalled tailscale node.
#
# Policy (Mark's decision Nov 30 2026): interface-wide allow in on tailscale0 -
# the tailnet is the trust boundary, mirroring 40-security.sh's guest model.
# The per-port rules from the owning slices are re-declared VERBATIM (ufw
# dedupes; re-apply prints "Skipping adding existing rule") as reconciliation,
# and stay as harmless redundancy so each slice's own check keeps passing.
# This reconciliation also closes the backlog question of whether the tang
# 8060 rule ever landed: re-apply re-asserts every rule regardless of what
# earlier applies did.
#
# LOCKOUT RITUAL: ssh comes over the tailnet and the interface rule covers
# it; still keep the current session open during the apply and prove a NEW
# session connects before closing the old one.
source "$(dirname "$0")/common.sh"; require_root
[[ "$(hostname -s)" == "desktop" ]] || { log "ufw-desktop.sh is for desktop only (this host: $(hostname -s)); refusing"; exit 3; }

# --- package: stand-alone on purpose. tang-desktop.sh and loghost-desktop.sh
# also install ufw, but a minimized image may have run neither. ---
[[ "$MODE" == "apply" ]] && apt-get install -y ufw
do_ "ufw installed" dpkg -s ufw

# --- tailscale direct-connection port on the LAN interface (autodetected
# default route, NOT tailscale0). No LAN default route = skip with a log:
# the tailnet still works via DERP, just without direct connections. ---
LAN_IF="$(ip -4 route show default 2>/dev/null | awk '{print $5; exit}')"
if [[ -n "$LAN_IF" && "$LAN_IF" != "tailscale0" ]]; then
    [[ "$MODE" == "apply" ]] && ufw allow in on "$LAN_IF" to any port 41641 proto udp comment 'tailscale direct connections'
    do_ "tailscale direct port open on $LAN_IF" bash -c 'ufw show added | grep -q "port 41641 proto udp"'
else
    log "no LAN default route found; skipping the tailscale direct-port rule (DERP-only tailnet)"
fi

# --- policy + rules; every allow lands BEFORE enable (ufw is idempotent;
# the interface rule is the proven-live 40-security.sh form) ---
if [[ "$MODE" == "apply" ]]; then
    ufw default deny incoming
    ufw default allow outgoing
    ufw allow in on tailscale0 comment 'tailnet'
    ufw allow out on tailscale0
    ufw allow in on tailscale0 to any port 22 proto tcp comment 'ssh tailnet only'
    ufw allow in on tailscale0 to any port 8060 proto tcp comment 'tang for container'
    ufw allow in on tailscale0 to any port 9100 proto tcp comment 'ILS node_exporter, tailnet only'
    ufw allow in on tailscale0 to any port 9090 proto tcp comment 'ILS prometheus, tailnet only'
    ufw allow in on tailscale0 to any port 9093 proto tcp comment 'ILS alertmanager, tailnet only'
    ufw allow in on tailscale0 to any port 3000 proto tcp comment 'ILS grafana, tailnet only'
    ufw allow in on tailscale0 to any port 19532 proto tcp comment 'journal upload from fleet only'
    ufw --force enable
fi

# --- checks (needles are apply-line substrings: `ufw show added` prints
# command syntax, the live Nov 29 lesson) ---
do_ "ufw active" bash -c 'ufw status | grep -q "Status: active"'
# real ufw prints the defaults on ONE comma-separated line:
# "Default: deny (incoming), allow (outgoing), ..." - so the needles are
# the parenthesized fragments, never "Default: allow ..." (found in
# rehearsal; same class as the ufw-show-added command-syntax lesson)
do_ "default deny incoming" bash -c 'ufw status verbose | grep -q "deny (incoming)"'
do_ "default allow outgoing" bash -c 'ufw status verbose | grep -q "allow (outgoing)"'
# the interface rule: an in-on-tailscale0 allow with NO port qualifier
do_ "tailnet trust boundary (interface-wide allow)" \
    bash -c 'ufw show added | grep "in on tailscale0" | grep -v "to any port" | grep -q .'
do_ "out on tailscale0 allowed" bash -c 'ufw show added | grep -q "allow out on tailscale0"'
do_ "ssh 22 tailnet rule" bash -c 'ufw show added | grep -q "port 22 proto tcp"'
do_ "tang 8060 rule (reconciled)" bash -c 'ufw show added | grep -q "port 8060 proto tcp"'
do_ "node_exporter 9100 rule (reconciled)" bash -c 'ufw show added | grep -q "port 9100 proto tcp"'
do_ "prometheus 9090 rule (reconciled)" bash -c 'ufw show added | grep -q "port 9090 proto tcp"'
do_ "alertmanager 9093 rule (reconciled)" bash -c 'ufw show added | grep -q "port 9093 proto tcp"'
do_ "grafana 3000 rule (reconciled)" bash -c 'ufw show added | grep -q "port 3000 proto tcp"'
do_ "journal upload 19532 rule (reconciled)" bash -c 'ufw show added | grep -q "port 19532 proto tcp"'
# post-enable listener evidence (a local connect over the tailnet IP; the
# cross-node firewall-path proof is the run sequence's round-trip checks)
do_ "tangd answering behind firewall" bash -c 'curl -sf "http://$(tailscale ip -4):8060/adv" >/dev/null'
finish
