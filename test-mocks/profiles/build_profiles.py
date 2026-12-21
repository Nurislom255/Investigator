#!/usr/bin/env python3
"""Builds simulated gaming-laptop profiles (profiles/*.json) for the Investigator test run.
Each profile is what Windows, nvidia-smi and lqc-helper would report on that laptop, plus the
results Investigator should come to ("expect"). Hardware data from public spec sheets and pci.ids."""
import json, os
HERE = os.path.dirname(os.path.abspath(__file__))

def edid(mfr, code, w, h, hz, texts, year=2023):
    e = [0] * 128
    e[0:8] = [0, 255, 255, 255, 255, 255, 255, 0]
    v = ((ord(mfr[0]) - 64) << 10) | ((ord(mfr[1]) - 64) << 5) | (ord(mfr[2]) - 64)
    e[8], e[9] = v >> 8, v & 255
    pc = int(code, 16) if all(c in '0123456789ABCDEF' for c in code) else 0x1234
    e[10], e[11] = pc & 255, pc >> 8
    e[16], e[17], e[18], e[19], e[20] = 1, year - 1990, 1, 4, 0xA5
    e[21], e[22] = 34, 22
    e[25:35] = [0xEE, 0x91, 0xA3, 0x54, 0x4C, 0x99, 0x26, 0x0F, 0x50, 0x54]
    hb, vb = 160, max(30, int(h * 0.03))
    pclk = int((w + hb) * (h + vb) * hz / 10000)
    o = 54
    e[o], e[o + 1] = pclk & 255, pclk >> 8
    e[o + 2], e[o + 3], e[o + 4] = w & 255, hb & 255, ((w >> 8) << 4) | (hb >> 8)
    e[o + 5], e[o + 6], e[o + 7] = h & 255, vb & 255, ((h >> 8) << 4) | (vb >> 8)
    for i, t in enumerate(texts[:3]):
        o = 72 + 18 * i
        e[o + 3] = 0xFE
        b = (t[:13] + '\n').ljust(13)[:13].encode()
        e[o + 5:o + 18] = list(b)
    e[127] = (256 - sum(e[:127]) % 256) % 256
    return ','.join(map(str, e))

