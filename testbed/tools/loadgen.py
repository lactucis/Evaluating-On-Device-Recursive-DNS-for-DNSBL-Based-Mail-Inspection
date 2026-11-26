#!/usr/bin/env python3
"""Open-loop message generator for the DNSBL testbed (runs inside the inspection namespace).

Messages arrive as a Poisson process at --rate messages/s, independently of how fast Rspamd
answers (open loop: a slow system does not reduce the offered load). Each message is sent to
Rspamd's /checkv2 endpoint with a sender IP from the test DNSBL ground truth, and one row per
message is written to messages.csv.

Sender IPs are drawn uniformly from a pool of --pool addresses. A small pool means the same
names repeat often (more resolver cache hits); a large pool means mostly new names.

The 'Hostname' header passes the sender's reverse-DNS name as an MTA would, so Rspamd does not
perform its own PTR lookup before the DNSBL lookup.
"""
import argparse, asyncio, csv, json, os, random, time

ap = argparse.ArgumentParser()
ap.add_argument('--rate', type=float, required=True, help='offered load, messages per second')
ap.add_argument('--duration', type=float, required=True, help='measurement period (s)')
ap.add_argument('--warmup', type=float, default=0.0, help='warm-up period before measurement (s)')
ap.add_argument('--pool', type=int, default=65536, help='number of distinct sender IPs used')
ap.add_argument('--deadline', type=float, default=5.0, help='per-message inspection deadline (s)')
ap.add_argument('--max-outstanding', type=int, default=20000)
ap.add_argument('--procs', type=int, default=0,
                help='generator worker processes (0 = auto: one per 1,500 msg/s, at most 4)')
ap.add_argument('--seed', type=int, default=1)
ap.add_argument('--truth', default='/var/lib/dnsbl-testbed/dnsbl/ground_truth.csv')
ap.add_argument('--host', default='127.0.0.1')
ap.add_argument('--port', type=int, default=11333)
ap.add_argument('--run-id', default='run')
ap.add_argument('--out', required=True, help='output directory')
a = ap.parse_args()

rng = random.Random(a.seed)
truth = [(r['ip'], int(r['listed'])) for r in csv.DictReader(open(a.truth))]
pool = rng.sample(truth, min(a.pool, len(truth)))

FIELDS = ['run_id', 'msg_id', 'phase', 'ip', 'expected_listed', 't_sched_s', 't_send_s', 't_done_s',
          'latency_ms', 'send_lag_ms', 'http_status', 'rspamd_time_ms', 'outcome', 'correct',
          'tb_symbols', 'error']


def classify(symbols):
    """Map the test-DNSBL symbols of one Rspamd result to an outcome category (Table 2).

    Rspamd's RBL module adds TEST_BL_LISTED / TEST_BL_POLICY for the configured return codes
    and TEST_BL_FAIL when the DNS lookup failed (verified by tests/acceptance.sh: resolver
    stopped, upstream loss 100%). No TEST_BL symbol means a valid negative answer.
    Returned symbol strings keep Rspamd's options, e.g. 'TEST_BL_FAIL[...]'.
    """
    tb = sorted(s for s in symbols if s.startswith('TEST_BL'))
    shown = [s + ('[' + '/'.join(map(str, symbols[s].get('options', []))) + ']'
                  if symbols[s].get('options') else '') for s in tb]
    if 'TEST_BL_LISTED' in tb:
        return 'listed', shown
    if 'TEST_BL_POLICY' in tb:
        return 'policy_error', shown
    if 'TEST_BL_FAIL' in tb:
        return 'dns_failure', shown
    if tb:
        return 'other_or_unknown', shown
    return 'not_listed', shown


