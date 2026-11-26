#!/usr/bin/env python3
"""Summarise one run directory (messages.csv, loadgen.json, resources.csv) into summary.json.

Only messages scheduled in the measurement phase are counted. With one DNSBL check per
message, verified check completion C_r (Eq. 3) and complete-message inspection F_r (Eq. 4)
coincide: a check is completed when Rspamd returned a valid listed / not-listed result
before the deadline.
"""
import csv, json, os, statistics, sys

run = sys.argv[1]
meta = json.load(open(os.path.join(run, 'loadgen.json')))
rows = [r for r in csv.DictReader(open(os.path.join(run, 'messages.csv'))) if r['phase'] == 'measure']

def pct(xs, p):
    if not xs:
        return None
    xs = sorted(xs)
    k = (len(xs) - 1) * p / 100
    lo, hi = int(k), min(int(k) + 1, len(xs) - 1)
    return xs[lo] + (xs[hi] - xs[lo]) * (k - lo)

counts = {}
for r in rows:
    counts[r['outcome']] = counts.get(r['outcome'], 0) + 1
valid = [r for r in rows if r['outcome'] in ('listed', 'not_listed')]
lat = [float(r['latency_ms']) for r in valid]
rsp = [float(r['rspamd_time_ms']) for r in valid if r['rspamd_time_ms']]
lag = [float(r['send_lag_ms']) for r in rows if r.get('send_lag_ms')]
wrong = sum(1 for r in valid if r['correct'] == '0')

summary = {
    'run_id': meta['run_id'],
    'offered_rate_per_s': meta['rate'],
    'measure_s': meta['duration'],
    'pool': meta['pool'],
    'deadline_s': meta['deadline'],
    'eligible_checks': len(rows),
    'outcomes': counts,
    'C_r_verified_completion': round(len(valid) / len(rows), 6) if rows else None,
    'misclassified_vs_ground_truth': wrong,
    'completed_throughput_per_s': round(len(valid) / meta['duration'], 3),
    'latency_ms': {k: (round(v, 3) if v is not None else None) for k, v in
                   {'median': pct(lat, 50), 'p95': pct(lat, 95), 'p99': pct(lat, 99),
                    'max': max(lat) if lat else None}.items()},
    'rspamd_scan_ms_median': round(pct(rsp, 50), 3) if rsp else None,
    'generator_send_lag_ms_p99': round(pct(lag, 99), 3) if lag else None,
    'generator_procs': meta.get('procs', 1),
    'generator_dropped': meta.get('generator_dropped', 0),
}
# the offered load is trustworthy only if the generator actually offered the planned rate
# (measurement-phase messages / duration within 3% of --rate) and dropped nothing.
# Send lag (scheduled vs actual send time) is reported separately; it grows when the system
# under test is overloaded and many connections stay open.
offered_rate = len(rows) / meta['duration'] if meta['duration'] else 0
summary['offered_rate_actual_per_s'] = round(offered_rate, 2)
summary['generator_ok'] = bool(abs(offered_rate - meta['rate']) <= 0.03 * meta['rate']
                               and summary['generator_dropped'] == 0)

# resources during the measurement phase
res_file = os.path.join(run, 'resources.csv')
if os.path.exists(res_file):
    t_start = meta['t0_mono'] + meta['warmup']
    t_end = t_start + meta['duration']
    per = {}
    for r in csv.DictReader(open(res_file)):
        t = float(r['t_mono'])
        if t_start <= t <= t_end:
            per.setdefault(r['slice'], []).append((t, int(r['cpu_usage_usec']), int(r['memory_bytes']),
                                                    int(r.get('memory_anon_bytes') or 0)))
    summary['resources'] = {}
    for s, xs in per.items():
        if len(xs) < 2:
            continue
        dt = xs[-1][0] - xs[0][0]
        cpu_s = (xs[-1][1] - xs[0][1]) / 1e6
        summary['resources'][s] = {
            'cpu_seconds': round(cpu_s, 3),
            'avg_cpus_busy': round(cpu_s / dt, 3) if dt > 0 else None,
            'memory_mb_max': round(max(x[2] for x in xs) / 2**20, 1),
            'memory_mb_mean': round(statistics.mean(x[2] for x in xs) / 2**20, 1),
            'memory_anon_mb_max': round(max(x[3] for x in xs) / 2**20, 1),
        }

json.dump(summary, open(os.path.join(run, 'summary.json'), 'w'), indent=2)
print(json.dumps(summary, indent=2))
