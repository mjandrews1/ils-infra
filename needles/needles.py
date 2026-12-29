"""ils/tools/needles.py - N1 crash-flag sweep + N2 canary write (item 24,
the jobs-census needles; authored Dec 29 2026 per docs/jobs-census.md).

THE MOTIVATING INCIDENT (Dec 24): the entity region sat in Crash TRUE
journal state for 26 hours while every green check stayed honestly
green - nothing asked the engine whether it could take a write. These
two needles close that class at the probe cycle (minute-class), not
at the next load.

N1 (crash-flag sweep): for each region journal, run
  mupip journal -show -forward <journal>
and parse the Crash / Recover-interrupted lines. READS THE FILE ONLY,
never opens the region (proven Dec 24: SHOW works on a crashed
journal). Emits meshgraph_jnl_crash{region} 0/1.

N2 (canary write): yset ^erm("canary","ts") = <epoch> per writable
region (erm first) - the engine proves it can accept work by actually
accepting a piece of work. The write rides the M triggers like any
write, which is the point. Emits meshgraph_canary_age{region} (seconds
since the last success). PRE-ARM GATE PASSED Dec 29 (the live paste):
the sync daemon's globals are ^entity ^issn ^load ^meshEdge ^suc
^syncCtl ^syncState ^zchg ^zchgSeq - ^erm is NOT projected.

FAILURE CONTRACT (the fleet's probe pattern): the payload owns
ils_needles.prom atomically (write .tmp, rename - the textfile
collector never reads a half-written file); any failure leaves ONE
honest fallback block, never a partial metric file, never silence.
Env (provided by the wrapper, the pForth probe pattern):
ydb_dist, ydb_gbldir.

Moves to meshgraph-ils ils/tools/ at the repo touch. Tests:
test_needles.py (fake mupip, fake ydb - the fake-harness pattern).
"""

import os
import re
import subprocess
import sys
import time

TEXTFILE = os.environ.get(
    "ILS_TEXTFILE",
    "/var/lib/prometheus-node-exporter/textfile")
OUT = os.path.join(TEXTFILE, "ils_needles.prom")
GLD = os.environ.get("ydb_gbldir", "/var/lib/yottadb/ols/ils.gld")
INSTANCE_DIR = os.path.dirname(GLD)
# Writable regions for the canary (census: "erm first; extend per
# region as warranted"). N1 sweeps ALL journals it can find; N2 writes
# only the regions named here.
CANARY_REGIONS = ("erm",)
CANARY_GLOBAL = "^erm"
CANARY_SUBS = ("canary", "ts")
CANARY_MAX_AGE = 120   # > 2x the minute probe cadence = RED
FALLBACK = (
    "# HELP meshgraph_needles_success 1 when the needles payload ran"
    " to completion.\n"
    "# TYPE meshgraph_needles_success gauge\n"
    "meshgraph_needles_success 0\n")


def _fallback(reason):
    """One honest block, never a partial file (the failure contract)."""
    _write(FALLBACK)
    print("needles: FAIL %s" % reason, file=sys.stderr)
    return 1


def _write(body):
    os.makedirs(TEXTFILE, exist_ok=True)
    tmp = OUT + ".tmp"
    with open(tmp, "w") as f:
        f.write(body)
    os.replace(tmp, OUT)     # atomic: the collector never sees halves


def journals_from_gld(gld_path):
    """Region -> journal file. The gld is BINARY (found live Dec 29:
    the pre-arm paste showed binary bytes, so the tolerant text parse
    never matches on this instance and the glob below is the live
    path; the text shapes stay for instances that do carry text glds).
    Globs the instance dir for CURRENT journals ONLY - endswith,
    because rotated journals (<region>.mjl_<timestamp>) live beside
    them and an old rotation's state is not the live region's state
    (a rotated journal could RED-falsely)."""
    found = {}
    try:
        with open(gld_path) as f:
            text = f.read()
        for m in re.finditer(
                r'(?:REGION|region)\s+(\S+)[^\n]*?JOURNAL[^\n]*?'
                r'FILENAME\s*=\s*"([^"]+)"', text):
            found[m.group(1)] = m.group(2)
        if not found:      # second shape: journal file named inline
            for m in re.finditer(
                    r'(?:REGION|region)\s+(\S+)[^\n]*?'
                    r'"([^"]*\.mjl[^"]*)"', text):
                found[m.group(1)] = m.group(2)
    except OSError:
        pass
    if not found:
        try:
            names = os.listdir(INSTANCE_DIR)
        except OSError:
            names = []
        for p in sorted(os.path.join(INSTANCE_DIR, f)
                        for f in names if f.endswith(".mjl")):
            found.setdefault(os.path.basename(p)[:-4], p)
    return found