async def one(msg_id, phase, ip, exp, t0, t_sched, rows, stats):
    body = (f'From: sender@example.test\r\nTo: rcpt@example.test\r\nSubject: load {msg_id}\r\n'
            f'Date: Thu, 26 Nov 2026 00:00:00 +0000\r\n'
            f'Message-ID: <{a.run_id}-{msg_id}@example.test>\r\n\r\nhello\r\n').encode()
    head = (f'POST /checkv2 HTTP/1.1\r\nHost: {a.host}\r\nIP: {ip}\r\n'
            f'Hostname: mx-{ip.replace(".", "-")}.example.test\r\nHelo: mx.example.test\r\n'
            f'From: sender@example.test\r\nRcpt: rcpt@example.test\r\n'
            f'Queue-Id: {a.run_id}-{msg_id}\r\nContent-Length: {len(body)}\r\n'
            f'Connection: close\r\n\r\n').encode()
    t_send = time.monotonic()
    row = dict(run_id=a.run_id, msg_id=msg_id, phase=phase, ip=ip, expected_listed=exp,
               t_sched_s=f'{t_sched - t0:.6f}', t_send_s=f'{t_send - t0:.6f}',
               send_lag_ms=f'{(t_send - t_sched) * 1000:.3f}', http_status='', rspamd_time_ms='',
               outcome='', correct='', tb_symbols='', error='')
    stats['outstanding'] += 1
    try:
        async def exchange():
            r, w = await asyncio.open_connection(a.host, a.port)
            w.write(head + body)
            await w.drain()
            data = await r.read()
            w.close()
            return data
        data = await asyncio.wait_for(exchange(), timeout=a.deadline)
        t_done = time.monotonic()
        status_line, _, rest = data.partition(b'\r\n')
        row['http_status'] = status_line.split()[1].decode() if len(status_line.split()) > 1 else ''
        payload = rest.split(b'\r\n\r\n', 1)[1] if b'\r\n\r\n' in rest else b''
        res = json.loads(payload)
        outcome, tb = classify(res.get('symbols', {}))
        row['outcome'] = outcome
        row['tb_symbols'] = ';'.join(tb)
        if 'time_real' in res:
            row['rspamd_time_ms'] = f"{res['time_real'] * 1000:.3f}"
        if outcome in ('listed', 'not_listed'):
            row['correct'] = int((outcome == 'listed') == bool(exp))
    except asyncio.TimeoutError:
        t_done = time.monotonic()
        row['outcome'] = 'deadline_exceeded'
    except Exception as e:  # connection refused, malformed reply, ...
        t_done = time.monotonic()
        row['outcome'] = 'client_error'
        row['error'] = type(e).__name__ + ':' + str(e)[:80]
    stats['outstanding'] -= 1
    row['t_done_s'] = f'{t_done - t0:.6f}'
    row['latency_ms'] = f'{(t_done - t_send) * 1000:.3f}'
    rows.append(row)


async def generate(k, procs, t0, rows, stats):
    """Worker k of procs: a Poisson stream at rate/procs. The superposition of the workers'
    independent Poisson streams is a Poisson stream at the full rate."""
    rng_k = random.Random(a.seed * 1000 + k)
    rate_k = a.rate / procs
    total = a.warmup + a.duration
    tasks = []
    await asyncio.sleep(max(0.0, t0 - time.monotonic()))     # common start for all workers
    t_next, i = t0, 0
    while True:
        t_next += rng_k.expovariate(rate_k)
        if t_next - t0 >= total:
            break
        delay = t_next - time.monotonic()
        if delay > 0:
            await asyncio.sleep(delay)
        phase = 'warmup' if t_next - t0 < a.warmup else 'measure'
        ip, exp = pool[rng_k.randrange(len(pool))]
        msg_id = k + 1 + procs * i                            # unique across workers
        i += 1
        stats['offered'] += 1
        if stats['outstanding'] >= a.max_outstanding // procs:   # generator-side protection, reported
            stats['dropped'] += 1
            rows.append(dict(run_id=a.run_id, msg_id=msg_id, phase=phase, ip=ip, expected_listed=exp,
                             t_sched_s=f'{t_next - t0:.6f}', outcome='generator_dropped'))
            continue
        tasks.append(asyncio.ensure_future(one(msg_id, phase, ip, exp, t0, t_next, rows, stats)))
    if tasks:
        await asyncio.gather(*tasks)


def worker(k, procs, t0):
    rows, stats = [], {'outstanding': 0, 'dropped': 0, 'offered': 0}
    asyncio.run(generate(k, procs, t0, rows, stats))
    with open(os.path.join(a.out, f'.part{k}.csv'), 'w', newline='') as f:
        w = csv.DictWriter(f, fieldnames=FIELDS, restval='')
        w.writeheader()
        w.writerows(rows)
    json.dump(stats, open(os.path.join(a.out, f'.part{k}.json'), 'w'))


def main():
    import math, multiprocessing as mp
    os.makedirs(a.out, exist_ok=True)
    procs = a.procs or min(4, max(1, math.ceil(a.rate / 1500)))
    t0 = time.monotonic() + 0.5           # leave time for the workers to start
    ps = [mp.Process(target=worker, args=(k, procs, t0)) for k in range(procs)]
    for p in ps:
        p.start()
    for p in ps:
        p.join()
    rows, offered, dropped = [], 0, 0
    for k in range(procs):
        rows += list(csv.DictReader(open(os.path.join(a.out, f'.part{k}.csv'))))
        st = json.load(open(os.path.join(a.out, f'.part{k}.json')))
        offered += st['offered']
        dropped += st['dropped']
        os.remove(os.path.join(a.out, f'.part{k}.csv'))
        os.remove(os.path.join(a.out, f'.part{k}.json'))
    rows.sort(key=lambda r: float(r['t_sched_s']))
    with open(os.path.join(a.out, 'messages.csv'), 'w', newline='') as f:
        w = csv.DictWriter(f, fieldnames=FIELDS, restval='')
        w.writeheader()
        w.writerows(rows)
    meta = dict(vars(a), procs=procs, t0_mono=t0, messages_offered=offered, generator_dropped=dropped,
                pool_listed=sum(e for _, e in pool), wall_s=time.monotonic() - t0)
    with open(os.path.join(a.out, 'loadgen.json'), 'w') as f:
        json.dump(meta, f, indent=2)
    print(f'offered {offered} messages in {meta["wall_s"]:.1f} s with {procs} worker(s) '
          f'(dropped by generator: {dropped})')


main()
