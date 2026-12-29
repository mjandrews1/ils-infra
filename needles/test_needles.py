"""needles tests (item 24, N1+N2) - the fake-harness pattern: a fake
mupip (fixture outputs), a fake yottadb module, a fixture gld. The
pre-arm validation pastes (Dec 29) confirmed the LIVE shapes: binary
gld -> glob path, TRUE/FALSE mupip lines, ^erm unprojected.
"""

import os
import sys
import tempfile
import types

REPO_ROOT = os.path.dirname(
    os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
TOOLS_PATH = os.path.join(REPO_ROOT, "ils", "tools")
if os.path.isdir(TOOLS_PATH):
    sys.path.insert(0, TOOLS_PATH)
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

import needles  # noqa: E402

RESULTS = {"pass": 0, "fail": 0}

GLD_FIXTURE = """
REGION	DEFAULT	SEG=DEFAULT	JOURNAL=(BEFORE,filename="/var/lib/yottadb/ols/DEFAULT.mjl")
REGION	erm	SEG=erm	JOURNAL=(filename="/var/lib/yottadb/ols/erm.mjl")
"""

# Fixtures in the LIVE format (validated Dec 29 by the pre-arm paste:
# the real mupip journal show carries TRUE/FALSE values on both census
# lines, plus the NOBEFORE header - the verdict: before-imaging stays
# DISABLED per the Dec 24 ruling; the crash flag is what the needle
# reads).
MJL_CLEAN = """Journal file name       /var/lib/yottadb/ols/erm.mjl
 Before-image journal                     DISABLED
 Crash                                       FALSE
 Recover interrupted                         FALSE
 Journal file encrypted                      FALSE
"""

MJL_CRASHED = """Journal file name       /var/lib/yottadb/ols/erm.mjl
 Before-image journal                     DISABLED
 Crash                                       TRUE
 Recover interrupted                         FALSE
"""

MJL_INTERRUPTED = """Journal file name       /var/lib/yottadb/ols/erm.mjl
 Before-image journal                     DISABLED
 Crash                                       FALSE
 Recover interrupted                         TRUE
"""


def _stage():
    d = tempfile.mkdtemp()
    needles.TEXTFILE = d
    needles.OUT = os.path.join(d, "ils_needles.prom")
    gld = os.path.join(d, "ils.gld")
    with open(gld, "w") as f:
        f.write(GLD_FIXTURE)
    needles.GLD = gld
    needles.INSTANCE_DIR = d
    return d


def _read_out():
    with open(needles.OUT) as f:
        return f.read()


def test_01_gld_parse_finds_regions_and_journals():
    _stage()
    j = needles.journals_from_gld(needles.GLD)
    assert j == {"DEFAULT": "/var/lib/yottadb/ols/DEFAULT.mjl",
                 "erm": "/var/lib/yottadb/ols/erm.mjl"}


def test_02_gld_fallback_globs_mjl():
    d = _stage()
    needles.GLD = os.path.join(d, "missing.gld")   # unparseable
    for n in ("erm.mjl", "DEFAULT.mjl"):
        open(os.path.join(d, n), "w").close()
    j = needles.journals_from_gld(needles.GLD)
    assert set(j) == {"erm", "DEFAULT"}


def test_02b_rotated_journals_excluded_from_the_sweep():
    # The pre-arm paste found them: <region>.mjl_<timestamp> rotations
    # live beside the current journals; an old rotation's state is not
    # the live region's state - sweeping it could RED-falsely.
    d = _stage()
    needles.GLD = os.path.join(d, "missing.gld")
    for n in ("erm.mjl", "erm.mjl_2026363023001",
              "circ.mjl", "circ.mjl_2026363023001"):
        open(os.path.join(d, n), "w").close()
    j = needles.journals_from_gld(needles.GLD)
    assert set(j) == {"erm", "circ"}


def test_03_crash_parse_clean_and_crashed():
    assert needles.parse_crash(MJL_CLEAN) == (0, 0)
    assert needles.parse_crash(MJL_CRASHED) == (1, 0)
    assert needles.parse_crash(MJL_INTERRUPTED) == (0, 1)
    c, i = needles.parse_crash("totally unexpected shape")
    assert c is None and i is None, "surprise is None, never silent 0"


def test_04_n1_emits_per_region_metrics():
    _stage()
    needles.CANARY_REGIONS = ()      # isolate N1

    def fake_run(cmd, **kw):
        j = cmd[-1]
        out = MJL_CRASHED if "erm" in j else MJL_CLEAN
        return types.SimpleNamespace(stdout=out)
    real_run = needles.subprocess.run
    needles.subprocess.run = fake_run
    needles.os.environ["ydb_dist"] = "/opt/yottadb"
    try:
        lines, ok = needles.run_n1()
    finally:
        needles.subprocess.run = real_run
    assert ok
    assert ('meshgraph_jnl_crash{region="erm"} 1' in lines)
    assert ('meshgraph_jnl_crash{region="DEFAULT"} 0' in lines)


def test_05_n1_unknown_shape_is_honest():
    _stage()
    needles.CANARY_REGIONS = ()

    def fake_run(cmd, **kw):
        return types.SimpleNamespace(stdout="novel mupip header v99")
    real_run = needles.subprocess.run
    needles.subprocess.run = fake_run
    try:
        lines, ok = needles.run_n1()
    finally:
        needles.subprocess.run = real_run
    assert ok
    assert any('state="unknown"' in ln for ln in lines)


def test_06_n2_canary_write_and_age():
    _stage()
    needles.CANARY_REGIONS = ("erm",)
    store = {}
    fake = types.ModuleType("yottadb")
    fake.set = lambda g, s, v: store.__setitem__(s, v)
    fake.get = lambda g, s: store.get(s)
    sys.modules["yottadb"] = fake
    try:
        lines, ok = needles.run_n2()
    finally:
        del sys.modules["yottadb"]
    assert ok
    assert len(lines) == 1
    name, val = lines[0].rsplit(" ", 1)
    assert 'region="erm"' in name and int(val) == 0


def test_07_n2_write_failure_is_visible_minus_one():
    _stage()
    needles.CANARY_REGIONS = ("erm",)
    fake = types.ModuleType("yottadb")

    def boom(g, s, v):
        raise RuntimeError("REQRECOV: database requires recovery")
    fake.set = boom
    fake.get = lambda g, s: None
    sys.modules["yottadb"] = fake
    try:
        lines, ok = needles.run_n2()
    finally:
        del sys.modules["yottadb"]
    assert ok
    assert lines == ['meshgraph_canary_age{region="erm"} -1'], (
        "the writer-blocking class lands visibly, never silently")


def test_08_main_writes_prom_atomically_with_success():
    d = _stage()
    needles.CANARY_REGIONS = ("erm",)

    def fake_run(cmd, **kw):
        return types.SimpleNamespace(stdout=MJL_CLEAN)
    fake = types.ModuleType("yottadb")
    fake.set = lambda g, s, v: None
    fake.get = lambda g, s: str(int(needles.time.time()))
    needles.subprocess.run = fake_run
    sys.modules["yottadb"] = fake
    try:
        rc = needles.main()
    finally:
        del sys.modules["yottadb"]
    assert rc == 0
    body = _read_out()
    assert "meshgraph_needles_success 1" in body
    assert 'meshgraph_jnl_crash{region="erm"} 0' in body
    assert "meshgraph_needles_ts " in body
    assert not os.path.exists(needles.OUT + ".tmp")


def test_09_total_failure_writes_honest_fallback():
    d = _stage()
    needles.GLD = os.path.join(d, "nothing.gld")
    needles.INSTANCE_DIR = d                # no .mjl files either
    needles.CANARY_REGIONS = ()
    rc = needles.main()
    assert rc == 1
    assert "meshgraph_needles_success 0" in _read_out()


def test_10_n2_only_still_succeeds_without_journals():
    d = _stage()
    needles.GLD = os.path.join(d, "nothing.gld")
    needles.CANARY_REGIONS = ("erm",)
    fake = types.ModuleType("yottadb")
    fake.set = lambda g, s, v: None
    fake.get = lambda g, s: str(int(needles.time.time()))
    sys.modules["yottadb"] = fake
    try:
        rc = needles.main()
    finally:
        del sys.modules["yottadb"]
    assert rc == 0
    assert 'meshgraph_canary_age{region="erm"}' in _read_out()


def main():
    for name, fn in sorted(globals().items()):
        if name.startswith("test_") and callable(fn):
            try:
                fn()
                RESULTS["pass"] += 1
                print("PASS %s" % name)
            except AssertionError as exc:
                RESULTS["fail"] += 1
                print("FAIL %s: %s" % (name, exc))
    print("\n%d passed, %d failed" % (RESULTS["pass"], RESULTS["fail"]))
    return 1 if RESULTS["fail"] else 0


if __name__ == "__main__":
    sys.exit(main())
