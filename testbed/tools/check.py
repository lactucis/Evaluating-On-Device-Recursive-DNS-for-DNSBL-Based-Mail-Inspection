#!/usr/bin/env python3
"""Send test messages to Rspamd (/checkv2) and report the DNSBL outcome per message.

Run inside the inspection namespace:
    ip netns exec insp python3 tools/check.py --n 20
Each message uses a sender IP from the ground-truth list; the result is compared with the
expected listing state. This is a functional check, not the load generator.
"""
import argparse, csv, json, random, time, urllib.request

ap = argparse.ArgumentParser()
ap.add_argument('--n', type=int, default=10)
ap.add_argument('--truth', default='/var/lib/dnsbl-testbed/dnsbl/ground_truth.csv')
ap.add_argument('--url', default='http://127.0.0.1:11333/checkv2')
ap.add_argument('--seed', type=int, default=7)
a = ap.parse_args()

rows = list(csv.DictReader(open(a.truth)))
rng = random.Random(a.seed)
listed = [r['ip'] for r in rows if r['listed'] == '1']
unlisted = [r['ip'] for r in rows if r['listed'] == '0']
sample = [(ip, 1) for ip in rng.sample(listed, a.n // 2)] + \
         [(ip, 0) for ip in rng.sample(unlisted, a.n - a.n // 2)]
rng.shuffle(sample)

body = (b'From: sender@example.test\r\nTo: rcpt@example.test\r\nSubject: test\r\n'
        b'Message-ID: <tb-%d@example.test>\r\n\r\nhello\r\n')
ok = 0
for k, (ip, exp) in enumerate(sample):
    # 'Hostname' carries the sender's reverse-DNS name, as an MTA (e.g. Postfix) passes it to
    # Rspamd. Without it Rspamd performs its own PTR lookup, which a real MTA-integrated
    # deployment does not do and which is outside the DNSBL check measured in the paper.
    req = urllib.request.Request(a.url, data=body % k, method='POST',
                                 headers={'IP': ip, 'From': 'sender@example.test',
                                          'Rcpt': 'rcpt@example.test', 'Helo': 'mx.example.test',
                                          'Hostname': 'mx-' + ip.replace('.', '-') + '.example.test'})
    t0 = time.perf_counter()
    res = json.load(urllib.request.urlopen(req, timeout=30))
    dt = (time.perf_counter() - t0) * 1000
    syms = [s for s in res.get('symbols', {}) if s.startswith('TEST_BL')]
    got = 1 if 'TEST_BL_LISTED' in syms else 0
    ok += got == exp
    print(f'{ip:15s} expected={"listed" if exp else "not listed":10s} symbols={",".join(syms) or "-":16s} '
          f'{"OK" if got == exp else "MISMATCH"}  {dt:6.1f} ms')
print(f'{ok}/{len(sample)} matched')
