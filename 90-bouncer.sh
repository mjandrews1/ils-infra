#!/usr/bin/env bash
# 90-bouncer.sh - public TLS termination node (bouncer). Runs DIRECTLY on
# bouncer (no lxc; this is a different host from the container/ils pair).
# Scope per design: bouncer is the ONLY node with public listeners (WAN
# 80/443 -> router port-forward, proven from cellular); CenturyLink public
# IP is DYNAMIC, so opac.<domain> A records are kept fresh by a Porkbun
# API DDNS updater (cron */5, TTL 300); Caddy terminates TLS with DNS-01
# (no inbound-80 ACME dependency). Serving slice (Dec 1 2026): /opac/* is
# reverse-proxied to the ils guest OPAC over the tailnet (guest IP
# resolved at apply time and baked literally into the Caddyfile - re-run
# this script if the guest's tailnet IP ever changes); EVERYTHING else,
# including every /staff/* path, answers 404 at the edge - a hard route
# boundary: no WAN path ever reaches the staff routes (tailnet-only).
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
# FAIL2BAN (Nov 30 2026 hardening increment): bouncer is now PUBLICLY
# reachable (router forwards proven live from three external vantage
# points), so the caddy jail below stands guard on the Caddy JSON
# access log. Grounded in the rehearsal sandbox against the PINNED
# binary itself (real curl requests through the real v2.11.9 build) and
# fail2ban-regex 1.1.0 from upstream source: line shape is single-line
# JSON with "ts":<float epoch> first and "remote_ip" BEFORE "status";
# the staged failregex + datepattern "ts":{EPOCH} scored 4/4 date hits,
# 2/2 correct matches on real 401/403 lines, and 0 false positives on
# 200s. 401/403 ONLY by design: /opac/* never authenticates and /staff/*
# never leaves the tailnet (404 at the edge), so the PUBLIC chain still
# cannot produce organic 401/403 - the jail stays armed for the day a
# public auth surface exists; 404s are deliberately NOT matched
# (shared-NAT users hitting dead links now that real routes exist).
# fail2ban installs with --no-install-recommends (fleet no-MTA policy;
# no python3-pyinotify/python3-systemd), so the jail pins
# backend=polling for a deterministic backend choice. Ban action is the
# stock ufw action (ban = ufw prepend reject from <ip>, unban = ufw
# delete). TEETH CHECK: both modes do a live ban/unban round-trip with
# TEST-NET-1 192.0.2.66 (ban, expect the ufw rule, unban, expect it
# gone; converges to zero firewall delta).
source "$(dirname "$0")/common.sh"; require_root

