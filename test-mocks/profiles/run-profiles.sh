#!/bin/bash
# Runs Investigator.ps1 (Quick mode) on every simulated laptop in this folder and checks the results.
# Needs pwsh and python3; Node + Playwright for the results-page checks. Usage: run-profiles.sh [profile-name ...]
set -u
HERE="$(cd "$(dirname "$0")" && pwd)"; SRC="$(cd "$HERE/../.." && pwd)"
OUT="${LQC_TEST_OUT:-/tmp/lqc-profiles}"; rm -rf "$OUT"; mkdir -p "$OUT"
python3 "$HERE/build_profiles.py" >/dev/null
names=("$@"); [ ${#names[@]} -eq 0 ] && names=($(ls "$HERE"/*.json | xargs -n1 basename | sed 's/\.json$//'))
for n in "${names[@]}"; do
  R="$OUT/$n"; mkdir -p "$R/app" "$R/sys/System32"
  cp "$SRC/app/Investigator.ps1" "$SRC/app/ui.html" "$R/app/"
  cp "$HERE/fakehelper.py" "$R/app/lqc-helper.exe"; chmod +x "$R/app/lqc-helper.exe"
  if python3 -c "import json,sys; sys.exit(0 if json.load(open('$HERE/$n.json'))['smi'] else 1)"; then
    cp "$HERE/fake-nvidia-smi.py" "$R/sys/System32/nvidia-smi.exe"; chmod +x "$R/sys/System32/nvidia-smi.exe"; fi
  ( cd "$R" && LQC_PROFILE="$HERE/$n.json" SystemRoot="$R/sys" ProgramFiles="$R/pf" timeout 600 pwsh -NoProfile -Command \
      ". '$HERE/mockprofile.ps1'; & '$R/app/Investigator.ps1' -Mode Quick -Gui -NoOpen" > "$R/run.log" 2>&1 )
  ls "$R"/Results/*.json >/dev/null 2>&1 || echo "$n: NO REPORT (see $R/run.log)"
done
python3 "$HERE/check-profiles.py" "$OUT" "${names[@]}"
