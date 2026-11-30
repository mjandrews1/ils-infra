#!/usr/bin/env bash
# 90-bouncer.sh - public TLS termination node (bouncer). Runs DIRECTLY on
# bouncer (no lxc; this is a different host from the container/ils pair).
# Scope per design: bouncer is the ONLY node with public listeners (WAN
# 80/443 -> router port-forward, proven from cellular); CenturyLink public
# IP is DYNAMIC, so opac.<domain> A records are kept fresh by a Porkbun
# API DDNS updater (cron */5, TTL 300); Caddy terminates TLS with DNS-01
# (no inbound-80 ACME dependency); Phase 2 placeholder only - NO reverse
# proxy to OPAC yet (respond body says so).
# Grounded Nov 30 2026 against the Porkbun API v3 DNS reference
# (porkbun.com/llms/dns) and the REAL custom Caddy build:
#   - caddyserver.com/api/download?os=linux&arch=amd64&p=github.com/caddy-dns/porkbun
#     serves a RAW static ELF binary (not a tarball), Caddy v2.11.9 with
#     dns.providers.porkbun present (sandbox-verified: version, list-modules,
#     and `caddy validate` on the exact Caddyfile staged below).
#   - The download service builds the LATEST stable: the version below is a
#     PIN, and apply FAILS on drift (consciously re-pin after review).
# Secrets: /etc/ils/porkbun.env is hand-staged by Mark (root:root 600) and
# lives ONLY on bouncer + the offline Mac copy in ~/Documents/recovery_codes;
# it is never in this repo. systemd reads it as root before the privilege
# drop; the caddy process only sees env vars, and the AppArmor profile
# denies caddy any open() of the file itself.
# UFW ARMING (live fact Nov 30 2026: bouncer had NO ufw package - the
# first apply died at `ufw allow 80/tcp` with command-not-found): this
# slice installs ufw and arms it with the fleet policy proven live on
# desktop by ufw-desktop.sh (tailnet = trust boundary, interface-wide
# allow, default deny incoming, ssh tailnet-only) plus the two WAN ports
# this node exists to serve. LOCKOUT RITUAL: every allow lands BEFORE
# enable, established sessions survive enable, and a NEW tailnet ssh
# must be proven before closing the current session.
source "$(dirname "$0")/common.sh"; require_root

DOMAINS="flamingyak.com flamingyak.net flamingyak.org"
DDNS_HOST="opac"
PB_API="https://api.porkbun.com/api/json/v3"
PB_ENV_FILE="/etc/ils/porkbun.env"
# LAN default-route interface (the tailscale direct-connection port goes
# on the LAN side, autodetected; same form as ufw-desktop.sh)
LAN_IF="$(ip -4 route show default 2>/dev/null | awk '{print $5; exit}')"
DDNS_CRON="*/5 * * * * root /usr/local/sbin/ils-ddns.sh >> /var/log/ils/ddns.log 2>&1"
CADDY_URL="https://caddyserver.com/api/download?os=linux&arch=amd64&p=github.com/caddy-dns/porkbun"
CADDY_VERSION="v2.11.9"
# Known-good sha256 of the Nov 30 2026 build of the pinned version
# (advisory record; the VERSION check above is the enforced pin):
CADDY_SHA256="4d146bd4b448346d0af0534f88367ec0fbb28da14b8c1799ffc48883979f0d1e"

# --- pre-stage gates (both modes; a missing secret file must abort apply,
# the same belt-and-suspenders order as the restic password file) ---
do_ "porkbun env file staged, mode 600" \
    bash -c "test -f $PB_ENV_FILE && [ \"\$(stat -c %a $PB_ENV_FILE)\" = \"600\" ]"
do_ "porkbun env file has key + secret" \
    bash -c "grep -q '^PORKBUN_API_KEY=' $PB_ENV_FILE && grep -q '^PORKBUN_API_SECRET_KEY=' $PB_ENV_FILE"

