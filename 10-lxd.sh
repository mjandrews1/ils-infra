#!/usr/bin/env bash
source "$(dirname "$0")/common.sh"; require_root
ILS_CT="ils"
do_ "lxd initialized" lxc storage list
if [[ "$MODE" == "apply" ]] && ! lxc profile show "$ILS_CT" 2>/dev/null | grep -q ydbdisk; then
    lxc profile show "$ILS_CT" >/dev/null 2>&1 || lxc profile create "$ILS_CT"
    cat << 'EOF' | lxc profile edit "$ILS_CT"
name: ils
description: meshgraph ils (yotta + tarantool co-located, FFI path)
config:
  limits.memory: 28GB  # leave 4GB for host/m1-build (was limits.mem; not an LXD key)
  security.nesting: "true"  # required for LUKS-less overlay + ufw inside
  limits.kernel.nofile: 1048576      # modern LXD rejects raw.lxc lxc.prlimit.* (found live Nov 29 2026)
  limits.kernel.memlock: unlimited  # mlock for yotta db + tarantool memtx
devices:
  ydbdisk:
    type: disk
    path: /var/lib/yottadb
    source: /var/lib/ils/ydb  # dedicated fs (put this on LUKS at disk setup)
EOF
    log "profile configured; see 00-preflight note re LUKS for /var/lib/ils/ydb"
fi
do_ "profile 'ils' exists" lxc profile show "$ILS_CT"
if [[ "$MODE" == "apply" ]] && ! lxc list -c n | grep -qw "$ILS_CT"; then
    lxc launch ubuntu:26.04 "$ILS_CT" --profile default --profile "$ILS_CT"
fi
# Boot-settle wait (found live, Nov 29 2026): LXD "RUNNING" is not "ready" -
# the first ~30s race systemd-resolved/chrony inside a fresh guest and the
# next scripts' curls/service checks fail. Wait for systemd + DNS.
if [[ "$MODE" == "apply" ]]; then
    lxc exec "$ILS_CT" -- bash -c 'for i in $(seq 1 60); do systemctl is-system-running 2>/dev/null | grep -qE "^(running|degraded)$" && getent hosts archive.ubuntu.com >/dev/null 2>&1 && exit 0; sleep 2; done; echo "guest not settled after 120s" >&2; exit 1'
fi
# Found live Nov 29 2026: the old check ran "lxc list --format csv -c n s",
# which lxc parses as columns=n plus name-filter "s" - csv output was just
# "ils", the state column was never printed, and the grep could never match.
do_ "container '$ILS_CT' running" bash -c 'lxc list --format csv -c ns | grep -q "^ils,RUNNING"'
# Boot-decryption ordering: if the LUKS data device is slow/unavailable at boot
# (clevis stall, Tang down, typo'd passphrase), the node must NOT start a
# half-alive ils container against a missing ydbdisk. Order lxd after the mount.
# LXD here is a SNAP: the daemon unit is snap.lxd.daemon.service (found live
# Nov 29 2026: the old lxd.service.d drop-in targeted a unit that does not
# exist on snap installs, so the ordering was never enforced).
# LAYERING (explicit): LUKS + clevis live on the HOST block device
# (/dev/mapper/... -> host /var/lib/ils/ydb). The guest's /var/lib/yottadb is
# this host path via disk passthrough - the guest NEVER sees cryptsetup/LUKS.
# All LUKS/clevis checks in this repo therefore run host-side (no lxc exec);
# guest-side checks (lxc exec ...) are for software and services only.
D=/etc/systemd/system/snap.lxd.daemon.service.d
if [[ "$MODE" == "apply" ]] && [[ ! -f "$D/ils-ydb-order.conf" ]]; then
    mkdir -p "$D"
    cat > "$D/ils-ydb-order.conf" <<'EOF'
[Unit]
# ydb mount unit name: systemd escaping of /var/lib/ils/ydb
After=var-lib-ils-ydb.mount
Requires=var-lib-ils-ydb.mount
EOF
    systemctl daemon-reload
fi
do_ "lxd mounts-after-ydb drop-in" test -f "$D/ils-ydb-order.conf"
do_ "lxd ordered after ydb mount (systemd consumed the drop-in)" \
    bash -c 'systemctl show -p After -p Requires snap.lxd.daemon.service | grep -q var-lib-ils-ydb.mount'
finish
