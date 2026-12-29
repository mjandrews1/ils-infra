#!/usr/bin/env bash
# 96-fleetwatch.sh - fleet-watch collector (Dec 11 2026 design; the Dec 9
# security audit's grep shapes, automated). Runs on EVERY observed host
# (container, bouncer, storage, desktop; dailydriver deliberately outside
# the scrape config). Self-tailoring: fail2ban series appear only where
# fail2ban runs, ufw series only where the kernel journal carries UFW
# lines, caddy series only where /var/log/caddy/access.log is readable
# (bouncer; the access log is file-borne, NOT journald).
# WHAT THIS IS NOT: not a second node_exporter - node_* already covers
# disk/cpu/mem (the landing dashboard shows those). This emitter collects
# only what the exporter CANNOT see: journal and log signatures.
# Series contract (the fleet alert rules in observability-desktop.sh
# depend on these EXACT names - the run_bench.py series-name lesson):
#   meshgraph_fleet_probe_ts               freshness stamp (dead-timer
#                                          class, the watch.4th lesson)
#   meshgraph_fleet_sshd_failpw_24h        local-journal "Failed password"
#                                          sshd lines, last 24h
#   meshgraph_fleet_sshd_ext_failpw_24h    subset with source OUTSIDE
#                                          100.64.0.0/10 (= not tailnet;
#                                          the Dec 9 audit baseline is
#                                          EXACTLY 0 fleet-wide)
#   meshgraph_fleet_ufw_wan_block_24h      kernel-journal UFW BLOCK lines
#                                          with SRC= outside the tailnet
#                                          range (constant background
#                                          radiation: MEASURE FIRST - no
#                                          alert until a drift threshold
#                                          is chosen from a baseline week)
#   meshgraph_fleet_f2b_banned{jail=...}   fail2ban currently-banned per
#                                          jail (omitted without fail2ban)
#   meshgraph_fleet_caddy_5xx/_4xx/_total  access-log status classes over
#                                          the WHOLE file (the series name
#                                          deliberately claims no window:
#                                          the window is the log's own
#                                          rotation policy)
#   meshgraph_fleet_caddy_cert_days        days until the localhost:443
#                                          cert expires (LE renews ~30d
#                                          out, so <21 = renewal failing)
#   meshgraph_fleet_digest_age             seconds since the newest
#                                          fleet digest landed (storage
#                                          only; -1 = none yet). The Dec
#                                          17-19 silent-death class,
#                                          closed at the reader level
# Failure contract: tool missing or source unreadable -> the series line
# is OMITTED, never a lying zero (0 is a real measurement and must mean
# zero); probe_ts ALWAYS lands. Atomic .tmp + mv. 5-min systemd timer
# (the 73-timed.sh precedent). Alert thresholds: observability-desktop.sh.
source "$(dirname "$0")/common.sh"; require_root
TEXTFILE_DIR="/var/lib/prometheus-node-exporter/textfile"
EMITTER="/usr/local/sbin/ils-fleet-probe.sh"
OUT="$TEXTFILE_DIR/ils_fleet.prom"
if [[ "$MODE" == "apply" ]]; then
    mkdir -p "$(dirname "$EMITTER")"
    cat > "$EMITTER" << 'FLEET_EOF'
