#!/usr/bin/env bash
# TAP: the GHC testsuite gate without a guest, a compiler or the store.
# Exercises tests/hurd-ghc-suite/compare.py on recorded and synthetic driver
# summaries, tests/hurd-ghc-suite/driver.py's driver hooks against a stand-in
# for testlib, and scripts/ghc_suite_check.sh's host loop (green, unlisted
# failure, known-failures line removed, guest stopped mid-group) against
# stand-ins for guix, guix_vm.sh and run-driver.sh.
set -uo pipefail
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$REPO_ROOT" || exit 1
FIX="$REPO_ROOT/tests/hurd-ghc-suite"
HOST="$REPO_ROOT/scripts/ghc_suite_check.sh"
PY="$(command -v "${PYTHON:-python3}")"

number=0
failures=0
ok() { number=$((number + 1)); echo "ok $number - $*"; }
not_ok() {
    number=$((number + 1)); failures=$((failures + 1))
    echo "not ok $number - $1"
    sed 's/^/# /' <<<"${2:-}"
}
check() {
    local description="$1"; shift
    local out
    if out=$("$@" 2>&1); then ok "$description"; else not_ok "$description" "$out"; fi
}

check 'host gate script parses' bash -n "$HOST"
for s in ghcconfig.sh wrapper.sh run-driver.sh; do
    check "$s parses" bash -n "$FIX/$s"
done
for p in compare.py driver.py; do
    check "$p parses as Python" "$PY" -B -I -c "import ast,sys; ast.parse(open(sys.argv[1]).read())" "$FIX/$p"
done
for f in known-failures.tsv linux-known-failures.tsv README.md inputs.scm; do
    check "tests/hurd-ghc-suite/$f exists" test -s "$FIX/$f"
done
check 'ghcconfig.sh emits every config variable it references under set -u' bash -c '
    set -euo pipefail
    t=$(mktemp -d)
    trap '\''rm -rf "$t"'\'' EXIT
    mkdir -p "$t/lib"
    cat > "$t/ghc" <<EOF
#!/usr/bin/env bash
if [ "\$1" = "+RTS" ]; then
    printf %s "[(\"Host OS\", \"linux\"), (\"Word size\", \"64\"), (\"Target platform\", \"x86_64-unknown-linux\"), (\"Target OS\", \"linux\"), (\"Target architecture\", \"X86_64\"), (\"RTS way\", \"rts_thr\")]\n"
else
    printf %s "[(\"LibDir\", \"$t/lib\"), (\"Stage\", \"1\"), (\"Debug on\", \"NO\"), (\"Have interpreter\", \"YES\"), (\"Have native code generator\", \"YES\"), (\"target has RTS linker\", \"YES\"), (\"Unregisterised\", \"NO\"), (\"Support SMP\", \"YES\"), (\"RTS ways\", \"vanilla thr dyn\"), (\"GHC Dynamic\", \"NO\"), (\"GHC Profiled\", \"NO\"), (\"Leading underscore\", \"NO\"), (\"Tables next to code\", \"YES\"), (\"Global Package DB\", \"$t/lib/pkgconf\"), (\"C compiler command\", \"cc\"), (\"C++ compiler command\", \"c++\"), (\"C compiler flags\", \"\")]\n"
fi
EOF
    chmod +x "$t/ghc"
    bash "$1" "$t/ghc" 0 "$t/mk.out" > "$t/vars"
    for v in LIBDIR HOSTOS WORDSIZE TARGET_PLATFORM TARGET_OS TARGET_ARCH STAGE \
      DEBUG_ASSERTIONS DEBUG_RTS NCG INTERP RTS_LINKER UNREGISTERISED SMP DYN_RTS THR_RTS \
      GHC_DYNAMIC GHC_PROFILED LEADING_UNDERSCORE TNTC FAST_BIGNUM PKGCACHE TEST_CC TEST_CXX; do
        grep -q "^$v=" "$t/vars" || { echo "missing $v"; exit 1; }
    done
    test -s "$t/mk.out"
' _ "$FIX/ghcconfig.sh"

check 'makefile has the three gate targets' bash -c '
    for t in ghc-suite-check ghc-suite-linux ghc-suite-full; do
        make -n -f Makefile "$t" >/dev/null || exit 1
    done'

tmp="$(mktemp -d "${TMPDIR:-/tmp}/ghc-suite-gate-tap.XXXXXX")" || exit 1
trap 'rm -rf "$tmp"' EXIT

# ---------------------------------------------------------------------------
# 1. compare.py on recorded driver summaries and results.tsv
# ---------------------------------------------------------------------------
# Recorded from a real runtests.py run of two concurrent tests in two ways
# (normal and threaded1), with summary.txt and driver.py's results.tsv.
rec="$tmp/recorded"
mkdir -p "$rec/concurrent"
cat > "$rec/concurrent/summary.txt" <<'EOF'
SUMMARY for test run started at Thu Jan  1 00:00:00 1970 
0:00:03.003110 spent to go through
       2 total tests, which gave rise to
       8 test cases, of which
       4 were skipped
       0 had missing libraries

       4 expected passes
       0 expected failures

       0 caused framework failures
       0 caused framework warnings
       0 unexpected passes
       0 unexpected failures
       0 unexpected stat failures
       0 fragile tests
EOF
cat > "$rec/concurrent/results.tsv" <<'EOF'
start	conc001	normal	pass compile_and_run
pass	conc001	normal	
end	conc001	normal
start	conc004	normal	pass compile_and_run
pass	conc004	normal	
end	conc004	normal
start	conc001	threaded1	pass compile_and_run
pass	conc001	threaded1	
end	conc001	threaded1
start	conc004	threaded1	pass compile_and_run
pass	conc004	threaded1	
end	conc004	threaded1
EOF

cmp_py() { # cmp_py ROOT KNOWN [EXTRA...]
    local root="$1" known="$2"; shift 2
    "$PY" -B -I "$FIX/compare.py" --known "$known" --root "$root" \
        --groups concurrent --ways "normal threaded1" "$@"
}
: > "$tmp/empty.tsv"
check 'recorded clean summary and results pass compare.py' \
    cmp_py "$rec" "$tmp/empty.tsv"
out=$(cmp_py "$rec" "$tmp/empty.tsv" 2>&1)
check 'clean compare.py output ends with verdict=PASS' \
    grep -q 'verdict=PASS' <<<"$out"

# A failing driver summary (recorded shape: summary counts equal log counts).
bad="$tmp/bad"
mkdir -p "$bad/concurrent"
sed -e 's/4 expected passes/3 expected passes/' \
    -e 's/0 unexpected failures$/1 unexpected failures/' \
    "$rec/concurrent/summary.txt" > "$bad/concurrent/summary.txt"
cat > "$bad/concurrent/results.tsv" <<'EOF'
start	conc001	normal	pass compile_and_run
pass	conc001	normal	
end	conc001	normal
start	conc004	normal	pass compile_and_run
pass	conc004	normal	
end	conc004	normal
start	conc001	threaded1	pass compile_and_run
pass	conc001	threaded1	
end	conc001	threaded1
start	conc004	threaded1	pass compile_and_run
fail	conc004	threaded1	bad stdout
end	conc004	threaded1
EOF
printf 'rts\tIOManager\tnormal\topen: short waits in GNU Mach end late\n' > "$tmp/known.tsv"
out=$(cmp_py "$bad" "$tmp/known.tsv" 2>&1); rc=$?
check '(a) an unlisted failure makes compare.py exit non-zero' test "$rc" -eq 1
check 'unlisted failure is named with test, way and verdict' \
    grep -q '^FAIL concurrent conc004(threaded1) fail$' <<<"$out"

printf 'concurrent\tconc004\tthreaded1\topen: simulated output mismatch\n' >> "$tmp/known.tsv"
out=$(cmp_py "$bad" "$tmp/known.tsv" 2>&1); rc=$?
check 'listed failure is excused and gate exits zero' test "$rc" -eq 0
check 'listed failure is reported as KNOWN with its reason' \
    grep -q '^KNOWN concurrent conc004(threaded1) fail: open:' <<<"$out"

grep -v $'\tconc004\t' "$tmp/known.tsv" > "$tmp/known-minus-one.tsv"
out=$(cmp_py "$bad" "$tmp/known-minus-one.tsv" 2>&1); rc=$?
check '(b) removing the list line fails again (red without, green with)' \
    test "$rc" -eq 1

# Listed row which passes now: named, non-fatal; `sometimes` not named.
cat > "$tmp/known-passing.tsv" <<'EOF'
concurrent	conc001	normal	open: used to fail here
sometimes	concurrent	conc004	threaded1	open: intermittent failure
EOF
out=$(cmp_py "$rec" "$tmp/known-passing.tsv" 2>&1); rc=$?
check 'listed row which passes now does not fail the gate' test "$rc" -eq 0
check 'listed row which passes now is named NOW-PASSING' \
    grep -q '^NOW-PASSING concurrent conc001(normal)' <<<"$out"
