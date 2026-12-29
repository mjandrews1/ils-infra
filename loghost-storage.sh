#!/usr/bin/env bash
# Central journal receiver for the fleet (re-homed Dec 16 2026 from
# desktop, which returns to its owner at the Christmas window; supersedes
# the Nov 29 2026 "not storage" objection per the fleet audit: storage is
# least-bad among four nodes that all carry objections, and the central
# journal is a forensic SECOND copy - every node keeps its local journal).
# Twin of loghost-desktop.sh (which stays until the window). Native systemd
# machinery only: systemd-journal-remote here, systemd-journal-upload on
# the senders (logs-forward.sh). Zero daemons beyond systemd.
#
# Trust model (Mark's decision Nov 29 2026): tailnet only. WireGuard
# transport + listener bound to the tailscale address + ufw tailnet-only
# rule. NO TLS layer on top: push-forwarding is availability, not
# tamper-proofing, and that is fine for this threat model.
#
# Division of labor: the central journal is for FORENSICS and post-mortems,
# not the alerting path. Alerting stays per-node (local emitters reading
# local journals); the ONLY receiver-side alert is forwarding freshness
# (the emitter staged below) - a broken forwarder is silent on its own
# host, and only the receiver can see the silence.
source "$(dirname "$0")/common.sh"; require_root
# Host guard (the storage.sh lesson, Nov 29 2026): node-specific scripts
# refuse wrong hosts.
[[ "$(hostname -s)" == "storage" ]] || { log "loghost-storage.sh is for storage only (this host: $(hostname -s)); refusing"; exit 3; }
PORT="19532"                              # systemd-journal-remote default
REMOTE_DIR="/var/log/journal/remote"      # receiver default (journal-remote.c REMOTE_JOURNAL_PATH)
TEXTFILE_DIR="/var/lib/prometheus-node-exporter/textfile"
TIP="$(tailscale ip -4)"                  # bind pattern proven on tangd.socket (step 4)
# --- receiver package (same deb ships the uploader on senders) ---
[[ "$MODE" == "apply" ]] && apt-get install -y systemd-journal-remote
do_ "journal-remote package installed" dpkg -s systemd-journal-remote
# --- sender-role retirement (found live Dec 23 2026, the desktop
# retirement): storage was a SENDER in the desktop-loghost era, and the
# Dec 16 migration moved the receiver here but never removed storage's
# own fossil uploader - /etc/systemd/journal-upload.conf still pointed
# at desktop:19532 and the uploader fail-looped (136s connect timeouts,
# Restart drop-in cycling it) from the moment desktop went cold at
# 19:28. Storage is the receiver, never a sender (logs-forward.sh's
# host guard is the twin of this block); its journal is already local
# to the loghost, so the fossil pushed a redundant copy at desktop at
# best. Zero archive loss. This block makes the receiver-side refusal
# as assertive as the sender-side one. ---
UPCONF=/etc/systemd/journal-upload.conf
if [[ "$MODE" == "apply" ]]; then
    systemctl disable --now systemd-journal-upload.service 2>/dev/null || true
    [[ -f "$UPCONF" ]] && mv "$UPCONF" "${UPCONF}.retired-desktop-era"
fi
do_ "storage is not a journal sender (uploader disabled, desktop-era fossil retired)" \
    bash -c '! systemctl is-enabled --quiet systemd-journal-upload.service 2>/dev/null && ! test -e "$0"' "$UPCONF"
# --- output dir: SplitMode=host lands per-peer files here as
# remote-<peer>.journal. NB: the peer is the CONNECTION endpoint, so the
# ils guest's uploads (NAT'd through the container host) share the
# container host's file; per-host separation is recovered by _HOSTNAME
# matching at query time (see the emitter below). ---
if [[ "$MODE" == "apply" ]]; then
    mkdir -p "$REMOTE_DIR"
    chown -R systemd-journal-remote:systemd-journal-remote "$REMOTE_DIR" 2>/dev/null \
        || log "NOTE: no systemd-journal-remote user/group for chown; TODO-verify resolute packaging runs the unit as"
fi
do_ "remote journal dir exists" test -d "$REMOTE_DIR"
# --- receiver config drop-in (journal-remote.conf(5): recommended local
# override form): explicit SplitMode=host + a disk cap so the aggregate
# journal can never crowd the observability node's disk ---
CONF_D=/etc/systemd/journal-remote.conf.d
if [[ "$MODE" == "apply" ]] && ! file_contains "$CONF_D/60-ils.conf" "SplitMode=host"; then
    mkdir -p "$CONF_D"
    printf '%s\n' '[Remote]' 'SplitMode=host' 'MaxUse=4G' 'MaxFiles=100' > "$CONF_D/60-ils.conf"