#!/usr/bin/env bash
# ils-fleet-probe.sh - fleet-watch textfile emitter (staged by
# 96-fleetwatch.sh, run by ils-fleet.timer every 5 min). Series names and
# the failure contract are documented in 96-fleetwatch.sh; the fleet alert
# rules (observability-desktop.sh) depend on these EXACT names. Counting
# is grep-based: the Dec 9 audit's own shapes.
set -u
TEXTFILE=/var/lib/prometheus-node-exporter/textfile
OUT="$TEXTFILE/ils_fleet.prom"
mkdir -p "$TEXTFILE"
tmp="$OUT.tmp"
{
    printf '# HELP meshgraph_fleet_probe_ts Unix seconds of the last fleet-probe emitter run.\n'
    printf '# TYPE meshgraph_fleet_probe_ts gauge\n'
    printf 'meshgraph_fleet_probe_ts %s\n' "$(date +%s)"

    # --- sshd failed passwords: LOCAL journal only. Bare journalctl on
    # the loghost does NOT read /var/log/journal/remote (the audit's
    # census needed an explicit -D for those), so per-node semantics
    # hold: desktop counts desktop, every node counts itself. ---
    if command -v journalctl >/dev/null 2>&1; then
        scan=$(journalctl -q --no-pager --since "-24h" 2>/dev/null | grep -a "Failed password for" || true)
        if [[ -n "$scan" ]]; then
            total=$(printf '%s\n' "$scan" | grep -c .)
            ext=$(printf '%s\n' "$scan" | grep -a -o "from [0-9.]*" | awk '{print $2}' | grep -c -v "^100\." || true)
        else
            total=0
            ext=0
        fi
        printf '# HELP meshgraph_fleet_sshd_failpw_24h sshd "Failed password" lines in the local journal, last 24h.\n'
        printf '# TYPE meshgraph_fleet_sshd_failpw_24h gauge\n'
        printf 'meshgraph_fleet_sshd_failpw_24h %s\n' "$total"
        printf '# HELP meshgraph_fleet_sshd_ext_failpw_24h Subset with source outside 100.64.0.0/10 (not tailnet). Dec 9 audit baseline: 0.\n'
        printf '# TYPE meshgraph_fleet_sshd_ext_failpw_24h gauge\n'
        printf 'meshgraph_fleet_sshd_ext_failpw_24h %s\n' "$ext"

        # --- ufw WAN blocks (kernel journal; hosts without ufw produce
        # no UFW lines -> 0, which is a real measurement) ---
        kscan=$(journalctl -q -k --no-pager --since "-24h" 2>/dev/null | grep -a "UFW BLOCK" || true)
        if [[ -n "$kscan" ]]; then
            wan=$(printf '%s\n' "$kscan" | grep -a -o "SRC=[0-9.]*" | cut -d= -f2 | grep -c -v "^100\." || true)
        else
            wan=0
        fi
        printf '# HELP meshgraph_fleet_ufw_wan_block_24h Kernel-journal UFW BLOCK lines with SRC outside the tailnet range, last 24h. Constant background radiation: measure first, no alert until a drift threshold is set.\n'
        printf '# TYPE meshgraph_fleet_ufw_wan_block_24h gauge\n'
        printf 'meshgraph_fleet_ufw_wan_block_24h %s\n' "$wan"
    fi

    # --- fail2ban (present only where installed; honest absence) ---
    if command -v fail2ban-client >/dev/null 2>&1; then
        jails=$(fail2ban-client status 2>/dev/null | sed -n 's/.*Jail list:[[:space:]]*//p' | tr ',' ' ')
        for jail in $jails; do
            banned=$(fail2ban-client status "$jail" 2>/dev/null | sed -n 's/.*Currently banned:[[:space:]]*//p')
            if [[ "${banned:-}" =~ ^[0-9]+$ ]]; then
                printf '# HELP meshgraph_fleet_f2b_banned fail2ban currently-banned count per jail.\n'
                printf '# TYPE meshgraph_fleet_f2b_banned gauge\n'
                printf 'meshgraph_fleet_f2b_banned{jail="%s"} %s\n' "$jail" "$banned"
            fi
        done
    fi

    # --- caddy access log (bouncer; file-borne, NOT journald). Counts
    # are over the WHOLE file - the window is the log's rotation policy,
    # and the series names deliberately claim no 24h window. The combined
    # pattern matches both the JSON form ("status":503) and the CLF form
    # ("GET / HTTP/1.1" 503 2326); grep -c counts matching LINES, so a
    # line carrying both patterns still counts once. ---
    if [[ -r /var/log/caddy/access.log ]]; then
        log=/var/log/caddy/access.log
        c5=$(grep -acE '"status":5[0-9][0-9]|" 5[0-9][0-9] ' "$log" || true)
        c4=$(grep -acE '"status":4[0-9][0-9]|" 4[0-9][0-9] ' "$log" || true)
        ct=$(grep -ac . "$log" || true)
        printf '# HELP meshgraph_fleet_caddy_5xx Caddy access-log lines with a 5xx status (whole file; window = log rotation).\n'
        printf '# TYPE meshgraph_fleet_caddy_5xx gauge\n'
        printf 'meshgraph_fleet_caddy_5xx %s\n' "$c5"
        printf '# HELP meshgraph_fleet_caddy_4xx Caddy access-log lines with a 4xx status (whole file; window = log rotation).\n'
        printf '# TYPE meshgraph_fleet_caddy_4xx gauge\n'
        printf 'meshgraph_fleet_caddy_4xx %s\n' "$c4"
        printf '# HELP meshgraph_fleet_caddy_total Caddy access-log lines total (whole file).\n'
        printf '# TYPE meshgraph_fleet_caddy_total gauge\n'
        printf 'meshgraph_fleet_caddy_total %s\n' "$ct"
    fi

    # --- cert days (bouncer: the localhost 443 listener). LE renews ~30d
    # out, so <21 days means renewal is failing. The probe carries no
    # SNI: it reads whichever cert caddy serves first - enough for the
    # renewal health signal. Series omitted when 443 is not answering. ---
    if enddate=$(echo | openssl s_client -connect 127.0.0.1:443 2>/dev/null | openssl x509 -noout -enddate 2>/dev/null | sed -n 's/^notAfter=//p') && [[ -n "$enddate" ]]; then
        now=$(date +%s)
        exp=$(date -d "$enddate" +%s 2>/dev/null || echo 0)
        if [[ "$exp" -gt "$now" ]]; then
            days=$(( (exp - now) / 86400 ))
            printf '# HELP meshgraph_fleet_caddy_cert_days Days until the localhost:443 cert expires. LE renews ~30d out; below 21 = renewal failing.\n'
            printf '# TYPE meshgraph_fleet_caddy_cert_days gauge\n'
            printf 'meshgraph_fleet_caddy_cert_days %s\n' "$days"
        fi
    fi

    # --- digest freshness (storage only; self-tailored like the caddy
    # series). THE DEC 17-19 CLASS, CLOSED AT THE READER LEVEL: a dead
    # digest scheduler once stayed silent for 3 days; now the digest's
    # own age is a gauge on the 5-min probe cycle, and a dead timer
    # goes visibly stale here within one probe (the fleet alert layer
    # can threshold on meshgraph_fleet_digest_age). Age = seconds
    # since the newest digest file's mtime; -1 = the directory exists
    # but no digest ever landed (first-run state, not a silent zero -
    # the failure contract: absent series means no loghost, -1 means
    # the reader never read). ---
    if [[ -d /var/log/ils-fleet ]]; then
        newest=$(find /var/log/ils-fleet -maxdepth 1 -name 'digest-????-??-??.txt' -printf '%T@\n' 2>/dev/null | sort -rn | head -1 | cut -d. -f1)
        if [[ -n "${newest:-}" ]]; then
            age=$(( $(date +%s) - newest ))
        else
            age=-1
        fi
        printf '# HELP meshgraph_fleet_digest_age Seconds since the newest fleet digest landed (storage loghost). -1 = no digest file yet. A dead digest timer goes stale here within one probe cycle (the Dec 17-19 silent-death class).\n'
        printf '# TYPE meshgraph_fleet_digest_age gauge\n'
        printf 'meshgraph_fleet_digest_age %s\n' "$age"
    fi
} > "$tmp"
mv "$tmp" "$OUT"
FLEET_EOF
    chmod 755 "$EMITTER"
    cat > /etc/systemd/system/ils-fleet.service << 'EOF'
