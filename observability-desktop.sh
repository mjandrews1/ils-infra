#!/usr/bin/env bash
# observability-desktop.sh - the Phase 0.5 observability arm on desktop:
# Prometheus + Alertmanager (PINNED UPSTREAM TARBALLS, our own systemd
# units) + Grafana (official apt.grafana.com repo), scraping the fleet's
# node_exporters over tailscale0 by MagicDNS names. Observer must not
# live on the observed (Phase 0.5): the whole stack lands on desktop.
#
# PACKAGE-SOURCE CORRECTION (found while grounding this slice, Nov 29
# 2026): the design notes' "prometheus-community repo" does NOT EXIST as
# an APT source - prometheus.io ships binary tarballs only. The
# not-trailing-archive intent therefore lands as pinned upstream
# tarballs (versions hard-pinned below; upgrades are a deliberate act:
# bump, re-run, verify). Alertmanager ships the same way. Grafana DOES
# have an official repo (apt.grafana.com, OSS package "grafana").
#
# Trust model: every listener (prometheus :9090, alertmanager :9093,
# grafana :3000) binds the TAILSCALE address only, matching the fleet
# posture (loghost, tang). ufw rules are belt-and-suspenders (desktop
# ufw stays disabled until the node-hardening port review). The TSDB
# under /var/lib/prometheus is REGENERABLE and deliberately outside any
# restic policy.
#
# Alertmanager Phase 1: alerts are VISIBLE in the Prometheus and
# Alertmanager UIs but nobody is paged - real routing is Phase 4 by
# design; the empty receiver is a deliberate no-op, not an accident.
source "$(dirname "$0")/common.sh"; require_root
[[ "$(hostname -s)" == "desktop" ]] || { log "observability-desktop.sh is for desktop only (this host: $(hostname -s)); refusing"; exit 3; }
TIP="$(tailscale ip -4)"
[[ -n "$TIP" ]] || { log "no tailscale address on this host"; exit 2; }
PVERSION="3.16.0"   # prometheus.io, pinned; tarball URL verified live Nov 29 2026
AVERSION="0.35.1"   # alertmanager, pinned; tarball URL verified live Nov 29 2026
PURL="https://github.com/prometheus/prometheus/releases/download/v${PVERSION}/prometheus-${PVERSION}.linux-amd64.tar.gz"
AURL="https://github.com/prometheus/alertmanager/releases/download/v${AVERSION}/alertmanager-${AVERSION}.linux-amd64.tar.gz"
PDIR=/opt/prometheus
ADIR=/opt/alertmanager
ETC=/etc/prometheus
AETC=/etc/alertmanager
PROV=/etc/grafana/provisioning
# --- tooling (desktop is a minimized image) ---
[[ "$MODE" == "apply" ]] && apt-get install -y curl tar
do_ "curl present (download and evidence tooling)" command -v curl
# --- pinned tarballs -> /opt, plus service users ---
if [[ "$MODE" == "apply" ]]; then
    if [[ ! -x "$PDIR/prometheus" || "$(cat "$PDIR/.ils-version" 2>/dev/null)" != "$PVERSION" ]]; then
        log "installing prometheus v$PVERSION from pinned tarball"
        mkdir -p "$PDIR"
        curl -fsSL --retry 3 "$PURL" -o /tmp/prometheus.tar.gz
        tar -xzf /tmp/prometheus.tar.gz --strip-components=1 -C "$PDIR"
        printf '%s\n' "$PVERSION" > "$PDIR/.ils-version"
    fi
    if [[ ! -x "$ADIR/alertmanager" || "$(cat "$ADIR/.ils-version" 2>/dev/null)" != "$AVERSION" ]]; then
        log "installing alertmanager v$AVERSION from pinned tarball"
        mkdir -p "$ADIR"
        curl -fsSL --retry 3 "$AURL" -o /tmp/alertmanager.tar.gz
        tar -xzf /tmp/alertmanager.tar.gz --strip-components=1 -C "$ADIR"
        printf '%s\n' "$AVERSION" > "$ADIR/.ils-version"
    fi
    id -u prometheus >/dev/null 2>&1 || useradd --system --home-dir /var/lib/prometheus --shell /usr/sbin/nologin prometheus
    id -u alertmanager >/dev/null 2>&1 || useradd --system --home-dir /var/lib/alertmanager --shell /usr/sbin/nologin alertmanager
    mkdir -p /var/lib/prometheus /var/lib/alertmanager
    chown prometheus:prometheus /var/lib/prometheus
    chown alertmanager:alertmanager /var/lib/alertmanager
fi
do_ "prometheus binary present, pinned v$PVERSION" bash -c '[[ -x "$1/prometheus" && "$(cat "$1/.ils-version" 2>/dev/null)" == "$0" ]]' "$PVERSION" "$PDIR"
do_ "alertmanager binary present, pinned v$AVERSION" bash -c '[[ -x "$1/alertmanager" && "$(cat "$1/.ils-version" 2>/dev/null)" == "$0" ]]' "$AVERSION" "$ADIR"
# --- configs (rewritten every apply; cheap, idempotent-by-overwrite) ---
if [[ "$MODE" == "apply" ]]; then
    mkdir -p "$ETC" "$AETC"
    # UNQUOTED heredoc on purpose: ${TIP} renders into the self-scrape and
    # alertmanager targets (127.0.1.1 note in the body).
    cat > "$ETC/prometheus.yml" << EOF
