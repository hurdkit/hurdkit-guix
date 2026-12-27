#!/usr/bin/env python3
# Compare a testsuite run directory with a known-failures list (README has the rules).
import argparse
import os
import re
import sys
from collections import Counter

GOOD = ('pass', 'xfail')
SUMMARY_LINES = (
    (r'^\s+(\d+)\s+expected passes$', 'pass'),
    (r'^\s+(\d+)\s+expected failures$', 'xfail'),
    (r'^\s+(\d+)\s+caused framework failures$', 'framework-fail'),
    (r'^\s+(\d+)\s+unexpected passes$', 'xpass'),
    (r'^\s+(\d+)\s+unexpected failures$', 'fail'),
    (r'^\s+(\d+)\s+unexpected stat failures$', 'stat-fail'),
)
VERDICT_PRIORITY = ('hung', 'framework-fail', 'fail', 'stat-fail', 'xpass',
                    'fragile-fail', 'fragile-pass', 'pass')


def load_known(path):
    rows = {}
    with open(path, encoding='utf-8') as f:
        for lineno, line in enumerate(f, 1):
            line = line.rstrip('\n')
            if not line.strip() or line.lstrip().startswith('#'):
                continue
            fields = line.split('\t')
            sometimes = False
            skip = False
            if fields and fields[0].strip() == 'sometimes':
                sometimes = True
                fields = fields[1:]
            elif fields and fields[0].strip() == 'skip':
                skip = True
                fields = fields[1:]
            if len(fields) != 4 or any(not x.strip() for x in fields):
                raise ValueError('%s:%d: expected 4 non-empty tab-separated fields' % (path, lineno))
            g, t, w, why = (x.strip() for x in fields)
            why_l = why.lower()
            if not skip and not (why_l.startswith('linux too:') or why_l.startswith('open:')
                                 or re.search(r'hurdkit/[a-z0-9_.-]+#\d+', why_l)):
                raise ValueError('%s:%d: WHY must say "Linux too: ...", "open: ..." or name a hurdkit/...#N request' % (path, lineno))
            key = (g, t, w)
            if key in rows:
                raise ValueError('%s:%d: duplicate row for %s %s(%s)' % (path, lineno, g, t, w))
            rows[key] = {'why': why, 'sometimes': sometimes, 'skip': skip}
    return rows


def parse_results(path):
    cases = {}
    starts = Counter()
    if not os.path.exists(path):
        return cases, starts
    with open(path, encoding='utf-8', errors='replace') as f:
        for line in f:
            fields = line.rstrip('\n').split('\t')
            if len(fields) < 3:
                continue
            kind, test, way = fields[0], fields[1], fields[2]
            key = (test, way)
            entry = cases.setdefault(key, {'kinds': set(), 'expect': ''})
            if kind == 'start':
                starts[way] += 1
                if len(fields) > 3 and fields[3]:
                    entry['expect'] = fields[3].split()[0]
            entry['kinds'].add(kind)
    verdicts = {}
    for key, entry in cases.items():
        v = next((k for k in VERDICT_PRIORITY if k in entry['kinds']), None)
        if v is None:
            v = 'xfail' if ('end' in entry['kinds'] and entry['expect'] == 'fail') else 'no-verdict'
        verdicts[key] = v
    return verdicts, starts


def parse_one_attempt(gdir, label):
    sfile = os.path.join(gdir, 'summary.txt')
    rfile = os.path.join(gdir, 'results.tsv')
    imark = os.path.join(gdir, 'incomplete')
    why = None
    if os.path.exists(imark):
        why = open(imark, encoding='utf-8', errors='replace').read().strip() or 'incomplete'
    if not os.path.isfile(sfile) or not os.path.getsize(sfile):
        if not why:
            why = 'missing summary.txt (driver did not finish)'
        cases, starts = parse_results(rfile)
        return {'label': label, 'incomplete': why, 'cases': cases, 'summary': {}, 'starts': starts}
    text = open(sfile, encoding='utf-8', errors='replace').read()
    verdicts, starts = parse_results(rfile)
    counts = Counter(verdicts.values())
    summary = {}
    mismatch = []
    for pat, field in SUMMARY_LINES:
        m = re.search(pat, text, re.M)
        if not m:
            mismatch.append('summary lacks field %s' % field)
        else:
            summary[field] = int(m.group(1))
            # A case started and still without a verdict at summary time can
            # only happen if the summary came from another run or was cut.
            counted = counts[field] + (counts['no-verdict'] if field == 'fail' else 0)
            # On a stopped-guest attempt, results are already failing via
            # `why` and `hung` cases, and failures seen after failmark are
            # booked `hung` rather than `fail`. On a normal attempt the
            # summary and results.tsv must agree exactly.
            if field == 'fail' and why:
                continue
            if summary[field] != counted and summary[field] != counts[field]:
                mismatch.append('%s: summary %d != results.tsv %d' % (field, summary[field], counts[field]))
    m = re.search(r'^\s+(\d+)\s+were skipped$', text, re.M)
    summary['skipped'] = int(m.group(1)) if m else 0
    m = re.search(r'^\s+(\d+)\s+fragile tests$', text, re.M)
    fsum = int(m.group(1)) if m else -1
    if fsum != counts['fragile-pass'] + counts['fragile-fail']:
        mismatch.append('fragile: summary %d != results.tsv %d' % (fsum, counts['fragile-pass'] + counts['fragile-fail']))
    summary['fragile-fail'] = counts['fragile-fail']
    summary['fragile-pass'] = counts['fragile-pass']
    summary['started'] = sum(starts.values())
    m = re.search(r'^(\S+)\s+spent to go through$', text, re.M)
    summary['elapsed'] = m.group(1) if m else '?'
    if mismatch and not why:
        why = '; '.join(mismatch)
    return {'label': label, 'incomplete': why, 'cases': verdicts, 'summary': summary, 'starts': starts}