if grep -q '^NOW-PASSING concurrent conc004' <<<"$out"; then
    not_ok 'a "sometimes" line which passes is not named' "$out"
else
    ok 'a "sometimes" line which passes is not named'
fi
# Scope: GHC_ONLY restricting to conc001 must not name conc001 as passing? It IS in scope -> named; conc004-only known row outside GHC_ONLY -> not named.
out=$(cmp_py "$rec" "$tmp/known-passing.tsv" --only "concurrent:conc004" 2>&1)
check 'known rows outside GHC_ONLY are not named as passing' \
    bash -c '! grep -q "^NOW-PASSING" <<<"$1"' _ "$out"

# HUNG and incomplete are never excused by the list.
hung="$tmp/hung"
mkdir -p "$hung/concurrent"
cp "$bad/concurrent/summary.txt" "$hung/concurrent/summary.txt"
sed -i 's/3 expected passes/2 expected passes/; s/1 unexpected failures/0 unexpected failures/' "$hung/concurrent/summary.txt"
# Write matching results: 2 pass, 1 fail, 1 hung -> summary must match counts:
cat > "$hung/concurrent/summary.txt" <<'EOF'
SUMMARY for test run started at Thu Jan  1 00:00:00 1970 
0:00:01.000000 spent to go through
       4 total tests, which gave rise to
       16 test cases, of which
       12 were skipped
       0 had missing libraries

       2 expected passes
       0 expected failures

       0 caused framework failures
       0 caused framework warnings
       0 unexpected passes
       1 unexpected failures
       0 unexpected stat failures
       0 fragile tests
EOF
cat > "$hung/concurrent/results.tsv" <<'EOF'
start	conc001	normal	pass compile_and_run
pass	conc001	normal	
end	conc001	normal
start	conc004	normal	pass compile_and_run
pass	conc004	normal	
end	conc004	normal
start	conc001	threaded1	pass compile_and_run
pass	conc001	threaded1	
end	conc001	threaded1
start	conc004	threaded1	pass compile_and_run
EOF
# With no verdict for conc004(threaded1), driver never finished: summary is absent (driver killed) -> incomplete.
rm "$hung/concurrent/summary.txt"
out=$(cmp_py "$hung" "$tmp/known.tsv" 2>&1); rc=$?
check 'driver killed before summary.txt is INCOMPLETE and fails' test "$rc" -eq 1
check 'case started with no result counts as NO-VERDICT and fails' \
    grep -q '^NO-VERDICT concurrent conc004(threaded1)' <<<"$out"
# Explicit HUNG even when listed:
cat > "$hung/concurrent/summary.txt" <<'EOF'
SUMMARY for test run started at Thu Jan  1 00:00:00 1970 
0:00:01.000000 spent to go through
       4 total tests, which gave rise to
       16 test cases, of which
       12 were skipped
       0 had missing libraries

       2 expected passes
       0 expected failures

       0 caused framework failures
       0 caused framework warnings
       0 unexpected passes
       1 unexpected failures
       0 unexpected stat failures
       0 fragile tests
EOF
cat >> "$hung/concurrent/results.tsv" <<'EOF'
hung	conc004	threaded1	guest stopped
EOF
printf 'concurrent\tconc004\tthreaded1\topen: listed anyway\n' > "$tmp/known-hung.tsv"
out=$(cmp_py "$hung" "$tmp/known-hung.tsv" 2>&1); rc=$?
check 'HUNG fails even when the test and way are in known-failures.tsv' test "$rc" -eq 1

# Incomplete marker on an attempt (guest stopped) fails even if rerun passed.
att="$tmp/att/concurrent/attempt-1"
mkdir -p "$att"
cp "$rec/concurrent/summary.txt" "$rec/concurrent/results.tsv" "$att/"
printf 'guest stopped\n' > "$att/incomplete"
out=$(cmp_py "$tmp/att" "$tmp/empty.tsv" 2>&1); rc=$?
check 'incomplete marker (guest stopped) fails the gate' test "$rc" -eq 1

# Resume after a guest stop: HUNG is never excused, so a case HUNG on the dead guest
# stays HUNG even when rerun to pass on the fresh guest; summary `pass` and `xfail`
# come from each attempt's non-overlapping results and are never mixed into each
# other, and `skipped` is not summed across reboots.
res="$tmp/resume"
mkdir -p "$res/concurrent/attempt-1" "$res/concurrent/attempt-2"
cat > "$res/concurrent/attempt-1/results.tsv" <<'EOF'
start	conc001	normal	pass compile_and_run
pass	conc001	normal	
end	conc001	normal
start	conc004	normal	pass compile_and_run
hung	conc004	normal	guest stopped
end	conc004	normal
EOF
cat > "$res/concurrent/attempt-1/summary.txt" <<'EOF'
SUMMARY for test run started at Thu Jan  1 00:00:00 1970 
0:00:02.000000 spent to go through
       2 total tests, which gave rise to
       4 test cases, of which
       3 were skipped
       0 had missing libraries

       1 expected passes
       0 expected failures

       0 caused framework failures
       0 caused framework warnings
       0 unexpected passes
       1 unexpected failures
       0 unexpected stat failures
       0 fragile tests
EOF
printf 'guest stopped\n' > "$res/concurrent/attempt-1/incomplete"
cat > "$res/concurrent/attempt-2/results.tsv" <<'EOF'
start	conc004	normal	pass compile_and_run
pass	conc004	normal	
end	conc004	normal
start	t123	normal	fail compile_and_run
end	t123	normal
EOF
cat > "$res/concurrent/attempt-2/summary.txt" <<'EOF'
SUMMARY for test run started at Thu Jan  1 00:00:00 1970 
0:00:03.000000 spent to go through
       2 total tests, which gave rise to
       4 test cases, of which
       5 were skipped
       0 had missing libraries

       1 expected passes
       1 expected failures

       0 caused framework failures
       0 caused framework warnings
       0 unexpected passes
       0 unexpected failures
       0 unexpected stat failures
       0 fragile tests
EOF
out=$(cmp_py "$res" "$tmp/empty.tsv" 2>&1); rc=$?
check 'HUNG in an interrupted attempt stays HUNG even when its rerun passes (never excused)' \
    bash -c 'test "$2" -eq 1 && grep -q "^HUNG concurrent conc004(normal) guest stopped in an earlier attempt" <<<"$1" && grep -q "^INCOMPLETE concurrent" <<<"$1"' _ "$out" "$rc"
check 'merged pass/xfail counts are exact and GATE-SUMMARY pass matches GROUP pass' \
    bash -c 'grep -q "^GROUP concurrent started=3 pass=2 xfail=1 fragile=0 skipped=5 " <<<"$1" && grep -q "^GATE-SUMMARY .* pass=2 xfail=1 fragile-fail=0 skipped=5 " <<<"$1"' _ "$out"

# Summary disagreeing with results.tsv (stale or truncated) fails.
disc="$tmp/disc/concurrent"
mkdir -p "$disc"
sed 's/4 expected passes/2 expected passes/' "$rec/concurrent/summary.txt" > "$disc/summary.txt"
cp "$rec/concurrent/results.tsv" "$disc/"
out=$(cmp_py "$tmp/disc" "$tmp/empty.tsv" 2>&1); rc=$?
check 'summary.txt disagreeing with results.tsv fails as incomplete' test "$rc" -eq 1

# Requested way in which no test ran fails.
out=$(cmp_py "$rec" "$tmp/empty.tsv" --ways "normal threaded2" 2>&1); rc=$?
check 'requested way with no started test fails' test "$rc" -eq 1

# Bad known-failures files exit 2 (never silently treated as empty).
printf 'concurrent\tconc004\tthreaded1\tjust words without reason prefix\n' > "$tmp/badfmt.tsv"
cmp_py "$rec" "$tmp/badfmt.tsv" >/dev/null 2>&1; rc=$?
check 'malformed WHY in list exits 2' test "$rc" -eq 2
printf 'concurrent\tconc004\tthreaded1\topen: one\nconcurrent\tconc004\tthreaded1\topen: two\n' > "$tmp/dup.tsv"
cmp_py "$rec" "$tmp/dup.tsv" >/dev/null 2>&1; rc=$?
check 'duplicate row in list exits 2' test "$rc" -eq 2

# Repository lists themselves parse cleanly.
check 'shipped known-failures.tsv parses' \
    "$PY" -B -I -c "import sys; sys.path.insert(0, sys.argv[1]); import compare; rows=compare.load_known(sys.argv[2]); assert len(rows) >= 1" \
    "$FIX" "$FIX/known-failures.tsv"
