#!/bin/bash
case "$1" in
 cpuinfo) echo '{"cores":16,"logical":24,"pCores":8,"eCores":8,"smtCores":8,"hybrid":true,"lp":[{"id":"0,0","core":0,"p":1},{"id":"0,1","core":0,"p":1},{"id":"0,2","core":1,"p":1},{"id":"0,3","core":1,"p":1},{"id":"0,4","core":2,"p":1},{"id":"0,5","core":2,"p":1},{"id":"0,6","core":3,"p":1},{"id":"0,7","core":3,"p":1},{"id":"0,8","core":4,"p":1},{"id":"0,9","core":4,"p":1},{"id":"0,10","core":5,"p":1},{"id":"0,11","core":5,"p":1},{"id":"0,12","core":6,"p":1},{"id":"0,13","core":6,"p":1},{"id":"0,14","core":7,"p":1},{"id":"0,15","core":7,"p":1},{"id":"0,16","core":8,"p":0},{"id":"0,17","core":9,"p":0},{"id":"0,18","core":10,"p":0},{"id":"0,19","core":11,"p":0},{"id":"0,20","core":12,"p":0},{"id":"0,21","core":13,"p":0},{"id":"0,22","core":14,"p":0},{"id":"0,23","core":15,"p":0}]}';;
 cpu) if [ "$2" = "1" ]; then r=1000; else r=11000; fi
      for i in 2 4 6 8 10 12 14 16 18 20 22 24 26 28 30 40 60 80 100; do echo "{\"t\":$i,\"rate\":$((r - i*20))}"; done
      [ "$2" = "0" ] && sleep 8; echo "{\"done\":true,\"threads\":24,\"seconds\":10,\"avg\":$r,\"first\":$r,\"last\":$((r-500)),\"min\":$((r-2000)),\"max\":$r,\"sink\":1}";;

 membw) echo '{"readGBs":62.5,"threads":24,"workingSetMB":1024,"sink":3}';;
 gpulist) echo '{"adapters":[{"index":0,"name":"NVIDIA GeForce RTX 4060 Laptop GPU","vendorId":"10DE","deviceId":"28A0","subSysId":"3C1817AA","revision":161,"dedicatedMB":7948,"sharedMB":16000,"software":false}]}';;
 gpu) echo '{"adapter":"NVIDIA GeForce RTX 4060 Laptop GPU","index":0,"vendorId":"10DE","deviceId":"28A0","dedicatedMB":7948}'; echo '{"calibrated_iters":2048,"threads":1048576}'
      for i in 1 2 3 4 5; do echo "{\"t\":$i,\"gflops\":12000}"; done; sleep 4
      echo '{"done":true,"seconds":120,"avgGflops":12000,"peakGflops":12500,"checks":40,"mismatches":0,"deviceLost":false}';;
 vram) echo '{"done":true,"testedMB":7040,"requestedMB":7168,"passes":2,"errors":0,"deviceLost":false,"seconds":4.2}';;
 nvme) echo '{"criticalWarning":0,"temperatureC":38,"availableSparePct":100,"spareThresholdPct":10,"percentageUsed":3,"dataReadTB":20.1,"dataWrittenTB":12.4,"powerCycles":900,"powerOnHours":2100,"unsafeShutdowns":40,"mediaErrors":0,"errorLogEntries":0,"warningTempMinutes":0,"criticalTempMinutes":0}';;
 disk) echo "{\"sizeMB\":512,\"seqWriteMBs\":3900,\"seqReadMBs\":5100,\"rand4kQ1T1Iops\":18000,\"rand4kQ1T8Iops\":120000,\"rand4kQ1T1MBs\":70,\"rand4kQ1T8MBs\":470,\"writeFirstMBs\":1800,\"writeLastMBs\":120,\"arg\":\"$2\"}";;
 battery) echo "{\"batteries\":[{\"name\":\"L21L3PF0\",\"maker\":\"SMP\",\"designMWh\":80000,\"fullMWh\":68000,\"cycles\":210,\"relative\":0,\"chem\":\"LiP\"}]}";;
 displays) echo '{"displays":[{"device":"\\\\.\\DISPLAY1","adapter":"Intel(R) UHD Graphics","adapterId":"PCI\\VEN_8086","primary":true,"current":{"w":2560,"h":1600,"hz":60,"bpp":32},"native":{"w":2560,"h":1600},"rates":[60,240],"monitors":[{"name":"Generic PnP Monitor","interface":"\\\\?\\DISPLAY#CSO1604#4&abc&0&UID8388688#{e6f07b5f-ee97-4a90-b076-33f57bf4eaa7}"}]}]}';;
esac