def parse_group(root, group):
    """Parse one group's attempts ($root/G directly, or $root/G/attempt-*/)."""
    gdir = os.path.join(root, group)
    if (os.path.exists(os.path.join(gdir, 'results.tsv'))
            or os.path.exists(os.path.join(gdir, 'summary.txt'))
            or not os.path.isdir(gdir)):
        return merge_attempts(group, [parse_one_attempt(gdir, group)])
    dirs = sorted((d for d in os.listdir(gdir) if d.startswith('attempt-')), key=lambda d: int(d.split('-', 1)[1]) if d.split('-', 1)[1].isdigit() else 0)
    if not dirs:
        return merge_attempts(group, [parse_one_attempt(gdir, group)])
    return merge_attempts(group, [parse_one_attempt(os.path.join(gdir, d), d) for d in dirs])


def merge_attempts(group, attempts):
    cases = {}
    lost = {}  # cases HUNG or NO-VERDICT in an interrupted attempt: never excused
    summary = {'pass': 0, 'xfail': 0, 'fragile-pass': 0, 'fragile-fail': 0,
               'skipped': 0, 'started': 0}
    elapsed_parts = []
    reasons = []
    for a in attempts:
        for k, v in a['summary'].items():
            if k not in ('elapsed', 'skipped'):
                summary[k] = summary.get(k, 0) + v
        # `skipped` is never summed over reboots (a resume attempt's narrowed
        # only_ways makes testlib count unfinished cases as skipped too).
        summary['skipped'] = max(summary['skipped'], a['summary'].get('skipped', 0))
        el = a['summary'].get('elapsed', '?')
        if el != '?':
            elapsed_parts.append(el)
        summary['elapsed'] = '+'.join(elapsed_parts) if elapsed_parts else '?'
        if a['incomplete']:
            reasons.append('%s: %s' % (a['label'], a['incomplete']))
        for key, v in a['cases'].items():
            cases[key] = v
            if v in ('hung', 'no-verdict'):
                lost[key] = v
    started_ways = Counter()
    for (_, w) in cases:
        started_ways[w] += 1
    summary['started'] = len(cases)
    return {'group': group, 'incomplete': '; '.join(reasons) if reasons else None,
            'cases': cases, 'lost': lost, 'summary': summary, 'starts': started_ways}


