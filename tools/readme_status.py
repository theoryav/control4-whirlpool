#!/usr/bin/env python3
"""Checks (or with --fix, rewrites) the Version and Status columns of the driver
table in README.md against releases.json: for each driver file, the newest
version that is not withdrawn, and that release's status."""
import json, os, re, sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
LABELS = {'rc': 'release candidate', 'stable': 'stable', 'critical': 'stable', 'beta': 'beta', 'alpha': 'alpha'}

def vkey(v):
    return [int(x) for x in re.findall(r'\d+', v)]

def newest():
    data = json.load(open(os.path.join(ROOT, 'releases.json')))
    rels = data['releases'] if isinstance(data, dict) else data
    best = {}
    for r in rels:
        if r.get('status') == 'withdrawn':
            continue
        for name, f in (r.get('files') or {}).items():
            v = f.get('version') or r['version']
            if name not in best or vkey(v) > vkey(best[name][0]):
                best[name] = (v, LABELS.get(r.get('status'), r.get('status')))
    return best

def main():
    fix = '--fix' in sys.argv
    path = os.path.join(ROOT, 'README.md')
    lines = open(path).read().split('\n')
    best, bad = newest(), []
    for i, l in enumerate(lines):
        m = re.match(r'^\| ([^|]+) \| `([^`]+\.c4z)` \| ([^|]+) \| ([^|]+) \| ([^|]+) \|', l)
        if not m or m.group(2) not in best:
            continue
        v, st = best[m.group(2)]
        if m.group(4).strip() != v or m.group(5).strip() != st:
            bad.append(f'{m.group(2)}: README {m.group(4).strip()} / {m.group(5).strip()}, releases.json {v} / {st}')
            lines[i] = l.replace(m.group(0), f'| {m.group(1)} | `{m.group(2)}` | {m.group(3)} | {v} | {st} |', 1)
    if fix:
        open(path, 'w').write('\n'.join(lines))
        print('README driver table updated' if bad else 'README driver table ok')
        return
    if bad:
        sys.exit('README driver table does not match releases.json:\n  ' + '\n  '.join(bad) + '\nrun tools/readme_status.py --fix')
    print('README driver table ok')

main()
