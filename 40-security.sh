#!/usr/bin/env bash
source "$(dirname "$0")/common.sh"; require_root
ILS_CT="ils"
# --- ufw: default-deny in, allow tailscale0, allow lo, that's all on this node ---
if [[ "$MODE" == "apply" ]]; then
    lxc exec "$ILS_CT" -- ufw default deny incoming
    lxc exec "$ILS_CT" -- ufw default allow outgoing
    lxc exec "$ILS_CT" -- ufw allow in on tailscale0 comment 'tailnet'
    lxc exec "$ILS_CT" -- ufw allow out on tailscale0
    lxc exec "$ILS_CT" -- ufw --force enable
fi
do_ "ufw active" bash -c 'lxc exec ils -- ufw status | grep -q "Status: active"'
# --- time sync: LXD guests share the host clock. chrony inside an
# unprivileged guest NEVER starts: chrony.service ships
# ConditionCapability=CAP_SYS_TIME ("start condition unmet", found live
# Nov 29 2026). Binding as-of timestamps are therefore guaranteed at HOST
# level: an NTP service must be active and synchronized on THIS node, and
# the guest clock is checked to track the host clock. The chrony package
# left installed in the guest is harmless (the condition keeps it dead).
if [[ "$MODE" == "apply" ]]; then
    # chrony owns the host clock (73-timed.sh canonicalization, Nov 29
    # 2026). The old block enabled BOTH chrony and timesyncd; two
    # steers is a fight, so timesyncd is deliberately NOT enabled here
    # anymore (73-timed.sh disables it and keeps it disabled).
    systemctl is-active chrony >/dev/null 2>&1 || apt-get install -y chrony
    systemctl enable --now chrony
fi
do_ "host time-sync service active" bash -c 'systemctl is-active chrony >/dev/null 2>&1 || systemctl is-active systemd-timesyncd >/dev/null 2>&1'
do_ "host clock NTP-synchronized" bash -c 'for i in 1 2 3 4 5 6 7 8; do timedatectl show -p NTPSynchronized 2>/dev/null | grep -q yes && exit 0; sleep 5; done; exit 1'
do_ "guest clock within 3s of host" bash -c 'h=$(date +%s); g=$(lxc exec ils -- date +%s); (( g >= h - 3 && g <= h + 3 ))'
# --- memlock limits for both engines (idempotent: grep before append) ---
LIMITS="/etc/security/limits.conf"
if [[ "$MODE" == "apply" ]]; then
    for u in ils ils-ydb; do
        lxc exec "$ILS_CT" -- grep -qE "^$u[[:space:]]+(soft|hard)[[:space:]]+memlock" "$LIMITS" 2>/dev/null || \
            printf '%s soft memlock unlimited\n%s hard memlock unlimited\n' "$u" "$u" \
            | lxc exec "$ILS_CT" -- tee -a "$LIMITS" >/dev/null
    done
fi
do_ "memlock unlimited for ils+ydb users" \
    bash -c 'lxc exec ils -- grep -q "memlock unlimited" /etc/security/limits.conf'
# --- unattended-upgrades in the guest ---
[[ "$MODE" == "apply" ]] && lxc exec "$ILS_CT" -- bash -c 'apt-get install -y unattended-upgrades'
do_ "unattended-upgrades active" lxc exec "$ILS_CT" -- systemctl is-active unattended-upgrades
# --- auditd on the HOST, not the guest: an unprivileged LXD guest cannot run
# auditd (no CAP_AUDIT_*), and guest file access traverses the host VFS via
# the ydbdisk passthrough, so a host watch on /var/lib/ils/ydb sees all guest
# access. Rules persist in /etc/audit/rules.d (auditctl -w alone is volatile
# across reboots; resolves the old TODO-verify).
if [[ "$MODE" == "apply" ]]; then
    apt-get install -y auditd
    systemctl enable --now auditd
    printf '%s\n' '-w /var/lib/ils/ydb -p r -k ils_ydb_access' > /etc/audit/rules.d/ils.rules
    augenrules --load
fi
do_ "auditd active (host)" systemctl is-active auditd
do_ "auditd rule on ydb dir" bash -c 'auditctl -l | grep -q ils_ydb_access'
finish
