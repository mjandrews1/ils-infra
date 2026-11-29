#!/usr/bin/env bash
# 73-timed.sh - fleet time canonicalization (the Nov 25 timed.sh draft,
# landed as a repo script Nov 29 2026; the meshgraph_ntp_* series had no
# producer until now, and the NTP alert rules were deliberately absent).
# Runs on EVERY host (container, bouncer, storage, desktop); host-level
# ONLY: chrony can never start inside the unprivileged ils guest
# (chrony.service ships ConditionCapability=CAP_SYS_TIME, found live
# Nov 29 2026), and the guest is an LXD CONTAINER - it shares the host
# kernel clock outright. Guest TZ stays 00-preflight's contract (already
# green; no second owner).
# Per the Nov 25 design:
#   (1) UTC pinned on every host (binds the gap-audit as-of item).
#   (2) chrony with the IDENTICAL upstream source set on all nodes
#       (2 ubuntu pools + time.cloudflare.com, makestep 1.0 3, rtcsync)
#       so intra-fleet skew is bounded by construction. Deliberately NO
#       LAN stratum server (an SPOF that buys nothing at n=5).
#   (3) skew monitoring: a per-node systemd timer writes
#       meshgraph_ntp_offset_ms / meshgraph_ntp_synced (+ a freshness
#       stamp, the watch.4th dead-cron lesson) into the node_exporter
#       textfile dir. Alert thresholds live in observability-desktop.sh:
#       abs(offset)>50ms for 5m, synced==0 for 5m, emitter stale >900s.
# TODO-verify resolved by construction: the chrony sources.d/conf.d
# split on 26.04 - the stock chrony.conf gets confdir appended if it
# lacks the include, so /etc/chrony/conf.d/60-ils.conf is always read.
source "$(dirname "$0")/common.sh"; require_root
TEXTFILE_DIR="/var/lib/prometheus-node-exporter/textfile"
CHRONY_CONF=/etc/chrony/chrony.conf
ILS_CONF=/etc/chrony/conf.d/60-ils.conf
EMITTER=/usr/local/sbin/ils-ntp-probe.sh
if [[ "$MODE" == "apply" ]]; then
    # (1) UTC
    timedatectl set-timezone UTC
    # (2) chrony canonical; timesyncd must not steer in parallel
    # (40-security used to enable BOTH - patched in the same slice).
    apt-get install -y chrony
    mkdir -p "$(dirname "$ILS_CONF")"
    if ! file_contains "$CHRONY_CONF" "confdir /etc/chrony/conf.d"; then
        printf '%s\n' "# ILS 73-timed.sh: read drop-ins (appended Nov 29 2026; stock conf lacked it)" "confdir /etc/chrony/conf.d" >> "$CHRONY_CONF"
        log "stock chrony.conf lacked confdir include; appended (Nov 25 TODO-verify, resolved live)"
    fi
    cat > "$ILS_CONF" << 'EOF'
# ILS fleet-canonical NTP (73-timed.sh): IDENTICAL source set on every
# node so intra-fleet skew is bounded by construction. Deliberately NO
# LAN stratum server (SPOF that buys nothing at n=5, Nov 25 decision).
# chrony can never run inside the unprivileged ils guest
# (ConditionCapability=CAP_SYS_TIME); the guest rides the host kernel
# clock and its TZ is 00-preflight's contract.
pool ntp.ubuntu.com         iburst maxsources 2
pool 0.ubuntu.pool.ntp.org  iburst maxsources 2
server time.cloudflare.com  iburst
# Step the clock on the first 3 updates if offset >1s (clock skew at
# boot), then never step: as-of math assumes no time jumps.
makestep 1.0 3
rtcsync
EOF
    systemctl disable --now systemd-timesyncd 2>/dev/null || true
    systemctl enable --now chrony
    systemctl restart chrony
fi
do_ "host TZ is UTC" bash -c '[[ "$(timedatectl show -p Timezone --value 2>/dev/null)" == *UTC ]]'
do_ "chrony active" systemctl is-active chrony
do_ "chrony.conf reads conf.d drop-ins" file_contains "$CHRONY_CONF" "confdir /etc/chrony/conf.d"
do_ "canonical source set staged (2 ubuntu pools + cloudflare)" bash -c 'grep -q "pool ntp.ubuntu.com" "$0" && grep -q "pool 0.ubuntu.pool.ntp.org" "$0" && grep -q "server time.cloudflare.com" "$0"' "$ILS_CONF"
do_ "makestep + rtcsync staged" bash -c 'grep -q "^makestep 1.0 3$" "$0" && grep -q "^rtcsync$" "$0"' "$ILS_CONF"
do_ "chronyc tracking answers" bash -c 'chronyc tracking 2>/dev/null | grep -q "Leap status"'
do_ "timesyncd inactive (chrony owns the clock)" bash -c '! systemctl is-active --quiet systemd-timesyncd'
# (3) emitter + timer
if [[ "$MODE" == "apply" ]]; then
    mkdir -p "$(dirname "$EMITTER")"
    cat > "$EMITTER" <<'EOF'
