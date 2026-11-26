#!/usr/bin/env python3
"""Sample CPU time and memory of the testbed host slices (cgroup v2) until stopped.

Writes resources.csv with one row per slice per sample:
  t_mono, slice, cpu_usage_usec (cumulative), memory_bytes (current, includes file cache),
  memory_anon_bytes (process memory only: memory.stat 'anon')
t_mono is CLOCK_MONOTONIC (same clock as loadgen.json 't0_mono'), so samples can be aligned
with the measurement period. CPU utilisation is computed from differences of cpu_usage_usec.
"""
import argparse, csv, os, signal, time

ap = argparse.ArgumentParser()
ap.add_argument('--out', required=True)
ap.add_argument('--interval', type=float, default=1.0)
ap.add_argument('--slices', default='insp,res,dnsbl')
a = ap.parse_args()

BASE = '/sys/fs/cgroup/tb.slice'
running = True
signal.signal(signal.SIGTERM, lambda *_: globals().__setitem__('running', False))
signal.signal(signal.SIGINT, lambda *_: globals().__setitem__('running', False))

def read(slice_):
    d = os.path.join(BASE, f'tb-{slice_}.slice')
    if not os.path.isdir(d):
        return None
    usage = 0
    for line in open(os.path.join(d, 'cpu.stat')):
        k, v = line.split()
        if k == 'usage_usec':
            usage = int(v)
    mem = int(open(os.path.join(d, 'memory.current')).read())
    anon = 0
    for line in open(os.path.join(d, 'memory.stat')):
        k, v = line.split()
        if k == 'anon':
            anon = int(v)
            break
    return usage, mem, anon

os.makedirs(os.path.dirname(os.path.abspath(a.out)), exist_ok=True)
with open(a.out, 'w', newline='') as f:
    w = csv.writer(f)
    w.writerow(['t_mono', 'slice', 'cpu_usage_usec', 'memory_bytes', 'memory_anon_bytes'])
    while running:
        t = time.monotonic()
        for s in a.slices.split(','):
            v = read(s)
            if v:
                w.writerow([f'{t:.6f}', s, v[0], v[1], v[2]])
        f.flush()
        time.sleep(a.interval)
