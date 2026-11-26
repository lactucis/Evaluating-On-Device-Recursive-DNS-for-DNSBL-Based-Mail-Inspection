#!/usr/bin/env python3
"""Split DNSBL lookup latency into L, P, and U (Equation 1) from the captures of experiments/run_lpu.sh.

  lpu.py RESULTS_DIR [--delay 20] [--warmup 10] [--duration 60]
  -> RESULTS_DIR/<run>/pcap/lpu.json per run, RESULTS_DIR/lpu_summary.csv, printed table

For one lookup (one DNS query of Rspamd for <reversed IP>.bl.test):
  T = t4 - t1   client side: query sent by the inspector .. response received by the inspector
  R = t3 - t2   resolver side: query received by the resolver .. response sent by the resolver
                (B: resolver side of the LAN; C: the same loopback capture, so R = T)
  U = elapsed upstream waiting on the lookup's path: union of the upstream exchanges for the same
      name that overlap [t2, t3], each from query send to response arrival
  L = T - R     client-resolver exchange (0 in C by construction: loopback transfer is in P)
  P = R - U     resolver-local processing and waiting outside upstream waits
tc netem delays outgoing packets before tcpdump sees them, so an upstream query is captured
DELAY ms after the resolver sent it. The configured one-way delay is therefore subtracted from
the captured query time (netem was configured without jitter).
Rspamd's DNSBL monitoring query (1.0.0.127.bl.test) is excluded. Only lookups that start after
the warm-up and before the end of the measurement phase (relative to the first client query)
are used. Raw captures are only read.
"""
import argparse, csv, glob, json, os, re, statistics, struct

ap = argparse.ArgumentParser()
ap.add_argument('results')
ap.add_argument('--delay', type=float, default=20.0, help='configured one-way upstream delay (ms)')
ap.add_argument('--warmup', type=float, default=10.0)
ap.add_argument('--duration', type=float, default=60.0)
a = ap.parse_args()
MONITOR = '1.0.0.127.bl.test'


def packets(path):
    """Yield (t_seconds, src, sport, dst, dport, txid, is_response, qname) for UDP/53 IPv4 packets."""
    with open(path, 'rb') as f:
        gh = f.read(24)
        magic = struct.unpack('<I', gh[:4])[0]
        if magic == 0xa1b23c4d:
            div, end = 1e9, '<'
        elif magic == 0xa1b2c3d4:
            div, end = 1e6, '<'
        else:
            raise ValueError(f'{path}: unsupported pcap magic {magic:#x}')
        linktype = struct.unpack(end + 'I', gh[20:24])[0]
        if linktype != 1:
            raise ValueError(f'{path}: link type {linktype} (expected Ethernet)')
        while True:
            h = f.read(16)
            if len(h) < 16:
                return
            sec, frac, incl, _ = struct.unpack(end + 'IIII', h)
            d = f.read(incl)
            if len(d) < 14 + 20 + 8 + 12 or struct.unpack('!H', d[12:14])[0] != 0x0800:
                continue
            ihl = (d[14] & 0x0F) * 4
            if d[23] != 17:
                continue
            src, dst = '.'.join(map(str, d[26:30])), '.'.join(map(str, d[30:34]))
            u = 14 + ihl
            sport, dport = struct.unpack('!HH', d[u:u + 4])
            dns = d[u + 8:]
            if len(dns) < 12:
                continue
            txid, flags = struct.unpack('!HH', dns[:4])
            labels, i = [], 12
            while i < len(dns) and dns[i] != 0:
                n = dns[i]
                labels.append(dns[i + 1:i + 1 + n].decode('ascii', 'replace'))
                i += 1 + n
            yield sec + frac / div, src, sport, dst, dport, txid, bool(flags & 0x8000), '.'.join(labels).lower()


def exchanges(path):
    """Map (client addr, client port, txid, qname) -> [t_query, t_response] (first of each)."""
    ex = {}
    for t, src, sp, dst, dp, txid, resp, q in packets(path):
        if resp:
            k = (dst, dp, txid, q)
            if k in ex and ex[k][1] is None:
                ex[k][1] = t
        else:
            k = (src, sp, txid, q)
            if k not in ex:
                ex[k] = [t, None]
    return ex


def union_len(iv):
    tot, cur = 0.0, None
    for s, e in sorted(iv):
        if cur is None or s > cur[1]:
            if cur:
                tot += cur[1] - cur[0]
            cur = [s, e]
        else:
            cur[1] = max(cur[1], e)
    if cur:
        tot += cur[1] - cur[0]
    return tot


