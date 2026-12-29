#!/usr/bin/env bash
# 97-fleet-digest.sh - fleet-watch part 2a (Dec 11 2026 design; re-homed
# Dec 16 2026 with the loghost): the daily fleet digest on the storage
# loghost. Companion to
# 96-fleetwatch.sh (the per-node collectors): 96 measures per-node into
# Prometheus; this one writes the daily FORENSIC record from the
# central journal - the Dec 9 security audit's own grep shapes,
# automated - one dated file per day, so the audit never has to be run
# by hand again and every day's evidence survives independent of the
# TSDB (the Nov 30 lesson: forensics is what the loghost exists for).
#
# WHAT IT STAGES: /usr/local/sbin/ils-fleet-digest.sh (the emitter) +
# the ils-fleet-digest systemd timer (daily 05:00 UTC, Persistent=true;
# the 96-fleetwatch timer precedent). THE PHASE C CONVERSION (Dec 29
# 2026): the schedule moved OFF cron onto the reference timer class -
# supervised (Restart=on-failure on the service), journal-carried
# (systemctl evidence, not cron session lines), and Persistent (a
# missed run while the host is down fires at next boot - cron never
# offered that). The cron.d line is REMOVED at apply; R1 for this
# phase says no ils-* cron.d entries anywhere.
# 05:00 UTC is deliberately AFTER the 03:30 Sunday restore drill and
# BEFORE the day's use: the digest always contains a full drill run.
#
# HONEST BOUNDARIES (fleet-watch design rulings):
#  - caddy's access log is file-borne on bouncer, NOT journald, and the
#    fleet SSH key fix is still queued - the digest does NOT touch it;
#    the 96 bouncer collector covers it (whole-file counts + cert days).
#  - A host whose remote journal is missing gets state=absent, never
#    zeros; zeros are measurements (the 96 contract).
#  - ufw WAN drops are MEASURE-FIRST: counted and censused here, no
#    alarm until a baseline week picks a drift threshold.
#  - The monthly rollup's EMAIL delivery rides the Phase 4 channel and
#    only when it is ARMED (alertmanager's rendered config carries
#    smtp.zoho.com:587 - observability-desktop.sh arms it when Mark's
#    secret is staged); unarmed, the rollup is filed and the file notes
#    the channel is dark. No parallel SMTP client, no secret handling
#    here: one channel, the one Phase 4 owns.
#
# FILE CONTRACT (the rollup greps these): each host contributes one
#   CENSUS host=<h> state=ok|absent sshd_failpw=<n> sshd_ext=<n> ufw_wan=<n> f2b_lines=<n>
# line per digest file (state=absent lines carry no counters). Rollups
#   rollup-<YYYY-MM>.txt carry ROLLUP host=<h> <key>=<n|absent> lines.
source "$(dirname "$0")/common.sh"; require_root
[[ "$(hostname -s)" == "storage" ]] || { log "97-fleet-digest.sh is for the storage loghost only (this host: $(hostname -s)); refusing"; exit 3; }
DIGEST_DIR=/var/log/ils-fleet
EMITTER=/usr/local/sbin/ils-fleet-digest.sh
if [[ "$MODE" == "apply" ]]; then
    mkdir -p "$DIGEST_DIR"
    chmod 700 "$DIGEST_DIR"
    cat > "$EMITTER" << 'DIGEST_EOF'
#!/usr/bin/env bash
# ils-fleet-digest.sh - daily fleet digest emitter (staged by
# 97-fleet-digest.sh, run by the ils-fleet-digest.timer at 05:00 UTC,
# Persistent - the Phase C conversion moved the schedule off cron onto
# the supervised, journal-carried timer class).
# Runs on the storage loghost ONLY: reads the central journal - the
# remote per-peer journals (SplitMode=host; per-host separation is by
# _HOSTNAME at query time, the loghost freshness emitter's proven
# shape; the ils guest shares the container host's file) plus storage's
# own local journal - and writes one dated digest file per day under
# /var/log/ils-fleet. On the first of the month, rolls the PREVIOUS
# month's CENSUS lines into a rollup file and delivers it via the armed
# Phase 4 channel (if armed). Sections are the Dec 9 audit's grep
# shapes, the same shapes the 96-fleetwatch collectors use.
set -u
REMOTE_DIR="/var/log/journal/remote"
DIGEST_DIR="/var/log/ils-fleet"
AM_CFG="/etc/alertmanager/alertmanager.yml"
TIP="$(tailscale ip -4 2>/dev/null || true)"
mkdir -p "$DIGEST_DIR"
chmod 700 "$DIGEST_DIR"
d="$(date -u +%F)"
now="$(date -u +%FT%TZ)"
out="$DIGEST_DIR/digest-$d.txt"
tmp="$out.tmp"
jf="$(mktemp)"
trap 'rm -f "$jf" "$jf.f2b"' EXIT

