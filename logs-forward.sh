#!/usr/bin/env bash
# Sender half of loghost-storage.sh (re-pointed Dec 16 2026 in the
# desktop->storage migration; ships this node's journal - and the ils
# guest's, when run on the container host - to the STORAGE receiver over
# the tailnet. Native systemd machinery only
# (systemd-journal-upload), no extra daemons.
#
# Alerting stays LOCAL per-node; forwarding is for central forensics plus
# the receiver-side freshness alert (loghost-storage.sh stages it). The
# receiver's only job for THIS script's failures is to notice the silence.
source "$(dirname "$0")/common.sh"; require_root
# Host guard: storage is the receiver, never a sender (it would ship to
# itself; its journal is already local).
[[ "$(hostname -s)" != "storage" ]] || { log "logs-forward.sh: storage is the receiver, not a sender; refusing"; exit 3; }
ILS_CT="ils"
# Storage's tailnet IP (fleet fact; Tang's storage twin lands on this
# same address at the Christmas window). Literal IP,
# not MagicDNS: the ils guest has no MagicDNS resolver (found live Nov 29
# 2026) and rides the host-NAT chain restic already proved, so ONE URL
# works everywhere. journal-upload appends "/upload" to host:port URLs
# itself (journal-upload.c), so the sender URL is bare host:port.
DEST="http://100.119.13.23:19532"
CONF=/etc/systemd/journal-upload.conf
# --- package: the same deb ships receiver + uploader ---
[[ "$MODE" == "apply" ]] && apt-get install -y systemd-journal-remote
do_ "journal-upload package installed" dpkg -s systemd-journal-remote
# --- upload config (journal-upload.conf(5), [Upload] section; URL= is
# mandatory - no default) ---
if [[ "$MODE" == "apply" ]] && ! file_contains "$CONF" "URL=$DEST"; then
    printf '%s\n' '[Upload]' "URL=$DEST" > "$CONF"
fi
do_ "upload config points at the storage loghost" file_contains "$CONF" "URL=$DEST"
# --- resilience: when the receiver is unreachable longer than the
# packaged NetworkTimeoutSec, journal-upload EXITS and the stock unit
# has no Restart; a dead-but-configured sender is exactly the
# silent-failure class the freshness alert exists to catch - but the
# cheap fix is a restart drop-in. ---
S=/etc/systemd/system/systemd-journal-upload.service.d
if [[ "$MODE" == "apply" ]] && ! file_contains "$S/10-restart.conf" "Restart=always"; then
    mkdir -p "$S"
    printf '%s\n' '[Unit]' 'StartLimitIntervalSec=0' '[Service]' 'Restart=always' 'RestartSec=30' > "$S/10-restart.conf"
    systemctl daemon-reload
fi
do_ "upload service restart drop-in" file_contains "$S/10-restart.conf" "Restart=always"
[[ "$MODE" == "apply" ]] && { systemctl daemon-reload; systemctl enable --now systemd-journal-upload.service; systemctl restart systemd-journal-upload.service; }
do_ "journal-upload service active" systemctl is-active systemd-journal-upload.service
# --- ils guest (container host only): same package/config/service inside
# the guest; reachability rides the proven guest -> host NAT -> tailscale0
# chain (restic proved it); entries arrive tagged _HOSTNAME=ils. ---
if [[ "$(hostname -s)" == "container" ]]; then
    if [[ "$MODE" == "apply" ]]; then
        lxc exec "$ILS_CT" -- apt-get install -y systemd-journal-remote
        lxc exec "$ILS_CT" -- bash -c "printf '%s\n' '[Upload]' 'URL=$DEST' > $CONF"
        lxc exec "$ILS_CT" -- mkdir -p "$S"
        lxc exec "$ILS_CT" -- bash -c "printf '%s\n' '[Unit]' 'StartLimitIntervalSec=0' '[Service]' 'Restart=always' 'RestartSec=30' > $S/10-restart.conf"
        lxc exec "$ILS_CT" -- systemctl daemon-reload
        lxc exec "$ILS_CT" -- systemctl enable --now systemd-journal-upload.service
        lxc exec "$ILS_CT" -- systemctl restart systemd-journal-upload.service
    fi
    do_ "guest upload config points at the storage loghost" lxc exec "$ILS_CT" -- grep -q "URL=$DEST" "$CONF"
    do_ "guest journal-upload service active" lxc exec "$ILS_CT" -- systemctl is-active systemd-journal-upload.service
fi
finish