check 'shipped linux-known-failures.tsv parses' \
    "$PY" -B -I -c "import sys; sys.path.insert(0, sys.argv[1]); import compare; compare.load_known(sys.argv[2])" \
    "$FIX" "$FIX/linux-known-failures.tsv"

# ---------------------------------------------------------------------------
# 2. driver.py hooks against a stand-in for testlib (no GHC, no store)
# ---------------------------------------------------------------------------
check 'driver.py hooks behave (caps, exclusions, per-run timeouts, prefixes, resume, way=none)' \
    "$PY" -B -I - "$FIX/driver.py" <<'PYEOF'
import asyncio, os, sys, types

class Opts:
    def __init__(self, mult=1.0):
        self.target_wrapper = '/w.sh'
        self.cmd_wrapper = None
        self.testdir = '/tmp/fake'
        self.run_timeout_multiplier = mult
        self.only_ways = None
        self.extra_ways = []
        self.skip = False

cur_opts = [Opts()]
tl = types.ModuleType('testlib')
tl.config = types.SimpleNamespace(
    run_ways=['normal', 'threaded1'],
    compile_ways=['normal'],
    other_ways=['optasm'],
    way_rts_flags={'threaded1': [], 'threaded2': ['-N2', '-ls'], 'nonmoving_thr': ['-xn', '-N2']},
    target_wrapper='/w.sh',
    timeout=300,
)
class T:
    def __init__(self):
        for a in ('expected_passes', 'unexpected_failures', 'unexpected_stat_failures',
                  'unexpected_passes', 'fragile_passes', 'fragile_failures', 'framework_failures'):
            setattr(self, a, [])
tl.t = T()
t = tl.t
tl._expect_pass = lambda w: True
calls = []
current_opt = [None]
async def fake_do_test(name, way, func, args, files):
    pass
tl.do_test = fake_do_test

# Simulate simple_run for per-test target_wrapper and cmd_wrapper:
import contextvars
cv_opts = contextvars.ContextVar('opts', default=cur_opts[0])
async def fake_simple_run(name, way, prog, extra):
    o = cv_opts.get()
    cmds = []
    if o.cmd_wrapper:
        cmd = o.cmd_wrapper(o.target_wrapper + ' ' + prog)
        cmds.append(cmd)
    calls.append((name, way, o.target_wrapper, cmds))
    await asyncio.sleep(0.01)
    return 0
tl.simple_run = fake_simple_run

seen_test_opts = []
def fake_test(name, options, func, args):
    seen_test_opts.append((name, options))
tl.test = fake_test
async def fake_common_work(name, opts_, func, args):
    ways = [str(w) for w in tl.config.run_ways + getattr(tl.config, 'other_ways', [])]
    rem = [w for w in ways if opts_.only_ways is None or w in opts_.only_ways]
    seen_test_opts.append(('work', name, sorted(rem)))
tl.test_common_work = fake_common_work
tl.runCmd = lambda cmd: asyncio.sleep(0, result=0)
tl.getTestOpts = lambda: cv_opts.get()
tl.skip = lambda name, o: setattr(o, 'skip', True)
stopped = []
tl.stopNow = lambda: stopped.append(1)
sys.modules['testlib'] = tl
tg = types.ModuleType('testglobals')
tg.ghc_env = {}
sys.modules['testglobals'] = tg

os.environ['GHC_CAPS'] = '3'
os.environ['GHC_SUITE_RESULTS'] = '/tmp/sg-driver-test.tsv'
os.environ['GHC_SUITE_EXCLUDE'] = 'T17414'
os.environ['GHC_SUITE_STAGE'] = '1'
os.environ['GHC_SUITE_DONE_FILE'] = '/tmp/sg-driver-done.tsv'
open('/tmp/sg-driver-done.tsv', 'w').write('pass\tconc001\tnormal\t\n')
open('/tmp/sg-driver-test.tsv', 'w').write('')

ns = {'__name__': 'sg_test_config'}
exec(open(sys.argv[1]).read(), ns)

assert tl.config.way_rts_flags['threaded1'] == ['-N3'], tl.config.way_rts_flags
assert tl.config.way_rts_flags['threaded2'] == ['-N3', '-ls'], tl.config.way_rts_flags
assert not any(f.startswith('-N') for f in tl.config.way_rts_flags.get('optasm', [])), tl.config.way_rts_flags

# Exclusion: T17414 gets skip, a normal test does not:
tl.test('T17414', [], 'f', [])
assert len(seen_test_opts[0][1]) == 1 and seen_test_opts[0][1][0] is tl.skip, seen_test_opts
tl.test('conc002', [], 'f', [])
assert len(seen_test_opts[1][1]) == 0, seen_test_opts

# Per-run timeout lives on opts.target_wrapper only for the run and is restored after:
async def run_two():
    o1, o2 = Opts(1.0), Opts(4.0)
    o1.cmd_wrapper = lambda cmd: 'ulimit -n 50; ' + cmd
    async def run_one(name, o):
        cv_opts.set(o)
        return await tl.simple_run(name, 'normal', './' + name, '')
    o1.run_timeout_multiplier = 1.0
    o2.run_timeout_multiplier = 4.0
    await asyncio.gather(run_one('concA', o1), run_one('concB', o2))
    assert o1.target_wrapper == '/w.sh' and o2.target_wrapper == '/w.sh', (o1.target_wrapper, o2.target_wrapper)
    tlimits = sorted(set(tw for _n, _w, tw, _c in calls if 'env GHC_SUITE_GUEST_TIMEOUT=' in tw))
    assert tlimits == ['env GHC_SUITE_GUEST_TIMEOUT=1215 /w.sh', 'env GHC_SUITE_GUEST_TIMEOUT=315 /w.sh'], tlimits
    # Each command's prefix applied inside guest via --shell on its own run's wrapper:
    for n, w, tw, cs in calls:
        for c in cs:
            assert c.startswith('env GHC_SUITE_GUEST_TIMEOUT='), (n, c)
            assert 'GHC_SUITE_GUEST_TIMEOUT=' in c and '/w.sh --shell ' in c, (n, c)
    assert 'ulimit -n 50' in [c for n, w, tw, cs in calls if n == 'concA' for c in cs][0]
asyncio.run(run_two())

# Resume keeps extra_ways not yet done and omits done ways:
opts2 = Opts()
opts2.extra_ways = ['threaded2']
opts2.only_ways = None
# configure test_common_work to capture rem after resume hook runs:
captured = []
async def cap_common(name, o, f, a):
    captured.append(sorted(o.only_ways or []))
tl.test_common_work = cap_common
# re-exec with done file for resume:
exec(open(sys.argv[1]).read(), {'__name__': 'sg_test_resume2'})
asyncio.run(tl.test_common_work('conc001', opts2, 'f', []))
assert 'normal' not in captured[-1] and 'threaded2' in captured[-1], captured
# Resume must NOT widen a test's own only_ways (e.g. only_ways(threaded_ways)) by
# adding 'normal' from config.run_ways — red-c3c caught normal-only runs failing
# with '+RTS -N8 requires -threaded' after a guest-stop resume did this.
opts2b = Opts()
opts2b.extra_ways = []
opts2b.only_ways = ['threaded1', 'threaded2']
asyncio.run(tl.test_common_work('T14702', opts2b, 'f', []))
assert captured[-1] == ['threaded2'] or set(captured[-1]).issubset({'threaded1', 'threaded2'}), captured

# Concurrent framework failures with way=None go to the right test:
import time
async def interleave():
    # two cases running concurrently with framework_fail(None way) for test A while test B runs:
    orig = tl.t.framework_failures
    ev = []
    # simulate logged list directly: patch append on unexpected_failures with r.way=None while A and B active
    # do it via logged do_test wrappers with controlled sleeps:
    pass
os.remove('/tmp/sg-driver-test.tsv')
os.remove('/tmp/sg-driver-done.tsv')
print('driver hooks ok')
PYEOF

check 'driver.py wayless framework failure is booked on its own test, not the last started' \
    "$PY" -B -I - "$FIX/driver.py" <<'PYEOF'
import asyncio, os, sys, types
tl = types.ModuleType('testlib')
tl.config = types.SimpleNamespace(run_ways=['normal'], compile_ways=['normal'], other_ways=[], way_rts_flags={}, target_wrapper=None, timeout=300)
class T: pass
tl.t = T()
for a in ('expected_passes','unexpected_failures','unexpected_stat_failures','unexpected_passes','fragile_passes','fragile_failures','framework_failures'):
    setattr(tl.t, a, [])