# ILS fleet scrape config (Phase 0.5): MagicDNS names over tailscale0.
# dailydriver deliberately absent (workstation, not infrastructure).
# container:9101 is the LXD proxy to the ils guest exporter
# (70-monitoring.sh); the host exporters come from 72-nodeexporter.sh.
# SELF-REFERENCES USE THE RENDERED TAILNET IP, NOT THE NAME: on desktop
# itself the name "desktop" resolves to 127.0.1.1 (the Ubuntu /etc/hosts
# hostname convention; files-first NSS beats MagicDNS locally), so
# desktop:9090 and desktop:9093 would dial a loopback the tailnet-bound
# listeners never answer (found live Nov 29 2026: self-scrape down with
# "dial tcp 127.0.1.1:9090: connect: connection refused"). desktop:9100
# in node-exporters resolves the same way but WORKS because
# node_exporter binds all interfaces. OTHER nodes resolving "desktop"
# get the MagicDNS tailnet IP and are unaffected.
global:
  scrape_interval: 30s
  evaluation_interval: 30s
alerting:
  alertmanagers:
    - static_configs:
        - targets: ['${TIP}:9093']
rule_files:
  - /etc/prometheus/ils-alerts.yml
scrape_configs:
  - job_name: node-exporters
    static_configs:
      - targets: ['container:9100', 'bouncer:9100', 'storage:9100', 'desktop:9100']
  - job_name: ils-guest-exporter
    static_configs:
      - targets: ['container:9101']
  - job_name: prometheus
    static_configs:
      - targets: ['${TIP}:9090']
EOF
    cat > "$ETC/ils-alerts.yml" << 'EOF'