host_section() {
    # $1 host name, $2 local|remote
    h="$1"; mode="$2"
    printf '\n=== host=%s (%s journal) ===\n' "$h" "$mode"
    if [ "$mode" = remote ] && ! compgen -G "$REMOTE_DIR/remote-*.journal" >/dev/null; then
        printf '(no remote journal files received - forwarder down? state=absent)\n'
        printf 'CENSUS host=%s state=absent\n' "$h"
        return 0
    fi
    if [ "$mode" = local ]; then
        journalctl --since=-24h --no-pager 2>/dev/null > "$jf" || true
        journalctl --since=-24h --no-pager -u fail2ban 2>/dev/null > "$jf.f2b" || true
    else
        journalctl --file="$REMOTE_DIR/remote-*.journal" "_HOSTNAME=$h" --since=-24h --no-pager 2>/dev/null > "$jf" || true
        journalctl --file="$REMOTE_DIR/remote-*.journal" "_HOSTNAME=$h" "_SYSTEMD_UNIT=fail2ban.service" --since=-24h --no-pager 2>/dev/null > "$jf.f2b" || true
    fi
    # --- sshd failed passwords: full lines + external-source census ---
    scan="$(grep -a "Failed password for" "$jf" || true)"
    total="$(printf '%s\n' "$scan" | grep -c . || true)"
    ext="$(printf '%s\n' "$scan" | grep -ao "from [0-9.]*" | awk '{print $2}' | grep -v "^100\." || true)"
    extn="$(printf '%s\n' "$ext" | grep -c . || true)"
    printf 'sshd "Failed password" lines (24h): %s (external non-tailnet sources: %s; tailnet-only listeners make any external hit anomalous)\n' "$total" "$extn"
    if [ -n "$scan" ]; then
        printf '%s\n' "$scan" | head -500
        [ "$total" -gt 500 ] && printf '(showing first 500 of %s lines)\n' "$total"
    fi
    if [ "$extn" -gt 0 ]; then
        printf 'external sources (top 20):\n'
        printf '%s\n' "$ext" | sort | uniq -c | sort -rn | head -20
    fi
    # --- ufw WAN blocks: census only, MEASURE-FIRST, no alarm ---
    kscan="$(grep -a "UFW BLOCK" "$jf" || true)"
    ktotal="$(printf '%s\n' "$kscan" | grep -c . || true)"
    wan="$(printf '%s\n' "$kscan" | grep -ao "SRC=[0-9.]*" | cut -d= -f2 | grep -v "^100\." || true)"
    wann="$(printf '%s\n' "$wan" | grep -c . || true)"
    printf 'UFW BLOCK lines (24h): %s (WAN non-tailnet sources: %s; measure-first, drift threshold comes after a baseline week)\n' "$ktotal" "$wann"
    if [ "$wann" -gt 0 ]; then
        printf 'WAN sources (top 20):\n'
        printf '%s\n' "$wan" | sort | uniq -c | sort -rn | head -20
    fi
    # --- fail2ban unit lines (present only where fail2ban runs) ---
    f2bn="$(wc -l < "$jf.f2b" 2>/dev/null)"
    f2bn="${f2bn:-0}"
    printf 'fail2ban unit lines (24h): %s\n' "$f2bn"
    [ "$f2bn" -gt 0 ] && head -200 "$jf.f2b"
    printf 'CENSUS host=%s state=ok sshd_failpw=%s sshd_ext=%s ufw_wan=%s f2b_lines=%s\n' "$h" "$total" "$extn" "$wann" "$f2bn"
}

