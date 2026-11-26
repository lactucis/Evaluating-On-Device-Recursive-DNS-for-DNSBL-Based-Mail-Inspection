#!/usr/bin/env python3
"""Print the LaTeX body rows of the RQ3 table (E3 conditions) from results/aggregate_conditions.csv.

  python3 testbed/tools/e3_table.py

The reference point is the E2 run at 1000 messages/s with 65,536 sender addresses (one-way
upstream delay 20 ms, loss 0 %, four CPUs, no LAN delay); every other row changes one factor.
Requirement: C_r >= 99 % and p99 <= 1000 ms. Values are means of three runs.
"""
import csv, os

HERE = os.path.dirname(os.path.abspath(__file__))
rows = {r['condition']: r for r in csv.DictReader(open(os.path.join(HERE, '..', '..', 'results',
                                                                     'aggregate_conditions.csv')))}

def cond(cfg, suffix):
    return f'E2-{cfg}-r1000-miss' if suffix is None else f'E3-{cfg}-{suffix}'

def cell(cfg, suffix):
    c = cond(cfg, suffix)
    if c not in rows:
        return ['---', '---', '---']
    p99, cr = float(rows[c]['lat_p99']), float(rows[c]['C_r']) * 100
    ok = 'Yes' if cr >= 99 and p99 <= 1000 else 'No'
    return [f'{p99:.1f}', f'{cr:.2f}', ok]

ROWS = [
    ('Reference point', None),
    (None, 'Upstream delay (one-way)'),
    ('0~ms', 'delay0'), ('10~ms', 'delay10'), ('50~ms', 'delay50'),
    (None, 'Upstream packet loss'),
    ('1\\%', 'loss1'), ('5\\%', 'loss5'),
    (None, 'Total CPUs (memory scaled)'),
    ('2 CPUs, 2~GB', 'cpu2'), ('8 CPUs, 8~GB', 'cpu8'),
    (None, 'LAN delay between B hosts (one-way)'),
    ('0.25~ms', 'lan0.25'), ('1~ms', 'lan1'),
]
for label, key in ROWS:
    if label is None:
        print(f'\\multicolumn{{7}}{{l}}{{\\textit{{{key}}}}} \\\\')
        continue
    print(' & '.join([label] + cell('B', key) + cell('C', key)) + ' \\\\')
