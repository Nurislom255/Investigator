#!/usr/bin/env python3
# Compares each simulated laptop's report with the profile's "expect" block. Exit code 1 on any mismatch.
import glob, json, os, subprocess, sys, tempfile
HERE = os.path.dirname(os.path.abspath(__file__))
out, names = sys.argv[1], sys.argv[2:]
fails, total, jobs, reps = [], 0, [], {}
for n in names:
    P = json.load(open(os.path.join(HERE, n + '.json'))); E = P['expect']
    js = glob.glob(os.path.join(out, n, 'Results', '*.json'))
    if not js: fails.append((n, 'no report')); continue
    R = json.load(open(js[0], encoding='utf-8-sig')); reps[n] = R
    F = R.get('facts') or {}; C = {c['id']: c for c in R.get('checks') or []}
    for k, v in E.get('facts', {}).items():
        total += 1
        if F.get(k) != v: fails.append((n, 'fact %s = %r, expected %r' % (k, F.get(k), v)))
    for k, v in E.get('checks', {}).items():
        total += 1
        got = C.get(k, {}).get('status')
        if got != v: fails.append((n, 'check %s = %r, expected %r (%s)' % (k, got, v, (C.get(k, {}).get('value') or ''))))
    for k, v in E.get('detailHas', {}).items():
        total += 1
        if v not in (C.get(k, {}).get('detail') or ''): fails.append((n, 'check %s detail lacks %r' % (k, v)))
    for k, v in E.get('valueEq', {}).items():
        total += 1
        if (C.get(k, {}).get('value')) != v: fails.append((n, 'check %s value %r, expected %r' % (k, C.get(k, {}).get('value'), v)))
    errs = [c for c in C.values() if c['id'].startswith('error-')]
    total += 1
    for c in errs: fails.append((n, 'engine error: ' + c['detail'][:200]))
    html = js[0][:-5] + '.html'
    jobs.append({'id': n, 'html': html, 'presets': list(E.get('ui', {}).keys()) + ['gamer1']})
if jobs:
    jf = tempfile.mktemp(suffix='.json'); json.dump(jobs, open(jf, 'w'))
    r = subprocess.run(['node', os.path.join(HERE, 'check-ui.js'), jf], capture_output=True, text=True)
    try: U = json.loads(r.stdout)
    except Exception: U = {}; fails.append(('ui', 'check-ui failed: ' + r.stderr[-500:]))
    for n, u in U.items():
        total += 1
        if u['errors']: fails.append((n, 'page errors: %s' % u['errors'][:3]))
        if u['textLen'] < 500: fails.append((n, 'results page looks empty'))
        E = json.load(open(os.path.join(HERE, n + '.json')))['expect']
        for preset, rows in E.get('ui', {}).items():
            for k, v in rows.items():
                total += 1
                got = u['rows'].get(preset, {}).get(k)
                if got != v: fails.append((n, 'target %s/%s = %r, expected %r' % (preset, k, got, v)))
print('%-36s %-14s %-12s %-30s %s' % ('profile', 'GPU key', 'vendor', 'model shown', 'checks (fail/warn)'))
for n, R in reps.items():
    C = R['checks']; F = R['facts']
    model = next((c['value'] for c in C if c['id'] == 'model'), '')
    print('%-36s %-14s %-12s %-30s %d/%d' % (n, F.get('gpuKey'), F.get('gpuVendor'), model[:30], sum(c['status'] == 'fail' for c in C), sum(c['status'] == 'warn' for c in C)))
print('\n%d expectations checked, %d failed' % (total, len(fails)))
for f in fails: print('  FAIL %s: %s' % f)
sys.exit(1 if fails else 0)