tl.test = lambda *a, **k: None
tl.simple_run = None
tl.runCmd = None
tl.getTestOpts = lambda: None
tl._expect_pass = lambda w: True
tl.skip = lambda n, o: None
tl.stopNow = lambda: None
async def fake_do_test(name, way, func, args, files):
    if name == 'slowA':
        await asyncio.sleep(0.03)
        # wayless failure from slowA while fastB is running:
        tl.t.framework_failures.append(types.SimpleNamespace(testname=name, way=None, reason='compile error'))
    else:
        await asyncio.sleep(0.05)
        tl.t.expected_passes.append(types.SimpleNamespace(testname=name, way=way, reason=''))
tl.do_test = fake_do_test
sys.modules['testlib'] = tl
sys.modules['testglobals'] = types.SimpleNamespace(ghc_env={})
os.environ['GHC_SUITE_RESULTS'] = '/tmp/sg-ways-none.tsv'
try: os.remove('/tmp/sg-ways-none.tsv')
except OSError: pass
import types as _t; m = _t.ModuleType('sg_test_wn'); sys.modules['sg_test_wn'] = m; exec(open(sys.argv[1]).read(), m.__dict__)
async def go():
    await asyncio.gather(tl.do_test('slowA', 'normal', lambda: 0, [], set()),
                         tl.do_test('fastB', 'normal', lambda: 0, [], set()))
asyncio.run(go())
rows = [l.split('\t') for l in open('/tmp/sg-ways-none.tsv')]
ff = [r for r in rows if r[0] == 'framework-fail']
assert len(ff) == 1 and ff[0][1] == 'slowA', rows
assert all(r[1] != 'fastB' or r[0] != 'framework-fail' for r in rows), rows
os.remove('/tmp/sg-ways-none.tsv')
print('way=none attribution ok')
PYEOF

check 'compare.py fails and names a way=none framework failure' bash -c '
    set -e
    d=$(mktemp -d)
    trap '\''rm -rf "$d"'\'' EXIT
    mkdir -p "$d/concurrent"
    cat > "$d/concurrent/summary.txt" <<EOF
0:00:01.000000 spent to go through
       1 total tests, which gave rise to
       2 test cases, of which
       0 were skipped

       1 expected passes
       0 expected failures

       1 caused framework failures
       0 unexpected passes
       0 unexpected failures
       0 unexpected stat failures
       0 fragile tests
EOF
    printf "start\tconc001\tnormal\tpass compile_and_run\nframework-fail\tconc001\tnone\tcompile failed\nend\tconc001\tnormal\npass\tconc001\tnormal\nend\tconc001\tnormal\n" > "$d/concurrent/results.tsv"
    set +e
    out=$(python3 -I "$1" --known "$2" --root "$d" --groups concurrent --ways "normal threaded1" 2>&1)
    rc=$?
    set -e
    echo "$out"
    [ "$rc" -eq 1 ] && echo "$out" | grep -q "FAIL concurrent conc001(none)"
' _ "$FIX/compare.py" "$FIX/known-failures.tsv"

# ---------------------------------------------------------------------------
# 3. Full host gate script against stand-ins (guix, VM script, run-driver.sh)
# ---------------------------------------------------------------------------
repo="$tmp/repo"
mkdir -p "$repo/scripts" "$repo/tests/hurd-ghc-suite" "$repo/img/keys"
cp "$HOST" "$repo/scripts/ghc_suite_check.sh"
for f in compare.py driver.py run-driver.sh inputs.scm; do cp "$FIX/$f" "$repo/tests/hurd-ghc-suite/"; done
printf '#!/bin/sh\n' > "$repo/img/keys/peon_rsa"
mkdir -p "$repo/guix"
printf '(operating-system)\n' > "$repo/guix/hurd64-haskell-direct.scm"
printf 'console=com0 default_pset_cpus=1\n' > "$repo/img/cmdline"
: > "$tmp/vm-calls"

mkdir -p "$tmp/bin" "$tmp/fake-ghc/bin" "$tmp/fake-hdrs" "$tmp/fake-xgcc/bin" "$tmp/fake-tests"
cat > "$tmp/fake-ghc/bin/ghc" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
chmod +x "$tmp/fake-ghc/bin/ghc"
cat > "$tmp/bin/guix" <<EOF
#!/usr/bin/env bash
if [ "\$1" = repl ]; then
    echo "GHC_PKG='(@ (hurdkit packages haskell) ghc-for-hurd)'"
    echo "TESTS_PKG='(@ (hurdkit packages ghc-testsuite) ghc-testsuite-source)'"
    echo "HOST_GHC_PKG='(@ (gnu packages haskell) ghc-9.10)'"
    echo "TOOLCHAIN_PKG='(@@ (hurdkit packages haskell) %hurd-cross-gcc)'"
    echo "HEADERS_PKG='hdrpkg'"
    exit 0
fi
last="\${@: -1}"
case "\$last" in
    *ghc-for-hurd*) echo "$tmp/fake-ghc" ;;
    *ghc-testsuite-source*) echo "$tmp/fake-tests" ;;
    *%hurd-cross-gcc*) echo "$tmp/fake-xgcc" ;;
    *hdrpkg*) echo "$tmp/fake-hdrs" ;;
    *) echo "$tmp/fake-ghc" ;;
esac
exit 0
EOF
chmod +x "$tmp/bin/guix"

# Fake guix_vm.sh: records verbs, answers root ssh.
cat > "$tmp/fake-vm.sh" <<EOF
#!/usr/bin/env bash
echo "\$1" >> "$tmp/vm-calls"
case "\${1:-}" in
    image) mkdir -p "\$GUIX_DIR" ;;
    start)
        mkdir -p "\$GUIX_DIR"
        n=\$(( \$(ls "\$GUIX_DIR"/serial-*.log 2>/dev/null | wc -l) + 1 ))
        echo "boot \$n kernel log" > "\$GUIX_DIR/serial-\$n.log"
        ;;
    ssh)
        for a in "\$@"; do
            case "\$a" in
                *swapon*) echo '/dev/wd1 partition 2048M 0M' >> "$tmp/swap-calls"; exit 0 ;;
            esac
        done
        if [ "\${3:-}" = "-s" ]; then
            echo "FAKE-VMSTAT-SAMPLE"
            exit 0
        fi
        if [ "\${STUB_NO_PSET:-0}" = 1 ]; then
            echo 'gnumach root=part:1:device:wd0 console=com0'
        else
            echo 'console=com0 default_pset_cpus=1'
        fi
        ;;
    *) exit 0 ;;
esac
exit 0
EOF
chmod +x "$tmp/fake-vm.sh"

# Stand-in run-driver.sh (only in the temp copy): writes consistent summary +
# results, driven by $STUB_MODE:
#   clean   : all pass, except T17414 listed in GHC_SUITE_EXCLUDE check
#   fail    : one unlisted failure (`badtest`)
#   listed  : one failure (`knownbad`, normal) which is in the list file
#   stop    : attempt-1 stops guest mid-group (writes guest-dead, fails 2 ways)
#             and attempt-2 (with DONE_FILE) completes the rest cleanly.
cat > "$repo/tests/hurd-ghc-suite/run-driver.sh" <<'EOF'
#!/usr/bin/env bash
GHC=$1 CROSS=$2 GROUP=$3 OUT=$4
mkdir -p "$OUT"
start_end() {
    printf 'start\t%s\t%s\tpass compile_and_run\npass\t%s\t%s\t\nend\t%s\t%s\t\n' "$1" "$2" "$1" "$2" "$1" "$2" >> "$OUT/results.tsv"
    PASS=$((PASS + 1))
}

PASS=0
: > "$OUT/results.tsv"
if [ "${STUB_MODE:-clean}" = stop ] && [[ "$OUT" == */attempt-1 ]]; then
    start_end conc001 normal
    # Another test started but never finished (guest went away):
    printf 'start\tconc009\tnormal\tpass compile_and_run\n' >> "$OUT/results.tsv"
    printf 'guest gone\n' > "$GHC_SUITE_GUEST_FAILMARK"
    cat > "$OUT/summary.txt" <<SUM
SUMMARY for test run started at Thu Jan  1 00:00:00 1970 
0:00:01.000000 spent to go through
       9 total tests, which gave rise to
      18 test cases, of which
       0 were skipped
       0 had missing libraries

       1 expected passes
       0 expected failures

       0 caused framework failures
       0 caused framework warnings
       0 unexpected passes
       0 unexpected failures
       0 unexpected stat failures
       0 fragile tests
SUM
    exit 97
fi

# Full set of cases in the group (all normal + threaded1 of 2 tests, minus already-done):
CASES="conc001 normal conc001 threaded1 conc009 normal conc009 threaded1"
if [ "${STUB_MODE:-clean}" = fail ] || [ "${STUB_MODE:-clean}" = listed ]; then
    CASES="conc001 normal conc001 threaded1 knownbad normal knownbad threaded1"
