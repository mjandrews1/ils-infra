#!/usr/bin/env bash
source "$(dirname "$0")/common.sh"; require_root
ILS_CT="ils"
execute_in_ils() { lxc exec "$ILS_CT" -- bash -c "$*"; }
if [[ "$MODE" == "apply" ]] && ! lxc exec ils -- grep -qF "deb [signed-by=/usr/share/keyrings/tarantool.gpg] https://download.tarantool.org/tarantool/release/series-3/linux-deb static main" /etc/apt/sources.list.d/tarantool.list 2>/dev/null; then
    # Official installer refuses unsupported distros (ubuntu/resolute, found
    # live Nov 29 2026). Tarantool publishes a STATIC series-3 deb repo serving
    # all deb systems (verified live Nov 29 2026):
    #   repo: https://download.tarantool.org/tarantool/release/series-3/linux-deb
    #         (dists/static/{InRelease,Release} exist; Components: main; amd64)
    #   gpg:  https://download.tarantool.org/tarantool/release/series-3/gpgkey
    # NB: paths WITHOUT the "series-" prefix (release/3/...) 302 to the
    # marketing site (soft-404 HTML). Do not "simplify" them. The guard is
    # content-based so a stale/incorrect tarantool.list re-registers.
    execute_in_ils "apt-get install -y gnupg curl"
    execute_in_ils "curl -fsSL https://download.tarantool.org/tarantool/release/series-3/gpgkey | gpg --dearmor > /usr/share/keyrings/tarantool.gpg"
    execute_in_ils "echo 'deb [signed-by=/usr/share/keyrings/tarantool.gpg] https://download.tarantool.org/tarantool/release/series-3/linux-deb static main' > /etc/apt/sources.list.d/tarantool.list"
    execute_in_ils "printf 'Package: tarantool\nPin: origin download.tarantool.org\nPin-Priority: 1001\n' > /etc/apt/preferences.d/tarantool"
    execute_in_ils "apt-get update"
    execute_in_ils "apt-get install -y tarantool"
fi
do_ "tarantool repo registered" lxc exec "$ILS_CT" -- test -f /etc/apt/sources.list.d/tarantool.list
do_ "tarantool installed" lxc exec "$ILS_CT" -- tarantool --version
[[ "$MODE" == "apply" ]] && lxc exec "$ILS_CT" -- useradd --system --home /var/lib/tarantool --shell /usr/sbin/nologin ils 2>/dev/null || true
do_ "ils system user exists" lxc exec "$ILS_CT" -- id -u ils
# The series-3 static deb ships NO systemd unit and NO /etc/tarantool tree
# (verified by unpacking tarantool_3.9.0-1_amd64.deb: payload is usr/bin +
# usr/share/tarantool only). We therefore own the instance dir, the config,
# and a dedicated unit. lxc file push does NOT create parent dirs, so the
# guest dirs are made via lxc exec BEFORE any push (the previous run failed
# with: Failed opening ".../instances_enabled/ils.lua" in instance "ils").
if [[ "$MODE" == "apply" ]]; then
    execute_in_ils "mkdir -p /etc/tarantool/instances_enabled /var/lib/tarantool/ils /var/log/tarantool"
    execute_in_ils "chown -R ils:ils /var/lib/tarantool/ils /var/log/tarantool"
    mkdir -p /tmp/instances_enabled
    cat > /tmp/instances_enabled/ils.lua << 'EOF'
-- meshgraph ils instance skeleton (real spaces live in meshgraph-ils repo)
box.cfg {
  listen = "127.0.0.1:3301", -- tailnet peers reach via socat/caddy, not direct
  memtx_memory = 18 * 1024^3, -- capacity model: title-only citation space headroom
  memtx_dir = "/var/lib/tarantool/ils",
  wal_dir = "/var/lib/tarantool/ils",
  vinyl_dir = "/var/lib/tarantool/ils",
  wal_mode = "write",
  log_level = 5,
  log = "/var/log/tarantool/ils.log",
}
-- App-schema hook (meshgraph-ils repo): infra must not REQUIRE the app
-- repo, so load its spaces/grants only when the clone is present; absent
-- clone = warn and stay up (the sync daemon retries; spaces are
-- disposable projections, rebuild-from-globals is the identity).
local schema_path = '/opt/meshgraph-ils/ils/tarantool/schema.lua'
local log = require('log')
local fh = io.open(schema_path, 'r')
if fh then
    fh:close()
    local chunk, load_err = loadfile(schema_path)
    if chunk then
        local ok, call_err = pcall(chunk)
        if ok then
            log.info('meshgraph schema loaded: ' .. schema_path)
        else
            log.error('meshgraph schema failed: ' .. tostring(call_err))
        end
    else
        log.error('meshgraph schema unparseable: ' .. tostring(load_err))
    end
else
    log.warn('meshgraph schema absent (clone meshgraph-ils to load spaces): ' .. schema_path)
end
EOF
    lxc file push /tmp/instances_enabled/ils.lua "$ILS_CT/etc/tarantool/instances_enabled/ils.lua"
    mkdir -p /tmp/ils-units
    cat > /tmp/ils-units/tarantool-ils.service << 'EOF'
[Unit]
Description=MeshGraph ILS Tarantool instance (ils)
After=network-online.target

[Service]
Type=simple
User=ils
Group=ils
ExecStart=/usr/bin/tarantool /etc/tarantool/instances_enabled/ils.lua
Restart=on-failure
RestartSec=2

[Install]
WantedBy=multi-user.target
EOF
    lxc file push /tmp/ils-units/tarantool-ils.service "$ILS_CT/etc/systemd/system/tarantool-ils.service"
    execute_in_ils "systemctl daemon-reload"
    # Config changed on re-apply: bounce the instance so box.cfg and the
    # app-schema hook are re-read (safe: wal_mode="write" recovers; spaces
    # are disposable projections).
    execute_in_ils "systemctl restart tarantool-ils"
fi
do_ "instance config present" lxc exec "$ILS_CT" -- test -f /etc/tarantool/instances_enabled/ils.lua
do_ "app-schema hook in instance config" lxc exec "$ILS_CT" -- grep -qF "meshgraph-ils/ils/tarantool/schema.lua" /etc/tarantool/instances_enabled/ils.lua
[[ "$MODE" == "apply" ]] && lxc exec "$ILS_CT" -- systemctl enable --now tarantool-ils 2>/dev/null || true
do_ "systemd unit 'tarantool-ils' enabled" lxc exec "$ILS_CT" -- systemctl is-enabled tarantool-ils
do_ "tarantool-ils active" lxc exec "$ILS_CT" -- systemctl is-active tarantool-ils
finish
