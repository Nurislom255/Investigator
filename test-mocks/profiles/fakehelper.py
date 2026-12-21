#!/usr/bin/env python3
# Stand-in for lqc-helper.exe that answers from the simulated laptop in $LQC_PROFILE
import json, os, sys, time
P = json.load(open(os.environ['LQC_PROFILE']))
H = P['helper']; a = sys.argv[1:]; c = a[0] if a else ''
def out(o): print(json.dumps(o), flush=True)
def dgpu():
    ads = [x for x in H['gpulist']['adapters'] if x['vendorId'] in ('10DE', '1002', '8086')]
    ads.sort(key=lambda x: (x['vendorId'] == '10DE', x['dedicatedMB']), reverse=True)
    return ads[0] if ads else None
if c == 'cpuinfo': out(H['cpuinfo'])
elif c == 'cpu':
    th = int(a[1]); r = H.get('cpuSingle', 1000) if th == 1 else H.get('cpuMulti', 11000)
    for i in range(2, 40, 2): out({'t': i, 'rate': r * (1 - 0.002 * i)})
    if th == 0: time.sleep(1.2)
    out({'done': True, 'threads': th, 'seconds': 10, 'avg': r, 'first': r, 'last': r * 0.95, 'min': r * 0.9, 'max': r, 'sink': 1})
elif c == 'membw': out({'readGBs': H.get('membw', 60), 'threads': 16, 'workingSetMB': 1024, 'sink': 3})
elif c == 'gpulist': out(H['gpulist'])
elif c in ('gpu', 'vram'):
    sel = a[2] if c == 'gpu' and len(a) > 2 else (a[2] if len(a) > 2 else 'auto')
    ads = H['gpulist']['adapters']
    ad = ads[int(sel)] if sel != 'auto' else dgpu()
    if not ad: out({'error': 'no adapter'}); sys.exit(2)
    if c == 'vram':
        mb = int(a[1]); out({'done': True, 'testedMB': mb, 'requestedMB': mb, 'passes': 2, 'errors': 0, 'deviceLost': False, 'seconds': 3}); sys.exit(0)
    out({'adapter': ad['name'], 'index': ads.index(ad), 'vendorId': ad['vendorId'], 'deviceId': ad['deviceId'], 'dedicatedMB': ad['dedicatedMB']})
    g = H.get('gflops', 10000)
    for i in range(1, 6): out({'t': i, 'gflops': g})
    time.sleep(1.5)
    out({'done': True, 'seconds': 120, 'avgGflops': g, 'peakGflops': g * 1.03, 'checks': 40, 'mismatches': 0, 'deviceLost': False})
elif c == 'nvme':
    d = H.get('nvme', {}).get(a[1]) if len(a) > 1 else None
    out(d if d else {'error': 'not an NVMe drive or driver blocks the query'})
elif c == 'disk': out(dict({'sizeMB': 512, 'seqWriteMBs': 3900, 'seqReadMBs': 5100, 'rand4kQ1T1Iops': 18000, 'rand4kQ1T8Iops': 120000, 'writeFirstMBs': 3000, 'writeLastMBs': 2500}, **H.get('disk', {})))
elif c == 'battery': out({'batteries': [{'name': 'BAT0', 'maker': 'SMP', 'designMWh': P.get('batteryWh', 80) * 1000, 'fullMWh': P.get('batteryWh', 80) * 880, 'cycles': 150, 'relative': 0, 'chem': 'LiP'}]})
elif c == 'displays': out(H['displays'])
elif c == 'gpumon':
    m = H.get('gpumon')
    if not m: out({'error': 'no GPU adapter'}); sys.exit(1)
    out({'gpumon': True, 'luid': a[2] if len(a) > 2 else 'auto', 'kmt': True, 'pdh': True})
    t0 = time.time()
    while time.time() - t0 < float(a[1]):
        time.sleep(0.25); out(dict(m, t=round(time.time() - t0, 1)))
else: out({'error': 'unknown command'}); sys.exit(1)