def topo(p, e, psmt, esmt):
    lp = []; core = 0
    for i in range(p):
        for _ in range(2 if i < psmt else 1): lp.append({'p': 1, 'core': core})
        core += 1
    for i in range(e):
        for _ in range(2 if i < esmt else 1): lp.append({'p': 0 if e and p else 1, 'core': core})
        core += 1
    for i, x in enumerate(lp): x['id'] = '%d,%d' % (i // 64, i % 64)
    return {'cores': p + e, 'logical': len(lp), 'pCores': p, 'eCores': e, 'smtCores': psmt + esmt, 'pSmt': psmt, 'eSmt': esmt,
            'classes': 2 if e else 1, 'hybrid': bool(e), 'lp': lp}

IGPU = {'intel': ('Intel(R) UHD Graphics', 'PCI\\VEN_8086&DEV_A788&SUBSYS_00000000&REV_04\\3&11583659&0&10'),
        'iris': ('Intel(R) Iris(R) Xe Graphics', 'PCI\\VEN_8086&DEV_46A6&SUBSYS_00000000&REV_0C\\3&11583659&0&10'),
        'arc': ('Intel(R) Arc(TM) Graphics', 'PCI\\VEN_8086&DEV_7D55&SUBSYS_00000000&REV_08\\3&11583659&0&10'),
        'amd': ('AMD Radeon(TM) Graphics', 'PCI\\VEN_1002&DEV_1681&SUBSYS_00000000&REV_C8\\4&1&0&0041'),
        '780m': ('AMD Radeon 780M Graphics', 'PCI\\VEN_1002&DEV_15BF&SUBSYS_00000000&REV_C1\\4&1&0&0041'),
        '890m': ('AMD Radeon 890M Graphics', 'PCI\\VEN_1002&DEV_150E&SUBSYS_00000000&REV_C1\\4&1&0&0041'),
        '8060s': ('AMD Radeon(TM) 8060S Graphics', 'PCI\\VEN_1002&DEV_1586&SUBSYS_00000000&REV_C1\\4&1&0&0041')}

def profile(id, mfr, model, version, cpu, p, e, psmt, esmt, base, mem, dgpu, igpu, panel, disks, expect,
            smi=None, acpi=None, overlay=None, screenOnDgpu=False, hidden=None, dsr=None, gpumon=None, err=0,
            drvAge=60, cpuW=45, batteryWh=80, gflops=12000, extraGpus=None, memSlots=2, membw=60):
    t = topo(p, e, psmt, esmt)
    gpus, ads = [], []
    luidI, luidD = '00000000_0000D1B2', '00000000_0000E4C1'
    if igpu:
        n, pnp = IGPU[igpu]
        gpus.append({'name': n, 'pnp': pnp, 'driver': '31.0.101.5592', 'driverAgeDays': 120, 'err': 0})
        ads.append({'index': 0, 'name': n, 'vendorId': pnp[8:12], 'deviceId': pnp[17:21], 'subSysId': '00000000', 'revision': 4,
                    'dedicatedMB': 512 if 'AMD' in n else 128, 'sharedMB': 16000, 'luid': luidI, 'software': False})
    if dgpu:
        n, ven, dev, vramGB = dgpu
        pnp = 'PCI\\VEN_%s&DEV_%s&SUBSYS_3C1817AA&REV_A1\\4&2a8b0b1&0&0008' % (ven, dev)
        gpus.append({'name': n, 'pnp': pnp, 'driver': '32.0.15.6636', 'driverAgeDays': drvAge, 'err': err})
        if not err:
            ads.append({'index': len(ads), 'name': n, 'vendorId': ven, 'deviceId': dev, 'subSysId': '3C1817AA', 'revision': 161,
                        'dedicatedMB': int(vramGB * 1024 - 52), 'sharedMB': 16000, 'luid': luidD, 'software': False})
    ads.append({'index': len(ads), 'name': 'Microsoft Basic Render Driver', 'vendorId': '1414', 'deviceId': '008C', 'subSysId': '00000000',
                'revision': 0, 'dedicatedMB': 0, 'sharedMB': 16000, 'luid': '00000000_0000A001', 'software': True})
    pm, pc, w, h, rates, cur, tech, wcm, hcm, ptxt = panel
    inst = 'DISPLAY\\%s%s\\4&2c9bd0b&0&UID8388688' % (pm, pc)
    iface = '\\\\?\\DISPLAY#%s%s#4&2c9bd0b&0&UID8388688#{e6f07b5f-ee97-4a90-b076-33f57bf4eaa7}' % (pm, pc)
    drv = gpus[-1] if (screenOnDgpu or not igpu) else gpus[0]
    drvAd = [a for a in ads if a['name'] == drv['name']]
    modes = [[w, h, r] for r in rates] + [[1920, 1080, 60], [1280, 720, 60]]
    maxw, maxh = w, h
    if dsr:
        modes += [[dsr[0], dsr[1], r] for r in rates]; maxw, maxh = dsr
    disp = {'displays': [{'device': '\\\\.\\DISPLAY1', 'adapter': drv['name'], 'adapterId': drv['pnp'].split('\\4&')[0].split('\\3&')[0],
                          'primary': True, 'current': {'w': w, 'h': h, 'hz': cur, 'bpp': 32}, 'native': {'w': maxw, 'h': maxh},
                          'rates': rates, 'modes': modes, 'monitors': [{'name': 'Generic PnP Monitor', 'interface': iface}]}],
            'targets': [{'source': '\\\\.\\DISPLAY1', 'monitorPath': iface, 'name': '', 'tech': tech,
                         'adapterLuid': drvAd[0]['luid'] if drvAd else luidI, 'currentHz': cur,
                         'preferred': {'w': w, 'h': h, 'hz': max(rates)}}]}
    memList = []
    for i in range(mem[0]):
        memList.append({'Capacity': mem[1] * 1073741824, 'Speed': mem[3], 'ConfiguredClockSpeed': mem[3], 'Manufacturer': 'Samsung',
                        'PartNumber': 'M425R1GB4BB0-CQK', 'DeviceLocator': 'DIMM %d' % i, 'BankLabel': 'BANK %d' % i,
                        'FormFactor': mem[4], 'SMBIOSMemoryType': {'DDR4': 26, 'DDR5': 34, 'LPDDR5': 35, 'LPDDR4': 30}[mem[2]]})
    nvme = {}
    dl = []
    for i, (dn, gb, bus) in enumerate(disks):
        dl.append({'DeviceId': str(i), 'FriendlyName': dn, 'BusType': bus, 'Size': gb * 1000000000, 'HealthStatus': 'Healthy'})
        if bus == 'NVMe':
            nvme[str(i)] = {'criticalWarning': 0, 'temperatureC': 38, 'availableSparePct': 100, 'spareThresholdPct': 10, 'percentageUsed': 2 + i,
                            'dataReadTB': 10.5, 'dataWrittenTB': 8.2 + i, 'powerCycles': 600, 'powerOnHours': 1500 + 100 * i, 'unsafeShutdowns': 20,
                            'mediaErrors': 0, 'errorLogEntries': 0}
    pr = {'id': id, 'cs': {'Manufacturer': mfr, 'Model': model, 'TotalPhysicalMemory': mem[0] * mem[1] * 1073741824 - 300000000, 'PartOfDomain': False,
                          'AdminPasswordStatus': 3, 'PowerOnPasswordStatus': 3},
          'csp': {'Version': version}, 'bios': {'SerialNumber': 'SN' + id[:6].upper(), 'SMBIOSBIOSVersion': 'V1.12', 'ageDays': 500, 'Manufacturer': mfr},
          'cpu': {'Name': cpu, 'NumberOfCores': t['cores'], 'NumberOfLogicalProcessors': t['logical'], 'MaxClockSpeed': base},
          'mem': memList, 'memSlots': memSlots, 'gpus': gpus, 'hiddenGpus': hidden or [], 'disks': dl,
          'monitors': [{'inst': inst, 'mfr': pm, 'code': pc, 'tech': tech, 'wcm': wcm, 'hcm': hcm, 'edid': edid(pm, pc, w, h, max(rates), ptxt)}],
          'acpi': acpi or {}, 'powerOverlay': overlay, 'cpuW': cpuW, 'batteryWh': batteryWh, 'smi': smi,
          'helper': {'membw': membw, 'cpuinfo': t, 'gpulist': {'adapters': ads}, 'displays': disp, 'nvme': nvme, 'gflops': gflops, 'gpumon': gpumon,
                     'cpuSingle': 1000, 'cpuMulti': int(1000 * ((p + 0.25 * psmt) + (e + 0.25 * esmt) * (0.8 if 'AMD' in cpu else 0.55)) * 0.85)},
          'expect': expect}
    json.dump(pr, open(os.path.join(HERE, id + '.json'), 'w'), indent=1)

def smi(name, dev, vram, lim, draw, clk=2100, temp=78, maxlim=None):
    return {'name': name, 'memory.total': vram * 1024 - 300, 'pci.device_id': '0x%s10DE' % dev, 'driver_version': '566.36', 'vbios_version': '95.07.37',
            'pcie.link.gen.max': 4, 'pcie.link.width.max': 8, 'power.draw': draw, 'temperature.gpu': temp, 'clocks.gr': clk, 'clocks.mem': 8000,
            'utilization.gpu': 99, 'power.limit': lim, 'enforced.power.limit': lim, 'power.default_limit': lim, 'power.max_limit': maxlim or lim,
            'power.min_limit': 5, 'clocks.max.gr': 3105, 'clocks.max.mem': 8001, 'clocks_throttle_reasons.active': '0x0000000000000004',
            'clocks_event_reasons.active': '0x0000000000000004', 'pstate': 'P0', 'fan.speed': '[N/A]'}

BEST, BAL = 'ded574b5-45a0-4f42-8737-46345c09c238', '00000000-0000-0000-0000-000000000000'
P240 = ('CSO', '1604', 2560, 1600, [60, 240], 240, 2147483648, 34, 22, ['MNG007DA1-9', 'CSOT T3'])
P165 = ('BOE', '0A1C', 2560, 1600, [60, 165], 165, 2147483648, 34, 22, ['NE160QDM-NY1', 'BOE CQ'])
P144 = ('AUO', '82ED', 1920, 1080, [60, 144], 144, 2147483648, 34, 19, ['B156HAN08.4', 'AUO'])

profile('lenovo-legion-pro5-rtx4060', 'LENOVO', '82WM', 'Legion Pro 5 16IRX8', '13th Gen Intel(R) Core(TM) i7-13700HX', 8, 8, 8, 0, 2100,
        (2, 8, 'DDR5', 4800, 12), ('NVIDIA GeForce RTX 4060 Laptop GPU', '10DE', '28A0', 8), None, P240,
        [('SKHynix_HFS001TEJ9X115N', 1024, 'NVMe'), ('Samsung SSD 990 PRO 2TB', 2000, 'NVMe')],
        smi=smi('NVIDIA GeForce RTX 4060 Laptop GPU', '28A0', 8, 140, 135), acpi={'lenovoMode': 2}, overlay=BAL, screenOnDgpu=True,
        expect={'facts': {'model': 'Legion Pro 5 16IRX8', 'brand': 'Lenovo', 'gpuKey': 'RTX 4060', 'screenHz': 240, 'screenRes': '2560 x 1600', 'storageCount': 2, 'screenOnDgpu': True, 'vendorMode': 'Balanced'},
                'checks': {'gpu-model': 'pass', 'gpu-vram': 'pass', 'gpu-tgp': 'pass', 'perf-mode': 'warn', 'gpu-power': 'pass', 'disk-1': 'pass'},
                'ui': {'gamer2': {'gpu': 'pass', 'cpu': 'pass', 'hz': 'pass'}}})
profile('asus-rog-strix-g16-rtx4070', 'ASUSTeK COMPUTER INC.', 'ROG Strix G614JI_G614JI', '1.0', '13th Gen Intel(R) Core(TM) i9-13980HX', 8, 16, 8, 0, 2200,
        (2, 16, 'DDR5', 4800, 12), ('NVIDIA GeForce RTX 4070 Laptop GPU', '10DE', '2860', 8), 'intel', P165,
        [('Micron_2400_MTFDKBA1T0QFM', 1024, 'NVMe')], dsr=(3840, 2400),
        smi=smi('NVIDIA GeForce RTX 4070 Laptop GPU', '2860', 8, 140, 138), acpi={'asus': {'00120075': 1, '00090020': 0, '00090016': 1}}, overlay=BEST,
        expect={'facts': {'model': 'ROG Strix G614JI', 'brand': 'ASUS', 'gpuKey': 'RTX 4070', 'screenHz': 165, 'screenRes': '2560 x 1600', 'screenOnDgpu': False, 'vendorMode': 'Turbo'},
                'checks': {'gpu-model': 'pass', 'perf-mode': 'info', 'refresh': 'pass', 'model': 'info'}, 'detailHas': {'refresh': 'virtual resolution'},
                'ui': {'gamer3': {'gpu': 'fail', 'cpu': 'pass'}, 'gamer2': {'gpu': 'pass'}}})
profile('asus-tuf-a16-rx7600s', 'ASUSTeK COMPUTER INC.', 'ASUS TUF Gaming A16 FA617NS_FA617NS', '1.0', 'AMD Ryzen 7 7735HS with Radeon Graphics', 8, 0, 8, 0, 3200,
        (2, 8, 'DDR5', 4800, 12), ('AMD Radeon RX 7600S', '1002', '7480', 8), 'amd', P165, [('WD PC SN560 SDDPNQE-512G', 512, 'NVMe')],
        gpumon={'util': 97, 'tempC': 84.5, 'clkMHz': 2150, 'memMHz': 2250, 'powerPct': 96.0}, acpi={'asus': {'00120075': 0}}, gflops=7000,
        expect={'facts': {'model': 'ASUS TUF Gaming A16 FA617NS', 'brand': 'ASUS', 'gpuKey': 'RX 7600S', 'gpuVendor': 'AMD', 'vramGB': 8},
                'checks': {'gpu-model': 'info', 'gpu-vram': 'pass', 'gpu-load': None, 'gpu-temp': 'pass', 'gpu-power': 'info', 'gpu-perf': 'pass', 'gpu-stability': 'pass', 'gpu-sensors': 'info'},
                'ui': {'gamer1': {'gpu': 'pass', 'cpu': 'pass'}, 'gamer2': {'gpu': 'fail', 'cpu': 'fail'}}})
profile('asus-zephyrus-g14-eco-mode', 'ASUSTeK COMPUTER INC.', 'ROG Zephyrus G14 GA403UV_GA403UV', '1.0', 'AMD Ryzen 9 8945HS w/ Radeon 780M Graphics', 8, 0, 8, 0, 4000,
        (8, 4, 'LPDDR5', 6400, 11), None, '780m', ('SDC', '419F', 2880, 1800, [60, 120], 120, 2147483648, 31, 19, ['ATNA40CU05-0', 'Samsung']),
        [('Micron_2400_MTFDKBA1T0QFM', 1024, 'NVMe')], acpi={'asus': {'00120075': 0, '00090020': 1, '00090016': 1}}, memSlots=8,
        expect={'facts': {'model': 'ROG Zephyrus G14 GA403UV', 'gpuKey': None, 'igpu': 'AMD Radeon 780M Graphics', 'screenHz': 120},
                'checks': {'gpu-model': 'warn', 'ram-layout': 'info'}, 'detailHas': {'gpu-model': 'Eco'}, 'ui': {'gamer1': {'gpu': 'fail', 'cpu': 'pass'}}})
profile('msi-katana-15-rtx4050', 'Micro-Star International Co., Ltd.', 'Katana 15 B13VEK', 'REV:1.0', '13th Gen Intel(R) Core(TM) i7-13620H', 6, 4, 6, 0, 2400,
        (1, 16, 'DDR5', 5200, 12), ('NVIDIA GeForce RTX 4050 Laptop GPU', '10DE', '28A1', 6), 'intel', P144, [('Micron_2400_MTFDKBA512QFM', 512, 'NVMe')],
        smi=smi('NVIDIA GeForce RTX 4050 Laptop GPU', '28A1', 6, 45, 44, clk=1750), overlay=BAL,
        expect={'facts': {'model': 'Katana 15 B13VEK', 'brand': 'MSI', 'gpuKey': 'RTX 4050', 'screenHz': 144, 'screenRes': '1920 x 1080'},
                'checks': {'gpu-model': 'pass', 'gpu-tgp': 'fail', 'gpu-vram': 'pass', 'perf-mode': 'info', 'gpu-perf': 'pass'},
                'ui': {'gamer1': {'gpu': 'pass', 'cpu': 'pass', 'hz': 'pass'}}})
profile('hp-omen-16-ryzen-rtx4050', 'HP', 'OMEN by HP Laptop 16-xf0xxx', '', 'AMD Ryzen 7 7840HS w/ Radeon 780M Graphics', 8, 0, 8, 0, 3800,
        (2, 8, 'DDR5', 5600, 12), ('NVIDIA GeForce RTX 4050 Laptop GPU', '10DE', '28E1', 6), '780m', P144,
        [('KIOXIA KBG50ZNV512G', 512, 'NVMe')], smi=smi('NVIDIA GeForce RTX 4050 Laptop GPU', '28E1', 6, 140, 120),
        expect={'facts': {'model': 'OMEN by HP Laptop 16-xf0xxx', 'brand': 'HP', 'gpuKey': 'RTX 4050'}, 'checks': {'gpu-model': 'pass', 'gpu-tgp': 'pass', 'perf-mode': 'info'}, 'valueEq': {'model': 'OMEN by HP Laptop 16-xf0xxx'},
                'ui': {'gamer1': {'gpu': 'pass', 'cpu': 'pass'}, 'gamer2': {'cpu': 'pass', 'gpu': 'fail'}}})
profile('acer-nitro5-rtx3050-old-driver', 'Acer', 'Nitro AN515-57', 'V1.10', '11th Gen Intel(R) Core(TM) i5-11400H @ 2.70GHz', 6, 0, 6, 0, 2700,
        (1, 8, 'DDR4', 3200, 12), ('NVIDIA GeForce RTX 3050 Laptop GPU', '10DE', '25A2', 4), 'iris', P144, [('WDC PC SN530 SDBPNPZ-512G-1014', 512, 'NVMe')],
        smi=smi('NVIDIA GeForce RTX 3050 Laptop GPU', '25A2', 4, 80, 76, clk=1600), drvAge=800, memSlots=2, membw=21,
        expect={'facts': {'model': 'Nitro AN515-57', 'brand': 'Acer', 'gpuKey': 'RTX 3050', 'ramChannel': 'single'},
                'checks': {'gpu-model': 'pass', 'gpu-driver': 'warn', 'gpu-vram': 'pass', 'ram-channel': 'warn', 'gpu-perf': 'pass'},
                'ui': {'gamer1': {'gpu': 'fail', 'cpu': 'fail', 'ram': 'fail'}, 'study': {'cpu': 'pass'}}})
profile('alienware-m16-r2-ultra9', 'Alienware', 'Alienware m16 R2', '', 'Intel(R) Core(TM) Ultra 9 185H', 6, 10, 6, 0, 2300,
        (2, 16, 'DDR5', 5600, 12), ('NVIDIA GeForce RTX 4070 Laptop GPU', '10DE', '2820', 8), 'arc', P240,
        [('NVMe KXG80ZNV1T02 KIOXIA', 1024, 'NVMe')], smi=smi('NVIDIA GeForce RTX 4070 Laptop GPU', '2820', 8, 115, 112), screenOnDgpu=False,
        expect={'facts': {'model': 'Alienware m16 R2', 'brand': 'Alienware', 'gpuKey': 'RTX 4070', 'igpu': 'Intel(R) Arc(TM) Graphics'},
                'checks': {'gpu-model': 'pass', 'model': 'info'}, 'valueEq': {'model': 'Alienware m16 R2'},
                'ui': {'gamer2': {'gpu': 'pass', 'cpu': 'pass'}}})
profile('dell-g15-5520-rtx3060', 'Dell Inc.', 'Dell G15 5520', '', '12th Gen Intel(R) Core(TM) i7-12700H', 6, 8, 6, 0, 2300,
        (2, 8, 'DDR5', 4800, 12), ('NVIDIA GeForce RTX 3060 Laptop GPU', '10DE', '2560', 6), 'iris', P165,
        [('BC711 NVMe SK hynix 512GB', 512, 'NVMe')], smi=smi('NVIDIA GeForce RTX 3060 Laptop GPU', '2560', 6, 115, 110, clk=1700),
        expect={'facts': {'model': 'Dell G15 5520', 'brand': 'Dell', 'gpuKey': 'RTX 3060'}, 'checks': {'gpu-model': 'pass', 'gpu-perf': 'pass'},
                'ui': {'gamer1': {'gpu': 'pass', 'cpu': 'pass'}, 'gamer2': {'gpu': 'fail', 'cpu': 'fail'}}})
profile('lenovo-legion5-2020-gtx1660ti', 'LENOVO', '82B1', 'Lenovo Legion 5 15ARH05', 'AMD Ryzen 7 4800H with Radeon Graphics', 8, 0, 8, 0, 2900,
        (2, 8, 'DDR4', 3200, 12), ('NVIDIA GeForce GTX 1660 Ti', '10DE', '2191', 6), 'amd', P144, [('WDC PC SN730 SDBPNTY-512G-1101', 512, 'NVMe')],
        smi=smi('NVIDIA GeForce GTX 1660 Ti', '2191', 6, 80, 78, clk=1450), acpi={'lenovoMode': 3},
        expect={'facts': {'gpuKey': 'GTX 1660 Ti', 'brand': 'Lenovo', 'model': 'Lenovo Legion 5 15ARH05', 'vendorMode': 'Performance'},
                'checks': {'gpu-model': 'pass', 'gpu-vram': 'pass', 'gpu-tgp': 'pass', 'gpu-perf': 'pass', 'perf-mode': 'info'},
                'ui': {'gamer1': {'gpu': 'fail', 'cpu': 'fail'}, 'study': {'cpu': 'fail'}}})
profile('msi-raider-ge78-rtx4090', 'Micro-Star International Co., Ltd.', 'Raider GE78 HX 13VI', '1.0', '13th Gen Intel(R) Core(TM) i9-13980HX', 8, 16, 8, 0, 2200,
        (2, 32, 'DDR5', 5600, 12), ('NVIDIA GeForce RTX 4090 Laptop GPU', '10DE', '2757', 16), 'intel', P240,
        [('Samsung SSD 990 PRO 2TB', 2000, 'NVMe'), ('Samsung SSD 990 PRO 2TB', 2000, 'NVMe'), ('WD_BLACK SN850X 4000GB', 4000, 'NVMe')],
        smi=smi('NVIDIA GeForce RTX 4090 Laptop GPU', '2757', 16, 175, 170, clk=2300), cpuW=120,
        expect={'facts': {'gpuKey': 'RTX 4090', 'storageCount': 3, 'storageGB': 8000, 'brand': 'MSI', 'model': 'Raider GE78 HX 13VI'},
                'checks': {'gpu-model': 'pass', 'gpu-vram': 'pass', 'gpu-tgp': 'pass', 'disk-0': 'pass', 'disk-1': 'pass', 'disk-2': 'pass'},
                'ui': {'gamer3': {'gpu': 'pass', 'cpu': 'pass', 'ram': 'pass', 'ssd': 'pass'}}})
profile('asus-scar18-rtx5090', 'ASUSTeK COMPUTER INC.', 'ROG Strix SCAR 18 G835LX_G835LX', '1.0', 'Intel(R) Core(TM) Ultra 9 275HX', 8, 16, 0, 0, 2700,
        (2, 32, 'DDR5', 6400, 12), ('NVIDIA GeForce RTX 5090 Laptop GPU', '10DE', '2C58', 24), 'intel',
        ('NEC', '4A10', 2560, 1600, [60, 240], 240, 2147483648, 40, 25, ['NE180QDM-NM1', 'BOE']), [('Samsung PM9A1 2TB', 2000, 'NVMe')],
        smi=dict(smi('NVIDIA GeForce RTX 5090 Laptop GPU', '2C58', 24, 175, 172, clk=2200), newDriver=True),
        acpi={'asus': {'00120075': 1, '00090016': 0}}, screenOnDgpu=True, gflops=40000,
        expect={'facts': {'gpuKey': 'RTX 5090', 'vramGB': 24, 'model': 'ROG Strix SCAR 18 G835LX', 'screenOnDgpu': True},
                'checks': {'gpu-model': 'pass', 'gpu-vram': 'pass', 'gpu-tgp': 'pass', 'gpu-power': 'pass', 'cpu-scaling': 'pass'},
                'ui': {'gamer3': {'gpu': 'pass', 'cpu': 'pass'}}})
profile('gigabyte-aorus15g-rtx2080super', 'GIGABYTE', 'AORUS 15G XB', 'Default string', 'Intel(R) Core(TM) i7-10875H CPU @ 2.30GHz', 8, 0, 8, 0, 2300,
        (2, 8, 'DDR4', 2933, 12), ('NVIDIA GeForce RTX 2080 Super with Max-Q Design', '10DE', '1ED3', 8), 'intel',
        ('SHP', '14D0', 1920, 1080, [60, 240], 240, 2147483648, 34, 19, ['LQ156M1JW03', 'SHARP']), [('ADATA SX8200PNP', 512, 'NVMe')],
        smi=smi('NVIDIA GeForce RTX 2080 Super with Max-Q Design', '1ED3', 8, 80, 79, clk=1350), drvAge=300,
        expect={'facts': {'gpuKey': 'RTX 2080 SUPER', 'model': 'AORUS 15G XB', 'brand': 'Gigabyte'},
                'checks': {'gpu-model': 'pass', 'gpu-vram': 'pass', 'gpu-perf': 'pass', 'gpu-tgp': 'fail'},
                'ui': {'gamer1': {'gpu': 'pass', 'cpu': 'fail'}}})
profile('xmg-intel-arc-a730m', 'Notebook', 'NP50RNx', 'Not Applicable', '12th Gen Intel(R) Core(TM) i7-12700H', 6, 8, 6, 0, 2300,
        (2, 8, 'DDR4', 3200, 12), ('Intel(R) Arc(TM) A730M Graphics', '8086', '5691', 12), 'iris', P144, [('Samsung SSD 980 1TB', 1000, 'NVMe')],
        gpumon={'util': 95, 'tempC': 79.0, 'clkMHz': 1750, 'powerPct': 88.0}, gflops=9000,
        expect={'facts': {'gpuKey': 'Arc A730M', 'gpuVendor': 'Intel', 'model': 'NP50RNx', 'vramGB': 12}, 'valueEq': {'model': 'NP50RNx'},
                'checks': {'gpu-model': 'info', 'gpu-vram': 'pass', 'gpu-temp': 'pass', 'gpu-perf': 'pass', 'gpu-stability': 'pass'},
                'ui': {'gamer1': {'gpu': 'fail', 'cpu': 'pass'}}})
profile('asus-flow-z13-ryzen-ai-max', 'ASUSTeK COMPUTER INC.', 'ROG Flow Z13 GZ302EA_GZ302EA', '1.0', 'AMD RYZEN AI MAX+ 395 w/ Radeon 8060S', 16, 0, 16, 0, 3000,
        (8, 4, 'LPDDR5', 8000, 11), None, '8060s', ('TMA', '1301', 2560, 1600, [60, 180], 180, 2147483648, 30, 19, ['TL134ADXP01-0', 'Tianma']),
        [('Micron_2500_MTFDKBA1T0QGN', 1024, 'NVMe')], memSlots=8, acpi={'asus': {'00120075': 1}},
        expect={'facts': {'gpuKey': None, 'igpu': 'AMD Radeon(TM) 8060S Graphics', 'model': 'ROG Flow Z13 GZ302EA', 'ramGB': 32},
                'checks': {'gpu-model': 'info', 'ram-layout': 'info'}, 'detailHas': {'gpu-model': 'Ryzen AI Max'},
                'ui': {'gamer2': {'gpu': 'pass', 'cpu': 'pass'}, 'gamer3': {'gpu': 'fail'}}})
profile('lenovo-loq-ryzen-ai9-rtx5070', 'LENOVO', '83JC', 'Legion 5 15AKP10', 'AMD Ryzen AI 9 HX 370 w/ Radeon 890M', 4, 8, 4, 8, 2000,
        (2, 16, 'DDR5', 5600, 12), ('NVIDIA GeForce RTX 5070 Laptop GPU', '10DE', '2D58', 8), '890m', P165, [('SKHynix_HFS001TEJ9X125N', 1024, 'NVMe')],
        smi=dict(smi('NVIDIA GeForce RTX 5070 Laptop GPU', '2D58', 8, 115, 113), newDriver=True), acpi={'lenovoMode': 255},
        expect={'facts': {'gpuKey': 'RTX 5070', 'vendorMode': 'Custom', 'model': 'Legion 5 15AKP10'},
                'checks': {'gpu-model': 'pass', 'gpu-tgp': 'pass', 'cpu-scaling': 'pass', 'perf-mode': 'info'}, 'detailHas': {'cpu-model': 'compact'},
                'ui': {'gamer2': {'gpu': 'pass', 'cpu': 'pass'}}})
profile('fake-rtx4070-is-4050', 'LENOVO', '82YU', 'LOQ 15IRH8', '13th Gen Intel(R) Core(TM) i5-13420H', 4, 4, 4, 0, 2100,
        (2, 8, 'DDR5', 5200, 12), ('NVIDIA GeForce RTX 4070 Laptop GPU', '10DE', '28A1', 6), 'intel', P144, [('WDC PC SN740 512GB', 512, 'NVMe')],
        smi=smi('NVIDIA GeForce RTX 4050 Laptop GPU', '28A1', 6, 95, 90),
        expect={'facts': {'gpuKey': 'RTX 4050'}, 'checks': {'gpu-model': 'fail', 'gpu-vram': 'pass'}, 'ui': {'gamer2': {'gpu': 'fail', 'cpu': 'fail'}}})
profile('dead-gpu-code43', 'HP', 'Victus by HP Gaming Laptop 15-fa1xxx', '', '13th Gen Intel(R) Core(TM) i5-13500H', 4, 8, 4, 0, 2600,
        (2, 8, 'DDR4', 3200, 12), ('NVIDIA GeForce RTX 4050 Laptop GPU', '10DE', '28E1', 6), 'iris', P144, [('KIOXIA BG5 512GB', 512, 'NVMe')], err=43,
        expect={'facts': {'gpuKey': 'RTX 4050', 'model': 'Victus by HP Gaming Laptop 15-fa1xxx'}, 'checks': {'gpu-error': 'fail', 'gpu-model': 'pass'}})
profile('rtx3050-6gb-intel-raid', 'ASUSTeK COMPUTER INC.', 'ASUS TUF Gaming F15 FX507ZU4_FX507ZU4', '1.0', '12th Gen Intel(R) Core(TM) i5-12500H', 4, 8, 4, 0, 2500,
        (2, 8, 'DDR4', 3200, 12), ('NVIDIA GeForce RTX 3050 6GB Laptop GPU', '10DE', '25EC', 6), 'iris', P144, [('Intel Raid 0 Volume', 1024, 'RAID')],
        smi=smi('NVIDIA GeForce RTX 3050 6GB Laptop GPU', '25EC', 6, 95, 93, clk=1650),
        expect={'facts': {'gpuKey': 'RTX 3050', 'model': 'ASUS TUF Gaming F15 FX507ZU4', 'storageGB': 1024}, 'checks': {'gpu-model': 'pass', 'gpu-vram': 'pass', 'disk-0': 'pass'},
                'ui': {'gamer1': {'gpu': 'fail', 'cpu': 'pass'}}})
print('built', len([f for f in os.listdir(HERE) if f.endswith('.json')]), 'profiles')