def parse_crash(text):
    """The two census lines. A truthy Crash or a Recover-interrupted
    marker is a TRUE; anything else (including parse surprise) is
    honestly reported as unknown, never silently 0. LIVE SHAPE
    (validated Dec 29 by the pre-arm paste): both lines carry
    TRUE/FALSE values."""
    crash = None
    interrupted = None
    for line in text.splitlines():
        if re.match(r"\s*Crash\b", line):
            truthy = re.search(
                r"\b(TRUE|YES|1)\b", line, re.IGNORECASE)
            crash = 1 if truthy else 0
        if "Recover interrupted" in line:
            # CATCH #16 (rehearsal, Dec 29): the line ALWAYS exists in
            # real output with a truth value - an unconditional flag
            # here would RED every clean region on the live guest.
            truthy = re.search(r"\b(YES|TRUE|1)\b", line,
                               re.IGNORECASE)
            interrupted = 1 if truthy else 0
    return crash, interrupted


def run_n1():
    """The crash-flag sweep. Returns (metrics_lines, ok)."""
    lines = []
    journals = journals_from_gld(GLD)
    if not journals:
        return lines, False
    ydb = os.path.join(os.environ.get("ydb_dist", ""), "mupip")
    for region, journal in sorted(journals.items()):
        try:
            r = subprocess.run(
                [ydb, "journal", "-show", "-forward", journal],
                capture_output=True, text=True, timeout=60)
            crash, interrupted = parse_crash(r.stdout or "")
            if crash is None and interrupted is None:
                # Unknown output shape: parse surprise is HONEST and
                # labeled, never a silent 0 (measure, don't assume)
                # - and never a crash claim either: the region's
                # state label tells the reader the sweep could not
                # parse this region.
                lines.append('meshgraph_jnl_crash{region="%s",'
                             'state="unknown"} 0' % region)
                continue
            val = 1 if (crash == 1 or interrupted == 1) else 0
            lines.append('meshgraph_jnl_crash{region="%s"} %d'
                          % (region, val))
        except (OSError, subprocess.TimeoutExpired):
            lines.append('meshgraph_jnl_crash{region="%s",'
                         'state="unreadable"} 0' % region)
    return lines, True


def run_n2():
    """The canary write. Returns (metrics_lines, ok). The yottadb
    import is lazy: N1 must work where the binding is absent."""
    lines = []
    try:
        import yottadb
    except ImportError:
        return lines, False
    now = int(time.time())
    for region in CANARY_REGIONS:
        try:
            yottadb.set(CANARY_GLOBAL, CANARY_SUBS, str(now))
            back = yottadb.get(CANARY_GLOBAL, CANARY_SUBS)
            age = now - int(back) if back else -1
            lines.append('meshgraph_canary_age{region="%s"} %d'
                         % (region, age))
        except Exception as exc:      # ydb error, REQRECOV, ENOSPC...
            # THE POINT: a writer-blocking failure lands here, age -1,
            # visibly - the exact class the incident hid for 26h.
            lines.append('meshgraph_canary_age{region="%s"} -1'
                         % region)
            print("needles: canary write failed (%s): %s"
                  % (region, exc), file=sys.stderr)
    return lines, True


def main():
    t0 = time.time()
    n1_lines, n1_ok = run_n1()
    n2_lines, n2_ok = run_n2()
    if not n1_ok and not n2_lines:
        return _fallback("no journals found and no canary regions")
    body = (
        "# HELP meshgraph_needles_success 1 when the needles payload"
        " ran to completion.\n"
        "# TYPE meshgraph_needles_success gauge\n"
        "meshgraph_needles_success %d\n"
        "# HELP meshgraph_jnl_crash 1 when the region journal shows"
        " crash/interrupted state (mupip journal -show, read-only).\n"
        "# TYPE meshgraph_jnl_crash gauge\n"
        "# HELP meshgraph_canary_age Seconds since the last successful"
        " canary write; -1 = write failed (the writer-blocking class).\n"
        "# TYPE meshgraph_canary_age gauge\n"
        "# HELP meshgraph_needles_ts Unix seconds of the last needles"
        " run.\n"
        "# TYPE meshgraph_needles_ts gauge\n"
        "meshgraph_needles_ts %d\n"
        % (1 if (n1_ok and n2_ok) else 0, int(t0)))
    body += "\n".join(n1_lines + n2_lines) + "\n"
    _write(body)
    return 0


if __name__ == "__main__":
    sys.exit(main())