DOMAINS="flamingyak.com flamingyak.net flamingyak.org"
DDNS_HOST="opac"
FIRST_DOMAIN="flamingyak.com"   # demo SNI probe target (the first listed name)
PB_API="https://api.porkbun.com/api/json/v3"
PB_ENV_FILE="/etc/ils/porkbun.env"
# LAN default-route interface (the tailscale direct-connection port goes
# on the LAN side, autodetected; same form as ufw-desktop.sh)
LAN_IF="$(ip -4 route show default 2>/dev/null | awk '{print $5; exit}')"
DDNS_CRON="*/5 * * * * root /usr/local/sbin/ils-ddns.sh >> /var/log/ils/ddns.log 2>&1"
# OPAC upstream: the CONTAINER host's tailscale IP. The ils guest is
# NOT a tailnet peer (found live Dec 2 2026: its only interfaces are
# lo + eth0 on lxdbr0; it rides the host NAT outbound and is reached
# inbound via the 75-opac-expose.sh LXD proxy listening on the
# container host's tailscale address, port 8080). Resolved ON THIS
# NODE from the tailnet at apply time and baked literally below.
# (.Peer is an object in current tailscale builds; `values` covers the
# array shape too, and head -1 keeps one answer deterministic.)
ILS_UPSTREAM_IP="$(tailscale status --json 2>/dev/null | jq -r '(.Peer // {}) | values | map(select(.HostName=="container")) | .[0].TailscaleIPs[0] // empty' | head -1)"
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
    apt-get install -y --no-install-recommends curl jq apparmor ufw cron fail2ban
    id -u caddy >/dev/null 2>&1 || \
        useradd --system --home /var/lib/caddy --create-home --shell /usr/sbin/nologin caddy
    mkdir -p /etc/caddy /var/lib/caddy /var/log/ils
    # caddy-owned log dir, the fail2ban jail input (hardening increment,
    # Nov 30 2026): caddy needs dir write for its file sink + rotation
    # renames; fail2ban (root) only reads; 750 keeps other local users
    # out of traffic data. File pre-created caddy:caddy 640 so the jail
    # never starts against a missing logpath.
    install -d -o caddy -g caddy -m 750 /var/log/caddy
    touch /var/log/caddy/access.log
    chown caddy:caddy /var/log/caddy/access.log
    chmod 640 /var/log/caddy/access.log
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
	# Access log = the fail2ban jail input (hardening increment, Nov 30
	# 2026): JSON lines grounded against this exact binary; Caddy owns
	# rotation (10mb x 3); the jail's polling backend re-reads by path,
	# so a roll costs at most one poll cycle of visibility (~1s,
	# accepted).
	log {
		output file /var/log/caddy/access.log {
			roll_size 10mb
			roll_keep 3
		}
		format json
	}
	# Public anonymous surface (serving slice, Dec 1 2026): OPAC routes
	# only, proxied to the container host's OPAC LXD proxy
	# (75-opac-expose.sh, the ils guest behind it) over the tailnet. Two mutually
	# exclusive handle blocks plus the demo root (below): the @public
	# proxy, the one-file demo page at exactly "/", and a bare fallback
	# that answers 404 AT THE EDGE for everything else - no WAN path
	# ever reaches /staff/* (tailnet-only by design).
	@public path /opac/*
	handle @public {
		reverse_proxy http://__ILS_UPSTREAM_IP__:8080
	}
	# Demo page (Dec 14 2026): a one-file static HTML shell that CALLS
	# the same public /opac/* routes - no new backend surface, the API
	# is already the whole machine surface. Served at exactly the root
	# path from /var/www/ils-demo (staged below, AppArmor-scoped r);
	# everything else still 404s at the edge.
	handle / {
		root * /var/www/ils-demo
		file_server
	}
	# The Flaming Yak logo (Dec 18 2026): ONE additional static file
	# served from the same AppArmor-scoped root as the demo page - the
	# exact path only, no directory listing, no new surface.
	handle /flamingyak.png {
		root * /var/www/ils-demo
		file_server
	}
	handle {
		respond "Not Found" 404
	}
}
CADDYFILE_EOF
    # Bake the resolved upstream IP into the staged Caddyfile (the
    # heredoc above stays fully quoted; one deterministic substitution).
    if [[ -z "$ILS_UPSTREAM_IP" ]]; then
        log "FAIL: cannot resolve the OPAC upstream (container host tailscale IP, tailscale status --json)"
        exit 1
    fi
    sed -i "s/__ILS_UPSTREAM_IP__/$ILS_UPSTREAM_IP/" /etc/caddy/Caddyfile
    log "Caddyfile staged: /opac/* -> http://$ILS_UPSTREAM_IP:8080, demo page at /, all else 404 at the edge"
    # --- demo page (Dec 14 2026): one static file, no backend change ---
    # The shell CALLS the same public /opac/* routes (same origin, no
    # CORS); the API is already the whole machine surface. NLM terms:
    # the acknowledgment + currency disclosure appear on the page AND
    # /opac/about carries the machine-readable form.
    install -d -m 755 /var/www/ils-demo
    cat > /var/www/ils-demo/index.html << 'DEMO_EOF'
<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>meshgraph demo catalog</title>
<style>
 body { font-family: system-ui, sans-serif; margin: 0 auto; max-width: 760px;
        padding: 1.5rem; color: #222; background: #fafaf7; line-height: 1.5; }
 h1 { font-size: 1.4rem; margin-bottom: 0.25rem; }
 .sub { color: #666; font-size: 0.9rem; margin-bottom: 1.25rem; }
 .card { background: #fff; border: 1px solid #ddd; border-radius: 8px;
         padding: 1rem 1.25rem; margin: 0.75rem 0; }
 .card h2 { font-size: 1rem; margin: 0 0 0.5rem; }
 code, .mono { font-family: ui-monospace, monospace; font-size: 0.85em; }
 button.tn { font-family: ui-monospace, monospace; font-size: 0.8em; margin: 0.15rem;
             padding: 0.15rem 0.4rem; cursor: pointer; }
 input { font-family: ui-monospace, monospace; padding: 0.35rem; width: 11rem; }
 .err { color: #a11; }
 .note { color: #666; font-size: 0.8rem; }
 table { border-collapse: collapse; width: 100%; font-size: 0.85rem; }
 td, th { text-align: left; padding: 0.15rem 0.5rem; border-bottom: 1px solid #eee; }
 footer { margin-top: 2rem; padding-top: 0.75rem; border-top: 1px solid #ddd;
          font-size: 0.78rem; color: #555; }
</style>
</head>
<body>
<div style="display:flex;align-items:center;gap:0.75rem;margin-bottom:1rem">
 <img src="/flamingyak.png" alt="Flaming Yak Limited Company" style="height:52px">
 <div>
  <h1 style="margin:0">meshgraph demo catalog</h1>
  <p class="sub" style="margin-bottom:0">a Flaming Yak Limited Company project</p>
 </div>
</div>
<p class="sub">This is the pilot catalog for meshgraph, a biomedical citation system. meshgraph uses the U.S. National Library of Medicine's MeSH controlled vocabulary to relate PubMed citations, monographs, serials, and other data to each other. This is a static web page with a "live" search you can try. You can search by MeSH descriptor; full text search of citations, including abstracts and notes, will be added later. Result sets are capped windows: the facet shows the 20 most recent works (Dec 2026 sizing); descriptor and tree lookups show the first 20 rows of their larger capped windows. Attempts to exceed a cap are tracked and stopped.</p>
<div class="card">
 <h2>Look up a MeSH descriptor</h2>
 <p><input id="dui" value="D009157" spellcheck="false">
    <button onclick="go()">Look up</button></p>
 <p class="note">D009157 = Myasthenia Gravis, the corpus's central
    descriptor. Any MeSH descriptor ID works, e.g. D000747.</p>
 <div id="desc"><p class="note">Nothing fetched yet.</p></div>
 <p><button onclick="facet()">Show works carrying this descriptor (facet)</button></p>
 <div id="facet"></div>
 <div id="detail"></div>
</div>
<div class="card">
 <h2>Tree browse</h2>
 <p class="note">Click a tree number in the descriptor card to walk that
    subtree (the exact tree number plus every dot-boundary descendant).</p>
 <div id="tree"><p class="note">Pick a descriptor first.</p></div>
</div>
<footer>
 <p style="margin:0 0 0.5rem">&copy; 2026 Flaming Yak Limited Company.
 The Flaming Yak logo &copy; Flaming Yak Limited Company; logo design:
 Harun Sinanbasic (Scalebranding).</p>
 <p style="margin:0 0 0.5rem"><b>Software</b>:
 <a href="https://yottadb.com/">YottaDB</a> (YottaDB LLC; GNU AGPL v3,
 a derivative of GT.M, &copy; Fidelity National Information Services)
 &middot; <a href="https://www.tarantool.com/">Tarantool</a> (BSD-2-Clause)
 &middot; <a href="https://www.python.org/">Python</a> (PSF License)
 &middot; <a href="https://caddyserver.com/">Caddy</a> (Apache-2.0,
 &copy; Matthew Holt and contributors)
 &middot; TLS certificates by <a href="https://letsencrypt.org/">Let's Encrypt</a>.
 Development of this service was AI-assisted:
 <a href="https://mistral.ai/">Mistral AI</a> (Vibe).</p>
 <p style="margin:0 0 0.5rem"><b>Data</b>:
 Data derived from U.S. National Library of Medicine products,
 including PubMed, MeSH, NLM Catalog, and ClinicalTrials.gov record
 data (U.S. government works, public domain). NLM does not
 endorse this service. This copy is refreshed on a schedule and may not
 reflect NLM's current data &mdash; <a href="/opac/about">per-source details</a>.
 Availability evidence from
 <a href="https://www.crossref.org/">Crossref</a> and
 <a href="https://unpaywall.org/">Unpaywall</a> (OurResearch);
 monograph enrichment from
 <a href="https://openlibrary.org/">Open Library</a> (Internet Archive,
 data dedicated CC0).</p>
 <p style="margin:0">Pilot demo; the full discovery interface is Phase 3. API:
 <a href="/opac/about">/opac/about</a> &middot;
 <a href="/opac/mesh/D009157">/opac/mesh/D009157</a></p>
</footer>
<script>
const esc = s => String(s).replace(/[&<>"']/g,
  c => ({'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;',"'":'&#39;'}[c]));
async function api(path) {
  const r = await fetch(path);
  const body = await r.json().catch(() => ({}));
  return { status: r.status, body };
}
function showErr(el, r) {
  el.innerHTML = '<p class="err">HTTP ' + esc(r.status) + ' &mdash; ' +
    esc(r.body && r.body.error ? r.body.error : 'no error body') + '</p>';
}
async function go() {
  const dui = document.getElementById('dui').value.trim();
  const desc = document.getElementById('desc');
  const tree = document.getElementById('tree');
  document.getElementById('facet').innerHTML = '';
  tree.innerHTML = '<p class="note">Pick a tree number below.</p>';
  if (!dui) { desc.innerHTML = '<p class="err">Enter a descriptor ID.</p>'; return; }
  const r = await api('/opac/mesh/' + encodeURIComponent(dui));
  if (r.status !== 200) { showErr(desc, r); return; }
  if (!r.body.results || !r.body.results.length) {
    desc.innerHTML = '<p class="note">No descriptor loaded for <code>' +
      esc(dui) + '</code> (absent = an empty answer here, never an error).</p>';
    return;
  }
  let h = '<table>';
  for (const row of r.body.results) {
    h += '<tr><td><code>' + esc(row.dui) + '</code></td><td><b>' +
         esc(row.term) + '</b></td><td>MeSH ' + esc(row.version) + '</td></tr>';
    h += '<tr><td></td><td colspan="2" class="note">tree numbers:</td></tr><tr><td></td><td colspan="2">';
    if (row.tree && row.tree.length) {
      for (const t of row.tree)
        h += '<button class="tn" onclick="tnum(\'' + esc(t) + '\')">' + esc(t) + '</button> ';
    } else { h += '<span class="note">none loaded</span>'; }
    h += '</td></tr>';
  }
  desc.innerHTML = h + '</table>' +
    '<p class="note">Descriptor answer as-of MeSH release ' + esc(r.body.version) + '.</p>';
}
async function tnum(t) {
  const el = document.getElementById('tree');
  el.innerHTML = '<p class="note">Fetching subtree ' + esc(t) + '&#8230;</p>';
  const r = await api('/opac/tree/' + encodeURIComponent(t));
  if (r.status !== 200) { showErr(el, r); return; }
  let h = '<p class="note">root <code>' + esc(r.body.root) + '</code>, as-of MeSH ' +
          esc(r.body.version) + ', ' + r.body.results.length + ' row(s) in this window' +
          (r.body.results.length >= 100 ? ' (server window cap reached)' : '') + ':</p>';
  h += '<table><tr><th>tree no</th><th>dui</th><th>term</th></tr>';
  for (const row of r.body.results.slice(0, 20))
    h += '<tr><td><code>' + esc(row.tree_no) + '</code></td><td><code>' +
         esc(row.dui) + '</code></td><td>' + esc(row.term) + '</td></tr>';
  el.innerHTML = h + '</table>' +
    (r.body.results.length > 20 ? '<p class="note">&#8230;first 20 rows shown of ' +
      r.body.results.length + ' in the window.</p>' : '');
}
async function citation(wid) {
  // Citation view Phase A+B (Dec 18 2026): the projected record with
  // the full verbatim byline, the Tier 1 outbound links (built HERE
  // from the record-carried doi/pmcid/work_id - never invented
  // server-side), and the work's MeSH descriptors as chips back into
  // the descriptor card. Absent = an empty answer, never an error.
  const el = document.getElementById('detail');
  el.innerHTML = '<p class="note">Fetching record <code>' + esc(wid) + '</code>&#8230;</p>';
  const r = await api('/opac/citation/' + encodeURIComponent(wid));
  if (r.status !== 200) { showErr(el, r); return; }
  if (!r.body.results.length) {
    el.innerHTML = '<p class="note">No record loaded for <code>' + esc(wid) +
      '</code> (absent = an empty answer here, never an error).</p>';
    return;
  }
  const c = r.body.results[0];
  let h = '<div class="card"><h2>Citation record</h2>';
  h += '<p><b>' + esc(c.title || '') + '</b></p>';
  h += '<p>' + esc(c.byline || c.first_author || '') + '</p>';
  h += '<p class="note">year: ' + esc(c.year || 'n/a') +
    ' &middot; status: ' + esc(c.indexing_status || '') + '</p>';
  h += '<p class="note">record id: <code>' + esc(c.work_id) + '</code>';
  if (c.doi)
    h += ' &middot; <a href="https://doi.org/' + encodeURIComponent(c.doi) + '">doi</a>';
  if (c.pmcid)
    h += ' &middot; <a href="https://www.ncbi.nlm.nih.gov/pmc/articles/' + encodeURIComponent(c.pmcid) + '/">PMC</a>';
  if (c.work_id.indexOf('PMID_') === 0)
    h += ' &middot; <a href="https://pubmed.ncbi.nlm.nih.gov/' + encodeURIComponent(c.work_id.slice(5)) + '/">PubMed</a>';
  h += '</p>';
  if (c.descriptors && c.descriptors.length) {
    h += '<p>MeSH: ';
    for (const d of c.descriptors)
      h += '<button class="tn" onclick="duiLookup(\'' + esc(d.dui) + '\')">' +
        esc(d.dui) + '</button> ';
    h += '</p>';
  }
  // Outbound citations (Dec 19 2026, the citation-layer slice): the
  // API now carries the work's in-subset cited works (title, year,
  // first_author, enriched server-side; citations_total is the true
  // count, the rendered list is window-bounded for wide bibliographies).
  // Each row links to that work's OWN record card (the recursive
  // browse); a titleless cited work renders its record id, honest,
  // never invented.
  if (c.citations && c.citations.length) {
    h += '<p class="note">cites ' + esc('' + c.citations_total) +
      ' record' + (c.citations_total === 1 ? '' : 's') +
      ' in this corpus:</p>';
    h += '<ul>';
    for (const ct of c.citations)
      h += '<li><a href="#" onclick="event.preventDefault();citation(\'' +
        esc(ct.work_id) + '\')">' + esc(ct.title || ct.work_id) + '</a>' +
        (ct.year ? ' (' + esc(ct.year) + ')' : '') +
        (ct.first_author ? ' &middot; ' + esc(ct.first_author) : '') +
        '</li>';
    h += '</ul>';
    if (c.citations_total > c.citations.length)
      h += '<p class="note">+ ' + (c.citations_total - c.citations.length) +
        ' more not shown (wide bibliography).</p>';
  }
  // Cited-by (Dec 20 2026, the inbound leg's rendering): the API now
  // carries the works that cite this one (the dst_src reverse walk,
  // cited_by_total the true count, the same window bound). The same
  // recursive row idiom as the outbound block; an empty answer
  // renders nothing - the corpus-internal graph, not a metric.
  if (c.cited_by && c.cited_by.length) {
    h += '<p class="note">cited by ' + esc('' + c.cited_by_total) +
      ' record' + (c.cited_by_total === 1 ? '' : 's') +
      ' in this corpus:</p>';
    h += '<ul>';
    for (const cb of c.cited_by)
      h += '<li><a href="#" onclick="event.preventDefault();citation(\'' +
        esc(cb.work_id) + '\')">' + esc(cb.title || cb.work_id) + '</a>' +
        (cb.year ? ' (' + esc(cb.year) + ')' : '') +
        (cb.first_author ? ' &middot; ' + esc(cb.first_author) : '') +
        '</li>';
    h += '</ul>';
    if (c.cited_by_total > c.cited_by.length)
      h += '<p class="note">+ ' + (c.cited_by_total - c.cited_by.length) +
        ' more not shown (wide bibliography).</p>';
  }
  // Tier 3 (Dec 18 2026, the abstracts slice): the record carries
  // abs_ptr (the pointer = the work id) exactly when an abstract is
  // stored; the fetch is ON DEMAND (lazy - the facet never grows),
  // rendered verbatim, escaped.
  if (c.abs_ptr)
    h += '<p><button class="tn" onclick="abstractFetch(\'' + esc(c.work_id) + '\')">abstract</button></p>' +
         '<div id="abs"></div>';
  h += '</div>';
  el.innerHTML = h;
  // Deep links (Dec 19 2026): the viewed record becomes the URL, so the
  // card is always copyable/shareable from the address bar.
  try { history.replaceState(null, '', '?record=' +
      encodeURIComponent(c.work_id)); } catch (e) {}
}
async function abstractFetch(wid) {
  const el = document.getElementById('abs');
  el.innerHTML = '<p class="note">Fetching abstract&#8230;</p>';
  const r = await api('/opac/abstract/' + encodeURIComponent(wid));
  if (r.status !== 200) {
    el.innerHTML = '<p class="err">HTTP ' + esc(r.status) +
      ' &mdash; abstracts are temporarily unavailable.</p>';
    return;
  }
  const t = r.body.abstract || '';
  el.innerHTML = t ? '<p style="white-space:pre-wrap">' + esc(t) + '</p>'
                   : '<p class="note">No abstract stored (an empty answer, never an error).</p>';
}
function duiLookup(dui) {
  document.getElementById('dui').value = dui;
  go();
}
async function facet() {
  const dui = document.getElementById('dui').value.trim();
  const el = document.getElementById('facet');
  if (!dui) { el.innerHTML = '<p class="err">Enter a descriptor ID first.</p>'; return; }
  el.innerHTML = '<p class="note">Fetching facet&#8230;</p>';
  const r = await api('/opac/facet/' + encodeURIComponent(dui));
  if (r.status !== 200) { showErr(el, r); return; }
  let h = '<p class="note">works carrying <code>' + esc(r.body.dui) + '</code> &mdash; ' +
    'population: ' + esc(r.body.status_filter) + ', as-of MeSH ' + esc(r.body.version) +
    ', ' + r.body.results.length + ' in this window' +
    // facet window = 20 (Dec 17 2026 PI ruling: the wire window IS the
    // display set - the server caps the facet at 20)
    (r.body.results.length >= 20 ? ' (server window cap reached)' : '') + '.</p>';
  h += '<table><tr><th>year</th><th>first author</th><th>title</th></tr>';
  // Phase A (Dec 18 2026): the title is the click target for the
  // citation record view; the machine identifier (work_id) stays in
  // the detail card, not the browsing table (the column ruling).
  for (const row of r.body.results.slice(0, 20))
    h += '<tr><td>' + esc(row.year || 'n/a') + '</td><td>' +
         esc(row.first_author || '') + '</td><td><a href="?record=' + encodeURIComponent(row.work_id) +
         '" onclick="event.preventDefault();citation(\'' +
         esc(row.work_id) + '\')">' +
         esc(row.title || '') + '</a></td></tr>';
  el.innerHTML = h + '</table>' +
    (r.body.results.length > 20 ? '<p class="note">&#8230;first 20 rows shown of ' +
      r.body.results.length + ' in the window.</p>' : '');
}

// Deep links (Dec 19 2026, Mark's ruling): opening the page with a
// record URL (?record=PMID_x) loads that citation card directly.
const _sharedRecord = new URLSearchParams(location.search).get('record');
if (_sharedRecord) citation(_sharedRecord);
</script>
</body>
</html>
DEMO_EOF
    chmod 644 /var/www/ils-demo/index.html
    # The Flaming Yak logo: repo file www/flamingyak.png (committed by
    # Mark from the purchased original; copyright transferred to him
    # in full Oct 2 2026, worldwide, per the Scalebranding declaration).
    # Fail loud when the repo lacks it - never a silently unbranded page.
    if [ ! -f www/flamingyak.png ]; then
        echo "90-bouncer: MISSING www/flamingyak.png (run from the repo root; commit the logo file first)" >&2
        exit 1
    fi
    install -m 644 www/flamingyak.png /var/www/ils-demo/flamingyak.png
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
# /var/log/caddy = the access-log sink (fail2ban input, hardening
# increment Nov 30 2026); caddy owns dir + file, AppArmor scopes it.
ReadWritePaths=/var/lib/caddy /var/log/caddy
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
  /var/log/caddy/** rw,
  # demo page (Dec 14 2026): read-only static shell at the root path
  # from /var/www/ils-demo; the unit's ProtectSystem=strict already
  # forbids writes there, this scopes the reads under confinement.
  # BOTH rules required (found live Dec 14, round 3): file_server
  # OPENS THE DIRECTORY to locate index.html - /** covers files
  # beneath but NOT the dir open, and the kernel denied
  # name="/var/www/ils-demo/" (edge answered 403) until the dir rule
  # joined. The /var/lib/caddy/** pattern needs no dir rule only
  # because caddy owns that path; this dir is root-owned.
  /var/www/ils-demo/ r,
  /var/www/ils-demo/** r,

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
    # --- PHASE C CONVERSION (Dec 30 2026, the 97 precedent): the DDNS
    # refresh moves off cron onto the supervised timer class - journal-
    # carried, Persistent, Restart=on-failure (the 96 fleet-timer
    # cadence shape for the */5 cron). ---
    printf '%s\n' '[Unit]' \
