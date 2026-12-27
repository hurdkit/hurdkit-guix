# Configuration extension of GHC's testsuite driver, loaded through
# --config-file before .T files are scanned.
# Environment:
#   GHC_SUITE_RESULTS   file receiving KIND <tab> TEST <tab> WAY <tab> DETAIL
#                       lines as cases start and finish.
#   GHC_CAPS            when non-empty (integer N), replace -N in ways' RTS
#                       flags with -N<N> (ways without -N keep theirs).
#   GHC_SUITE_EXCLUDE   space-separated test names to skip via upstream's
#                       testlib.skip (counted among skipped, never passes).
#   GHC_SUITE_STAGE     when 1, run the target wrapper once with
#                       GHC_SUITE_STAGE_ONLY=1 before each timed run.
#   GHC_SUITE_DONE_FILE optional results.tsv lines from earlier attempts of
#                       this group: only (test, way) pairs without a verdict
#                       yet are run (used after a guest stop).
#   GHC_SUITE_GUEST_FAILMARK  when this file appears, guest has stopped
#                       answering: failures are booked HUNG and driver stops.
def _ghc_suite_driver_setup():
    import math
    import os
    import shlex
    import testlib

    try:
        from testglobals import ghc_env as test_ghc_env
    except ImportError:
        test_ghc_env = os.environ

    caps = os.environ.get('GHC_CAPS', '')
    if caps:
        for w, flags in list(getattr(testlib.config, 'way_rts_flags', {}).items()):
            # threaded1 has way_rts_flags == [] in upstream config/ghc (it implies
            # -N1 at link time rather than via way_rts_flags), so apply -N<caps>
            # to every threaded* way as well as ways that carry an explicit -N.
            if w.startswith('threaded') or any(f.startswith('-N') for f in flags):
                if any(f.startswith('-N') for f in flags):
                    testlib.config.way_rts_flags[w] = (
                        [('-N' + caps) if f.startswith('-N') else f for f in flags])
                else:
                    testlib.config.way_rts_flags[w] = ['-N' + caps] + list(flags)

    failmark = os.environ.get('GHC_SUITE_GUEST_FAILMARK', '')
    path = os.environ.get('GHC_SUITE_RESULTS')
    if path:
        out = open(path, 'a', encoding='utf-8', buffering=1)

        def emit(kind, name, way, detail=''):
            out.write('%s\t%s\t%s\t%s\n'
                      % (kind, name, way, ' '.join(str(detail).split())))

        # (test, way) pairs currently inside do_test (async tasks may interleave
        # at await points, so a single "current case" is not enough).
        active = {}

        class Logged(list):
            def __init__(self, kind, items):
                super().__init__(items)
                self.kind = kind

            def append(self, r):
                tname = str(getattr(r, 'testname', '') or '')
                way = getattr(r, 'way', None)
                way_s = str(way) if way is not None else ''
                if way_s in ('', 'None', 'none'):
                    ways = active.get(tname, [])
                    way_s = ways[-1] if len(set(ways)) == 1 and ways else 'none'
                if tname:
                    kind_ = self.kind
                    detail = getattr(r, 'reason', '')
                    if kind_ in ('fail', 'framework-fail') and (
                            (failmark and os.path.exists(failmark))):
                        kind_ = 'hung'
                        detail = 'guest stopped'
                    emit(kind_, tname, way_s, detail)
                super().append(r)

        for attr, kind in (('expected_passes', 'pass'),
                           ('unexpected_failures', 'fail'),
                           ('unexpected_stat_failures', 'stat-fail'),
                           ('unexpected_passes', 'xpass'),
                           ('fragile_passes', 'fragile-pass'),
                           ('fragile_failures', 'fragile-fail'),
                           ('framework_failures', 'framework-fail')):
            setattr(testlib.t, attr, Logged(kind, getattr(testlib.t, attr)))

        orig_do_test = testlib.do_test

        async def logged_do_test(name, way, func, args, files):
            if failmark and os.path.exists(failmark):
                testlib.stopNow()
                return
            expect = 'pass' if testlib._expect_pass(way) else 'fail'
            active.setdefault(str(name), []).append(str(way))
            emit('start', name, way, '%s %s' % (expect, func.__name__))
            try:
                await orig_do_test(name, way, func, args, files)
            finally:
                emit('end', name, way)
                lst = active.get(str(name), [])
                if str(way) in lst:
                    lst.remove(str(way))
                if not lst:
                    active.pop(str(name), None)

        testlib.do_test = logged_do_test

    excluded = set(os.environ.get('GHC_SUITE_EXCLUDE', '').split())
    # Per-way skips from `skip` rows of known-failures.tsv, formatted by
    # run-driver.sh as `TEST=WAY` words (for this group only):
    skip_ways = {}
    for item in os.environ.get('GHC_SUITE_SKIP_WAYS', '').split():
        if '=' in item:
            tname, wname = item.split('=', 1)
            if tname and wname:
                skip_ways.setdefault(tname, []).append(wname)
    orig_test = testlib.test

    def filtering_test(name, options, func, *args, **kwargs):
        opts_list = list(options) if isinstance(options, (list, tuple)) else [options]
        if excluded and name in excluded:
            opts_list.append(testlib.skip)
        if name in skip_ways:
            wlist = list(skip_ways[name])
            if hasattr(testlib, 'omit_ways'):
                opts_list.append(testlib.omit_ways(wlist))
            else:
                def _omit_local(_n, o, _w=wlist):
                    o.omit_ways = list(getattr(o, 'omit_ways', []) or []) + _w
                opts_list.append(_omit_local)
        return orig_test(name, opts_list, func, *args, **kwargs)

    testlib.test = filtering_test

    done_file = os.environ.get('GHC_SUITE_DONE_FILE')
    done = set()
    if done_file and os.path.exists(done_file):
        with open(done_file, encoding='utf-8') as f:
            for line in f:
                parts = line.rstrip('\n').split('\t')
                if len(parts) >= 3 and parts[0] not in ('start', 'hung', 'end'):
                    done.add((parts[1], parts[2]))

    orig_common_work = getattr(testlib, 'test_common_work', None)
    if orig_common_work is not None and done:
        async def resume_common_work(name, opts, func, args, _orig=orig_common_work, _done=done):
            if _done:
                pool = []
                if getattr(opts, 'only_ways', None) is not None:
                    pool.extend(str(w) for w in opts.only_ways)
                else:
                    for attr in ('run_ways', 'compile_ways', 'other_ways'):
                        pool.extend(str(w) for w in getattr(testlib.config, attr, []))
                    pool.extend(str(w) for w in getattr(opts, 'extra_ways', []))
                rem = []
                for w in pool:
                    if (str(name), w) not in _done and w not in rem:
                        rem.append(w)
                opts.only_ways = rem
            return await _orig(name, opts, func, args)
        testlib.test_common_work = resume_common_work

    orig_run = testlib.simple_run
    orig_run_cmd = testlib.runCmd

    async def target_simple_run(name, way, prog, extra_run_opts):
        opts = testlib.getTestOpts()
        wrapper = opts.target_wrapper or testlib.config.target_wrapper
        if wrapper is None:
            return await orig_run(name, way, prog, extra_run_opts)
        # Per-test guest-side limit above the driver's own limit: give this
        # run's target_wrapper its own `env GHC_SUITE_GUEST_TIMEOUT=N ...'
        # so no shared variable outlives a test with a large multiplier.
        needed = int(math.ceil(testlib.config.timeout * opts.run_timeout_multiplier)) + 15
        saved_tw = opts.target_wrapper
        run_wrapper = 'env GHC_SUITE_GUEST_TIMEOUT=%d %s' % (needed, wrapper)
        opts.target_wrapper = run_wrapper
        try:
            if os.environ.get('GHC_SUITE_STAGE') == '1':
                await orig_run_cmd('cd "%s" && GHC_SUITE_STAGE_ONLY=1 %s %s'
                                   % (opts.testdir, wrapper, prog))
            prefix = opts.cmd_wrapper
            if prefix is not None:
                def in_target(cmd, _w=run_wrapper, _prefix=prefix):
                    if cmd.startswith(_w + ' '):
                        rest = cmd[len(_w) + 1:]
                        return '%s --shell %s' % (_w, shlex.quote(_prefix(rest)))
                    return _prefix(cmd)
                opts.cmd_wrapper = in_target
            try:
                r = await orig_run(name, way, prog, extra_run_opts)
                if failmark and os.path.exists(failmark):
                    testlib.stopNow()
                return r
            finally:
                opts.cmd_wrapper = prefix
        finally:
            opts.target_wrapper = saved_tw

    testlib.simple_run = target_simple_run

    # exec'd by runtests.py via exec(f.read()) inside module scope: mirror the
    # wrapped hooks into that namespace so runtests.py's own `test` and
    # `simple_run` (bound earlier or later from testlib) call our wrappers.
    try:
        import __main__ as _main
        g = globals()
        targets = [g] if g is _main.__dict__ else [g, _main.__dict__]
        for _k in ('test', 'simple_run', 'do_test', 'test_common_work'):
            for _d in targets:
                if hasattr(testlib, _k):
                    _d[_k] = getattr(testlib, _k)
    except Exception:
        pass


_ghc_suite_driver_setup()