# --- apply: everything below is idempotent; re-runs converge ---
if [[ "$MODE" == "apply" ]]; then
    # --no-install-recommends: cron's only dependency chain difference is
    # an MTA (mail-transport-agent) as a RECOMMENDED package; the fleet has
    # no MTAs by design (the Nov 30 cron-invisibility lesson), and every
    # cron line in this slice redirects to a log file instead.
    apt-get install -y --no-install-recommends curl jq apparmor ufw cron
    id -u caddy >/dev/null 2>&1 || \
        useradd --system --home /var/lib/caddy --create-home --shell /usr/sbin/nologin caddy
    mkdir -p /etc/caddy /var/lib/caddy /var/log/ils
    log "downloading caddy custom build ($CADDY_URL)"
    curl -sL "$CADDY_URL" -o /usr/local/bin/caddy.new
    chmod +x /usr/local/bin/caddy.new
    if [ "$(/usr/local/bin/caddy.new version 2>/dev/null | awk '{print $1}')" != "$CADDY_VERSION" ]; then
        rm -f /usr/local/bin/caddy.new
        log "FAIL: caddy binary drift - download service ships newer than $CADDY_VERSION; review + re-pin"
        exit 1
    fi
    /usr/local/bin/caddy.new list-modules 2>/dev/null | grep -q '^dns\.providers\.porkbun$' || {
        rm -f /usr/local/bin/caddy.new
        log "FAIL: custom build lacks the porkbun DNS module"
        exit 1
    }
    mv /usr/local/bin/caddy.new /usr/local/bin/caddy
    log "caddy $CADDY_VERSION installed (sha256 $CADDY_SHA256 at pin time)"
    cat > /etc/caddy/Caddyfile << 'CADDYFILE_EOF'
# ILS bouncer TLS termination (Phase 1: placeholder, no upstream proxy).
# DNS-01 via the porkbun module: issuance needs NO inbound port 80; port
# 80 stays open only for the automatic HTTP->HTTPS redirect. Secrets
# arrive as environment variables (systemd EnvironmentFile, read as root
# before the privilege drop; the caddy process never opens
# /etc/ils/porkbun.env - the AppArmor profile denies it outright).
opac.flamingyak.com, opac.flamingyak.net, opac.flamingyak.org {
	tls {
		dns porkbun {
			api_key {env.PORKBUN_API_KEY}
			api_secret_key {env.PORKBUN_API_SECRET_KEY}
		}
	}
	# (No \n escape: Caddyfile quoted strings pass it through literally -
	# found live Nov 30 2026, the probe body served "OPAC.\n" verbatim.)
	respond "ILS bouncer placeholder. Phase 2 will route to OPAC." 200
}
CADDYFILE_EOF
    cat > /etc/systemd/system/caddy.service << 'UNIT_EOF'
[Unit]
Description=Caddy (ILS custom build, porkbun DNS-01)
Documentation=https://caddyserver.com/docs/
After=network-online.target
Wants=network-online.target

[Service]
User=caddy
Group=caddy
# Cert storage under the service home (official-unit pattern); the
# AppArmor profile scopes writes to /var/lib/caddy/** as well.
Environment=XDG_DATA_HOME=/var/lib/caddy
Environment=XDG_CONFIG_HOME=/var/lib/caddy
# Read by systemd AS ROOT before the drop; caddy only inherits the vars.
EnvironmentFile=/etc/ils/porkbun.env
ExecStart=/usr/local/bin/caddy run --config /etc/caddy/Caddyfile --adapter caddyfile
ExecReload=/usr/local/bin/caddy reload --config /etc/caddy/Caddyfile --adapter caddyfile
TimeoutStopSec=5s
LimitNOFILE=1048576
AmbientCapabilities=CAP_NET_BIND_SERVICE
CapabilityBoundingSet=CAP_NET_BIND_SERVICE
NoNewPrivileges=true
ProtectSystem=strict
ProtectHome=true
ReadWritePaths=/var/lib/caddy
PrivateTmp=true
PrivateDevices=true
Restart=on-failure
RestartSec=3

[Install]
WantedBy=multi-user.target
UNIT_EOF
    cat > /etc/apparmor.d/caddy << 'AA_EOF'
#include <tunables/global>

