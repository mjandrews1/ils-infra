# HTTP/3 (QUIC over UDP 443): record-only status

Recorded Dec 1 2026, queue item 7. No firewall or router change is made or
authorized by this file; it exists so a future enable is a decision with
evidence attached, not an archaeology dig.

## Live evidence (sandbox vantage, Dec 1 2026)

Caddy v2.11.9 serves h3 by default and advertises it externally:

    $ curl -I https://opac.flamingyak.com/
    HTTP/2 200
    alt-svc: h3=":443"; ma=2592000

External QUIC cannot complete today:

    $ curl -I --http3-only https://opac.flamingyak.com/
    curl: (28) Connection timed out

    $ curl -I --http3 https://opac.flamingyak.com/
    HTTP/2 200   # QUIC attempt fails, curl falls back to h2

Impact is benign: clients that honor alt-svc try UDP 443, time out, and
fall back to h2 exactly as the third probe shows. Nothing is broken; the
h3 latency win is simply unrealized externally.

## Why external h3 is unreachable: exactly two layers

Both are required for external QUIC; neither alone is enough.

1. CenturyLink router: port-forwards cover TCP 80/443 to 192.168.0.31
   only. Enabling h3 needs a NEW forward: UDP 443 -> 192.168.0.31 (same
   router-admin class as the Dec 1 TCP-target fix; no sandbox or repo
   action can do it).
2. Bouncer ufw: 90-bouncer.sh opens 443/tcp only (default-deny blocks
   inbound UDP 443). Enabling h3 needs a 90-bouncer.sh amendment adding
   ufw allow 443/udp plus a matching --check needle.

## Verified non-blockers (do not re-derive)

- Caddy: h3/QUIC is on by default; the Caddyfile has no protocols
  directive disabling it, and alt-svc is already served. No Caddy config
  or certificate change is needed.
- AppArmor: the caddy profile carries `network,` (full socket set, dgram
  included), not a stream-only rule.
- fail2ban caddy jail: Caddy's JSON access log is protocol-agnostic (h3
  requests log the same remote_ip/status fields), so 401/403 matching
  carries over unchanged when h3 traffic arrives.

## Go-plan (requires an explicit separate go)

1. Router admin: add UDP 443 forward to 192.168.0.31.
2. 90-bouncer.sh slice: ufw allow 443/udp comment 'public HTTP/3 QUIC
   (WAN)' + --check needle, then apply on bouncer.
3. Verify: bouncer `ss -lun | grep :443` (Caddy QUIC listener; expected
   to hold already since h3 binds at startup), external
   `curl -I --http3-only https://opac.flamingyak.com/` expecting
   HTTP/3 200, and `sudo ./90-bouncer.sh --check` with 0 failed.
