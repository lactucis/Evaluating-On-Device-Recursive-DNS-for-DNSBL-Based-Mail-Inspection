#!/usr/bin/env python3
"""Share of measured checks whose sender address had not appeared earlier in the same run.

  first_seen.py RESULTS_DIR  -> RESULTS_DIR/first_seen.csv and a printed summary

Every run starts with an empty resolver cache and runs for 70 s, shorter than the 300 s
positive and negative TTLs of the test zone. A check for an address that already appeared
earlier in the run can therefore be answered from the resolver cache; a first appearance
needs an upstream query. Sender addresses are drawn uniformly with replacement, so with a
fixed pool the share of first appearances falls as the offered load rises. Messages the
generator did not send (generator_dropped) are ignored. Raw files are only read.
"""
import csv, glob, os, re, statistics, sys

res = sys.argv[1]
pat = re.compile(r'_(E[123]-.+)-rep(\d+)$')
out = []
for d in sorted(glob.glob(os.path.join(res, '*'))):
    m = pat.search(os.path.basename(d))
    if not m or not os.path.exists(os.path.join(d, 'summary.json')):
        continue
    rows = [r for r in csv.DictReader(open(os.path.join(d, 'messages.csv')))
            if r['outcome'] != 'generator_dropped']
    rows.sort(key=lambda r: float(r['t_sched_s']))
    seen, first, measured = set(), 0, 0
    for r in rows:
        new = r['ip'] not in seen
        seen.add(r['ip'])
        if r['phase'] == 'measure':
            measured += 1
            first += new
    out.append({'condition': m.group(1), 'rep': m.group(2), 'measured': measured,
                'first_seen_share': round(first / measured, 4) if measured else ''})
with open(os.path.join(res, 'first_seen.csv'), 'w', newline='') as fh:
    w = csv.DictWriter(fh, ['condition', 'rep', 'measured', 'first_seen_share'])
    w.writeheader(); w.writerows(out)
by = {}
for o in out:
    by.setdefault(o['condition'], []).append(o['first_seen_share'])
for c in sorted(by):
    print(f'{c:<22} {statistics.mean(by[c]) * 100:6.2f} %')
