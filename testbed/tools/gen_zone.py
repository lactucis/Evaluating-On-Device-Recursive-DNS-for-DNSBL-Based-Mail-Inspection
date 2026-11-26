#!/usr/bin/env python3
"""Generate the test DNSBL zone (bl.test) and its ground-truth list.

Sender addresses come from 198.18.0.0/15 (RFC 2544 benchmarking range, never routed on
the Internet). A deterministic fraction of them is listed with 127.0.0.2; the rest are
unlisted and receive NXDOMAIN, following the RFC 5782 convention.
"""
import argparse, ipaddress, os, random

ap = argparse.ArgumentParser()
ap.add_argument('--out', required=True, help='output directory')
ap.add_argument('--pool', type=int, default=65536, help='number of sender addresses from 198.18.0.0')
ap.add_argument('--listed-fraction', type=float, default=0.1)
ap.add_argument('--ttl', type=int, default=300, help='TTL of positive answers (s)')
ap.add_argument('--neg-ttl', type=int, default=300, help='SOA minimum = negative-caching TTL (s)')
ap.add_argument('--seed', type=int, default=1)
a = ap.parse_args()

rng = random.Random(a.seed)
base = ipaddress.IPv4Address('198.18.0.0')
addrs = [base + i for i in range(a.pool)]
listed = set(rng.sample(range(a.pool), int(a.pool * a.listed_fraction)))

def rev(ip):
    return '.'.join(reversed(str(ip).split('.')))

os.makedirs(a.out, exist_ok=True)
with open(os.path.join(a.out, 'bl.test.zone'), 'w') as z, \
     open(os.path.join(a.out, 'ground_truth.csv'), 'w') as g:
    z.write(f'$TTL {a.ttl}\n')
    z.write(f'@ IN SOA ns.bl.test. hostmaster.bl.test. 1 3600 600 86400 {a.neg_ttl}\n')
    z.write('@ IN NS ns.bl.test.\nns IN A 10.10.9.4\n')
    z.write('; RFC 5782 test points\n2.0.0.127 IN A 127.0.0.2\n2.0.0.127 IN TXT "test entry"\n')
    g.write('ip,listed\n')
    for i, ip in enumerate(addrs):
        hit = i in listed
        g.write(f'{ip},{int(hit)}\n')
        if hit:
            z.write(f'{rev(ip)} IN A 127.0.0.2\n')
print(f'bl.test: {len(listed)} listed of {a.pool} addresses, ttl={a.ttl}, neg_ttl={a.neg_ttl}')