# ILS Phase 1 alert rules. Series-name discipline (the run_bench.py
# lesson): every rule references a series that EXISTS today or carries
# the honest state of its producer in a comment. NTP rules went live
# with the 73-timed.sh slice (Nov 29 2026): the emitters now produce
# meshgraph_ntp_offset_ms / meshgraph_ntp_synced / meshgraph_ntp_probe_ts
# on every observed host. Perf rules went live with the perf slice
# (Nov 29 2026): run_bench.py (meshgraph-ils ils/perf/) produces
# meshgraph_perf_red / meshgraph_perf_run_success / meshgraph_perf_run_ts
# weekly (Sunday 04:30 UTC via the ils-perf.sh wrapper). Refresh rules
# went live with the item-12 slice (Dec 2 2026): the ils-refresh.sh
# guest wrapper (74-refresh.sh) produces meshgraph_refresh_success and
# meshgraph_refresh_last_success per source (weekly pubmed, monthly
# marc).
groups:
  - name: ils-pipeline
    rules:
      # THE pipeline-death metric: writers append ^zchg records, the
      # ils-sync daemon projects them within its 5s poll, so healthy lag
      # is ALWAYS 0. Climbing lag = dead or wedged daemon. Phase 0.5
      # mandates a "sync queue-depth alarm on change-log global lag"
      # without a number; >10 records is the chosen default: two daemon
      # polls would clear it, 10 tolerates bursts without hiding a
      # real death.
      - alert: MeshSyncLag
        expr: meshgraph_sync_lag > 10
        for: 5m
        labels:
          severity: critical
        annotations:
          summary: "sync pipeline lagging {{ $value }} records (daemon dead or wedged?)"
      # Dead cron / dead wrapper: probe_ts is stamped by the wrapper on
      # every run (the probe ABI has no clock word by design).
      - alert: MeshProbeStale
        expr: time() - meshgraph_sync_probe_ts > 120
        for: 2m
        labels:
          severity: warning
        annotations:
          summary: "watch.4th probe not run for {{ $value }}s (dead cron or wrapper)"
      - alert: MeshProbeFailed
        expr: meshgraph_sync_probe_success == 0
        for: 2m
        labels:
          severity: warning
        annotations:
          summary: "watch.4th probe reports a read failure"
      - alert: LoghostStale
        expr: meshgraph_loghost_stale_hosts > 0
        for: 10m
        labels:
          severity: warning
        annotations:
          summary: "{{ $value }} fleet journals not received in the last hour"
      - alert: NodeDown
        expr: up{job=~"node-exporters|ils-guest-exporter"} == 0
        for: 5m
        labels:
          severity: warning
        annotations:
          summary: "exporter target down: {{ $labels.instance }}"
      # Backup producers exist and the crons are armed, BUT ils-backup.sh
      # still carries TODO-verify placeholders (flagged follow-up), so
      # these two rules are honest-but-noisy until the backup slice
      # lands: BackupMissing fires until the first real successful run
      # (next armed slot: Nov 30 02:30 UTC) writes its timestamp.
      - alert: BackupAge
        expr: time() - meshgraph_mupip_backup_ts > 93600
        for: 15m
        labels:
          severity: warning
        annotations:
          summary: "last successful mupip backup older than 26h"
      - alert: BackupMissing
        expr: absent(meshgraph_mupip_backup_ts)
        for: 15m
        labels:
          severity: critical
        annotations:
          summary: "no successful backup timestamp has ever been recorded"
      - alert: RestoreDrillFailed
        expr: meshgraph_restore_drill_exit != 0
        labels:
          severity: critical
        annotations:
          summary: "restore drill exited nonzero: {{ $value }}"
      # NTP (73-timed.sh producer, thresholds from the Nov 25 draft):
      # 50ms is far tighter than $H's 1s precision - hear about drift
      # long before as-of math misleads. intra-fleet skew is bounded by
      # construction (identical source set on all nodes).
      - alert: MeshNtpOffset
        expr: abs(meshgraph_ntp_offset_ms) > 50
        for: 5m
        labels:
          severity: warning
        annotations:
          summary: "NTP offset {{ $value }}ms on {{ $labels.instance }}"
      - alert: MeshNtpUnsynced
        expr: meshgraph_ntp_synced == 0
        for: 5m
        labels:
          severity: warning
        annotations:
          summary: "NTP not synchronized on {{ $labels.instance }}"
      # Timer-death class (the watch.4th dead-cron lesson): a dead
      # ils-ntp.timer leaves the last .prom file in place forever.
      # 5-min cadence, so 900s means at least 3 missed ticks.
      - alert: MeshNtpStale
        expr: time() - meshgraph_ntp_probe_ts > 900
        for: 5m
        labels:
          severity: warning
        annotations:
          summary: "NTP emitter not run for {{ $value }}s (dead timer?)"
      # Perf (run_bench.py producer, perf slice Nov 29 2026): weekly
      # Sunday 04:30 UTC band comparison vs the HUMAN-revised
      # perf_model.json. "3 consecutive REDs = a human re-baselines"
      # is a human process, NOT an alert - this rule is the visibility.
      - alert: PerfBandRed
        expr: meshgraph_perf_red > 0
        for: 5m
        labels:
          severity: warning
        annotations:
          summary: "{{ $value }} perf band(s) RED on the last weekly bench"
      - alert: PerfRunFailed
        expr: meshgraph_perf_run_success == 0
        for: 5m
        labels:
          severity: warning
        annotations:
          summary: "perf bench failed to complete"
      # Weekly cadence: 8 days = the Sunday slot plus one day of grace
      # for a down node (timer-death class, the watch.4th lesson).
      - alert: PerfStale
        expr: time() - meshgraph_perf_run_ts > 691200
        for: 15m
        labels:
          severity: warning
        annotations:
          summary: "perf bench has not run for {{ $value }}s (dead cron?)"
      # Refresh (74-refresh.sh producers, item 12, Dec 2 2026): the
      # guest wrapper's EXIT trap writes meshgraph_refresh_success and,
      # ONLY on success, meshgraph_refresh_last_success per source, so
      # a dead cron reads STALE via the old timestamp (timer-death
      # class) and a failed run reads FAILED immediately.
      # Thresholds: pubmed weekly Tue 03:10 UTC -> 8 days (691200s, the
      # PerfStale precedent); marc monthly 2nd 03:40 UTC -> 35 days
      # (3024000s) because NLM month-dates the products and a few days
      # of posting jitter must not page.
      - alert: RefreshStalePubmed
        expr: time() - meshgraph_refresh_last_success{source="pubmed"} > 691200
        for: 15m
        labels:
          severity: warning
        annotations:
          summary: "PubMed refresh has not succeeded for {{ $value }}s (dead cron?)"
      - alert: RefreshStaleMarc
        expr: time() - meshgraph_refresh_last_success{source="marc"} > 3024000
        for: 15m
        labels:
          severity: warning
        annotations:
          summary: "MARC monthly refresh has not succeeded for {{ $value }}s (dead cron?)"
      - alert: RefreshFailed
        expr: meshgraph_refresh_success == 0
        for: 5m
        labels:
          severity: warning
        annotations:
          summary: "data refresh failed for source {{ $labels.source }} (see /var/log/ils/refresh.log in the guest)"
EOF
    cat > "$AETC/alertmanager.yml" << 'EOF'
# Phase 1: alert VISIBILITY only. Nobody is paged - real routing
# (email / push) is Phase 4 by design. The empty receiver is a
# deliberate no-op; alerts are visible in the Prometheus (:9090) and
# Alertmanager (:9093) UIs, tailnet-only.
global:
  resolve_timeout: 5m
route:
  group_by: ['alertname']
  group_wait: 30s
  group_interval: 5m
  repeat_interval: 4h
  receiver: phase1-log
receivers:
  - name: phase1-log
inhibit_rules: []
EOF
fi
# --- systemd units (written every apply; restart picks up edits) ---
if [[ "$MODE" == "apply" ]]; then
    cat > /etc/systemd/system/prometheus.service << EOF
[Unit]
Description=Prometheus (ILS, pinned upstream tarball v${PVERSION})
Wants=network-online.target
After=network-online.target tailscaled.service