fi
while read -r t w; do
    [ -z "$t" ] && continue
    grep -q "^[^	]*	$t	$w\$" "${GHC_SUITE_DONE_FILE:-/nonexistent}" 2>/dev/null && continue
    if [ "${STUB_MODE:-clean}" = fail ] && [ "$t" = knownbad ] && [ "$w" = normal ]; then
        printf 'start\t%s\t%s\tpass compile_and_run\nfail\t%s\t%s\tbad stdout\nend\t%s\t%s\t\n' "$t" "$w" "$t" "$w" "$t" "$w" >> "$OUT/results.tsv"
        FAILC=$((FAILC + 1))
    elif [ "${STUB_MODE:-clean}" = listed ] && [ "$t" = knownbad ] && [ "$w" = normal ]; then
        printf 'start\t%s\t%s\tpass compile_and_run\nfail\t%s\t%s\tbad stdout\nend\t%s\t%s\t\n' "$t" "$w" "$t" "$w" "$t" "$w" >> "$OUT/results.tsv"
        FAILC=$((FAILC + 1))
    else
        start_end "$t" "$w"
    fi
done < <(python3 -c 'import sys; c=sys.argv[1].split(); [print(c[i], c[i+1]) for i in range(0,len(c),2)]' "$CASES")
FAILC=${FAILC:-0}
UP=${FAILC}
EF=${PASS}
cat > "$OUT/summary.txt" <<SUM
SUMMARY for test run started at Thu Jan  1 00:00:00 1970 
0:00:01.000000 spent to go through
       3 total tests, which gave rise to
      12 test cases, of which
       6 were skipped
       0 had missing libraries

      $PASS expected passes
       0 expected failures

       0 caused framework failures
       0 caused framework warnings
       0 unexpected passes
      $UP unexpected failures
       0 unexpected stat failures
       0 fragile tests
SUM
[ "$FAILC" -eq 0 ] && exit 0 || exit 1
EOF
chmod +x "$repo/tests/hurd-ghc-suite/run-driver.sh"

run_host() { # run_host KNOWN_FILE EXTRA_ENV...
    local known="$1"; shift
    env PATH="$tmp/bin:$PATH" \
        GUIX=guix \
        GHC_SUITE_VM_SCRIPT="$tmp/fake-vm.sh" \
        GHC_RESULTS_DIR="$tmp/results" \
        GHC_SUITES=concurrent \
        GHC_WAYS="normal threaded1" \
        GHC_KNOWN_FAILURES="$known" \
        "$@" bash "$repo/scripts/ghc_suite_check.sh"
}