def pct(xs, p):
    xs = sorted(xs)
    k = (len(xs) - 1) * p / 100
    lo, hi = int(k), min(int(k) + 1, len(xs) - 1)
    return xs[lo] + (xs[hi] - xs[lo]) * (k - lo)


def stats(xs):
    if not xs:
        return None
    return {'n': len(xs), 'mean': round(statistics.mean(xs), 3), 'median': round(pct(xs, 50), 3),
            'p99': round(pct(xs, 99), 3)}


rows = []
for d in sorted(glob.glob(os.path.join(a.results, '*_LPU-*'))):
    m = re.search(r'_LPU-([BC])-r(\d+)-rep(\d+)$', d)
    pc = os.path.join(d, 'pcap')
    if not m or not os.path.isdir(pc):
        continue
    cfg, rate, rep = m.group(1), int(m.group(2)), int(m.group(3))
    client = exchanges(os.path.join(pc, 'client.pcap'))
    resolver = client if cfg == 'C' else exchanges(os.path.join(pc, 'resolver_client.pcap'))
    up = {}
    for (_, _, _, q), (tq, tr) in exchanges(os.path.join(pc, 'upstream.pcap')).items():
        if tr is not None:
            up.setdefault(q, []).append((tq - a.delay / 1000, tr))
    lookups = [(k, v) for k, v in client.items() if k[3] != MONITOR and k[3].endswith('bl.test')]
    t_first = min(v[0] for _, v in lookups)
    t_lo, t_hi = t_first + a.warmup, t_first + a.warmup + a.duration
    comp = {'hit': {x: [] for x in 'TLPU'}, 'miss': {x: [] for x in 'TLPU'}}
    unanswered = unmatched = 0
    for k, (t1, t4) in lookups:
        if not t_lo <= t1 < t_hi:
            continue
        if t4 is None:
            unanswered += 1
            continue
        rv = resolver.get(k)
        if not rv or rv[1] is None:
            unmatched += 1
            continue
        t2, t3 = rv
        iv = [(max(s, t2), min(e, t3)) for s, e in up.get(k[3], []) if s < t3 and e > t2]
        U = union_len(iv)
        T, R = t4 - t1, t3 - t2
        cat = 'miss' if U > 0 else 'hit'
        for x, val in zip('TLPU', (T, T - R, R - U, U)):
            comp[cat][x].append(val * 1000)
    res = {'config': cfg, 'rate': rate, 'rep': rep, 'delay_ms': a.delay,
           'unanswered': unanswered, 'unmatched': unmatched,
           'lookups': {c: len(comp[c]['T']) for c in comp},
           'ms': {c: {x: stats(comp[c][x]) for x in 'TLPU'} for c in comp}}
    json.dump(res, open(os.path.join(pc, 'lpu.json'), 'w'), indent=2)
    rows.append(res)

# summary: mean over repetitions of per-run medians / p99 (ms)
out = []
keys = sorted({(r['config'], r['rate']) for r in rows}, key=lambda k: (k[1], k[0]))
for cfg, rate in keys:
    rs = [r for r in rows if r['config'] == cfg and r['rate'] == rate]
    for c in ('miss', 'hit'):
        o = {'config': cfg, 'rate': rate, 'kind': c, 'reps': len(rs),
             'lookups_per_run': round(statistics.mean(r['lookups'][c] for r in rs)),
             'unanswered': sum(r['unanswered'] for r in rs), 'unmatched': sum(r['unmatched'] for r in rs)}
        for x in 'TLPU':
            for s in ('median', 'p99', 'mean'):
                vals = [r['ms'][c][x][s] for r in rs if r['ms'][c][x]]
                o[f'{x}_{s}'] = round(statistics.mean(vals), 3) if vals else None
        out.append(o)
if out:
    with open(os.path.join(a.results, 'lpu_summary.csv'), 'w', newline='') as fh:
        w = csv.DictWriter(fh, list(out[0])); w.writeheader(); w.writerows(out)
for o in out:
    f = lambda x, s: '   -  ' if o[f'{x}_{s}'] is None else f"{o[f'{x}_{s}']:7.3f}"
    print(f"{o['config']} r{o['rate']:<5} {o['kind']:<4} n/run={o['lookups_per_run']:>6} "
          f"T med {f('T','median')} p99 {f('T','p99')} | L med {f('L','median')} p99 {f('L','p99')} | "
          f"P med {f('P','median')} p99 {f('P','p99')} | U med {f('U','median')} p99 {f('U','p99')} "
          f"| unans {o['unanswered']} unmatched {o['unmatched']}")