#!/usr/bin/env bash
# ils-ntp-probe.sh - NTP textfile emitter (staged by 73-timed.sh, run by
# ils-ntp.timer every 5 min). Series contract - the alert rules depend on
# these EXACT names: meshgraph_ntp_offset_ms (gauge, ms, fast=positive),
# meshgraph_ntp_synced (gauge 1/0), meshgraph_ntp_probe_ts (freshness
# stamp: a dead timer must be observable - the watch.4th dead-cron
# lesson). Failure contract: chrony unreachable/dead -> synced 0 and NO
# offset line (an offset 0 would lie); the file always lands atomically
# (.tmp + mv: the collector must never read a half-written .prom).
set -u
TEXTFILE=/var/lib/prometheus-node-exporter/textfile
OUT="$TEXTFILE/ils_ntp.prom"
mkdir -p "$TEXTFILE"
tmp="$OUT.tmp"
{
if tracking=$(chronyc tracking 2>/dev/null); then
    printf '# HELP meshgraph_ntp_synced 1 when chrony leap status is Normal.\n'
    printf '# TYPE meshgraph_ntp_synced gauge\n'
    leap=$(printf '%s\n' "$tracking" | awk -F': *' '/^Leap status/ {print $2}')
    if [[ "$leap" == "Normal" ]]; then
        printf 'meshgraph_ntp_synced 1\n'
    else
        printf 'meshgraph_ntp_synced 0\n'
    fi
    # "System time     : 0.000123456 seconds fast of NTP time"
    # ($4 = value; $6 = fast|slow; slow = behind = negative)
    off=$(printf '%s\n' "$tracking" | awk '/^System time/ {print $4}')
    sgn=$(printf '%s\n' "$tracking" | awk '/^System time/ {print ($6=="slow") ? -1 : 1}')
    if [[ "${off:-}" =~ ^[0-9.]+$ ]]; then
        printf '# HELP meshgraph_ntp_offset_ms Host clock offset vs NTP, milliseconds (fast=positive).\n'
        printf '# TYPE meshgraph_ntp_offset_ms gauge\n'
        awk -v o="$off" -v s="$sgn" 'BEGIN {printf "meshgraph_ntp_offset_ms %.3f\n", o*s*1000}'
    fi
else
    printf '# HELP meshgraph_ntp_synced 1 when chrony leap status is Normal.\n'
    printf '# TYPE meshgraph_ntp_synced gauge\n'
    printf 'meshgraph_ntp_synced 0\n'
fi
printf '# HELP meshgraph_ntp_probe_ts Unix seconds of the last NTP emitter run.\n'
printf '# TYPE meshgraph_ntp_probe_ts gauge\n'
printf 'meshgraph_ntp_probe_ts %s\n' "$(date +%s)"
} > "$tmp"
mv "$tmp" "$OUT"
EOF
    chmod 755 "$EMITTER"
    cat > /etc/systemd/system/ils-ntp.service << 'EOF'
[Unit]
Description=ILS NTP textfile emitter (one-shot, started by ils-ntp.timer)

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/ils-ntp-probe.sh
EOF
    cat > /etc/systemd/system/ils-ntp.timer << 'EOF'
[Unit]
Description=ILS NTP textfile emitter timer (every 5 min)

[Timer]
OnCalendar=*:0/5
Persistent=true

[Install]
WantedBy=timers.target
EOF
    systemctl daemon-reload
    systemctl enable --now ils-ntp.timer
    systemctl restart ils-ntp.timer
    # Immediate evidence: run the emitter now instead of waiting for the
    # first timer tick (the 70-monitoring pattern).
    "$EMITTER"
fi
do_ "NTP emitter staged" test -x "$EMITTER"
do_ "NTP timer enabled" systemctl is-enabled ils-ntp.timer
do_ "NTP timer active" systemctl is-active ils-ntp.timer
do_ "NTP metrics file present" test -s "$TEXTFILE_DIR/ils_ntp.prom"
finish
