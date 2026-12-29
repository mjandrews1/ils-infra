#!/usr/bin/env bash
# 70-monitoring.sh - node_exporter + textfile dir + probe crons on the
# ils guest. Prometheus/Grafana live on desktop (the fleet observability
# node, Phase 0.5 decision: observer must not live on the observed);
# this script only wires node_exporter and the textfile directory the
# probes write into.
source "$(dirname "$0")/common.sh"; require_root
ILS_CT="ils"
TEXTFILE_DIR="/var/lib/prometheus-node-exporter/textfile"
if [[ "$MODE" == "apply" ]]; then
    lxc exec "$ILS_CT" -- apt-get install -y prometheus-node-exporter
    # curl on the HOST itself (the exposure checks below scrape the
    # proxy from here; the desktop script's "download and evidence
    # tooling" pattern - curl is not guaranteed on a minimal host).
    apt-get install -y curl
    lxc exec "$ILS_CT" -- mkdir -p "$TEXTFILE_DIR"
    # The drop-in directory does not exist until created (found live Nov 29
    # 2026: the bare redirect failed with "textfile.conf: No such file or
    # directory" and node_exporter kept its default textfile directory).
    lxc exec "$ILS_CT" -- bash -c "mkdir -p /etc/systemd/system/prometheus-node-exporter.service.d && printf '%s\n' '[Service]' 'ExecStart=' 'ExecStart=/usr/bin/prometheus-node-exporter --collector.textfile.directory=$TEXTFILE_DIR' > /etc/systemd/system/prometheus-node-exporter.service.d/textfile.conf" || true
    lxc exec "$ILS_CT" -- systemctl daemon-reload
    lxc exec "$ILS_CT" -- systemctl restart prometheus-node-exporter
fi
do_ "node_exporter installed" lxc exec "$ILS_CT" -- systemctl is-active prometheus-node-exporter
do_ "textfile dir present" lxc exec "$ILS_CT" -- test -d "$TEXTFILE_DIR"
# --- tailnet exposure of the GUEST exporter (Phase 0.5 observability
# arm, Nov 29 2026): Prometheus lives on desktop (observer must not live
# on the observed) and scrapes the guest exporter through an LXD proxy
# device: desktop -> container:9101 (the container host's TAILNET
# address) -> guest:9100. The guest ufw is default-deny incoming
# (40-security), so the guest side needs explicit allows: the lxdbr0
# subnet (classic forkproxy: the connection originates at the bridge
# gateway) AND 100.64.0.0/10 (NAT-mode proxies preserve the tailnet
# client source; the CGNAT range covers all tailnet IPs). Nothing here
# opens the exporter to the LAN.
TIP="$(tailscale ip -4)"
GUEST_IP="$(lxc list "$ILS_CT" --format csv -c 4 | cut -d' ' -f1)"
BRIDGE_NET="$(lxc network get lxdbr0 ipv4.address)"
[[ -n "$TIP" && -n "$GUEST_IP" && -n "$BRIDGE_NET" ]] || { log "cannot resolve tailscale IP / guest IP / bridge subnet"; exit 2; }
if [[ "$MODE" == "apply" ]]; then
    # Refresh, not blind add: a guest DHCP address change would otherwise
    # leave a stale connect= IP and a silently dead scrape; the --check
    # probe below turns that into drift.
    if [[ "$(lxc config device get "$ILS_CT" nodeexporter connect 2>/dev/null || true)" != "tcp:${GUEST_IP}:9100" ]]; then
        lxc config device remove "$ILS_CT" nodeexporter 2>/dev/null || true
        lxc config device add "$ILS_CT" nodeexporter proxy listen=tcp:"${TIP}":9101 connect=tcp:"${GUEST_IP}":9100
    fi
    lxc exec "$ILS_CT" -- ufw allow from "$BRIDGE_NET" to any port 9100 proto tcp comment 'ILS exporter, LXD proxy' || true
    lxc exec "$ILS_CT" -- ufw allow from 100.64.0.0/10 to any port 9100 proto tcp comment 'ILS exporter, tailnet only' || true
    # Host side: the proxy listens on the container host's tailscale
    # address; allow the tailnet where a host firewall exists.
    command -v ufw >/dev/null 2>&1 && ufw allow in on tailscale0 to any port 9101 proto tcp comment 'ILS guest exporter proxy, tailnet only' || true
