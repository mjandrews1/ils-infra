#!/usr/bin/env bash
# 72-nodeexporter.sh - HOST node_exporter, fleet-wide (runs on any node).
# Phase 0.5 observability arm (Nov 29 2026): Prometheus on desktop scrapes
# MagicDNS-name targets over tailscale0, so every observed node needs an
# exporter on :9100 with the SAME textfile-directory convention as the
# ils guest (/var/lib/prometheus-node-exporter/textfile - the
# 70-monitoring.sh guest drop-in precedent; the desktop loghost
# freshness emitter already writes there and becomes scrapeable once
# this script runs on desktop). The guest's OWN exporter is installed
# inside the guest by 70-monitoring.sh and exported to the tailnet by
# its LXD proxy device (container:9101); this script is for the HOSTS:
# container, bouncer, storage, desktop. dailydriver is deliberately
# outside the scrape config (workstation, not ILS infrastructure) but
# running this there is harmless.
# Package source: Ubuntu archive prometheus-node-exporter (proven live
# on the guest, 1.10.2 on 26.04). No trailing-archive concern for the
# exporter: it is a small, stable collector; the not-trailing-archive
# posture applies to the Prometheus SERVER stack, which
# observability-desktop.sh pins via upstream tarballs.
source "$(dirname "$0")/common.sh"; require_root
TEXTFILE_DIR="/var/lib/prometheus-node-exporter/textfile"
DROPIN=/etc/systemd/system/prometheus-node-exporter.service.d/textfile.conf
if [[ "$MODE" == "apply" ]]; then
    apt-get install -y prometheus-node-exporter
    mkdir -p "$TEXTFILE_DIR"
    # Uniform textfile dir across every exporter in the fleet: one
    # convention, the guest's. mkdir FIRST so the bare redirect can
    # never fail (the Nov 29 70-monitoring drop-in lesson).
    mkdir -p "$(dirname "$DROPIN")"
    printf '%s\n' '[Service]' 'ExecStart=' "ExecStart=/usr/bin/prometheus-node-exporter --collector.textfile.directory=$TEXTFILE_DIR" > "$DROPIN"
    systemctl daemon-reload
    systemctl restart prometheus-node-exporter
fi
do_ "node_exporter installed and active" systemctl is-active prometheus-node-exporter
do_ "textfile dir present" test -d "$TEXTFILE_DIR"
do_ "textfile drop-in present" test -f "$DROPIN"
do_ "textfile collector armed" bash -c 'grep -q "collector.textfile.directory=$0" "$1"' "$TEXTFILE_DIR" "$DROPIN"
# Tailnet-only scrape exposure (belt-and-suspenders: most host firewalls
# are inactive or absent so far, so the listener binds all interfaces and
# THIS rule is the gate where a firewall exists; desktop ufw is installed
# but deliberately NOT enabled - node-hardening item, loghost-desktop.sh).
if command -v ufw >/dev/null 2>&1; then
    [[ "$MODE" == "apply" ]] && ufw allow in on tailscale0 to any port 9100 proto tcp comment 'ILS node_exporter, tailnet only'
    do_ "exporter scrapeable on tailnet (ufw rule)" bash -c 'ufw show added | grep -q "tailscale0.*9100"'
else
    ok "exporter scrapeable (no host firewall present)"
fi
finish