def main(argv=None):
    ap = argparse.ArgumentParser(description='compare GHC testsuite run with known-failures.tsv')
    ap.add_argument('--known', required=True)
    ap.add_argument('--root', required=True)
    ap.add_argument('--groups', required=True)
    ap.add_argument('--ways', default='normal threaded1')
    ap.add_argument('--only', default='')
    ap.add_argument('--table', default='')
    args = ap.parse_args(argv)

    groups = [g for g in re.split(r'[,\s]+', args.groups.strip()) if g]
    ways_all = args.ways.strip() == 'all'
    ways = set(args.ways.split()) if not ways_all else None
    only_pairs = set()
    if args.only.strip():
        for item in args.only.split():
            if ':' not in item:
                print('FAIL bad GHC_ONLY item %r (want GROUP:TEST)' % item, file=sys.stderr)
                return 2
            only_pairs.add(tuple(item.split(':', 1)))

    try:
        known = load_known(args.known)
    except (OSError, ValueError) as e:
        print('FAIL known-failures list: %s' % e, file=sys.stderr)
        return 2

    failures = 0
    started_ways = Counter()
    totals = Counter()
    now_passing = []
    table = ['group\ttest\tway\tverdict\tlisted']

    parsed = {}
    for group in groups:
        info = parsed[group] = parse_group(args.root, group)
        s = info['summary']
        cases = info['cases']
        started_ways.update(info['starts'])
        if info['incomplete']:
            failures += 1
            print('INCOMPLETE %s: %s' % (group, info['incomplete']))
        g_unexp = g_known = 0
        for (test, way) in sorted(cases):
            v = cases[(test, way)]
            row = known.get((group, test, way))
            listed = 'yes' if row else 'no'
            table.append('\t'.join((group, test, way, v, listed)))
            if v == 'fragile-pass':
                totals['fragile'] += 1
            elif v in GOOD:
                pass  # pass and xfail totals come from `summary` below
            elif v == 'fragile-fail':
                totals['fragile'] += 1
                print('FRAGILE-FAIL %s %s(%s)' % (group, test, way))
            elif v == 'hung':
                totals['hung'] += 1
                failures += 1
                print('HUNG %s %s(%s) guest stopped or group interrupted' % (group, test, way))
            elif v == 'no-verdict':
                totals['noverdict'] += 1
                failures += 1
                print('NO-VERDICT %s %s(%s)' % (group, test, way))
            elif row and not row.get('skip'):
                totals['known'] += 1
                g_known += 1
                print('KNOWN %s %s(%s) %s: %s' % (group, test, way, v, row['why']))
            else:
                totals['unexpected'] += 1
                g_unexp += 1
                print('FAIL %s %s(%s) %s' % (group, test, way, v))
                failures += 1
        for (test, way), lv in sorted(info.get('lost', {}).items()):
            totals['hung'] += 1
            failures += 1
            if cases.get((test, way)) == lv:
                continue  # already printed above as HUNG / NO-VERDICT
            # Even if a later attempt on a fresh guest ran this case again and it
            # passed, its interrupted run was HUNG: HUNG is never excused.
            print('HUNG %s %s(%s) guest stopped in an earlier attempt' % (group, test, way))
        if not s:
            s = {'started': 0, 'pass': 0, 'xfail': 0, 'fragile-pass': 0, 'fragile-fail': 0, 'skipped': 0, 'elapsed': '?'}
        print('GROUP %s started=%d pass=%d xfail=%d fragile=%d skipped=%d known=%d unlisted-fail=%d elapsed=%s%s'
              % (group, s.get('started', 0), s.get('pass', 0), s.get('xfail', 0),
                 s.get('fragile-pass', 0) + s.get('fragile-fail', 0), s.get('skipped', 0),
                 g_known, g_unexp, s.get('elapsed', '?'),
                 ' INCOMPLETE' if info['incomplete'] else ''))

    for (g, t, w), row in sorted(known.items()):
        if g not in groups:
            continue
        if ways is not None and w not in ways:
            continue
        if only_pairs and (g, t) not in only_pairs:
            continue
        if row.get('skip'):
            print('SKIP-LISTED %s %s(%s): %s' % (g, t, w, row['why']))
            continue
        if (t, w) not in parsed[g]['cases']:
            # Test was not run in this way (skipped by upstream's conditions,
            # excluded by name, or left out of --only): do not call it passing.
            continue
        v = parsed[g]['cases'].get((t, w))
        if v == 'pass' and not row['sometimes']:
            now_passing.append((g, t, w))
            print('NOW-PASSING %s %s(%s) (was: %s)' % (g, t, w, row['why']))

    if ways is not None:
        for w in sorted(ways):
            if started_ways[w] == 0:
                failures += 1
                print('FAIL no test ran in requested way %s' % w)
    if sum(started_ways.values()) == 0:
        failures += 1
        print('FAIL no test started in any group')
    if only_pairs:
        seen = set()
        for g in groups:
            for (test, _way) in parsed[g]['cases']:
                seen.add((g, test))
        for pair in sorted(only_pairs):
            if pair not in seen:
                failures += 1
                print('FAIL GHC_ONLY test %s:%s did not run' % pair)

    if args.table:
        with open(args.table, 'w', encoding='utf-8') as f:
            f.write('\n'.join(table) + '\n')

    verdict = 'PASS' if failures == 0 else 'FAIL'
    xfail = sum(parsed[g]['summary'].get('xfail', 0) for g in groups)
    skipped = sum(parsed[g]['summary'].get('skipped', 0) for g in groups)
    fragile_fail = sum(parsed[g]['summary'].get('fragile-fail', 0) for g in groups)
    npass = sum(parsed[g]['summary'].get('pass', 0) for g in groups)
    print('GATE-SUMMARY verdict=%s groups=%d started=%d pass=%d xfail=%d fragile-fail=%d skipped=%d known-failures=%d unlisted-failures=%d hung=%d no-verdict=%d now-passing=%d'
          % (verdict, len(groups), sum(started_ways.values()), npass, xfail,
             fragile_fail, skipped, totals['known'], totals['unexpected'],
             totals['hung'], totals['noverdict'], len(now_passing)))
    return 0 if failures == 0 else 1


if __name__ == '__main__':
    sys.exit(main())