'Description=ILS DDNS refresh (one-shot, started by ils-ddns.timer)' \
'' '[Service]' 'Type=oneshot' \
'ExecStart=/usr/local/sbin/ils-ddns.sh' \
'Restart=on-failure' 'RestartSec=10' > /etc/systemd/system/ils-ddns.service
    printf '%s\n' '[Unit]' \
'Description=ILS DDNS timer (every 5 min; Persistent)' \
'' '[Timer]' 'OnCalendar=*:0/5' 'Persistent=true' \
'' '[Install]' 'WantedBy=timers.target' > /etc/systemd/system/ils-ddns.timer
    systemctl daemon-reload
    systemctl enable --now ils-ddns.timer
    # THE CONVERSION'S R1 LINE: the cron.d dies here.
    rm -f /etc/cron.d/ils-ddns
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
    # HTTP/3 (QUIC) note: Caddy advertises alt-svc h3=":443" but external
    # QUIC is unreachable (router forwards TCP 80/443 only, and no 443/udp
    # rule here); clients fall back to h2, benign. See docs/http3-udp443.md
    # for live evidence and the go-plan. RECORD-ONLY as of Dec 1 2026.
    ufw --force enable
    # validate BEFORE arming the service (same env the unit will inject).
    # LIVE LESSON Dec 1 2026: run it AS THE CADDY USER. A root-run
    # validate is confined by the AppArmor profile too (profiles attach
    # to the binary, not the user), and the profile denies
    # CAP_DAC_OVERRIDE/CAP_DAC_READ_SEARCH, so root cannot open the
    # caddy-owned 750 dir / 640 sink the way the service (User=caddy)
    # can - the kernel audit lines proved exactly that capability pair.
    # Running as caddy validates the EXACT DAC context the unit runs
    # under (stricter, not looser). /usr/bin/env carries the secrets
    # past sudo's env policy: the caddy process sees only the two vars,
    # never the env file itself.
    do_ "caddy validate (pre-arm, as caddy)" \
        bash -c "set -a; . $PB_ENV_FILE; set +a; sudo -u caddy env PORKBUN_API_KEY=\"\$PORKBUN_API_KEY\" PORKBUN_API_SECRET_KEY=\"\$PORKBUN_API_SECRET_KEY\" /usr/local/bin/caddy validate --config /etc/caddy/Caddyfile --adapter caddyfile"
    systemctl daemon-reload
    systemctl enable caddy
    systemctl restart caddy
    # --- fail2ban: Caddy JSON access-log jail (public-80/443 hardening
    # increment, Nov 30 2026). Heredoc-staged so the repo owns the exact
    # bytes (same pattern as the Caddyfile/unit/profile). Restart AFTER
    # staging so one restart loads filter + jail; idempotent re-apply. ---
    cat > /etc/fail2ban/filter.d/caddy.conf << 'F2B_FILTER_EOF'
