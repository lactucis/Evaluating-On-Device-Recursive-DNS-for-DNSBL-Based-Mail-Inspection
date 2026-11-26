#!/usr/bin/env python3
"""Collect summary.json of the planned runs (E1-E3) into two CSV tables.

  aggregate.py RESULTS_DIR

  RESULTS_DIR/aggregate_runs.csv        one row per run
  RESULTS_DIR/aggregate_conditions.csv  one row per condition (mean, min, max over repetitions)

Only folders named <timestamp>_E<k>-...-rep<n> are used; tagged test runs are ignored.
Raw files are only read, never changed.
"""
import csv, glob, json, os, re, statistics, sys

res = sys.argv[1]
pat = re.compile(r'_(E[123]-.+)-rep(\d+)$')
rows = []
for d in sorted(glob.glob(os.path.join(res, '*'))):
    m = pat.search(os.path.basename(d))
    f = os.path.join(d, 'summary.json')
    if not m or not os.path.exists(f):
        continue
    s = json.load(open(f))
    o = s['outcomes']
    r = {
        'condition': m.group(1), 'rep': int(m.group(2)), 'dir': os.path.basename(d),
        'rate': s['offered_rate_per_s'], 'rate_actual': s['offered_rate_actual_per_s'],
        'pool': s['pool'], 'checks': s['eligible_checks'],
        'C_r': s['C_r_verified_completion'],
        'listed': o.get('listed', 0), 'not_listed': o.get('not_listed', 0),
        'policy_error': o.get('policy_error', 0), 'dns_failure': o.get('dns_failure', 0),
        'deadline_exceeded': o.get('deadline_exceeded', 0), 'client_error': o.get('client_error', 0),
        'misclassified': s['misclassified_vs_ground_truth'],
        'throughput': s['completed_throughput_per_s'],
        'lat_median': s['latency_ms']['median'], 'lat_p95': s['latency_ms']['p95'],
        'lat_p99': s['latency_ms']['p99'], 'lat_max': s['latency_ms']['max'],
        'gen_ok': s['generator_ok'], 'gen_dropped': s['generator_dropped'],
    }
    for sl, v in s.get('resources', {}).items():
        r[f'cpu_{sl}'] = v['avg_cpus_busy']
        r[f'mem_{sl}_max'] = v['memory_mb_max']
        if 'memory_anon_mb_max' in v:
            r[f'anon_{sl}_max'] = v['memory_anon_mb_max']
    rows.append(r)

keys = []
for r in rows:
    keys += [k for k in r if k not in keys]
with open(os.path.join(res, 'aggregate_runs.csv'), 'w', newline='') as fh:
    w = csv.DictWriter(fh, keys); w.writeheader(); w.writerows(rows)

def agg(xs):
    xs = [x for x in xs if x is not None]
    return (statistics.mean(xs), min(xs), max(xs)) if xs else (None, None, None)

conds = {}
for r in rows:
    conds.setdefault(r['condition'], []).append(r)
num = [k for k in keys if k not in ('condition', 'rep', 'dir', 'gen_ok')]
out = []
for c, rs in conds.items():
    o = {'condition': c, 'reps': len(rs), 'gen_ok_all': all(r['gen_ok'] for r in rs)}
    for k in num:
        mean, lo, hi = agg([r.get(k) for r in rs])
        o[k] = None if mean is None else round(mean, 4)
        if k in ('C_r', 'lat_p99', 'lat_median'):
            o[k + '_min'], o[k + '_max'] = lo, hi
    out.append(o)
ckeys = []
for o in out:
    ckeys += [k for k in o if k not in ckeys]
with open(os.path.join(res, 'aggregate_conditions.csv'), 'w', newline='') as fh:
    w = csv.DictWriter(fh, ckeys); w.writeheader(); w.writerows(out)

print(f'{len(rows)} runs, {len(out)} conditions, generator_ok false in '
      f'{sum(1 for r in rows if not r["gen_ok"])} runs')
for o in sorted(out, key=lambda o: o['condition']):
    cpu = ' '.join(f"{k[4:]}={o[k]:.2f}" for k in o if k.startswith('cpu_') and o[k] is not None)
    print(f"{o['condition']:<22} rate={o['rate_actual']:>7.0f} C_r={o['C_r']:.4f} "
          f"[{o['C_r_min']:.4f}-{o['C_r_max']:.4f}] med={o['lat_median'] or 0:>7.1f} "
          f"p99={o['lat_p99'] or 0:>8.1f} [{o['lat_p99_min'] or 0:.0f}-{o['lat_p99_max'] or 0:.0f}] "
          f"pol={o['policy_error']:.0f} dnsf={o['dns_failure']:.0f} dl={o['deadline_exceeded']:.0f} "
          f"cli={o['client_error']:.0f} wrong={o['misclassified']:.0f} gen_ok={o['gen_ok_all']} {cpu}")