fi
do_ "guest exporter proxy device present" bash -c '[[ "$(lxc config device get "$0" nodeexporter listen 2>/dev/null || true)" == "tcp:$1:9101" ]]' "$ILS_CT" "$TIP"
do_ "proxy connect matches current guest IP" bash -c '[[ "$(lxc config device get "$0" nodeexporter connect 2>/dev/null || true)" == "tcp:$1:9100" ]]' "$ILS_CT" "$GUEST_IP"
# ufw show added prints rule COMMAND SYNTAX ("ufw allow from ... to any
# port 9100 proto tcp"), not iptables-style "9100/tcp" - the first live
# run failed on exactly that (found Nov 29 2026; the loghost "port $N"
# grep pattern was the proven one all along).
do_ "guest ufw allows exporter scrapes (bridge + tailnet)" bash -c '[[ $(lxc exec "$0" -- ufw show added 2>/dev/null | grep -c "to any port 9100 proto tcp") -ge 2 ]]' "$ILS_CT"
if command -v ufw >/dev/null 2>&1; then
    do_ "host firewall allows proxy port on tailnet" bash -c 'ufw show added | grep -q "tailscale0.*9101"'
else
    ok "no host firewall (proxy port open by default)"
fi
# --- watch.4th lag probe (sync-lag, THE pipeline-death metric) ---
# The minute cron runs the wrapper, and the wrapper runs the pForth
# binary AS THE INTERPRETER for the app repo's watch.4th (the .4th file
# is source, never executable - cross-layer contract, Nov 27 2026).
#
# The Nov 27 cron line is replaced wholesale (found live Nov 29 2026,
# watch.4th slice: the line could never have produced a scrapeable
# metric): it named user "ils", which no infra script creates (cron
# skips jobs for unknown users); it redirected to ils.probes, and the
# textfile collector only reads *.prom files (the repo's own emitters
# write ils_backup.prom / ils_drill.prom); it carried no ydb_dist /
# ydb_gbldir, which the read-only probe words require (they never set
# their own env); no -q (the pForth banner would pollute the file); no
# stdin redirect (the EOF exit is what returns BYE-CODE). A fat cron
# line cannot fix all five cleanly, so the logic lives in the wrapper
# below, same pattern as 60-backup.sh's ils-backup.sh.
# Failure contract: a probe read error prints meshgraph_sync_probe_success
# 0 (visible series); a probe that cannot run leaves the same fallback
# line or an absent file; a dead cron stops advancing probe_ts
# (ProbeStale alert: time() - meshgraph_sync_probe_ts).
if [[ "$MODE" == "apply" ]]; then
    cat > /tmp/ils-watch.sh << 'EOF'