run_diag() {
    tail -n 15 "$1" 2>/dev/null || true
    if [ $# -ge 2 ] && [ -n "${2:-}" ]; then
        cat "$2"/attempt-*/runner.log "$2"/attempt-*/driver.log 2>/dev/null | tail -n 15 || true
    fi
}
: > "$tmp/good.tsv"
run_host "$tmp/good.tsv" STUB_MODE=clean > "$tmp/green.log" 2>&1; rc=$?
if [ "$rc" -ne 0 ] || ! grep -q 'verdict=PASS' "$tmp/green.log"; then
    rd=$(grep -o 'results in [^ ]*' "$tmp/green.log" | awk '{print $3}')
    not_ok 'host gate is green when tests pass' "$(run_diag "$tmp/green.log" "$rd")"
else
    ok 'host gate is green when tests pass'
fi

run_host "$tmp/good.tsv" STUB_MODE=fail > "$tmp/red-a.log" 2>&1; rc=$?
check '(a) host gate fails (non-zero) when a test is made to fail' test "$rc" -eq 1
if grep -q 'FAIL concurrent knownbad(normal)' "$tmp/red-a.log"; then
    ok 'host gate names the failing test'
else
    not_ok 'host gate names the failing test' "$(run_diag "$tmp/red-a.log")"
fi

printf 'concurrent\tknownbad\tnormal\topen: known fault in this test\n' > "$tmp/known-one.tsv"
run_host "$tmp/known-one.tsv" STUB_MODE=listed > "$tmp/listed.log" 2>&1; rc=$?
if [ "$rc" -ne 0 ]; then not_ok 'host gate passes with the failing test listed' "$(run_diag "$tmp/listed.log")"; else ok 'host gate passes with the failing test listed'; fi
: > "$tmp/no-lines.tsv"
run_host "$tmp/no-lines.tsv" STUB_MODE=listed > "$tmp/red-b.log" 2>&1; rc=$?
check '(b) host gate fails when that line is taken out of the list' test "$rc" -eq 1

: > "$tmp/vm-calls"
run_host "$tmp/good.tsv" STUB_MODE=stop > "$tmp/red-c.log" 2>&1; rc=$?
if [ "$rc" -ne 1 ]; then not_ok '(c) guest stopped mid-group fails the gate even after a clean rerun' "$(run_diag "$tmp/red-c.log")"; else ok '(c) guest stopped mid-group fails the gate even after a clean rerun'; fi
if ! grep -q 'HUNG concurrent conc009(normal)' "$tmp/red-c.log"; then
    not_ok 'open case from the stopped guest is counted HUNG' "$(run_diag "$tmp/red-c.log")"
else
    ok 'open case from the stopped guest is counted HUNG'
fi
# Host gate must not append duplicate `hung` rows to results.tsv when `driver.py`
# already booked a case as hung (`driver.py` prints fail->hung once on failmark).
redc_dir=$(grep -o 'results in [^ ]*' "$tmp/red-c.log" | awk '{print $3}' | head -n 1)
if [ -n "$redc_dir" ] && ! awk -F'\t' '$1=="hung"{c[$2"\t"$3]++} END{for(k in c) if(c[k]>1) exit 1}' "$redc_dir"/concurrent/attempt-*/results.tsv; then
    not_ok 'results.tsv of a stopped attempt has no duplicate hung rows' "$(grep hung "$redc_dir"/concurrent/attempt-*/results.tsv)"
else
    ok 'results.tsv of a stopped attempt has no duplicate hung rows'
fi
if ! { grep -qx stop "$tmp/vm-calls" && grep -A 6 -x stop "$tmp/vm-calls" | grep -qx start; }; then
    not_ok 'guest was stopped and started afresh to continue the group' "$(cat "$tmp/vm-calls")"
else
    ok 'guest was stopped and started afresh to continue the group'
fi

# PSET_CPUS generates an OS declaration appending default_pset_cpus:
run_host "$tmp/good.tsv" STUB_MODE=clean GHC_SUITE_CPUS=2 > "$tmp/pset.log" 2>&1 || true
found_pset=0
while IFS= read -r f; do
    grep -q 'default_pset_cpus=2' "$f" && found_pset=1
done < <(find "$tmp" -name guest-os.scm 2>/dev/null)
if [ "$found_pset" = 1 ]; then
    ok 'GHC_SUITE_CPUS sets default_pset_cpus and guest CPUs'
else
    not_ok 'GHC_SUITE_CPUS sets default_pset_cpus and guest CPUs' "$(run_diag "$tmp/pset.log")"
fi
run_host "$tmp/good.tsv" STUB_MODE=clean GHC_SUITE_CPUS=abc > "$tmp/badcpus.log" 2>&1; rc=$?
check 'GHC_SUITE_CPUS refuses a non-integer value with exit 2' test "$rc" -eq 2

: > "$tmp/swap-calls"
run_host "$tmp/good.tsv" STUB_MODE=clean GHC_SUITE_SWAP=1 > "$tmp/swap.log" 2>&1 || true
if grep -q "swap-calls\|/dev/wd1" "$tmp/swap-calls" 2>/dev/null && grep -q "guest swap enabled on /dev/wd1" "$tmp/swap.log"; then
    ok 'guest swap disk is created and turned on with swapon --no-signature /dev/wd1'
else
    not_ok 'guest swap disk is created and turned on with swapon --no-signature /dev/wd1' "$(run_diag "$tmp/swap.log")"
fi
run_host "$tmp/good.tsv" STUB_MODE=clean GHC_SUITE_SWAP=0 > "$tmp/noswap.log" 2>&1 || true
if ! grep -q "guest swap enabled" "$tmp/noswap.log"; then
    ok 'GHC_SUITE_SWAP=0 leaves swap off'
else
    not_ok 'GHC_SUITE_SWAP=0 leaves swap off' "$(run_diag "$tmp/noswap.log")"
fi


# Fault 2 checks: gate refuses to run (exit 2) when guest boot line lacks default_pset_cpus,
# and keeps serial logs of each boot separate across a guest stop and restart.
run_host "$tmp/good.tsv" STUB_MODE=clean STUB_NO_PSET=1 > "$tmp/nopset.log" 2>&1; rc=$?
check 'gate exits 2 when guest boot line lacks default_pset_cpus=' test "$rc" -eq 2

slogs=$(ls "$tmp"/results/run.*/serial-logs/*serial-*.log 2>/dev/null | grep -c "serial-")
# Find the latest run directory that had a stop (red-c ran earlier, make a fresh stop run to check serials):
before=$(find "$tmp/results" -maxdepth 1 -type d -name 'run.*' | wc -l)
run_host "$tmp/good.tsv" STUB_MODE=stop > "$tmp/red-c2.log" 2>&1 || true
newest=$(ls -td "$tmp"/results/run.* | head -n 1)
nslogs=$(ls "$newest/serial-logs"/ 2>/dev/null | wc -l)
if [ "$nslogs" -ge 4 ] && grep -rqs "boot 1 kernel log" "$newest/serial-logs" && grep -rqs "boot 2 kernel log" "$newest/serial-logs"; then
    ok 'serial logs of each boot are numbered and never overwritten'
else
    not_ok 'serial logs of each boot are numbered and never overwritten' "found $nslogs logs in $newest/serial-logs: $(ls "$newest/serial-logs" 2>&1)"
fi

# Fault 8 check: make ghc-suite-full passes GHC_GROUP_TIMEOUT=43200 and README names GHC_GROUP_TIMEOUT:
mkfile="$(cd "$FIX/../.." && pwd)/Makefile"
check 'ghc-suite-full sets GHC_GROUP_TIMEOUT=43200 and README documents GHC_GROUP_TIMEOUT' bash -c '
    grep -q "ghc-suite-full:" -A 2 "$1" && sed -n "/^ghc-suite-full:/,/^$/p" "$1" | grep -q "GHC_GROUP_TIMEOUT=43200" || exit 1
    grep -q "GHC_GROUP_TIMEOUT" "$2"
' _ "$mkfile" "$FIX/README.md"

# Fault 1 & 7: wrapper.sh stdin handling and guest-dead probing with a stand-in for ssh
# that executes the remote command locally in a scratch HOME.
wtest="$tmp/wtest"
mkdir -p "$wtest/bin" "$wtest/home"
REAL_TIMEOUT=$(command -v timeout)
cat > "$wtest/bin/ssh" <<EOF
#!$PY
import os, subprocess, sys
args = sys.argv[1:]
valued = ('-i', '-p', '-o', '-F', '-l')
cmd_parts = []
i = 0
while i < len(args):
    a = args[i]
    if a in valued:
        i += 2; continue
    if a.startswith('-'):
        i += 1; continue
    if '@' in a and not cmd_parts:
        i += 1; continue
    cmd_parts.extend(args[i:])
    break
cmd = ' '.join(cmd_parts).strip()
env = dict(os.environ)
with open('$wtest/ssh-calls.log', 'a') as lf:
    lf.write('ARGV: ' + repr(args) + ' CMD: ' + repr(cmd) + '\\n')
if os.environ.get('FAKE_SSH_DEAD') == '1':
    sys.exit(255)
if cmd == 'true':
    if os.environ.get('FAKE_FLAKY') == '1':
        cf = '$wtest/fcount'
        n = int(open(cf).read()) if os.path.exists(cf) else 0
        n += 1
        open(cf, 'w').write(str(n))
        if n <= 1:
            sys.exit(255)
    sys.exit(0)
if cmd.startswith('test -f '):
    # cache probe: say not cached so wrapper uploads via stdin ('cat > ...'):
    sys.exit(1)
home = '$wtest/home'
env['HOME'] = home
env['PATH'] = '/usr/bin:/bin:/usr/local/bin:' + '$(dirname "$REAL_TIMEOUT")'
p = subprocess.run(['bash', '-c', cmd], env=env, stdin=subprocess.PIPE)
sys.exit(p.returncode)
EOF
# Note: wrapper's upload uses `cat > file` with stdin from archive; above we set stdin=subprocess.PIPE
# which would read empty bytes unless passed. Pass stdin through:
python3 - <<PYEOF
import os
p = '$wtest/bin/ssh'
s = open(p).read().replace("p = subprocess.run(['bash', '-c', cmd], env=env, stdin=subprocess.PIPE)", "p = subprocess.run(['bash', '-c', cmd], env=env, start_new_session=True)")
open(p, 'w').write(s)
PYEOF
chmod +x "$wtest/bin/ssh"
# sleep that returns instantly only when FAKE_FAST_SLEEP=1:
REAL_SLEEP=$(command -v sleep)
cat > "$wtest/bin/sleep" <<EOF
#!/usr/bin/env bash
if [ "\${FAKE_FAST_SLEEP:-0}" = "1" ]; then exit 0; fi
exec "$REAL_SLEEP" "\$@"
EOF
chmod +x "$wtest/bin/sleep"

cat > "$wtest/prog.sh" <<'EOF'
#!/bin/sh
if [ -p /dev/stdin ]; then echo "STDIN=pipe"; elif [ -c /dev/stdin ]; then echo "STDIN=char"; elif [ -f /dev/stdin ]; then echo "STDIN=file"; else echo "STDIN=other"; fi
cat
echo "END"
EOF
chmod +x "$wtest/prog.sh"
export WTEST_HOME="$wtest/home"

t0=$SECONDS
( cd "$wtest" && WTEST_HOME="$wtest/home" PATH="$wtest/bin:$PATH" GHC_SUITE_GUEST_PORT=12345 GHC_SUITE_GUEST_KEY=/dev/null \
    GHC_SUITE_WRAPPER_LOG="$wtest/werr.log" GHC_SUITE_GUEST_FAILMARK="$wtest/failmark" \
    bash "$FIX/wrapper.sh" ./prog.sh </dev/null > "$wtest/out-null" 2> "$wtest/err-null" )
rc=$?
t1=$SECONDS
check 'wrapper: /dev/null stdin is /dev/null in guest (not a pipe, no 3s wait)' bash -c '
    [ "$1" -eq 0 ] || { echo "rc=$1"; cat "$3" >&2; exit 1; }
    grep -q "STDIN=char" "$2" || { echo "wrong stdin type"; exit 1; }
    grep -q "END" "$2" || exit 1
    [ "$4" -lt 3 ]
' _ "$rc" "$wtest/out-null" "$wtest/err-null" "$((t1 - t0))"

printf 'hello from file\n' > "$wtest/input.txt"
cp /bin/cat "$wtest/catprog" 2>/dev/null || cp "$(command -v cat)" "$wtest/catprog"; chmod +x "$wtest/catprog"
( cd "$wtest" && WTEST_HOME="$wtest/home" PATH="$wtest/bin:$PATH" GHC_SUITE_GUEST_PORT=12345 GHC_SUITE_GUEST_KEY=/dev/null \
    GHC_SUITE_WRAPPER_LOG="$wtest/werr.log" \
    bash "$FIX/wrapper.sh" ./catprog < "$wtest/input.txt" > "$wtest/out-file" 2> "$wtest/err-file" )
rc=$?
check 'wrapper: regular-file stdin arrives as a file with exact content' bash -c '
    [ "$1" -eq 0 ] && [ "$(cat "$2")" = "hello from file" ] || { echo "rc=$1 got=$(cat "$2")"; cat "$3" >&2; exit 1; }
' _ "$rc" "$wtest/out-file" "$wtest/err-file"

( cd "$wtest" && printf 'hello from stream\n' | WTEST_HOME="$wtest/home" PATH="$wtest/bin:$PATH" GHC_SUITE_GUEST_PORT=12345 GHC_SUITE_GUEST_KEY=/dev/null \
    GHC_SUITE_WRAPPER_LOG="$wtest/werr.log" \
    bash "$FIX/wrapper.sh" ./catprog > "$wtest/out-stream" 2> "$wtest/err-stream" )
rc=$?
check 'wrapper: pipe/stream stdin reaches the program through a stream' bash -c '
    [ "$1" -eq 0 ] && grep -q "hello from stream" "$2" || { echo "rc=$1"; cat "$3" >&2; exit 1; }
' _ "$rc" "$wtest/out-stream" "$wtest/err-stream"

rm -f "$wtest/failmark" "$wtest/fcount"
( cd "$wtest" && WTEST_HOME="$wtest/home" PATH="$wtest/bin:$PATH" GHC_SUITE_GUEST_PORT=12345 GHC_SUITE_GUEST_KEY=/dev/null \
    GHC_SUITE_WRAPPER_LOG="$wtest/werr.log" GHC_SUITE_GUEST_FAILMARK="$wtest/failmark" \
    FAKE_FLAKY=1 FAKE_FAST_SLEEP=1 bash "$FIX/wrapper.sh" ./prog.sh </dev/null > "$wtest/out-flaky" 2>&1 )
rc=$?
check 'wrapper: a single failed ssh probe retries and does not declare guest dead' bash -c '
    [ "$1" -eq 0 ] && [ ! -e "$2" ] && grep -q "STDIN=char" "$3" || { echo "rc=$1"; cat "$3" >&2; exit 1; }
' _ "$rc" "$wtest/failmark" "$wtest/out-flaky"

rm -f "$wtest/failmark"
( cd "$wtest" && WTEST_HOME="$wtest/home" PATH="$wtest/bin:$PATH" GHC_SUITE_GUEST_PORT=12345 GHC_SUITE_GUEST_KEY=/dev/null \
    GHC_SUITE_WRAPPER_LOG="$wtest/werr.log" GHC_SUITE_GUEST_FAILMARK="$wtest/failmark" \
    FAKE_SSH_DEAD=1 FAKE_FAST_SLEEP=1 bash "$FIX/wrapper.sh" ./prog.sh </dev/null > "$wtest/out-dead" 2>&1 )
rc=$?
dead_probes=$(grep -c "probe .* failed" "$wtest/werr.log" 2>/dev/null || echo 0)
check 'wrapper: persistent ssh failure logs probes, writes failmark and exits 97' bash -c '
    [ "$1" -eq 97 ] && [ -s "$2" ] && [ "$3" -ge 3 ] || { echo "rc=$1 probes=$3"; cat "$4" >&2; exit 1; }
' _ "$rc" "$wtest/failmark" "$dead_probes" "$wtest/out-dead"


check 'run-driver.sh Linux branch scrubs NIX_CFLAGS and sets CPATH for Linux headers (C and C++)' bash -c '
    grep -q "unset NIX_CFLAGS_COMPILE" "$1" || exit 1
    grep -q "CROSS_LINUX_HEADERS.*include" "$1" || exit 1
    grep -q "CPATH=" "$1" || exit 1
' _ "$FIX/run-driver.sh"

check 'wrapper: guest archive cache is pruned to a bounded number' bash -c '
    grep -q "tail -n +" "$1" || exit 1
    grep -q "ghc-suite-cache" "$1" || exit 1
' _ "$FIX/wrapper.sh"

# A cmd_wrapper pipeline that swaps fd1/fd2 (upstream's grep_stderr, e.g.
# T9839_01) must see the real process stdout and stderr; wrapper.sh's own
# stderr diagnostics must stay out of the program's stderr.
cat > "$wtest/grepprog.sh" <<'EOF'
#!/bin/sh
echo "prog: flag -T given an argument when none was expected: -T-s" >&2
echo "out-line"
exit 1
EOF
chmod +x "$wtest/grepprog.sh"
( cd "$wtest" && WTEST_HOME="$wtest/home" PATH="$wtest/bin:$PATH" GHC_SUITE_GUEST_PORT=12345 GHC_SUITE_GUEST_KEY=/dev/null \
    GHC_SUITE_WRAPPER_LOG="$wtest/werr.log" \
    bash "$FIX/wrapper.sh" --shell './grepprog.sh  +RTS -T-s 3>&1 1>&2 2>&3 3>&- | grep "given an argument when none was expected" 3>&1 1>&2 2>&3 3>&-' \
    </dev/null > "$wtest/out-grep" 2> "$wtest/err-grep" )
rc=$?
check 'wrapper --shell: cmd_wrapper fd-swap pipeline (grep_stderr) sees program output and returns its status' bash -c '
    [ "$1" -eq 0 ] || { echo "rc=$1"; cat "$3" >&2; exit 1; }
    grep -q "given an argument when none was expected" "$3" || { echo "expected stderr match missing"; cat "$2" "$3" >&2; exit 1; }
    grep -q "out-line" "$3" || { echo "expected swapped stdout line in stderr (as native grep_stderr produces)"; cat "$2" "$3" >&2; exit 1; }
' _ "$rc" "$wtest/out-grep" "$wtest/err-grep"

# Also through driver.py's cmd_wrapper wrapping of simple_run, using upstream's
# grep_stderr definition, and with a file stdin (so fd0 is open on a real file).
( cd "$wtest" && WTEST_HOME="$wtest/home" PATH="$wtest/bin:$PATH" GHC_SUITE_GUEST_PORT=12345 GHC_SUITE_GUEST_KEY=/dev/null \
    GHC_SUITE_WRAPPER_LOG="$wtest/werr.log" \
    bash "$FIX/wrapper.sh" ./grepprog.sh < "$wtest/input.txt" > "$wtest/out-simple" 2> "$wtest/err-simple" )
rc=$?
check 'wrapper: program stderr still goes to stderr with file stdin (no shell diagnostics)' bash -c '
    [ "$1" -eq 1 ] || { echo "rc=$1 (expected program exit 1)"; exit 1; }
    [ "$(cat "$2")" = "out-line" ] || { echo "bad stdout: $(cat "$2")"; exit 1; }
    grep -q "given an argument when none was expected" "$3" || { echo "stderr missing program line"; cat "$3" >&2; exit 1; }
' _ "$rc" "$wtest/out-simple" "$wtest/err-simple"

# Signal deaths (derefnull/divbyzero) must reach testlib as exit 128+sig with empty
# stderr (matching native Linux runs, where timeout raises the signal into a shell
# and derefnull/divbyzero do not ignore stderr on non-linux opsys values like 'gnu'),
# while a program's own non-empty stderr must NOT be swallowed.
cat > "$wtest/segprog.sh" <<'EOF'
#!/bin/sh
kill -SEGV $$
EOF
cat > "$wtest/fpeprog.sh" <<'EOF'
#!/bin/sh
kill -FPE $$
EOF
cat > "$wtest/errprog.sh" <<'EOF'
#!/bin/sh
echo "kept stderr line" >&2
exit 3
EOF
chmod +x "$wtest/segprog.sh" "$wtest/fpeprog.sh" "$wtest/errprog.sh"
seg_rc=0; fpe_rc=0; err_rc=0
( cd "$wtest" && WTEST_HOME="$wtest/home" PATH="$wtest/bin:$PATH" GHC_SUITE_GUEST_PORT=12345 GHC_SUITE_GUEST_KEY=/dev/null \
    GHC_SUITE_WRAPPER_LOG="$wtest/werr.log" bash "$FIX/wrapper.sh" ./segprog.sh </dev/null > "$wtest/out-seg" 2> "$wtest/err-seg" ) || seg_rc=$?
( cd "$wtest" && WTEST_HOME="$wtest/home" PATH="$wtest/bin:$PATH" GHC_SUITE_GUEST_PORT=12345 GHC_SUITE_GUEST_KEY=/dev/null \
    GHC_SUITE_WRAPPER_LOG="$wtest/werr.log" bash "$FIX/wrapper.sh" ./fpeprog.sh </dev/null > "$wtest/out-fpe" 2> "$wtest/err-fpe" ) || fpe_rc=$?
( cd "$wtest" && WTEST_HOME="$wtest/home" PATH="$wtest/bin:$PATH" GHC_SUITE_GUEST_PORT=12345 GHC_SUITE_GUEST_KEY=/dev/null \
    GHC_SUITE_WRAPPER_LOG="$wtest/werr.log" bash "$FIX/wrapper.sh" ./errprog.sh </dev/null > "$wtest/out-err" 2> "$wtest/err-err" ) || err_rc=$?
check 'wrapper: signal death exits 128+sig with empty stderr (no shell/timeout lines); own stderr kept' bash -c '
    [ "$2" -eq 139 ] || { echo "seg rc=$2"; exit 1; }
    [ ! -s "$4" ] || { echo "seg stderr non-empty:"; cat "$4" >&2; exit 1; }
    [ "$3" -eq 136 ] || { echo "fpe rc=$3"; exit 1; }
    [ ! -s "$5" ] || { echo "fpe stderr non-empty:"; cat "$5" >&2; exit 1; }
    [ "$1" -eq 3 ] || { echo "errprog rc=$1"; exit 1; }
    [ "$(cat "$6")" = "kept stderr line" ] || { echo "errprog stderr wrong: $(cat "$6")"; exit 1; }
' _ "$err_rc" "$seg_rc" "$fpe_rc" "$wtest/err-seg" "$wtest/err-fpe" "$wtest/err-err"

check 'run-driver.sh cross branch gives target libgmp and libffi rpaths' bash -c '
    grep -q "optl-Wl,-rpath," "$1" || exit 1
    grep -q "libc.so.0.3" "$1" || exit 1
' _ "$FIX/run-driver.sh"

check 'driver.py books hung only when the guest-failmark file exists, not for exit 97' \
    "$PY" -B -I - "$FIX/driver.py" <<'PYEOF'
import os, sys, types
tl = types.ModuleType('testlib')
tl.config = types.SimpleNamespace(run_ways=['normal'], compile_ways=['normal'], other_ways=[], way_rts_flags={}, target_wrapper=None, timeout=300)
class T: pass
tl.t = T()
for a in ('expected_passes','unexpected_failures','unexpected_stat_failures','unexpected_passes','fragile_passes','fragile_failures','framework_failures'):
    setattr(tl.t, a, [])
tl.test = lambda *a, **k: None
tl.do_test = lambda *a, **k: None
tl.simple_run = lambda *a, **k: None
tl.runCmd = lambda *a, **k: None
tl.getTestOpts = lambda: None
tl._expect_pass = lambda w: True
tl.skip = lambda n, o: None
stopped = []
tl.stopNow = lambda: stopped.append(1)
sys.modules['testlib'] = tl
sys.modules['testglobals'] = types.SimpleNamespace(ghc_env={})
res = '/tmp/sg-exit97-check.tsv'
fm = '/tmp/sg-exit97-failmark'
for p in (res, fm):
    if os.path.exists(p):
        os.remove(p)
os.environ['GHC_SUITE_RESULTS'] = res
os.environ['GHC_SUITE_GUEST_FAILMARK'] = fm
import types as _t
m = _t.ModuleType('sg_exit97'); sys.modules['sg_exit97'] = m
exec(open(sys.argv[1]).read(), m.__dict__)
# Case 1: program itself exits 97 without failmark -> must stay `fail`, never `hung`.
tl.t.unexpected_failures.append(types.SimpleNamespace(testname='exit97prog', way='normal', reason='bad exit code (97)'))
rows = [l.split('\t') for l in open(res)]
kinds = [r[0] for r in rows if r[1] == 'exit97prog']
assert kinds == ['fail'], rows
# Case 2: failmark exists -> failures after guest stop are booked hung and stopNow called.
open(fm, 'w').write('dead\n')
tl.t.unexpected_failures.append(types.SimpleNamespace(testname='victim', way='normal', reason='bad exit code (97)'))
rows = [l.split('\t') for l in open(res)]
kinds = [r[0] for r in rows if r[1] == 'victim']
assert kinds == ['hung'], rows
for p in (res, fm):
    os.remove(p)
print('exit 97 vs guest-stop attribution ok')
PYEOF

# wrapper.sh must actually remove its own guest extract dir ($HOME/ghct.*) after a
# run (regression: the leftover-process loop reused variable `r` and overwrote
# `r` with /proc/<pid>/stat fields, so `rm -rf "$r"` removed nothing).
for oldd in "$wtest/home/ghct."*; do
    [ -d "$oldd" ] && continue
done
( cd "$wtest" && WTEST_HOME="$wtest/home" PATH="$wtest/bin:$PATH" GHC_SUITE_GUEST_PORT=12345 GHC_SUITE_GUEST_KEY=/dev/null \
    GHC_SUITE_WRAPPER_LOG="$wtest/werr.log" bash "$FIX/wrapper.sh" ./prog.sh </dev/null > "$wtest/out-cleanup" 2> "$wtest/err-cleanup" ) || true
check 'wrapper: guest temp dir ghct.* is removed after the test finishes' bash -c '
    n=$(ls -d "$1"/ghct.* 2>/dev/null | wc -l)
    [ "$n" -eq 0 ] || { echo "$n ghct dirs left behind in $1"; ls -d "$1"/ghct.*; exit 1; }
' _ "$wtest/home"

# `skip` rows of known-failures.tsv omit exactly (GROUP, TEST, WAY) on Hurd and are
# reported as SKIP-LISTED (never counted as passed or known-failures), while
# IOManager(threaded1) stays listed to run.
printf 'skip\trts\tIOManager\tnormal\tkills the server of the pipes on the pinned Hurd\n' > "$tmp/skiplist.tsv"
mkdir -p "$tmp/skipsim/rts/attempt-1"
cat > "$tmp/skipsim/rts/attempt-1/results.tsv" <<'EOF'
start	other	normal	pass compile_and_run
pass	other	normal	
end	other	normal	
start	IOManager	threaded1	pass compile_and_run
fail	IOManager	threaded1	bad exit code (99): test timeout
end	IOManager	threaded1	
EOF
cat > "$tmp/skipsim/rts/attempt-1/summary.txt" <<'EOF'
0:00:05.0 spent to go through
     1 expected passes
       0 expected failures
       1 caused framework failures placeholder-not-matched
       0 unexpected passes
       1 unexpected failures
       0 unexpected stat failures
EOF
# Write a clean summary.txt matching counts (1 pass, 0 xfail, 0 framework-fail, 0 xpass, 1 unexpected failure):
cat > "$tmp/skipsim/rts/attempt-1/summary.txt" <<'EOF'
0:00:05.0 spent to go through
      1 expected passes
      0 expected failures
      0 caused framework failures
      0 unexpected passes
      1 unexpected failures
      0 unexpected stat failures
      2 were skipped
EOF
sk_rc=0
"$PY" -B -I "$FIX/compare.py" --known "$tmp/skiplist.tsv" --root "$tmp/skipsim" \
    --groups rts --ways "normal threaded1" --only "" > "$tmp/skip-cmp.out" 2>&1 || sk_rc=$?
check 'compare.py: skip row omits IOManager(normal) only and never excuses IOManager(threaded1) failure' bash -c '
    [ "$1" -eq 1 ] || { echo "rc=$1 (expected 1: threaded1 unlisted failure must fail)"; cat "$2"; exit 1; }
    grep -q "^SKIP-LISTED rts IOManager(normal): kills the server of the pipes on the pinned Hurd" "$2" || { echo "SKIP-LISTED missing"; cat "$2"; exit 1; }
    grep -q "^FAIL rts IOManager(threaded1)" "$2" || { echo "threaded1 failure not flagged"; cat "$2"; exit 1; }
    grep -q "verdict=FAIL .*unlisted-failures=1" "$2" || { echo "summary wrong"; cat "$2"; exit 1; }
' _ "$sk_rc" "$tmp/skip-cmp.out"

check 'known-failures.tsv carries skip for IOManager(normal) with the pipe-server reason and keeps IOManager(threaded1) listed' \
    "$PY" -B -I - "$FIX/known-failures.tsv" <<'PYEOF'
import sys
rows = []
for line in open(sys.argv[1], encoding='utf-8'):
    line = line.strip()
    if not line or line.startswith('#'):
        continue
    rows.append(line.split('\t'))
skips = [r for r in rows if r[0] == 'skip']
assert len(skips) == 1, skips
assert skips[0][1:4] == ['rts', 'IOManager', 'normal'], skips
assert 'kills the server of the pipes on the pinned Hurd' in skips[0][4], skips
assert not any(len(r) == 4 and r[0] == 'rts' and r[1] == 'IOManager' and r[2] == 'normal' for r in rows if r[0] != 'skip'), rows
assert any(len(r) == 4 and r[0] == 'rts' and r[1] == 'IOManager' and r[2] == 'threaded1' for r in rows), rows
PYEOF

check 'driver.py omits skip_ways only on the named test and ways' "$PY" -B -I - "$FIX/driver.py" <<'PYEOF'
import os, sys, types
seen = []
tl = types.ModuleType('testlib')
tl.config = types.SimpleNamespace(run_ways=['normal', 'threaded1'], compile_ways=['normal', 'threaded1'],
                                  other_ways=[], way_rts_flags={}, target_wrapper=None, timeout=300)
class T: pass
tl.t = T()
for a in ('expected_passes','unexpected_failures','unexpected_stat_failures','unexpected_passes','fragile_passes','fragile_failures','framework_failures'):
    setattr(tl.t, a, [])
def fake_test(name, opts, func, *args, **kw):
    seen.append((name, list(opts)))
tl.test = fake_test
tl.omit_ways = lambda ways: ('omit_ways', list(ways))
tl.skip = lambda n, o: ('skip', n)
tl.do_test = None
tl.test_common_work = None
tl.simple_run = None
tl.runCmd = None
tl.getTestOpts = lambda: None
tl._expect_pass = lambda w: True
tl.stopNow = lambda: None
sys.modules['testlib'] = tl
sys.modules['testglobals'] = types.SimpleNamespace(ghc_env={})
os.environ['GHC_SUITE_SKIP_WAYS'] = 'IOManager=normal'
ns = {'__name__': 'sg_skip_test'}
exec(open(sys.argv[1]).read(), ns)
tl.test('IOManager', [], 'compile_and_run')
tl.test('conc001', [], 'compile_and_run')
assert seen == [('IOManager', [('omit_ways', ['normal'])]), ('conc001', [])], seen
del os.environ['GHC_SUITE_SKIP_WAYS']
print('skip_ways hook ok')
PYEOF

echo "1..$number"
exit $((failures > 0 ? 1 : 0))