[Service]
User=prometheus
# Bound to the tailscale address (tailnet-only posture). tailscaled must
# own the IP first, so on-failure restarts retry the bind until it does.
ExecStart=${PDIR}/prometheus --config.file=${ETC}/prometheus.yml --storage.tsdb.path=/var/lib/prometheus --web.listen-address=${TIP}:9090
Restart=on-failure
RestartSec=5s

[Install]
WantedBy=multi-user.target
EOF
    cat > /etc/systemd/system/alertmanager.service << EOF
[Unit]
Description=Alertmanager (ILS, pinned upstream tarball v${AVERSION})
Wants=network-online.target
After=network-online.target tailscaled.service prometheus.service

[Service]
User=alertmanager
ExecStart=${ADIR}/alertmanager --config.file=${AETC}/alertmanager.yml --storage.path=/var/lib/alertmanager --web.listen-address=${TIP}:9093
Restart=on-failure
RestartSec=5s

[Install]
WantedBy=multi-user.target
EOF
    systemctl daemon-reload
    systemctl enable prometheus alertmanager
    systemctl restart prometheus alertmanager
fi
do_ "prometheus active" systemctl is-active prometheus
do_ "prometheus config valid (promtool check config, rules included)" "$PDIR/promtool" check config "$ETC/prometheus.yml"
do_ "alert rules valid (promtool check rules)" "$PDIR/promtool" check rules "$ETC/ils-alerts.yml"
# Retry loop, silent retries (-fs, no -S): systemctl restart returns
# before the listener binds. 15 s covers prometheus/alertmanager; the
# FIRST grafana boot took ~3 MINUTES live (Nov 29 2026: the background
# plugin installer downloads/updates every bundled plugin before the
# HTTP listener comes up), so grafana gets 90 x 2 s. Restarts are fast
# once plugins settle; the long budget only ever waits when something
# is genuinely broken.
do_ "prometheus API answers on tailnet" bash -c 'for i in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15; do curl -fs -o /dev/null "http://$0:9090/api/v1/status/config" && exit 0; sleep 1; done; exit 1' "$TIP"
do_ "alertmanager config valid (amtool check-config)" "$ADIR/amtool" check-config "$AETC/alertmanager.yml"
do_ "alertmanager active" systemctl is-active alertmanager
do_ "alertmanager UI answers on tailnet" bash -c 'for i in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15; do curl -fs -o /dev/null "http://$0:9093/" && exit 0; sleep 1; done; exit 1' "$TIP"
# --- Grafana (official apt repo, OSS package) ---
if [[ "$MODE" == "apply" ]]; then
    if ! file_contains /etc/apt/sources.list.d/grafana.list "apt.grafana.com"; then
        apt-get install -y apt-transport-https wget gnupg
        mkdir -p /etc/apt/keyrings
        # grafana.com docs, verified live Nov 29 2026: gpg-full.key is the
        # current documented key form (the 2023-era gpg.key still resolves
        # but this is the documented one).
        wget -q -O /etc/apt/keyrings/grafana.asc https://apt.grafana.com/gpg-full.key
        chmod 644 /etc/apt/keyrings/grafana.asc
        printf '%s\n' "deb [signed-by=/etc/apt/keyrings/grafana.asc] https://apt.grafana.com stable main" > /etc/apt/sources.list.d/grafana.list
        apt-get update
    fi
    apt-get install -y grafana
fi
do_ "grafana installed" dpkg -s grafana
do_ "grafana apt repo registered" file_contains /etc/apt/sources.list.d/grafana.list "apt.grafana.com"
# --- Grafana tailnet bind (env override, GF_<SECTION>_<KEY>; the loghost
# drop-in pattern: the packaged unit is untouched, one file to delete) ---
S=/etc/systemd/system/grafana-server.service.d
if [[ "$MODE" == "apply" ]] && ! file_contains "$S/ils-tailnet.conf" "GF_SERVER_HTTP_ADDR=${TIP}"; then
    mkdir -p "$S"
    printf '%s\n' '[Service]' "Environment=\"GF_SERVER_HTTP_ADDR=${TIP}\"" > "$S/ils-tailnet.conf"
    systemctl daemon-reload
fi
do_ "grafana bound to tailnet address" file_contains "$S/ils-tailnet.conf" "GF_SERVER_HTTP_ADDR=${TIP}"
# --- Grafana provisioning: datasource + dashboard, NO click-ops ---
# (Phase 0.5 contract: the datasource is http://desktop:9090 via
# provisioning YAML in the infra repo, never a hand-clicked UI setting.)
if [[ "$MODE" == "apply" ]]; then
    mkdir -p "$PROV/datasources" "$PROV/dashboards" /var/lib/grafana/dashboards
    # UNQUOTED heredoc: ${TIP} renders below. The datasource URL cannot
    # use the NAME "desktop": the grafana-server process resolves it via
    # /etc/hosts to 127.0.1.1 (same reason as the prometheus
    # self-scrape); the tailnet IP is the reachable, rendered form.
    cat > "$PROV/datasources/ils.yml" << EOF
