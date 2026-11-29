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
# Instance config lives under /etc/tarantool/instances_enabled/ils.lua, managed
# by the instance tooling (TODO-verify: tt vs tarantoolctl names on 3.x) =
# the unit is the stock tarantool@<instance> template, enabled below.
if [[ "$MODE" == "apply" ]]; then
    mkdir -p /tmp/instances_enabled
    cat > /tmp/instances_enabled/ils.lua << 'EOF'
-- meshgraph ils instance skeleton (real spaces live in meshgraph-ils repo)
box.cfg {
  listen = "127.0.0.1:3301", -- tailnet peers reach via socat/caddy, not direct
  memtx_memory = 18 * 1024^3, -- capacity model: title-only citation space headroom
  wal_mode = "write",
  log_level = 5,
  log = "/var/log/tarantool/ils.log",
}
EOF
    lxc file push /tmp/instances_enabled/ils.lua "$ILS_CT/etc/tarantool/instances_enabled/ils.lua"
fi
[[ "$MODE" == "apply" ]] && lxc exec "$ILS_CT" -- systemctl enable --now "tarantool@ils" 2>/dev/null || true
do_ "systemd unit 'tarantool@ils'" lxc exec "$ILS_CT" -- systemctl is-enabled "tarantool@ils"
finish