#!/usr/bin/env bash
# ils-watch.sh - minute watch.4th probe wrapper (/etc/cron.d/ils-probes).
# Staged by 70-monitoring.sh apply. The probe is read-only by
# construction (no ydb_set binding exists in the pForth extension);
# this wrapper provides the env the probe words never set themselves
# and lands the output atomically (write .tmp, rename: the textfile
# collector must never read a half-written .prom).
set -u
TEXTFILE=/var/lib/prometheus-node-exporter/textfile
OUT="$TEXTFILE/ils_watch.prom"
PFORTH=/opt/pforth/build/pforth_standalone
PROBE=/opt/meshgraph-ils/ils/probes/watch.4th
mkdir -p "$TEXTFILE"
# Installdir by known-paths probe (NOT command -v/readlink chains,
# unreliable under lxc exec - found live Nov 29 2026).
d=""
for x in /usr/local/lib/yottadb/* /opt/yottadb /opt/yottadb/*; do
    test -x "$x/ydb" && d="$x" && break
done
if [ -z "$d" ]; then
    printf 'meshgraph_sync_probe_success 0\n' > "$OUT.tmp"
else
    if ! ydb_dist="$d" ydb_gbldir=/var/lib/yottadb/ols/ils.gld \
        "$PFORTH" -q "$PROBE" < /dev/null > "$OUT.tmp" 2>/dev/null; then
        # Probe verdict (exit 255) or a probe that cannot run at all:
        # one honest fallback line, never a partial metric block.
        printf 'meshgraph_sync_probe_success 0\n' > "$OUT.tmp"
    fi
fi
# Freshness stamp: the read-only probe ABI has no clock word by design,
# so the wrapper owns ProbeStale evidence.
printf '# HELP meshgraph_sync_probe_ts Unix seconds of the last probe wrapper run.\n' >> "$OUT.tmp"
printf '# TYPE meshgraph_sync_probe_ts gauge\n' >> "$OUT.tmp"
printf 'meshgraph_sync_probe_ts %s\n' "$(date +%s)" >> "$OUT.tmp"
mv "$OUT.tmp" "$OUT"
# --- the needles (item 24, Dec 29 2026): N1 crash-flag sweep + N2
# canary write, the Python side-payload riding the SAME minute cycle
# (census R5: the needles ride the probe path, no new schedulers;
# the pForth ABI untouched - this is the census's "Python side-
# payload" placement). The payload owns ils_needles.prom atomically
# and leaves its own honest fallback block on any failure - never
# partial, never silent. PRE-ARM GATE: the N2 canary (^erm) must be
# verified against the sync daemon's projection family list before
# the first armed run (census constraint); N1 is read-only and safe
# to arm immediately.
NEEDLES_PY=/opt/meshgraph-ils/.venv/bin/python
NEEDLES=/opt/meshgraph-ils/ils/tools/needles.py
if [ -x "$NEEDLES_PY" ] && [ -f "$NEEDLES" ]; then
    ydb_dist="$d" ydb_gbldir=/var/lib/yottadb/ols/ils.gld \
        "$NEEDLES_PY" "$NEEDLES" || true
fi
EOF
    lxc file push /tmp/ils-watch.sh "$ILS_CT/usr/local/sbin/ils-watch.sh"
    lxc exec "$ILS_CT" -- chmod +x /usr/local/sbin/ils-watch.sh
    # --- PHASE C CONVERSION (Dec 30 2026, the 97 precedent): the
    # minute probe wrapper moves OFF cron onto the supervised timer
    # class. OnCalendar=minutely fires at second 0 of every minute
    # (the cron */1 shape); Persistent=true; the needles payload and
    # the watch.4th probes ride along unchanged - only the scheduler
    # class changed. Probe evidence is the prom file's ts, as ever. ---
    printf '%s\n' '[Unit]' \
'Description=ILS minute watch.4th probe wrapper (one-shot, started by ils-watch.timer)' \
'' '[Service]' 'Type=oneshot' \
'ExecStart=/usr/local/sbin/ils-watch.sh' \
'Restart=on-failure' 'RestartSec=10' \
        | lxc exec "$ILS_CT" -- tee /etc/systemd/system/ils-watch.service >/dev/null
    printf '%s\n' '[Unit]' \
'Description=ILS minute probe timer (OnCalendar=minutely; Persistent)' \
'' '[Timer]' 'OnCalendar=minutely' 'Persistent=true' \
'' '[Install]' 'WantedBy=timers.target' \
        | lxc exec "$ILS_CT" -- tee /etc/systemd/system/ils-watch.timer >/dev/null
    lxc exec "$ILS_CT" -- systemctl daemon-reload
    lxc exec "$ILS_CT" -- systemctl enable --now ils-watch.timer
    lxc exec "$ILS_CT" -- systemctl restart ils-watch.timer
    # THE CONVERSION'S R1 LINE: the probe cron dies here.
    lxc exec "$ILS_CT" -- rm -f /etc/cron.d/ils-probes
    # Immediate evidence: run the wrapper now instead of waiting for the
    # first cron tick, so every apply also validates watch.4th live.
    lxc exec "$ILS_CT" -- /usr/local/sbin/ils-watch.sh