apiVersion: 1
datasources:
  - name: Prometheus
    type: prometheus
    uid: ils-prometheus
    access: proxy
    url: http://${TIP}:9090
    isDefault: true
    editable: false
EOF
    cat > "$PROV/dashboards/ils.yml" << 'EOF'
apiVersion: 1
providers:
  - name: ILS
    folder: ILS
    type: file
    updateIntervalSeconds: 30
    options:
      path: /var/lib/grafana/dashboards
EOF
    cat > /var/lib/grafana/dashboards/ils-phase1.json << 'EOF'
{
  "uid": "ils-phase1",
  "title": "ILS Phase 1: sync pipeline",
  "tags": ["ils", "meshgraph"],
  "timezone": "utc",
  "schemaVersion": 39,
  "version": 1,
  "refresh": "30s",
  "panels": [
    {
      "id": 1,
      "type": "timeseries",
      "title": "Sync lag (unprojected ^zchg records)",
      "datasource": {"type": "prometheus", "uid": "ils-prometheus"},
      "gridPos": {"h": 8, "w": 12, "x": 0, "y": 0},
      "fieldConfig": {"defaults": {"custom": {"drawStyle": "line", "fillOpacity": 10, "lineWidth": 1}, "color": {"mode": "palette-classic"}, "thresholds": {"mode": "absolute", "steps": [{"color": "green", "value": null}, {"color": "red", "value": 10}]}}, "overrides": []},
      "options": {"legend": {"displayMode": "list", "placement": "bottom"}, "tooltip": {"mode": "single"}},
      "targets": [{"refId": "A", "expr": "meshgraph_sync_lag", "legendFormat": "lag"}]
    },
    {
      "id": 2,
      "type": "timeseries",
      "title": "Change-log head vs checkpoint",
      "datasource": {"type": "prometheus", "uid": "ils-prometheus"},
      "gridPos": {"h": 8, "w": 12, "x": 12, "y": 0},
      "fieldConfig": {"defaults": {"custom": {"drawStyle": "line", "fillOpacity": 10, "lineWidth": 1}, "color": {"mode": "palette-classic"}}, "overrides": []},
      "options": {"legend": {"displayMode": "list", "placement": "bottom"}, "tooltip": {"mode": "single"}},
      "targets": [
        {"refId": "A", "expr": "meshgraph_sync_head", "legendFormat": "head"},
        {"refId": "B", "expr": "meshgraph_sync_checkpoint", "legendFormat": "checkpoint"}
      ]
    },
    {
      "id": 3,
      "type": "stat",
      "title": "Probe success",
      "datasource": {"type": "prometheus", "uid": "ils-prometheus"},
      "gridPos": {"h": 5, "w": 6, "x": 0, "y": 8},
      "fieldConfig": {"defaults": {"color": {"mode": "thresholds"}, "thresholds": {"mode": "absolute", "steps": [{"color": "red", "value": null}, {"color": "green", "value": 1}]}}, "overrides": []},
      "options": {"colorMode": "background", "reduceOptions": {"calcs": ["lastNotNull"], "fields": "", "values": false}},
      "targets": [{"refId": "A", "expr": "meshgraph_sync_probe_success"}]
    },
    {
      "id": 4,
      "type": "stat",
      "title": "Probe age (s)",
      "datasource": {"type": "prometheus", "uid": "ils-prometheus"},
      "gridPos": {"h": 5, "w": 6, "x": 6, "y": 8},
      "fieldConfig": {"defaults": {"color": {"mode": "thresholds"}, "thresholds": {"mode": "absolute", "steps": [{"color": "green", "value": null}, {"color": "red", "value": 120}]}}, "overrides": []},
      "options": {"colorMode": "background", "reduceOptions": {"calcs": ["lastNotNull"], "fields": "", "values": false}},
      "targets": [{"refId": "A", "expr": "time() - meshgraph_sync_probe_ts"}]
    },
    {
      "id": 5,
      "type": "timeseries",
      "title": "Targets up (node exporters)",
      "datasource": {"type": "prometheus", "uid": "ils-prometheus"},
      "gridPos": {"h": 5, "w": 12, "x": 12, "y": 8},
      "fieldConfig": {"defaults": {"custom": {"drawStyle": "line", "fillOpacity": 10, "lineWidth": 1}, "color": {"mode": "palette-classic"}}, "overrides": []},
      "options": {"legend": {"displayMode": "list", "placement": "bottom"}, "tooltip": {"mode": "single"}},
      "targets": [{"refId": "A", "expr": "up{job=~\"node-exporters|ils-guest-exporter\"}", "legendFormat": "{{instance}}"}]
    },
    {
      "id": 6,
      "type": "timeseries",
      "title": "NTP offset (ms)",
      "datasource": {"type": "prometheus", "uid": "ils-prometheus"},
      "gridPos": {"h": 5, "w": 24, "x": 0, "y": 13},
      "fieldConfig": {"defaults": {"custom": {"drawStyle": "line", "fillOpacity": 10, "lineWidth": 1}, "color": {"mode": "palette-classic"}, "thresholds": {"mode": "absolute", "steps": [{"color": "green", "value": null}, {"color": "red", "value": 50}]}}, "overrides": []},
      "options": {"legend": {"displayMode": "list", "placement": "bottom"}, "tooltip": {"mode": "single"}},
      "targets": [{"refId": "A", "expr": "meshgraph_ntp_offset_ms", "legendFormat": "{{instance}}"}]
    },
    {
      "id": 7,
      "type": "timeseries",
      "title": "Perf band p95 (us)",
      "datasource": {"type": "prometheus", "uid": "ils-prometheus"},
      "gridPos": {"h": 5, "w": 24, "x": 0, "y": 18},
      "fieldConfig": {"defaults": {"custom": {"drawStyle": "line", "fillOpacity": 10, "lineWidth": 1}, "color": {"mode": "palette-classic"}}, "overrides": []},
      "options": {"legend": {"displayMode": "list", "placement": "bottom"}, "tooltip": {"mode": "single"}},
      "targets": [{"refId": "A", "expr": "meshgraph_perf_p95_us", "legendFormat": "{{band}}"}]
    },
    {
      "id": 8,
      "type": "timeseries",
      "title": "Refresh freshness (age of last successful refresh, s)",
      "datasource": {"type": "prometheus", "uid": "ils-prometheus"},
      "gridPos": {"h": 5, "w": 24, "x": 0, "y": 23},
      "fieldConfig": {"defaults": {"custom": {"drawStyle": "line", "fillOpacity": 10, "lineWidth": 1}, "color": {"mode": "palette-classic"}, "thresholds": {"mode": "absolute", "steps": [{"color": "green", "value": null}, {"color": "red", "value": 691200}]}}, "overrides": []},
      "options": {"legend": {"displayMode": "list", "placement": "bottom"}, "tooltip": {"mode": "single"}},
      "targets": [{"refId": "A", "expr": "time() - meshgraph_refresh_last_success", "legendFormat": "{{source}}"}]
    }
  ]
}
EOF
    # Landing dashboard (queued item, Dec 2 2026: "one landing dashboard,
    # fleet health row + ILS pipeline stat row"): the at-a-glance front
    # page, complementing the pipeline-only phase-1 dashboard. Series
    # discipline: every expr uses series that exist live (node_* from
    # the four host exporters plus the guest proxy target; the
    # meshgraph_* textfile gauges, all with live emitters as of the
    # item-12 close). The provider scans the whole dashboards
    # directory, so a second JSON in the same dir is the whole change.
    cat > /var/lib/grafana/dashboards/ils-landing.json << 'EOF'
{
  "uid": "ils-landing",
  "title": "ILS landing: fleet + pipeline",
  "tags": ["ils", "meshgraph", "landing"],
  "timezone": "utc",
  "schemaVersion": 39,
  "version": 1,
  "refresh": "30s",
  "panels": [
    {
      "id": 1,
      "type": "stat",
      "title": "Exporters up (of 5)",
      "datasource": {"type": "prometheus", "uid": "ils-prometheus"},
      "gridPos": {"h": 8, "w": 4, "x": 0, "y": 0},
      "fieldConfig": {"defaults": {"color": {"mode": "thresholds"}, "thresholds": {"mode": "absolute", "steps": [{"color": "red", "value": null}, {"color": "yellow", "value": 4}, {"color": "green", "value": 5}]}}, "overrides": []},
      "options": {"colorMode": "background", "graphMode": "none", "reduceOptions": {"calcs": ["lastNotNull"], "fields": "", "values": false}},
      "targets": [{"refId": "A", "expr": "sum(up{job=~\"node-exporters|ils-guest-exporter\"})"}]
    },
    {
      "id": 2,
      "type": "timeseries",
      "title": "CPU (cores used)",
      "datasource": {"type": "prometheus", "uid": "ils-prometheus"},
      "gridPos": {"h": 8, "w": 7, "x": 4, "y": 0},
      "fieldConfig": {"defaults": {"unit": "none", "custom": {"drawStyle": "line", "fillOpacity": 10, "lineWidth": 1}, "color": {"mode": "palette-classic"}}, "overrides": []},
      "options": {"legend": {"displayMode": "list", "placement": "bottom"}, "tooltip": {"mode": "single"}},
      "targets": [{"refId": "A", "expr": "sum by (instance) (rate(node_cpu_seconds_total{mode!=\"idle\"}[5m]))", "legendFormat": "{{instance}}"}]
    },
    {
      "id": 3,
      "type": "timeseries",
      "title": "Memory used (%)",
      "datasource": {"type": "prometheus", "uid": "ils-prometheus"},
      "gridPos": {"h": 8, "w": 6, "x": 11, "y": 0},
      "fieldConfig": {"defaults": {"unit": "percent", "min": 0, "max": 100, "custom": {"drawStyle": "line", "fillOpacity": 10, "lineWidth": 1}, "color": {"mode": "palette-classic"}}, "overrides": []},
      "options": {"legend": {"displayMode": "list", "placement": "bottom"}, "tooltip": {"mode": "single"}},
      "targets": [{"refId": "A", "expr": "100 * (1 - node_memory_MemAvailable_bytes / node_memory_MemTotal_bytes)", "legendFormat": "{{instance}}"}]
    },
    {
      "id": 4,
      "type": "timeseries",
      "title": "Disk used (max per instance, %)",
      "datasource": {"type": "prometheus", "uid": "ils-prometheus"},
      "gridPos": {"h": 8, "w": 7, "x": 17, "y": 0},
      "fieldConfig": {"defaults": {"unit": "percent", "min": 0, "max": 100, "custom": {"drawStyle": "line", "fillOpacity": 10, "lineWidth": 1}, "color": {"mode": "palette-classic"}, "thresholds": {"mode": "absolute", "steps": [{"color": "green", "value": null}, {"color": "red", "value": 85}]}}, "overrides": []},
      "options": {"legend": {"displayMode": "list", "placement": "bottom"}, "tooltip": {"mode": "single"}},
      "targets": [{"refId": "A", "expr": "max by (instance) (100 * (1 - node_filesystem_avail_bytes{fstype!~\"tmpfs.*|overlay|squashfs\"} / node_filesystem_size_bytes{fstype!~\"tmpfs.*|overlay|squashfs\"}))", "legendFormat": "{{instance}}"}]
    },
    {
      "id": 5,
      "type": "stat",
      "title": "Sync lag (records)",
      "datasource": {"type": "prometheus", "uid": "ils-prometheus"},
      "gridPos": {"h": 6, "w": 3, "x": 0, "y": 8},
      "fieldConfig": {"defaults": {"color": {"mode": "thresholds"}, "thresholds": {"mode": "absolute", "steps": [{"color": "green", "value": null}, {"color": "red", "value": 10}]}}, "overrides": []},
      "options": {"colorMode": "background", "graphMode": "none", "reduceOptions": {"calcs": ["lastNotNull"], "fields": "", "values": false}},
      "targets": [{"refId": "A", "expr": "meshgraph_sync_lag"}]
    },
    {
      "id": 6,
      "type": "stat",
      "title": "Probe success",
      "datasource": {"type": "prometheus", "uid": "ils-prometheus"},
      "gridPos": {"h": 6, "w": 3, "x": 3, "y": 8},
      "fieldConfig": {"defaults": {"color": {"mode": "thresholds"}, "thresholds": {"mode": "absolute", "steps": [{"color": "red", "value": null}, {"color": "green", "value": 1}]}}, "overrides": []},
      "options": {"colorMode": "background", "graphMode": "none", "reduceOptions": {"calcs": ["lastNotNull"], "fields": "", "values": false}},
      "targets": [{"refId": "A", "expr": "meshgraph_sync_probe_success"}]
    },
    {
      "id": 7,
      "type": "stat",
      "title": "Probe age (s)",
      "datasource": {"type": "prometheus", "uid": "ils-prometheus"},
      "gridPos": {"h": 6, "w": 3, "x": 6, "y": 8},
      "fieldConfig": {"defaults": {"unit": "s", "color": {"mode": "thresholds"}, "thresholds": {"mode": "absolute", "steps": [{"color": "green", "value": null}, {"color": "red", "value": 120}]}}, "overrides": []},
      "options": {"colorMode": "background", "graphMode": "none", "reduceOptions": {"calcs": ["lastNotNull"], "fields": "", "values": false}},
      "targets": [{"refId": "A", "expr": "time() - meshgraph_sync_probe_ts"}]
    },
    {
      "id": 8,
      "type": "stat",
      "title": "Backup age (26h budget)",
      "datasource": {"type": "prometheus", "uid": "ils-prometheus"},
      "gridPos": {"h": 6, "w": 3, "x": 9, "y": 8},
      "fieldConfig": {"defaults": {"unit": "s", "color": {"mode": "thresholds"}, "thresholds": {"mode": "absolute", "steps": [{"color": "green", "value": null}, {"color": "red", "value": 93600}]}}, "overrides": []},
      "options": {"colorMode": "background", "graphMode": "none", "reduceOptions": {"calcs": ["lastNotNull"], "fields": "", "values": false}},
      "targets": [{"refId": "A", "expr": "time() - meshgraph_mupip_backup_ts"}]
    },
    {
      "id": 9,
      "type": "stat",
      "title": "Refresh OK (worst source)",
      "datasource": {"type": "prometheus", "uid": "ils-prometheus"},
      "gridPos": {"h": 6, "w": 3, "x": 12, "y": 8},
      "fieldConfig": {"defaults": {"color": {"mode": "thresholds"}, "thresholds": {"mode": "absolute", "steps": [{"color": "red", "value": null}, {"color": "green", "value": 1}]}}, "overrides": []},
      "options": {"colorMode": "background", "graphMode": "none", "reduceOptions": {"calcs": ["lastNotNull"], "fields": "", "values": false}},
      "targets": [{"refId": "A", "expr": "min(meshgraph_refresh_success)"}]
    },
    {
      "id": 10,
      "type": "stat",
      "title": "Refresh age (oldest, 8d budget)",
      "datasource": {"type": "prometheus", "uid": "ils-prometheus"},
      "gridPos": {"h": 6, "w": 3, "x": 15, "y": 8},
      "fieldConfig": {"defaults": {"unit": "s", "color": {"mode": "thresholds"}, "thresholds": {"mode": "absolute", "steps": [{"color": "green", "value": null}, {"color": "red", "value": 691200}]}}, "overrides": []},
      "options": {"colorMode": "background", "graphMode": "none", "reduceOptions": {"calcs": ["lastNotNull"], "fields": "", "values": false}},
      "targets": [{"refId": "A", "expr": "max(time() - meshgraph_refresh_last_success)"}]
    },
    {
      "id": 11,
      "type": "stat",
      "title": "Perf bands RED",
      "datasource": {"type": "prometheus", "uid": "ils-prometheus"},
      "gridPos": {"h": 6, "w": 3, "x": 18, "y": 8},
      "fieldConfig": {"defaults": {"color": {"mode": "thresholds"}, "thresholds": {"mode": "absolute", "steps": [{"color": "green", "value": null}, {"color": "red", "value": 1}]}}, "overrides": []},
      "options": {"colorMode": "background", "graphMode": "none", "reduceOptions": {"calcs": ["lastNotNull"], "fields": "", "values": false}},
      "targets": [{"refId": "A", "expr": "meshgraph_perf_red"}]
    },
    {
      "id": 12,
      "type": "stat",
      "title": "Restore drill exit",
      "datasource": {"type": "prometheus", "uid": "ils-prometheus"},
      "gridPos": {"h": 6, "w": 3, "x": 21, "y": 8},
      "fieldConfig": {"defaults": {"color": {"mode": "thresholds"}, "thresholds": {"mode": "absolute", "steps": [{"color": "green", "value": null}, {"color": "red", "value": 1}]}}, "overrides": []},
      "options": {"colorMode": "background", "graphMode": "none", "reduceOptions": {"calcs": ["lastNotNull"], "fields": "", "values": false}},
      "targets": [{"refId": "A", "expr": "meshgraph_restore_drill_exit"}]
    }
  ]
}
EOF
    chown -R grafana:grafana /var/lib/grafana/dashboards
    # The grafana deb leaves the unit DISABLED ("NOT starting on
    # installation"; found live Nov 29 2026 via systemctl status) - a
    # restart alone would not survive a reboot.
    systemctl enable grafana-server
    systemctl restart grafana-server
    # Firewall rules are CONFIG, not health: they land HERE, ahead of
    # every health check, so a slow or broken service can never keep
    # them from being added (found live: the grafana slow-boot FAIL
    # aborted the apply before these lines ran, twice).
    ufw allow in on tailscale0 to any port 9090 proto tcp comment 'ILS prometheus, tailnet only'
    ufw allow in on tailscale0 to any port 9093 proto tcp comment 'ILS alertmanager, tailnet only'
    ufw allow in on tailscale0 to any port 3000 proto tcp comment 'ILS grafana, tailnet only'