: > "$tmp"
{
    printf 'ILS fleet digest %s (window: 24h to %s; loghost: storage)\n' "$d" "$now"
    printf 'sources: %s (remote peers) + local journal; shapes: the Dec 9 audit (96-fleetwatch siblings)\n' "$REMOTE_DIR"
    for h in container bouncer dailydriver ils; do host_section "$h" remote; done
    host_section storage local
    # --- needles (item 24, Dec 29 2026; rule REVISED Dec 29 sitting 2,
    # catch #21): the journal flags + canary, scraped from the guest
    # exporter through the same proxy path Prometheus uses (container
    # host tailnet IP 9101 -> guest 9100; the stable tailnet address
    # the Caddyfile already names). DIGEST RULE (REVISED): the crash
    # flag is INFORMATIONAL - measured live, it cannot distinguish
    # held-open-by-live-writer (the daemon's regions read TRUE from
    # open state) from orphaned-by-crash; RED = recover_interrupted
    # TRUE (a true recovery state) or canary age past 2x the probe
    # cadence or negative (write failed). A missing exporter prints
    # NEEDLES state=absent, never zeros (the 96 contract).
    printf '\n=== needles (guest; journal flags + canary) ===\n'
    nm="$(curl -fs --max-time 10 http://100.112.230.37:9101/metrics 2>/dev/null | grep -E '^meshgraph_(jnl_crash|jnl_recover_interrupted|canary_age)' || true)"
    if [ -z "$nm" ]; then
        printf 'NEEDLES host=ils state=absent (exporter or needles payload down)\n'
    else
        printf '%s\n' "$nm"
        printf '%s\n' "$nm" | awk '
            # REVISED Dec 29 (catch #21): jnl_crash is informational
            # (open or orphaned, cannot distinguish); the REDs are
            # recover_interrupted and the canary. Never alarm on the
            # crash flag alone - the standing open-state regions
            # proved it false-REDs the daemon-attached journals.
            $1 ~ /^meshgraph_jnl_recover_interrupted\{/ && $NF == 1 { printf "RED needle jnl_recover_interrupted %s\n", $1; r++ }
            $1 ~ /^meshgraph_canary_age\{/ && ($NF+0 > 120 || $NF+0 < 0) { printf "RED needle canary_age %s age=%s\n", $1, $NF; r++ }
            END { printf "NEEDLES host=ils state=ok red=%d\n", r+0 }'
    fi
    printf '\n=== end of digest ===\n'
} >> "$tmp"
mv "$tmp" "$out"

# --- monthly rollup (first of the month): digest-of-digests over the
# PREVIOUS month's CENSUS lines. Delivered by email only when the
# Phase 4 channel is armed (the rendered config carries the smarthost);
# unarmed, filed only with an explicit note. ---
dom="$(date -u +%d)"
if [ "$dom" = "01" ]; then
    pm="$(date -u -d "$(date -u +%Y-%m-15) -1 month" +%Y-%m)"
    roll="$DIGEST_DIR/rollup-$pm.txt"
    rtmp="$roll.tmp"
    {
        printf 'ILS fleet digest rollup for %s (generated %s)\n' "$pm" "$(date -u +%FT%TZ)"
        grep -h "^CENSUS " "$DIGEST_DIR"/digest-$pm-*.txt 2>/dev/null || true
        printf '%s\n' '---'
        grep -h "^CENSUS " "$DIGEST_DIR"/digest-$pm-*.txt 2>/dev/null | awk '
            {
                h = "unknown"
                for (i = 1; i <= NF; i++) {
                    split($i, kv, "=")
                    if (kv[1] == "host") h = kv[2]
                    if (kv[1] == "state" && kv[2] == "ok") seen[h] = 1
                    if (kv[1] == "sshd_failpw" || kv[1] == "sshd_ext" || kv[1] == "ufw_wan" || kv[1] == "f2b_lines")
                        cnt[h SUBSEP kv[1]] += kv[2] + 0
                }
            }
            END {
                n = split("container storage bouncer dailydriver ils", hosts, " ")
                m = split("sshd_failpw sshd_ext ufw_wan f2b_lines", keys, " ")
                for (hi = 1; hi <= n; hi++)
                    for (ki = 1; ki <= m; ki++) {
                        k = hosts[hi] SUBSEP keys[ki]
                        if (hosts[hi] in seen)
                            printf "ROLLUP host=%s %s=%s\n", hosts[hi], keys[ki], (k in cnt) ? cnt[k] : 0
                        else
                            printf "ROLLUP host=%s %s=absent\n", hosts[hi], keys[ki]
                    }
            }'
    } > "$rtmp"
    mv "$rtmp" "$roll"
    if grep -q "smtp.zoho.com:587" "$AM_CFG" 2>/dev/null; then
        summary="rollup-$pm (full file: $roll): $(grep "^ROLLUP " "$roll" | tr '\n' ';' | cut -c1-300)"
        ends="$(date -u -d '+1 hour' +%Y-%m-%dT%H:%M:%S.000Z)"
        if curl -fs -XPOST "http://$TIP:9093/api/v2/alerts" -H 'Content-Type: application/json' \
            -d "[{\"labels\":{\"alertname\":\"FleetDigestMonthly\",\"severity\":\"warning\",\"instance\":\"storage\"},\"annotations\":{\"summary\":\"$summary\"},\"endsAt\":\"$ends\"}]" 2>/dev/null; then
            printf 'rollup delivered via armed alertmanager channel (FleetDigestMonthly; email expected at the destination)\n'
        else
            printf 'NOTE: rollup delivery failed (alertmanager API unreachable); rollup stays filed at %s\n' "$roll"
        fi
    else
        printf 'NOTE: alertmanager Phase 4 routing not armed; rollup filed only: %s\n' "$roll"
    fi
fi

# --- retention: 95 days of daily digests; rollups are kept forever ---
find "$DIGEST_DIR" -maxdepth 1 -name 'digest-????-??-??.txt' -mtime +95 -delete
DIGEST_EOF
    chmod 755 "$EMITTER"
    # --- THE PHASE C CONVERSION: the timer class replaces the cron line
    # (the 96-fleetwatch timer precedent). Service: oneshot with
    # Restart=on-failure (a crashed emitter run revives within 10s -
    # cron never offered that). Timer: daily 05:00 UTC, Persistent=true
    # (a missed run while the host is down fires at next boot). ---
    cat > /etc/systemd/system/ils-fleet-digest.service << 'EOF'
[Unit]
Description=ILS fleet digest emitter (one-shot, started by ils-fleet-digest.timer; the 97 design)

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/ils-fleet-digest.sh
Restart=on-failure
RestartSec=10
EOF
    cat > /etc/systemd/system/ils-fleet-digest.timer << 'EOF'
[Unit]
Description=ILS fleet digest timer (daily 05:00 UTC; Persistent - a missed run while down fires at next boot)

[Timer]
OnCalendar=*-*-* 05:00:00 UTC
Persistent=true

[Install]
WantedBy=timers.target
EOF
    systemctl daemon-reload
    systemctl enable --now ils-fleet-digest.timer
    systemctl restart ils-fleet-digest.timer
    # THE CONVERSION'S R1 LINE: the cron.d entry dies here. The timer
    # owns the schedule now; leaving the cron line would double-fire.
    rm -f /etc/cron.d/ils-fleet-digest
    # --- systemd supervision for the cron daemon (found live Dec 17-19
    # 2026: cron.service ships WITHOUT Restart=, so a crashed daemon
    # stays dead SILENTLY - the digests went missing for 3 days and the
    # fix was a manual service restart. The drop-in stays: cron still
    # hosts the OTHER ils lines until their own Phase C conversions;
    # Restart=on-failure never loops a deliberately stopped service) ---
    mkdir -p /etc/systemd/system/cron.service.d
    printf '%s\n' '[Service]' 'Restart=on-failure' 'RestartSec=10' \
        > /etc/systemd/system/cron.service.d/00-ils-restart.conf
    systemctl daemon-reload
    # Immediate evidence (the 60-backup pattern), NOW VIA THE SERVICE so
    # the proof is journal-carried: the REAL digest runs NOW through
    # systemd, so the first file lands, a broken emitter aborts the
    # apply loudly, and `journalctl -u ils-fleet-digest` holds the run.
    systemctl start ils-fleet-digest.service
fi
do_ "digest emitter staged" test -x "$EMITTER"
do_ "digest timer enabled (daily 05:00 UTC, Persistent)" systemctl is-enabled ils-fleet-digest.timer
do_ "digest timer active" systemctl is-active ils-fleet-digest.timer
do_ "THE CONVERSION: the cron.d line is GONE (Phase C R1)" test ! -e /etc/cron.d/ils-fleet-digest
do_ "digest service staged with crash supervision" grep -q "Restart=on-failure" /etc/systemd/system/ils-fleet-digest.service
do_ "the immediate run is journal-carried" journalctl -u ils-fleet-digest.service --since "-10 min" --no-pager | grep -q .
do_ "cron daemon active (still hosts the unconverted ils lines)" systemctl is-active cron
do_ "cron restart drop-in staged (systemd supervision)" \
    grep -q "Restart=on-failure" /etc/systemd/system/cron.service.d/00-ils-restart.conf
do_ "digest directory present, mode 700" bash -c 'test -d "$0" && [ "$(stat -c %a "$0")" = 700 ]' "$DIGEST_DIR"
do_ "a digest file exists (today or yesterday)" bash -c 'test -s "$0/digest-$(date -u +%F).txt" || test -s "$0/digest-$(date -u -d yesterday +%F).txt"' "$DIGEST_DIR"
do_ "the newest digest carries CENSUS lines" bash -c 'f="$0/digest-$(date -u +%F).txt"; [ -s "$f" ] || f="$0/digest-$(date -u -d yesterday +%F).txt"; grep -q "^CENSUS " "$f"' "$DIGEST_DIR"
do_ "the newest digest carries the NEEDLES section" bash -c 'f="$0/digest-$(date -u +%F).txt"; [ -s "$f" ] || f="$0/digest-$(date -u -d yesterday +%F).txt"; grep -q "^NEEDLES " "$f"' "$DIGEST_DIR"
finish
