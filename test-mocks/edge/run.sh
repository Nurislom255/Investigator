#!/bin/bash
# usage: run.sh <srcdir> <name> <mode> [extra mock files...]  -> runs engine with mocks in a copy
S=/tmp/claude-0/-home-user/79e5a8c2-27e9-5732-9e7d-18dc328c6f20/scratchpad
src=$1; name=$2; mode=$3; shift 3
d=$S/runs/$name; rm -rf $d; mkdir -p $S/runs; cp -r $src $d
cp ${HELPER:-$src/test-mocks/fakehelper.sh} $d/app/lqc-helper.exe 2>/dev/null; chmod +x $d/app/lqc-helper.exe 2>/dev/null
[ -n "$NOHELPER" ] && rm -f $d/app/lqc-helper.exe
extra=""; for f in "$@"; do extra="$extra; . $f"; done
export SystemRoot=/tmp/claude-0/mock POWERSHELL_TELEMETRY_OPTOUT=1
cd $d && timeout 900 pwsh -NoProfile -c "${PRE:-}; . ./test-mocks/mocks.ps1; . ./test-mocks/pnp.ps1 $extra; & ./app/Investigator.ps1 -Gui -Mode $mode" > out.txt 2> err.txt
echo "exit=$? events=$(grep -c '@@LQC' out.txt) stderr_lines=$(grep -c . err.txt)"
pwsh -NoProfile -c '$j = Get-Content (Get-ChildItem Results/*.json | Select -First 1).FullName -Raw | ConvertFrom-Json; $j.checks | ForEach-Object { "{0,-6} {1,-18} {2} | {3}" -f $_.status, $_.id, $_.value, ($_.detail.Substring(0,[math]::Min(110,$_.detail.Length))) }; "meta: " + ($j.meta | ConvertTo-Json -Compress)' 2>&1