fi
do_ "probe timer enabled (minutely, Persistent)" lxc exec "$ILS_CT" -- systemctl is-enabled ils-watch.timer
do_ "probe timer active" lxc exec "$ILS_CT" -- systemctl is-active ils-watch.timer
do_ "probe service carries crash supervision" lxc exec "$ILS_CT" -- grep -q "Restart=on-failure" /etc/systemd/system/ils-watch.service
do_ "THE CONVERSION: the probe cron.d is GONE (Phase C R1)" lxc exec "$ILS_CT" -- test ! -e /etc/cron.d/ils-probes
do_ "probe wrapper present" lxc exec "$ILS_CT" -- test -x /usr/local/sbin/ils-watch.sh
do_ "watch.4th probe file present" lxc exec "$ILS_CT" -- test -f /opt/meshgraph-ils/ils/probes/watch.4th
do_ "probe metrics file present" lxc exec "$ILS_CT" -- test -s "$TEXTFILE_DIR/ils_watch.prom"
do_ "needles payload present (app repo, item 24)" lxc exec "$ILS_CT" -- test -f /opt/meshgraph-ils/ils/tools/needles.py
do_ "needles metrics file present" lxc exec "$ILS_CT" -- test -s "$TEXTFILE_DIR/ils_needles.prom"
# --- perf bench (weekly band comparison; run_bench.py lives in the app
# repo at ils/perf/, meshgraph-ils) ---
# The Nov 27 cron line invoked the repo script DIRECTLY - two
# known-defect classes at once (perf slice, Nov 29 2026): fresh guest
# clones carry no exec bit on run_bench.py (connector/git land 100644;
# the build_pforth lesson), and the line set no ydb_dist/ydb_gbldir
# (the watch.4th lesson: probes never set their own env). The logic
# therefore lives in the wrapper below (the established ils-watch.sh /
# ils-backup.sh pattern). run_bench.py owns ils_perf.prom including
# its freshness stamp on BOTH its success and handled-failure paths;
# the wrapper only writes a fallback block when python cannot run at
# all, so a broken venv is PerfRunFailed, not PerfStale.
if [[ "$MODE" == "apply" ]]; then
    cat > /tmp/ils-perf.sh << 'EOF'