fi
do_ "receiver conf drop-in (SplitMode=host, MaxUse=4G)" file_contains "$CONF_D/60-ils.conf" "SplitMode=host"
# --- bind the listener to the tailscale address ONLY (socket units bind
# addresses, not interfaces; same drop-in shape as tangd, step 4; the
# bare ListenStream= reset clears the packaged bind-all entries) ---
S=/etc/systemd/system/systemd-journal-remote.socket.d
# FreeBind=true (found live Dec 21 22:02:45 UTC, storage's own reboot:
# the socket tried to bind 100.119.13.23:19532 BEFORE tailscale0 had
# the address, failed "Input/output error", and stayed DEAD 24h while
# every sender RST'd - the same boot-race family as the clevis askpass
# gap. IP_FREEBIND lets the socket bind to an address that is not
# local YET; the listener goes live whenever tailscale0 gets the IP.
# No moving parts, and the belt-and-suspenders posture (bind to the
# tailnet address AND the ufw interface-scoped rule) stays intact.)
if [[ "$MODE" == "apply" ]] && ! file_contains "$S/ils-tailnet.conf" "FreeBind=true"; then
    mkdir -p "$S"
    printf '%s\n' '[Socket]' 'ListenStream=' "ListenStream=${TIP}:${PORT}" 'FreeBind=true' > "$S/ils-tailnet.conf"
    systemctl daemon-reload
fi
do_ "socket bound to tailnet address" \
    bash -c 'grep -q "ListenStream=$0" /etc/systemd/system/systemd-journal-remote.socket.d/ils-tailnet.conf' "${TIP}:${PORT}"
do_ "socket FreeBind (boot-race-proof bind, the Dec 21 22:02:45 lesson)" \
    file_contains "$S/ils-tailnet.conf" "FreeBind=true"
# --- plain HTTP (tailnet trust model): the packaged service speaks HTTPS
# by default; the tailnet-only URL scheme decides the wire format. One
# ListenStream = one socket fd (SD_LISTEN_FDS_START=3), so ExecStart
# re-points at --listen-http=-3 (systemd-journal-remote(8)). TODO-verify
# on first apply: if the stock unit differs, this drop-in fully defines it
# anyway; symptoms would be connection-reset on senders. ---
S2=/etc/systemd/system/systemd-journal-remote.service.d
if [[ "$MODE" == "apply" ]] && ! file_contains "$S2/ils-http.conf" "listen-http=-3"; then
    mkdir -p "$S2"
    printf '%s\n' '[Service]' 'ExecStart=' 'ExecStart=/usr/lib/systemd/systemd-journal-remote --listen-http=-3' > "$S2/ils-http.conf"
    systemctl daemon-reload
fi
do_ "service drop-in: plain HTTP listener" file_contains "$S2/ils-http.conf" "listen-http=-3"
# --- firewall: journal upload from the tailnet only ---
# Storage's ufw is ALREADY active (storage.sh: ssh 22 + node_exporter
# 9100, tailnet-only): this rule lands LIVE at apply, no deferred enable
# step on this host. The listener is tailnet-bound regardless; ufw is
# belt-and-suspenders.
# `ufw show added` reads the rule whether or not the firewall is active
# (`ufw status` prints only "Status: inactive" when disabled).
[[ "$MODE" == "apply" ]] && apt-get install -y ufw
do_ "ufw installed" dpkg -s ufw
[[ "$MODE" == "apply" ]] && ufw allow in on tailscale0 to any port "$PORT" proto tcp comment 'journal upload from fleet only'
do_ "ufw allows journal upload on tailnet" bash -c 'ufw show added | grep -q "tailscale0.*port $0"' "$PORT"
log "storage ufw: active since storage.sh; this 19532 tailnet rule lands live at apply"
# --- start ---
[[ "$MODE" == "apply" ]] && { systemctl daemon-reload; systemctl enable --now systemd-journal-remote.socket; systemctl restart systemd-journal-remote.socket; }
do_ "journal-remote socket active" systemctl is-active systemd-journal-remote.socket
do_ "listener on tailnet address only" bash -c 'ss -ltn | grep -q "$0"' "${TIP}:${PORT}"
# socket-activated: the service is inactive-but-not-failed until the
# first sender connects; only a real failure should drift here.
do_ "journal-remote service not failed" bash -c '! systemctl is-failed --quiet systemd-journal-remote.service'
# --- freshness emitter: THE receiver-side alert ---
# Freshness is probed by _HOSTNAME match, NOT by file names (see the
# SplitMode note above). Emits into the node_exporter textfile dir; the
# desktop exporter lands with the Phase-0.5 Prometheus/Grafana arm, and
# until then the .prom file is still written and greppable.
EMITTER=/usr/local/sbin/ils-loghost-freshness.sh
if [[ "$MODE" == "apply" ]]; then
    mkdir -p "$(dirname "$EMITTER")" "$TEXTFILE_DIR"
    cat > "$EMITTER" <<'EOF'