profile caddy /usr/local/bin/caddy {
  #include <abstractions/base>
  #include <abstractions/nameservice>

  /usr/local/bin/caddy mr,

  /etc/caddy/** r,
  /etc/ssl/** r,
  /var/lib/caddy/** rw,

  # full network socket set: outbound TLS to api.porkbun.com + ACME,
  # inbound 80/443, and resolver UDP (Go stdlib resolver).
  network,

  # bind 80/443 as the non-root caddy user (AmbientCapabilities)
  capability net_bind_service,

  # Belt-and-suspenders on the secret architecture: systemd injects the
  # Porkbun key as env before the drop; caddy must NEVER open the file.
  deny /etc/ils/porkbun.env rwkx,

  # /tmp is a systemd PrivateTmp instance owned by caddy
  owner /tmp/** rw,
}
AA_EOF
    apparmor_parser -r /etc/apparmor.d/caddy
    cat > /usr/local/sbin/ils-ddns.sh << 'DDNS_EOF'
#!/usr/bin/env bash
# Porkbun DDNS updater for the ILS public names (opac.<domain> x3).
# Cron every 5 min (TTL 300 design target). API contract grounded against
# the Porkbun v3 DNS reference (Nov 30 2026):
#   POST {api}/ping                                -> {status, yourIp}
#   POST {api}/dns/retrieveByNameType/{d}/A/opac    -> {status, records[]}
#   POST {api}/dns/create/{d}     {name,type,content,ttl} -> {status,id}
#   POST {api}/dns/editByNameType/{d}/A/opac {content,ttl} -> {status}
# Auth: apikey/secretapikey in the JSON body. Writes may carry warnings[]
# (advisory but load-bearing for us): nonempty warnings means the zone's
# nameservers are NOT Porkbun's and the write changed nothing that
# resolves - that is an honest FAIL, not a SUCCESS to log quietly.
# Surgical by construction: only records named "opac" type "A" are read,
# created or edited; nothing else in the zones is ever touched, and
# deleteByNameType is never used by this updater.
# Test hook: ILS_PB_API overrides the API base (rehearsal stubs); unset in
# production, defaults to the real endpoint.
set -euo pipefail
PB_ENV=/etc/ils/porkbun.env
test -r "$PB_ENV" || { echo "ils-ddns: missing $PB_ENV" >&2; exit 1; }
set -a; . "$PB_ENV"; set +a
: "${PORKBUN_API_KEY:?}" "${PORKBUN_API_SECRET_KEY:?}"
PB_API="${ILS_PB_API:-https://api.porkbun.com/api/json/v3}"
HOST=opac
DOMAINS="flamingyak.com flamingyak.net flamingyak.org"
TTL=300
stamp() { date -Is; }
req() { # req <path> [extra --arg/--argjson pairs...]
    local path="$1"; shift
    local body
    body=$(jq -nc --arg apikey "$PORKBUN_API_KEY" --arg secretapikey "$PORKBUN_API_SECRET_KEY" \
        "$@" '{apikey:$apikey, secretapikey:$secretapikey} + $ARGS.named')
    curl -sS --max-time 30 -X POST "$PB_API/$path" -H 'Content-Type: application/json' -d "$body"
}
ip=$(req ping | jq -r '.yourIp // empty')
test -n "$ip" || { echo "ils-ddns: ping returned no yourIp" >&2; exit 1; }
echo "ils-ddns: $(stamp) public ip $ip"
for d in $DOMAINS; do
    recs=$(req "dns/retrieveByNameType/$d/A/$HOST")
    st=$(echo "$recs" | jq -r '.status // empty')
    [ "$st" = "SUCCESS" ] || { echo "ils-ddns: $d retrieve status=$st" >&2; echo "$recs" >&2; exit 1; }
    n=$(echo "$recs" | jq '.records | length')
    synced=$(echo "$recs" | jq -r --arg ip "$ip" '[.records[].content] | all(. == $ip)')
    warn_of() { echo "$1" | jq -r '.warnings // [] | join("; ")'; }
    if [ "$n" -eq 0 ]; then
        ttlnote=" (ttl $TTL)"
        resp=$(req "dns/create/$d" --arg name "$HOST" --arg type A --arg content "$ip" --argjson ttl "$TTL")
        if [ "$(echo "$resp" | jq -r '.status // empty')" != "SUCCESS" ]; then
            # Account TTL minimum may exceed 300: retry once with the
            # account default (ttl omitted) and say so.
            ttlnote=" (account-default ttl after $TTL rejected)"
            resp=$(req "dns/create/$d" --arg name "$HOST" --arg type A --arg content "$ip")
        fi
        [ "$(echo "$resp" | jq -r '.status // empty')" = "SUCCESS" ] || { echo "ils-ddns: $d create failed" >&2; echo "$resp" >&2; exit 1; }
        w=$(warn_of "$resp"); [ -z "$w" ] || { echo "ils-ddns: $d create WARNING: $w" >&2; exit 1; }
        echo "ils-ddns: $(stamp) created $HOST.$d A $ip$ttlnote"
    elif [ "$synced" = "true" ]; then
        echo "ils-ddns: $(stamp) in-sync $HOST.$d A $ip ($n record(s))"
    else
        old=$(echo "$recs" | jq -r '.records[].content' | paste -sd, -)
        ttlnote=" (ttl $TTL)"
        resp=$(req "dns/editByNameType/$d/A/$HOST" --arg content "$ip" --argjson ttl "$TTL")
        if [ "$(echo "$resp" | jq -r '.status // empty')" != "SUCCESS" ]; then
            ttlnote=" (account-default ttl after $TTL rejected)"
            resp=$(req "dns/editByNameType/$d/A/$HOST" --arg content "$ip")
        fi
        [ "$(echo "$resp" | jq -r '.status // empty')" = "SUCCESS" ] || { echo "ils-ddns: $d edit failed" >&2; echo "$resp" >&2; exit 1; }
        w=$(warn_of "$resp"); [ -z "$w" ] || { echo "ils-ddns: $d edit WARNING: $w" >&2; exit 1; }
        echo "ils-ddns: $(stamp) updated $HOST.$d A $ip (was $old)$ttlnote"
    fi
done
DDNS_EOF
    chmod +x /usr/local/sbin/ils-ddns.sh
    printf '%s\n' "$DDNS_CRON" > /etc/cron.d/ils-ddns
    chmod 644 /etc/cron.d/ils-ddns
    # ufw arming, fleet policy: every allow lands BEFORE enable (ufw is
    # idempotent; the interface rule is the proven-live 40-security.sh
    # form); --force skips the disrupt-ssh prompt, established sessions
    # survive enable (the lockout ritual still applies to NEW sessions).
    if [[ -n "$LAN_IF" && "$LAN_IF" != "tailscale0" ]]; then
        ufw allow in on "$LAN_IF" to any port 41641 proto udp comment 'tailscale direct connections'
    fi
    ufw default deny incoming
    ufw default allow outgoing
    ufw allow in on tailscale0 comment 'tailnet'
    ufw allow out on tailscale0
    ufw allow in on tailscale0 to any port 22 proto tcp comment 'ssh tailnet only'
    ufw allow 80/tcp comment 'public TLS: http->https redirect (WAN)'
    ufw allow 443/tcp comment 'public TLS termination (WAN)'
    ufw --force enable
    # validate BEFORE arming the service (same env the unit will inject)
    do_ "caddy validate (pre-arm)" \
        bash -c "set -a; . $PB_ENV_FILE; set +a; /usr/local/bin/caddy validate --config /etc/caddy/Caddyfile --adapter caddyfile"
    systemctl daemon-reload
    systemctl enable caddy
    systemctl restart caddy
fi

# --- immediate evidence (apply only, BEFORE the checks: the A-record and
# TLS-probe do_ checks below verify state this block creates, so on first
# apply the DDNS records must land and the certs issue FIRST - the
# ordering bug found live Nov 30 2026, attempt 2 aborted at the record
# check because the updater had not run yet). The DNS records land NOW,
# the cert is issued NOW (DNS-01 needs no inbound 80), and all three
# names are probed through real TLS handshakes before the run reports
# success. The DDNS output is TEE'd into /var/log/ils/ddns.log (the
# immediate run is a real ddns run; the cron redirect only creates the
# file when cron fires first - the backup.log lesson). ---
if [[ "$MODE" == "apply" ]]; then
    /usr/local/sbin/ils-ddns.sh 2>&1 | tee -a /var/log/ils/ddns.log
    log "waiting for TLS listener (DNS-01 issuance, up to ~90s)"
    probed=""
    for i in $(seq 1 45); do
        if curl -sS --max-time 5 --resolve "$DDNS_HOST.flamingyak.com:443:127.0.0.1" \
            "https://$DDNS_HOST.flamingyak.com/" >/dev/null 2>&1; then probed=1; break; fi
        sleep 2
    done
    if [ -z "$probed" ]; then
        log "FAIL: HTTPS probe did not come up; last caddy logs:"
        journalctl -u caddy --no-pager -n 20 >&2 || true
        exit 1
    fi
    for d in $DOMAINS; do
        echo "--- https://$DDNS_HOST.$d/ (cert chain verified against system CAs)"
        curl -sS --max-time 15 --resolve "$DDNS_HOST.$d:443:127.0.0.1" "https://$DDNS_HOST.$d/" || true
    done
    journalctl -u caddy --no-pager 2>/dev/null | grep -i "certificate obtained" | tail -5 || true
fi

# --- helper functions used by do_ checks (run on THIS host) ---
pb_var() { bash -c "set -a; . '$PB_ENV_FILE'; set +a; printf '%s' \"\${$1:-}\""; }
# pb_post: POST with retry (3 attempts, 2s backoff) on transport failure
# OR non-JSON response. Live fact, attempt 3 (Nov 30 2026): one response
# in a 7-call burst came back non-JSON and jq died mid-check - a
# transient must not fail a verification sweep. Returns 0 on a JSON
# response; after 3 failures prints the last body and returns 1 (the
# caller's check then fails honestly, with the body in the evidence).
pb_post() { # pb_post <path> [extra --arg/--argjson pairs...]
    local path="$1"; shift
    local body out i
    body=$(jq -nc --arg apikey "$(pb_var PORKBUN_API_KEY)" --arg secretapikey "$(pb_var PORKBUN_API_SECRET_KEY)" \
        "$@" '{apikey:$apikey, secretapikey:$secretapikey} + $ARGS.named')
    out=""
    for i in 1 2 3; do
        if out=$(curl -sS --max-time 30 -X POST "$PB_API/$path" -H 'Content-Type: application/json' -d "$body" 2>/dev/null); then
            if printf '%s' "$out" | jq -e . >/dev/null 2>&1; then printf '%s\n' "$out"; return 0; fi
            log "porkbun non-JSON response on $path (attempt $i), backing off"
        else
            log "porkbun transport failure on $path (attempt $i), backing off"
        fi
        sleep 2
    done
    printf '%s\n' "$out"
    return 1
}
pb_ping_ok() {
    [ "$(pb_post ping | jq -r '.status // empty' 2>/dev/null)" = "SUCCESS" ]
}
# One ping per run (the per-domain checks used to re-ping each time;
# fewer calls = a smaller burst into Porkbun's edge).
PB_MYIP=""
pb_ip() {
    if [[ -z "$PB_MYIP" ]]; then
        PB_MYIP=$(pb_post ping | jq -r '.yourIp // empty' 2>/dev/null) || PB_MYIP=""
    fi
    printf '%s' "$PB_MYIP"
}
pb_record_synced() { # pb_record_synced <domain>
    local d="$1" ip recs
    ip=$(pb_ip) || return 1
    [ -n "$ip" ] || return 1
    recs=$(pb_post "dns/retrieveByNameType/$d/A/$DDNS_HOST" 2>/dev/null) || return 1
    [ "$(echo "$recs" | jq -r '.status // empty' 2>/dev/null)" = "SUCCESS" ] || return 1
    [ "$(echo "$recs" | jq '.records | length' 2>/dev/null)" -ge 1 ] || return 1
    [ "$(echo "$recs" | jq -r --arg ip "$ip" '[.records[].content] | all(. == $ip)' 2>/dev/null)" = "true" ]
}
caddy_version_ok() {
    [ "$(/usr/local/bin/caddy version 2>/dev/null | awk '{print $1}')" = "$CADDY_VERSION" ]
}
caddy_module_ok() {
    /usr/local/bin/caddy list-modules 2>/dev/null | grep -q '^dns\.providers\.porkbun$'
}
caddyfile_ok() {
    local d
    for d in $DOMAINS; do grep -q "$DDNS_HOST.$d" /etc/caddy/Caddyfile || return 1; done
    grep -q "dns porkbun" /etc/caddy/Caddyfile
}
caddy_validate_ok() {
    bash -c "set -a; . '$PB_ENV_FILE'; set +a; /usr/local/bin/caddy validate --config /etc/caddy/Caddyfile --adapter caddyfile" >/dev/null 2>&1
}
port_listening() { ss -ltn | grep -q ":$1 "; }
ufw_allows() { ufw status | grep -qE "^$1/tcp[[:space:]]+ALLOW"; }
# AppArmor 5's aa-status lists profile NAMES with modes only in section
# headers/counts - no single line ever says "caddy ... enforce", which bit
# two needles in a row (live Nov 30 2026, attempts 4+5). The honest needle
# reads the KERNEL's own profile table, which prints "caddy (enforce)"
# exactly (live-grounded), and the process-attachment check encodes the
# aa-status evidence line "/usr/local/bin/caddy (57510) caddy": the
# profile is not just loaded, the RUNNING process is confined under it.
# aa-status INDENTS its listing lines (the attachment line prints as
# "   /usr/local/bin/caddy (57510) caddy" - live-grounded from Mark's
# paste; the first regex anchored at column zero and drifted). Keep the
# end anchor, drop the start anchor.
aa_enforced() { grep -q "^caddy (enforce)$" /sys/kernel/security/apparmor/profiles; }
caddy_confined() { aa-status 2>/dev/null | grep -qE "/usr/local/bin/caddy \([0-9]+\) caddy$"; }
ddns_fresh_ok() { test -s /var/log/ils/ddns.log && [ -n "$(find /var/log/ils/ddns.log -mmin -15 2>/dev/null)" ]; }
tls_probe_ok() { # cert chain verifies against system CAs; --resolve avoids NAT hairpin
    local d="$1"
    curl -sS --max-time 15 --resolve "$DDNS_HOST.$d:443:127.0.0.1" "https://$DDNS_HOST.$d/" 2>/dev/null \
        | grep -q "ILS bouncer placeholder"
}

# --- checks (both modes) ---
do_ "curl installed" curl --version
do_ "jq installed" jq --version
do_ "porkbun ping answers SUCCESS (live)" pb_ping_ok
for d in $DOMAINS; do
    do_ "$DDNS_HOST.$d A record synced to current public IP" pb_record_synced "$d"
done
do_ "caddy binary version is pinned $CADDY_VERSION" caddy_version_ok
do_ "caddy carries porkbun DNS module" caddy_module_ok
do_ "caddy user exists" id -u caddy
do_ "Caddyfile staged with all three names + porkbun DNS" caddyfile_ok
do_ "caddy validate passes" caddy_validate_ok
do_ "caddy service enabled" systemctl is-enabled caddy
do_ "caddy service active" systemctl is-active caddy
do_ "port 80 listening" port_listening 80
do_ "port 443 listening" port_listening 443
# ufw posture (fleet policy, mirroring ufw-desktop.sh; needles are
# apply-line substrings and parenthesized fragments - the live lessons:
# `ufw show added` prints command syntax, and the defaults print as
# "deny (incoming)" on ONE comma-separated line)
do_ "ufw installed" dpkg -s ufw
do_ "ufw active" bash -c 'ufw status | grep -q "Status: active"'
do_ "default deny incoming" bash -c 'ufw status verbose | grep -q "deny (incoming)"'
do_ "default allow outgoing" bash -c 'ufw status verbose | grep -q "allow (outgoing)"'
do_ "tailnet trust boundary (interface-wide allow)" \
    bash -c 'ufw show added | grep "in on tailscale0" | grep -v "to any port" | grep -q .'
do_ "out on tailscale0 allowed" bash -c 'ufw show added | grep -q "allow out on tailscale0"'
do_ "ssh 22 tailnet rule" bash -c 'ufw show added | grep -q "port 22 proto tcp"'
if [[ -n "$LAN_IF" && "$LAN_IF" != "tailscale0" ]]; then
    do_ "tailscale direct port open on $LAN_IF" bash -c 'ufw show added | grep -q "port 41641 proto udp"'
else
    log "no LAN default route found; skipping the tailscale direct-port rule (DERP-only tailnet)"
fi
do_ "WAN 80/tcp allowed" ufw_allows 80
do_ "WAN 443/tcp allowed" ufw_allows 443
do_ "AppArmor caddy profile enforced (kernel table)" aa_enforced
do_ "caddy process confined under profile (live attachment)" caddy_confined
do_ "DDNS updater present + executable" test -x /usr/local/sbin/ils-ddns.sh
# cron DAEMON active: the cron.d FILE existed since attempt 2 but the
# daemon never ran the line (live fact Nov 30 2026: exactly one hour
# between two tee'd apply runs, ZERO cron lines in ddns.log; bouncer is a
# minimized image and cron was not in its package set; the file-presence
# check alone proved nothing about execution - the invisibility lesson in
# miniature).
do_ "cron daemon active" systemctl is-active cron
do_ "DDNS cron present (*/5, log redirect)" grep -qF "$DDNS_CRON" /etc/cron.d/ils-ddns
do_ "ddns log fresh (cron alive)" ddns_fresh_ok
for d in $DOMAINS; do
    do_ "$DDNS_HOST.$d TLS termination probe (real cert, local resolve)" tls_probe_ok "$d"
done

finish