#!/usr/bin/env bash
# ils-perf.sh - weekly perf-bench wrapper (/etc/cron.d/ils-perf, Sun
# 04:30 UTC). Staged by 70-monitoring.sh apply. The cron line invokes
# THIS wrapper, never the repo script directly.
set -u
TEXTFILE=/var/lib/prometheus-node-exporter/textfile
OUT="$TEXTFILE/ils_perf.prom"
VENV_PY=/opt/meshgraph-ils/.venv/bin/python
BENCH=/opt/meshgraph-ils/ils/perf/run_bench.py
mkdir -p "$TEXTFILE"
# Installdir by known-paths probe (NOT command -v/readlink chains,
# unreliable under lxc exec - found live Nov 29 2026).
d=""
for x in /usr/local/lib/yottadb/* /opt/yottadb /opt/yottadb/*; do
    test -x "$x/ydb" && d="$x" && break
done
fallback() {
    printf '# HELP meshgraph_perf_run_success 1 when the weekly perf bench ran to completion.\n# TYPE meshgraph_perf_run_success gauge\nmeshgraph_perf_run_success 0\n' > "$OUT.tmp"
    printf '# HELP meshgraph_perf_run_ts Unix seconds of the last perf bench run.\n# TYPE meshgraph_perf_run_ts gauge\nmeshgraph_perf_run_ts %s\n' "$(date +%s)" >> "$OUT.tmp"
    mv "$OUT.tmp" "$OUT"
}
if [ -z "$d" ] || [ ! -x "$VENV_PY" ] || [ ! -f "$BENCH" ]; then
    fallback
    exit 0
fi
# run_bench.py handles its own expected failures and exits 0 with
# run_success 0 in the file; a NONZERO exit means the process itself
# died - the fallback block replaces whatever partial state exists.
if ! ydb_dist="$d" ydb_gbldir=/var/lib/yottadb/ols/ils.gld "$VENV_PY" "$BENCH"; then
    fallback
fi
exit 0
EOF
    lxc file push /tmp/ils-perf.sh "$ILS_CT/usr/local/sbin/ils-perf.sh"
    lxc exec "$ILS_CT" -- chmod +x /usr/local/sbin/ils-perf.sh
    # --- PHASE C CONVERSION (the 97 precedent): the weekly bench moves
    # off cron onto the timer class. Bench results now ride the JOURNAL
    # (journalctl -u ils-perf), not perf.log redirects - the census
    # habit follows the journal. ---
    printf '%s\n' '[Unit]' \
'Description=ILS weekly perf bench (one-shot, started by ils-perf.timer)' \
'' '[Service]' 'Type=oneshot' \
'ExecStart=/usr/local/sbin/ils-perf.sh' \
'Restart=on-failure' 'RestartSec=10' \
        | lxc exec "$ILS_CT" -- tee /etc/systemd/system/ils-perf.service >/dev/null
    printf '%s\n' '[Unit]' \
'Description=ILS weekly perf bench timer (Sun 04:30 UTC; Persistent)' \
'' '[Timer]' 'OnCalendar=Sun *-*-* 04:30:00 UTC' 'Persistent=true' \
'' '[Install]' 'WantedBy=timers.target' \
        | lxc exec "$ILS_CT" -- tee /etc/systemd/system/ils-perf.timer >/dev/null
    lxc exec "$ILS_CT" -- systemctl daemon-reload
    lxc exec "$ILS_CT" -- systemctl enable --now ils-perf.timer
    lxc exec "$ILS_CT" -- rm -f /etc/cron.d/ils-perf
    # Immediate evidence: run the wrapper now instead of waiting for
    # next Sunday 04:30 UTC (stdout = the human band table).
    lxc exec "$ILS_CT" -- /usr/local/sbin/ils-perf.sh
fi
do_ "perf timer enabled (Sun 04:30 UTC, Persistent)" lxc exec "$ILS_CT" -- systemctl is-enabled ils-perf.timer
do_ "perf timer active" lxc exec "$ILS_CT" -- systemctl is-active ils-perf.timer
do_ "perf service carries crash supervision" lxc exec "$ILS_CT" -- grep -q "Restart=on-failure" /etc/systemd/system/ils-perf.service
do_ "THE CONVERSION: the perf cron.d is GONE (Phase C R1)" lxc exec "$ILS_CT" -- test ! -e /etc/cron.d/ils-perf
do_ "perf wrapper present" lxc exec "$ILS_CT" -- test -x /usr/local/sbin/ils-perf.sh
do_ "perf bench script present (app repo)" lxc exec "$ILS_CT" -- test -f /opt/meshgraph-ils/ils/perf/run_bench.py
do_ "perf model file present (app repo)" lxc exec "$ILS_CT" -- test -f /opt/meshgraph-ils/ils/perf/perf_model.json
do_ "perf metrics file present" lxc exec "$ILS_CT" -- test -s "$TEXTFILE_DIR/ils_perf.prom"
# --- exporter exposure through the proxy (the trailing-space lesson,
# Dec 2 2026: node_exporter's textfile collector DROPS THE WHOLE FILE
# on one malformed line, and every presence check above stayed green
# for three days while the sync panels were blind - file present is
# not series exposed). Scrape through the SAME path Prometheus uses
# (host tailnet address -> proxy 9101 -> guest 9100) and require one
# series per emitted family; a poisoned file, a dead emitter or a
# broken proxy drops the family out of the merged output and turns
# the silent-blind class into sweep drift.
do_ "curl present (exposure evidence tooling)" command -v curl
do_ "watch family exposed through the proxy" bash -c 'curl -fs --max-time 10 "http://$0:9101/metrics" | grep -q "^meshgraph_sync_lag "' "$TIP"
do_ "backup family exposed through the proxy" bash -c 'curl -fs --max-time 10 "http://$0:9101/metrics" | grep -q "^meshgraph_mupip_backup_ts "' "$TIP"
do_ "drill family exposed through the proxy" bash -c 'curl -fs --max-time 10 "http://$0:9101/metrics" | grep -q "^meshgraph_restore_drill_exit "' "$TIP"
do_ "perf family exposed through the proxy" bash -c 'curl -fs --max-time 10 "http://$0:9101/metrics" | grep -q "^meshgraph_perf_run_success "' "$TIP"
do_ "needles family exposed through the proxy" bash -c 'curl -fs --max-time 10 "http://$0:9101/metrics" | grep -q "^meshgraph_needles_success "' "$TIP"
# Sync daemon unit is an APP-layer artifact (meshgraph-ils repo, Phase 1);
# deployed and active since the sync-daemon slice. Kept as a sweep check
# so the fleet sweep still SAYS when it is missing rather than never
# looking.
do_ "sync daemon unit present (app-layer, Phase 1)" lxc exec "$ILS_CT" -- test -f /etc/systemd/system/ils-sync.service
finish