[Unit]
Description=ILS fleet-watch textfile emitter (one-shot, started by ils-fleet.timer)

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/ils-fleet-probe.sh
EOF
    cat > /etc/systemd/system/ils-fleet.timer << 'EOF'
[Unit]
Description=ILS fleet-watch textfile emitter timer (every 5 min)

[Timer]
OnCalendar=*:0/5
Persistent=true

[Install]
WantedBy=timers.target
EOF
    systemctl daemon-reload
    systemctl enable --now ils-fleet.timer
    systemctl restart ils-fleet.timer
    # Immediate evidence (the 70-monitoring pattern): run the emitter now
    # instead of waiting for the first timer tick.
    "$EMITTER"
fi
do_ "fleet emitter staged" test -x "$EMITTER"
do_ "fleet timer enabled" systemctl is-enabled ils-fleet.timer
do_ "fleet timer active" systemctl is-active ils-fleet.timer
do_ "fleet metrics file present" test -s "$OUT"
do_ "fleet freshness stamp present" bash -c 'grep -q "^meshgraph_fleet_probe_ts " "$0"' "$OUT"
do_ "emitter carries the series contract" bash -c 'grep -q "meshgraph_fleet_sshd_ext_failpw_24h" "$0"' "$EMITTER"
do_ "digest freshness series emitted on the loghost" bash -c '[[ "$(hostname -s)" != "storage" ]] || grep -q "^meshgraph_fleet_digest_age " "$0"' "$OUT"
finish