# fail2ban filter: Caddy v2.11.9 JSON access log (90-bouncer.sh slice).
# Line shape grounded against the pinned custom build itself (rehearsal
# sandbox, real binary, real requests): single-line JSON; "ts":<float
# epoch> near line start; "remote_ip":"<addr>" inside the request object
# BEFORE "status":<int>. Only 401/403 count: until Phase 2 every path
# answers 200, so organic traffic cannot trip this filter BY DESIGN.
[Definition]
failregex = ^.*"remote_ip":"<HOST>".*"status":40[13].*$
datepattern = "ts":{EPOCH}
F2B_FILTER_EOF
    cat > /etc/fail2ban/jail.d/ils-caddy.local << 'F2B_JAIL_EOF'
# fail2ban jail: caddy (90-bouncer.sh slice, Nov 30 2026).
# backend=polling is pinned deliberately: the fleet installs with
# --no-install-recommends (no MTA, no python3-pyinotify/python3-systemd
# bindings), and polling makes the backend choice deterministic. ufw is
# the stock banaction: ban = ufw prepend reject from <ip>, unban = ufw
# delete. ignoreip covers loopback, the LAN (hairpin NAT appears as the
# router's LAN IP), and the tailnet CGNAT range. 5 failures in 60s -> 1h.
[caddy]
enabled = true
filter = caddy
logpath = /var/log/caddy/access.log
backend = polling
usedns = no
maxretry = 5
findtime = 60
bantime = 3600
ignoreip = 127.0.0.1/8 ::1 192.168.0.0/24 100.64.0.0/10
banaction = ufw
F2B_JAIL_EOF
    systemctl enable fail2ban
    systemctl restart fail2ban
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
    echo "--- fail2ban caddy jail (expect: 0 banned; local probes are 200s from 127.0.0.1, ignored by design)"
    fail2ban-client status caddy 2>&1 || true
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
    grep -q '@public path /opac/\*' /etc/caddy/Caddyfile
    grep -q "reverse_proxy http://" /etc/caddy/Caddyfile
    grep -q 'handle / {' /etc/caddy/Caddyfile
    grep -q 'root \* /var/www/ils-demo' /etc/caddy/Caddyfile
    grep -q 'respond "Not Found" 404' /etc/caddy/Caddyfile
    grep -q 'handle /flamingyak.png' /etc/caddy/Caddyfile
}
demo_page_ok() {
    test -s /var/www/ils-demo/index.html || return 1
    grep -q "National Library of Medicine" /var/www/ils-demo/index.html || return 1
    # single-line substring: the full phrase "may not reflect NLM"
    # wraps across two lines in the staged HTML source, and line-based
    # grep can never match across the wrap (found live Dec 14 2026 -
    # the apply's own check caught it)
    grep -q "reflect NLM's current data" /var/www/ils-demo/index.html
}
demo_answers_ok() {
    # local SNI probe at the edge: correct SNI + Host via --resolve to
    # loopback; the demo must answer 200 while everything else still
    # 404s (the edge fallback is checked by caddyfile_ok).
    curl -sk -o /dev/null -w '%{http_code}' \
        --resolve "$DDNS_HOST.$FIRST_DOMAIN:443:127.0.0.1" \
        "https://$DDNS_HOST.$FIRST_DOMAIN/" 2>/dev/null | grep -q 200
}
logo_staged_ok() {
    test -s /var/www/ils-demo/flamingyak.png
}
logo_answers_ok() {
    # the logo is the one extra static file the edge serves besides
    # the page and /opac/* - it must answer 200, everything else 404s.
    curl -sk -o /dev/null -w '%{http_code}' \
        --resolve "$DDNS_HOST.$FIRST_DOMAIN:443:127.0.0.1" \
        "https://$DDNS_HOST.$FIRST_DOMAIN/flamingyak.png" 2>/dev/null | grep -q 200
}
caddy_validate_ok() {
    # as caddy, see pre-arm comment: root-run validate cannot DAC-override
    # into the caddy-owned sink under the profile
    bash -c "set -a; . '$PB_ENV_FILE'; set +a; sudo -u caddy env PORKBUN_API_KEY=\"\$PORKBUN_API_KEY\" PORKBUN_API_SECRET_KEY=\"\$PORKBUN_API_SECRET_KEY\" /usr/local/bin/caddy validate --config /etc/caddy/Caddyfile --adapter caddyfile" >/dev/null 2>&1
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
f2b_jail_loaded() { fail2ban-client status caddy >/dev/null 2>&1; }
# f2b_filter_selftest_ok: deterministic in BOTH modes, needs no live
# traffic: two synthetic lines with the EXACT grounded shape (real
# captured access-log lines from the rehearsal run, remote_ip swapped to
# TEST-NET-1 192.0.2.66), one 401 and one 200. TWO assertions on one
# fail2ban-regex -v run (rehearsal fact Nov 30 2026: fail2ban-regex
# counts matches even when the date template gets ZERO hits - a broken
# datepattern still printed "1 matched, 1 missed" while the LIVE jail
# would skip every line as undated, so matched-count alone was blind):
#   1. exactly "1 matched, 1 missed" (failregex drift bites)
#   2. date template hits exactly [2] "ts":{EPOCH} (datepattern drift
#      bites; grep -F keeps the brackets literal)
f2b_filter_selftest_ok() {
    local tmp out rc=0
    tmp=$(mktemp)
    printf '%s\n' \
'{"level":"info","ts":1796084395.1211102,"logger":"http.log.access.log0","msg":"handled request","request":{"remote_ip":"192.0.2.66","remote_port":"40212","client_ip":"192.0.2.66","proto":"HTTP/1.1","method":"GET","host":"opac.flamingyak.com","uri":"/auth","headers":{"User-Agent":["probe"],"Accept":["*/*"]}},"bytes_read":0,"user_id":"","duration":0.000116307,"size":13,"status":401,"resp_headers":{"Server":["Caddy"],"Content-Type":["text/plain; charset=utf-8"]}}' \
'{"level":"info","ts":1796084395.2207532,"logger":"http.log.access.log0","msg":"handled request","request":{"remote_ip":"192.0.2.66","remote_port":"40236","client_ip":"192.0.2.66","proto":"HTTP/1.1","method":"GET","host":"opac.flamingyak.com","uri":"/","headers":{"User-Agent":["probe"],"Accept":["*/*"]}},"bytes_read":0,"user_id":"","duration":0.00002892,"size":2,"status":200,"resp_headers":{"Server":["Caddy"],"Content-Type":["text/plain; charset=utf-8"]}}' \
        > "$tmp"
    out=$(fail2ban-regex -v "$tmp" /etc/fail2ban/filter.d/caddy.conf 2>&1) || true
    printf '%s\n' "$out" | grep -q "1 matched, 1 missed" || rc=1
    printf '%s\n' "$out" | grep -qF '[2] "ts":{EPOCH}' || rc=1
    rm -f "$tmp"
    return "$rc"
}
# f2b_teeth_ok: the teeth check, deliberately MUTATES in both modes:
# ban TEST-NET-1 192.0.2.66, expect the ufw reject rule within ~5s,
# unban, expect it gone within ~5s. Converges to zero firewall delta;
# a broken fail2ban, ufw, or action wiring fails this honestly in
# --check too. (192.0.2.66 is documentation space, never legitimate.)
f2b_teeth_ok() {
    local ip="192.0.2.66" i seen
    fail2ban-client set caddy banip "$ip" >/dev/null 2>&1 || return 1
    seen=""
    for i in 1 2 3 4 5; do
        if ufw status 2>/dev/null | grep -q "$ip"; then seen=1; break; fi
        sleep 1
    done
    if [ -z "$seen" ]; then
        fail2ban-client set caddy unbanip "$ip" >/dev/null 2>&1 || true
        return 1
    fi
    fail2ban-client set caddy unbanip "$ip" >/dev/null 2>&1 || return 1
    for i in 1 2 3 4 5; do
        ufw status 2>/dev/null | grep -q "$ip" || return 0
        sleep 1
    done
    return 1
}
# f2b_organic_autoban_ok (item 10, Dec 2 2026): the DAEMON path, the half
# the teeth check never covered. Teeth bans via fail2ban-client banip (an
# operator command); this check never touches banip: it appends 5 real-
# shaped 401 access-log lines (the exact grounded JSON shape; distinct
# real epochs - rehearsal fact: identical-ts lines collapse to one
# failure) to the LIVE /var/log/caddy/access.log (caddy:caddy 640, root
# appends; O_APPEND, rotation-safe), and the ONLY way the ufw reject can
# appear is the jail itself: polling backend reads, filter matches,
# failure counter reaches maxretry=5 inside findtime=60, banaction fires.
# Rehearsed end to end against fail2ban 1.1.0 from source with the exact
# filter + jail semantics (dummy-action stand-in): auto-ban fired ~2s
# after append. Residual failure count for this IP from a prior run
# still inside findtime only makes the ban trip sooner; the assertion is
# "banned after the lines", never "exactly on the 5th". Deliberately
# mutates in BOTH modes (teeth discipline) and converges to zero: unban
# asserted, rule gone asserted. 192.0.2.67 is documentation space, never
# legitimate, and deliberately NOT the teeth check's 192.0.2.66 so the
# two drills cannot contaminate each other's per-IP state.
f2b_organic_autoban_ok() {
    local ip="192.0.2.67" i t seen
    for i in 1 2 3 4 5; do
        t="$(date +%s).${i}001000"
        printf '{"level":"info","ts":%s,"logger":"http.log.access.log0","msg":"handled request","request":{"remote_ip":"%s","remote_port":"40212","client_ip":"%s","proto":"HTTP/1.1","method":"GET","host":"opac.flamingyak.com","uri":"/auth","headers":{"User-Agent":["probe"],"Accept":["*/*"]}},"bytes_read":0,"user_id":"","duration":0.000116307,"size":13,"status":401,"resp_headers":{"Server":["Caddy"],"Content-Type":["text/plain; charset=utf-8"]}}\n' "$t" "$ip" "$ip" >> /var/log/caddy/access.log
    done
    seen=""
    for i in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do
        ufw status 2>/dev/null | grep -q "$ip" && { seen=1; break; }
        sleep 1
    done
    if [ -z "$seen" ]; then
        fail2ban-client set caddy unbanip "$ip" >/dev/null 2>&1 || true
        return 1
    fi
    fail2ban-client set caddy unbanip "$ip" >/dev/null 2>&1 || return 1
    for i in 1 2 3 4 5; do
        ufw status 2>/dev/null | grep -q "$ip" || return 0
        sleep 1
    done
    return 1
}
# f2b_ban_outranks_allows_ok (item 10, Dec 2 2026): the ORDER half. The
# teeth check proves banip adds a ufw rule and unban removes it; it never
# proves the rule WINS. ufw evaluates before.rules first (lo and
# ESTABLISHED always pass - which is why a self-vantage curl can never
# observe a block, and why an attacker's already-established connection
# survives a ban, both ufw design), then the user chain in order; the ufw
# action PREPENDS the reject, so it must sit at a LOWER numbered
# position than every allow it competes with: the WAN 443 allow (the
# public attacker path) and the tailscale0 interface allow (present in
# the user chain but SHADOWED for real tailnet traffic: tailscaled's
# ts-input chain accepts tailscale0 packets before any ufw chain, live
# finding Dec 2 2026 from the first drill run - the tailnet trust
# boundary is enforced by tailscaled, not ufw). This check asserts that
# order in the LIVE kernel
# listing while a TEST-NET-1 ban stands, then converges to zero.
# 192.0.2.69: documentation space, never legitimate, distinct from teeth
# .66 and organic .67 so the three checks cannot contaminate each
# other's per-IP state. The sed positions are bracket numbers from
# `ufw status numbered` (evaluation order), not output line numbers; the
# v6 twins carry a (v6) suffix the anchored patterns deliberately miss.
f2b_ban_outranks_allows_ok() {
    local ip="192.0.2.69" i num rej wan443 tnet
    fail2ban-client set caddy banip "$ip" >/dev/null 2>&1 || return 1
    num=""
    for i in 1 2 3 4 5; do
        ufw status 2>/dev/null | grep -q "$ip" && { num="$(ufw status numbered 2>/dev/null)"; break; }
        sleep 1
    done
    if [ -z "$num" ]; then
        fail2ban-client set caddy unbanip "$ip" >/dev/null 2>&1 || true
        return 1
    fi
    rej=$(printf '%s\n' "$num" | sed -n "s/^\[ *\([0-9]\+\)\].*REJECT IN.*$ip.*/\1/p" | head -1)
    wan443=$(printf '%s\n' "$num" | sed -n "s/^\[ *\([0-9]\+\)\] 443\/tcp *ALLOW IN.*/\1/p" | head -1)
    tnet=$(printf '%s\n' "$num" | sed -n "s/^\[ *\([0-9]\+\)\].*on tailscale0 *ALLOW IN.*/\1/p" | head -1)
    fail2ban-client set caddy unbanip "$ip" >/dev/null 2>&1 || return 1
    [ -n "$rej" ] && [ -n "$wan443" ] && [ -n "$tnet" ] || return 1
    [ "$rej" -lt "$wan443" ] && [ "$rej" -lt "$tnet" ] || return 1
    for i in 1 2 3 4 5; do
        ufw status 2>/dev/null | grep -q "$ip" || return 0
        sleep 1
    done
    return 1
}
# f2b_drill_evidence_ok: the live-fire drill's record (95-fail2ban-drill.sh
# writes /var/log/ils/f2b-drill.txt). Crash-drill precedent (85-drill.sh):
# until the drill has actually run once, this check honestly drifts.
f2b_drill_evidence_ok() {
    grep -q "MATCH: jail ban blocks the vantage" /var/log/ils/f2b-drill.txt 2>/dev/null
}
tls_probe_ok() { # cert chain verifies against system CAs; --resolve avoids NAT hairpin
    local d="$1" attempt
    # Demo slice (Dec 14 2026): "/" now answers the demo shell (200),
    # so the boundary assertion moved with it. The TLS chain is proven
    # by the fetch itself (curl -sS, no -k: a bad chain fails the
    # fetch and the needle never sees output); "/" must carry the demo
    # (single-line needle, the title line); and the route boundary is
    # asserted on the STAFF path, which must still answer the edge
    # 404 at every name - the actual security boundary (no WAN path
    # to authenticated surfaces), harder evidence than the old
    # trivial "/" 404.
    #
    # TRANSIENT-FLAKE POLICY (found live Dec 14/15, the demo saga's
    # closing lesson): this probe passed in an apply and DRIFTed in
    # the check 10 s later, while steady-state re-probes (3x both
    # legs, both domains) were all green - the failure class is a
    # transient under the rapid loopback handshake burst of an
    # apply-then-check sequence, not an outage. ONE retry separates
    # the classes honestly: a real outage fails EVERY attempt and
    # still DRIFTs; a transient passes the second attempt and no
    # longer false-alarms on routine --check runs.
    # AMENDED Dec 16 2026 (live fact, 21:49 apply): the flake can beat
    # the one-retry policy - both attempts failed fast (right after the
    # ufw rule re-assertion of the same apply) while BOTH legs were
    # green in steady state one minute later (demo needle x2, staff
    # boundary 404). Widened to three attempts, 2s apart: a real
    # outage still fails every attempt; a transient cannot outlast 5+
    # seconds of steady state.
    for attempt in 1 2 3; do
        if curl -sS --max-time 15 --resolve "$DDNS_HOST.$d:443:127.0.0.1" "https://$DDNS_HOST.$d/" 2>/dev/null \
            | grep -q "meshgraph demo" \
        && curl -sS --max-time 15 --resolve "$DDNS_HOST.$d:443:127.0.0.1" "https://$DDNS_HOST.$d/staff/space/citation/count" 2>/dev/null \
            | grep -q "Not Found"; then
            return 0
        fi
        [ "$attempt" -eq 3 ] || sleep 2
    done
    return 1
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
do_ "demo page staged with NLM acknowledgment + disclosure" demo_page_ok
do_ "demo page answers 200 over TLS at the edge (local SNI probe)" demo_answers_ok
do_ "Flaming Yak logo staged" logo_staged_ok
do_ "logo answers 200 over TLS at the edge" logo_answers_ok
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
do_ "DDNS timer enabled (*/5, Persistent)" systemctl is-enabled ils-ddns.timer
do_ "DDNS timer active" systemctl is-active ils-ddns.timer
do_ "DDNS service carries crash supervision" grep -q "Restart=on-failure" /etc/systemd/system/ils-ddns.service
do_ "THE CONVERSION: the DDNS cron.d is GONE (Phase C R1)" test ! -e /etc/cron.d/ils-ddns
do_ "ddns log fresh (cron alive)" ddns_fresh_ok
# ufw flush transient (live Dec 16 + Dec 20 2026, measured not
# assumed): the arming block's `ufw --force enable` flushes and
# rebuilds the ruleset even on an idempotent re-apply, and the
# checks' loopback handshake burst can land inside the reload
# tail - the .org probe failed 10 s past a green apply; all three
# names green in steady state, the .org handshake perfect (real
# LE cert, TLSv1.3, OpenSSL-verified). NOT another retry widening
# (the 3x2s policy was already beaten live): the settle instead,
# apply mode only - --check runs are already steady state.
if [[ "$MODE" == "apply" ]]; then sleep 10; fi
for d in $DOMAINS; do
    do_ "$DDNS_HOST.$d TLS termination probe (real cert, local resolve)" tls_probe_ok "$d"
done

# fail2ban caddy jail (hardening increment, Nov 30 2026): staged config,
# live service, loaded jail, live access log, filter self-test against
# synthetic grounded lines, the teeth round-trip (the one check that
# intentionally mutates the firewall - it always converges to zero), the
# organic auto-ban drill (item 10: real log lines drive the daemon to a
# ban with no operator command), the kernel-order check (item 10: the
# reject outranks the WAN + tailnet allows while it stands), and the
# live-fire drill evidence (item 10: a real vantage connection died
# inside a ban window and recovered after unban; 95-fail2ban-drill.sh).
do_ "fail2ban installed" dpkg -s fail2ban
do_ "caddy filter staged (filter.d/caddy.conf)" test -f /etc/fail2ban/filter.d/caddy.conf
do_ "caddy jail staged (jail.d/ils-caddy.local)" test -f /etc/fail2ban/jail.d/ils-caddy.local
do_ "fail2ban service enabled" systemctl is-enabled fail2ban
do_ "fail2ban service active" systemctl is-active fail2ban
do_ "caddy jail loaded (fail2ban-client status)" f2b_jail_loaded
do_ "access log live (caddy writing /var/log/caddy/access.log)" bash -c "test -s /var/log/caddy/access.log"
do_ "filter self-test (synthetic 401 matches, 200 misses)" f2b_filter_selftest_ok
do_ "jail teeth (ban -> ufw rule -> unban -> gone, TEST-NET-1)" f2b_teeth_ok
do_ "jail auto-bans organically (5 live log lines -> ban, TEST-NET-1 .67)" f2b_organic_autoban_ok
do_ "ban outranks every allow (live kernel order, TEST-NET-1 .69)" f2b_ban_outranks_allows_ok
do_ "fail2ban drill evidence (live-fire blocking proof ran once)" f2b_drill_evidence_ok

finish