#!/usr/bin/env bash
# Freshness emitter for the central journal receiver (staged by
# loghost-desktop.sh). A broken forwarder is invisible on its own host;
# the receiver is the only place the silence shows up. Emits node_exporter
# textfile metrics; alert on meshgraph_loghost_stale_hosts > 0 or on
# meshgraph_loghost_host_fresh{host=...} == 0. CAVEAT: a truly quiet node
# can false-positive; 60 min is deliberately generous and tunable.
set -euo pipefail
REMOTE_DIR="/var/log/journal/remote"
TEXTFILE_DIR="/var/lib/prometheus-node-exporter/textfile"
OUT="$TEXTFILE_DIR/ils_loghost.prom"
STALE_MIN=60
HOSTS="container bouncer dailydriver ils"
mkdir -p "$TEXTFILE_DIR"
tmp=$(mktemp)
trap 'rm -f "$tmp"' EXIT
stale=0
for h in $HOSTS; do
    fresh=0
    if compgen -G "$REMOTE_DIR/remote-*.journal" >/dev/null; then
        out=$(journalctl --file="$REMOTE_DIR/remote-*.journal" "_HOSTNAME=$h" --since=-${STALE_MIN}min -n 1 -o cat 2>/dev/null || true)
        if [[ -n "$out" ]]; then fresh=1; else stale=$((stale+1)); fi
    else
        stale=$((stale+1))
    fi
    printf 'meshgraph_loghost_host_fresh{host="%s"} %s\n' "$h" "$fresh" >> "$tmp"
done
printf 'meshgraph_loghost_stale_hosts %s\n' "$stale" >> "$tmp"
printf 'meshgraph_loghost_expected_hosts %s\n' "$(printf '%s\n' $HOSTS | wc -l)" >> "$tmp"
mv "$tmp" "$OUT"
chmod 644 "$OUT"
EOF
    chmod 755 "$EMITTER"
fi
do_ "freshness emitter staged" test -x "$EMITTER"
# --- emitter cron: every 10 min (chmod 644: cron.d ignores 600/640 files) ---
if [[ "$MODE" == "apply" ]]; then
    # --- PHASE C CONVERSION (Dec 30 2026, the 97 precedent): the
    # freshness emitter moves off cron onto the supervised timer
    # class (journal-carried, Persistent, Restart=on-failure). ---
    printf '%s\n' '[Unit]' \
'Description=ILS loghost freshness emitter (one-shot, started by ils-loghost-freshness.timer)' \
'' '[Service]' 'Type=oneshot' \
"ExecStart=$EMITTER" \
'Restart=on-failure' 'RestartSec=10' > /etc/systemd/system/ils-loghost-freshness.service
    printf '%s\n' '[Unit]' \
'Description=ILS loghost freshness timer (every 10 min; Persistent)' \
'' '[Timer]' 'OnCalendar=*:0/10' 'Persistent=true' \
'' '[Install]' 'WantedBy=timers.target' > /etc/systemd/system/ils-loghost-freshness.timer
    systemctl daemon-reload
    systemctl enable --now ils-loghost-freshness.timer
    rm -f /etc/cron.d/ils-loghost-freshness
fi
do_ "freshness timer enabled (*/10, Persistent)" systemctl is-enabled ils-loghost-freshness.timer
do_ "freshness timer active" systemctl is-active ils-loghost-freshness.timer
do_ "THE CONVERSION: the freshness cron.d is GONE (Phase C R1)" test ! -e /etc/cron.d/ils-loghost-freshness
do_ "cron daemon active (same class as the Dec 17-19 digest gap)" systemctl is-active cron
finish
