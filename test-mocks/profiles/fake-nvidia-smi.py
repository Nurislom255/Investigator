#!/usr/bin/env python3
# Stand-in for nvidia-smi.exe, answers from the simulated laptop's "smi" values
import json, os, sys
S = json.load(open(os.environ['LQC_PROFILE']))['smi']
a = sys.argv[1:]
q = [x for x in a if x.startswith('--query-gpu=')]
if q:
    f = q[0].split('=', 1)[1].split(',')
    if 'clocks_throttle_reasons.active' in f and S.get('newDriver'):
        print("Field \"clocks_throttle_reasons.active\" is not a valid field to query."); sys.exit(2)
    print(', '.join(str(S.get(x, '[N/A]')) for x in f))
elif '-d' in a: print('    Power Readings\n        Current Power Limit : %s W\n        Default Power Limit : %s W\n        Max Power Limit : %s W' % (S.get('power.limit'), S.get('power.default_limit'), S.get('power.max_limit')))
else: print('==============NVSMI LOG==============\nProduct Name : %s' % S.get('name'))