fi
do_ "grafana datasource provisioned (http://${TIP}:9090, default)" file_contains "$PROV/datasources/ils.yml" "http://${TIP}:9090"
do_ "grafana dashboard provisioned" bash -c 'test -s "$0" && grep -q "ils-phase1" "$0"' /var/lib/grafana/dashboards/ils-phase1.json
do_ "landing dashboard provisioned (fleet + pipeline)" bash -c 'test -s "$0" && grep -q "ils-landing" "$0"' /var/lib/grafana/dashboards/ils-landing.json
do_ "grafana enabled at boot" systemctl is-enabled grafana-server
do_ "grafana active" systemctl is-active grafana-server
# First grafana boot is minutes, not seconds (the background plugin
# installer downloads/updates every bundled plugin before the HTTP
# listener binds; found live Nov 29 2026, ~3 min); 90 x 2 s budget.
do_ "grafana answers on tailnet" bash -c 'for i in $(seq 1 90); do curl -fs -o /dev/null "http://$0:3000/api/health" && exit 0; sleep 2; done; exit 1' "$TIP"
# --- firewall rules (belt-and-suspenders; the ALLOW lines live in the
# last apply block, ahead of every health check, so a slow or broken
# service can never block them) ---
do_ "ufw allows prometheus 9090 on tailnet" bash -c 'ufw show added | grep -q "tailscale0.*9090"'
do_ "ufw allows alertmanager 9093 on tailnet" bash -c 'ufw show added | grep -q "tailscale0.*9093"'
do_ "ufw allows grafana 3000 on tailnet" bash -c 'ufw show added | grep -q "tailscale0.*3000"'
# --- MagicDNS: the scrape config and the AM target are all names ---
do_ "MagicDNS resolves scrape targets (container/bouncer/storage/desktop)" bash -c 'for h in container bouncer storage desktop; do getent hosts "$h" >/dev/null || exit 1; done'
log "no outstanding manual follow-ups (grafana admin password, target-health evidence, desktop ufw all closed Nov 30 2026; the former MANUAL follow-ups banner is retired by this commit)"
finish
