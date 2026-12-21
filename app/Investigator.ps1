<#
  Investigator - checks a used (gaming) laptop and writes one report.
  Runs on Windows 10/11 with the built-in Windows PowerShell 5.1. Needs admin rights.
  Start it with Start-Investigator.cmd (one folder up), which asks for admin rights.
#>
param(
    [ValidateSet('Quick', 'Standard', 'Thorough', 'InfoOnly', 'Ask')]
    [string]$Mode = 'Ask',
    [switch]$SkipUsbTest,
    [switch]$NoOpen,
    [switch]$Gui,          # started by Investigator.exe: no prompts, progress as JSON events on stdout
    [switch]$UsbOnly,      # run only the USB port test and add it to an existing report
    [string]$ReportBase,   # report path without extension (for -UsbOnly)
    [string]$StopFile      # the USB test ends when this file appears (GUI mode)
)

$ErrorActionPreference = 'Continue'
$ProgressPreference = 'Continue'
Set-StrictMode -Off
$script:Version = '2.2.0'
# -File gives the script path; when started as a script block (the app's fallback when a
# group policy blocks script files) the app passes the folder in LQC_APPDIR instead.
$script:AppDir = $(if ($MyInvocation.MyCommand.Path) { Split-Path -Parent $MyInvocation.MyCommand.Path } elseif ($PSScriptRoot) { $PSScriptRoot } else { $env:LQC_APPDIR })
$script:RootDir = Split-Path -Parent $script:AppDir
$script:Helper = Join-Path $script:AppDir 'lqc-helper.exe'
$script:Template = Join-Path $script:AppDir 'ui.html'
$script:Tmp = Join-Path ([IO.Path]::GetTempPath()) ('lqc_' + [guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -ItemType Directory -Path $script:Tmp -Force | Out-Null
try { Get-ChildItem -Path $script:RootDir -Recurse -File -ErrorAction SilentlyContinue | Unblock-File -ErrorAction SilentlyContinue } catch {}
try { $Host.UI.RawUI.WindowTitle = "Investigator $script:Version" } catch {}
if ($Gui) {
    $ProgressPreference = 'SilentlyContinue'
    try { [Console]::OutputEncoding = New-Object System.Text.UTF8Encoding($false) } catch {}
}
# Progress events for the windowed app (one JSON object per line, prefixed with @@LQC)
function Emit($obj) {
    if (-not $Gui) { return }
    try { [Console]::Out.WriteLine('@@LQC ' + ($obj | ConvertTo-Json -Compress -Depth 8)); [Console]::Out.Flush() } catch {}
}

# Turn off console "QuickEdit" mode. With it on, one click inside the window freezes the
# script until Enter is pressed, which looks like every check needs Enter to start.
$script:OrigConsoleMode = $null
try {
    Add-Type -Namespace LQC -Name Con -ErrorAction Stop -MemberDefinition @'
[DllImport("kernel32.dll")] public static extern IntPtr GetStdHandle(int h);
[DllImport("kernel32.dll")] public static extern bool GetConsoleMode(IntPtr h, out uint m);
[DllImport("kernel32.dll")] public static extern bool SetConsoleMode(IntPtr h, uint m);
'@
    $hIn = [LQC.Con]::GetStdHandle(-10)
    [uint32]$cm = 0
    if ([LQC.Con]::GetConsoleMode($hIn, [ref]$cm)) {
        $script:OrigConsoleMode = $cm
        $newMode = [uint32](($cm - ($cm -band 0x40)) -bor 0x80)   # clear QUICK_EDIT, set EXTENDED_FLAGS
        [void][LQC.Con]::SetConsoleMode($hIn, $newMode)
    }
} catch {}

# ----------------------------------------------------------------------------- output helpers
function Write-Title([string]$t) { Emit @{ t = 'section'; name = $t }; if ($Gui) { return }; Write-Host ''; Write-Host ('== ' + $t + ' ') -ForegroundColor Cyan }
function Write-Info([string]$t) { Emit @{ t = 'info'; text = $t }; if ($Gui) { return }; Write-Host ('   ' + $t) -ForegroundColor Gray }
function Write-StatusLine([string]$status, [string]$title, [string]$value) {
    $c = @{ pass = 'Green'; warn = 'Yellow'; fail = 'Red'; info = 'Gray'; skip = 'DarkGray' }[$status]
    if (-not $c) { $c = 'Gray' }
    $tag = ('[' + $status.ToUpper() + ']').PadRight(7)
    Write-Host ('   ' + $tag) -ForegroundColor $c -NoNewline
    Write-Host (' ' + $title + ': ') -NoNewline
    Write-Host $value -ForegroundColor White
}

$script:Checks = New-Object System.Collections.Generic.List[object]
$script:Raw = [ordered]@{}
$script:Series = [ordered]@{}
$script:Facts = [ordered]@{}   # detected values the report's spec-match uses

# status: pass | warn | fail | info | skip
# source: measured | reported | estimated | manual
function Add-Check {
    param([string]$Section, [string]$Id, [string]$Title, [string]$Status, [string]$Value,
        [string]$Detail = '', [string]$Source = 'reported', $Data = $null)
    $o = [ordered]@{ section = $Section; id = $Id; title = $Title; status = $Status; value = $Value; detail = $Detail; source = $Source }
    if ($null -ne $Data) { $o.data = $Data }
    $script:Checks.Add($o)
    Emit @{ t = 'check'; check = $o; facts = $script:Facts }
    if (-not $Gui) { Write-StatusLine $Status $Title $Value }
}

function Invoke-Safe([string]$Section, [string]$Name, [scriptblock]$Block) {
    try { & $Block }
    catch {
        $where = $(if ($_.InvocationInfo) { " (script line $($_.InvocationInfo.ScriptLineNumber))" } else { '' })
        Add-Check -Section $Section -Id ('error-' + $Name) -Title ("$Section check '$Name'") -Status 'skip' -Value 'Could not be checked' -Detail ("This check hit an error and was skipped: " + $_.Exception.Message + $where) -Source 'reported'
    }
}

# Dates always in the Gregorian calendar with fixed separators (Thai, Arabic or Persian Windows
# settings would otherwise write e.g. the year 2569 or another calendar into the report).
function DT($d, [string]$f) { if ($null -eq $d) { return '' }; try { return ([datetime]$d).ToString($f, [Globalization.CultureInfo]::InvariantCulture) } catch { return "$d" } }
function Fmt([string]$f) { return [string]::Format([Globalization.CultureInfo]::InvariantCulture, $f, [object[]]$args) }
function Round1($v) { if ($null -eq $v) { return $null }; return [math]::Round([double]$v, 1) }
function Round0($v) { if ($null -eq $v) { return $null }; return [math]::Round([double]$v, 0) }
function Num($s) {
    if ($null -eq $s) { return $null }
    $t = "$s".Trim()
    if ($t -eq '' -or $t -match 'N/A|Not Supported|\[') { return $null }
    $d = 0.0
    if ([double]::TryParse($t, [Globalization.NumberStyles]::Float, [Globalization.CultureInfo]::InvariantCulture, [ref]$d)) { return $d }
    return $null
}
function Avg($arr) { $a = @($arr | Where-Object { $null -ne $_ }); if ($a.Count -eq 0) { return $null }; return ($a | Measure-Object -Average).Average }
function Max($arr) { $a = @($arr | Where-Object { $null -ne $_ }); if ($a.Count -eq 0) { return $null }; return ($a | Measure-Object -Maximum).Maximum }
function Min($arr) { $a = @($arr | Where-Object { $null -ne $_ }); if ($a.Count -eq 0) { return $null }; return ($a | Measure-Object -Minimum).Minimum }

# ----------------------------------------------------------------------------- helper exe
function Read-HelperOutput([string]$file) {
    $res = New-Object System.Collections.Generic.List[object]
    if (Test-Path $file) {
        foreach ($line in (Get-Content -Path $file -Encoding UTF8 -ErrorAction SilentlyContinue)) {   # helper writes UTF-8; PowerShell 5.1 would read it as ANSI
            if ($line -match '^\s*\{') { try { $res.Add(($line | ConvertFrom-Json)) } catch {} }
        }
    }
    return , ($res.ToArray())
}

# Last JSON line of a file a running helper is still writing to
function Read-LastJson([string]$file) {
    try {
        $fs = New-Object IO.FileStream($file, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::ReadWrite)
        try {
            $len = $fs.Length; $n = [int][math]::Min(4096, $len)
            if ($n -le 0) { return $null }
            [void]$fs.Seek($len - $n, [IO.SeekOrigin]::Begin)
            $buf = New-Object byte[] $n; [void]$fs.Read($buf, 0, $n)
        } finally { $fs.Dispose() }
        $lines = [Text.Encoding]::ASCII.GetString($buf) -split "`r?`n" | Where-Object { $_ -match '^\{.*\}\s*$' }
        if ($lines) { return (@($lines)[-1] | ConvertFrom-Json) }
    } catch {}
    return $null
}

function Start-Helper([string[]]$HelperArgs) {
    $out = Join-Path $script:Tmp ('h_' + [guid]::NewGuid().ToString('N') + '.txt')
    $p = Start-Process -FilePath $script:Helper -ArgumentList $HelperArgs -RedirectStandardOutput $out `
        -RedirectStandardError ($out + '.err') -NoNewWindow -PassThru
    $null = $p.Handle  # makes ExitCode available later on Windows PowerShell 5.1
    return [pscustomobject]@{ Proc = $p; Out = $out }
}

function Invoke-Helper([string[]]$HelperArgs, [int]$TimeoutSec = 180) {
    if (-not (Test-Path $script:Helper)) { return [pscustomobject]@{ Lines = @(); ExitCode = -1; Last = $null } }   # reported once, in System
    $h = Start-Helper $HelperArgs
    if (-not $h.Proc.WaitForExit($TimeoutSec * 1000)) { try { $h.Proc.Kill() } catch {} }
    $lines = Read-HelperOutput $h.Out
    if ($lines.Count -eq 0) { Start-Sleep -Milliseconds 500; $lines = Read-HelperOutput $h.Out }
    return [pscustomobject]@{ Lines = $lines; ExitCode = $h.Proc.ExitCode; Last = $(if ($lines.Count) { $lines[$lines.Count - 1] } else { $null }) }
}

# ----------------------------------------------------------------------------- nvidia-smi
$script:Smi = $null
foreach ($c in @("$env:SystemRoot\System32\nvidia-smi.exe", "$env:ProgramFiles\NVIDIA Corporation\NVSMI\nvidia-smi.exe")) {
    if (Test-Path $c) { $script:Smi = $c; break }
}
if (-not $script:Smi) {
    $f = Get-ChildItem "$env:SystemRoot\System32\DriverStore\FileRepository\nv*\nvidia-smi.exe" -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($f) { $script:Smi = $f.FullName }
}
$script:ThrottleField = 'clocks_throttle_reasons.active'

function Invoke-Smi([string[]]$a) {
    if (-not $script:Smi) { return $null }
    try { return (& $script:Smi @a 2>$null) } catch { return $null }
}

function Get-SmiQuery([string[]]$fields) {
    $o = Invoke-Smi @("--query-gpu=$($fields -join ',')", '--format=csv,noheader,nounits')
    if (-not $o) { return $null }
    $line = @($o)[0]
    if ($line -match 'Field .* is not a valid field') { return $null }
    $parts = $line -split ',\s*'
    $h = @{}
    for ($i = 0; $i -lt $fields.Count; $i++) { $h[$fields[$i]] = $(if ($i -lt $parts.Count) { $parts[$i].Trim() } else { $null }) }
    return $h
}

# ----------------------------------------------------------------------------- live sampling
$script:T0 = Get-Date
function Get-Sample {
    $s = [ordered]@{ t = [math]::Round(((Get-Date) - $script:T0).TotalSeconds, 1); pt = $null }
    if ($script:Smi) {
        $q = Get-SmiQuery @('power.draw', 'temperature.gpu', 'clocks.gr', 'clocks.mem', 'utilization.gpu', 'power.limit', $script:ThrottleField, 'pstate')
        if ($q) {
            $s.gpuW = Num $q['power.draw']; $s.gpuT = Num $q['temperature.gpu']; $s.gpuClk = Num $q['clocks.gr']
            $s.gpuMem = Num $q['clocks.mem']; $s.gpuUtil = Num $q['utilization.gpu']; $s.gpuLimW = Num $q['power.limit']
            $thr = $q[$script:ThrottleField]
            if ($thr -match '0x[0-9a-fA-F]+') { $s.gpuThr = [Convert]::ToInt64($thr.Substring(2), 16) }
            $s.pstate = $q['pstate']
        }
    }
    # AMD / Intel Arc (or NVIDIA without nvidia-smi): load, clock and temperature as Task Manager reads them
    if ($script:GpuMonOut) {
        $m = Read-LastJson $script:GpuMonOut
        if ($m -and $null -ne $m.t) {
            if ($null -eq $s.gpuUtil -and $null -ne $m.util) { $s.gpuUtil = [double]$m.util }
            if ($null -eq $s.gpuT -and $null -ne $m.tempC) { $s.gpuT = [double]$m.tempC }
            if ($null -eq $s.gpuClk -and $null -ne $m.clkMHz) { $s.gpuClk = [double]$m.clkMHz }
            if ($null -ne $m.powerPct) { $s.gpuPowerPct = [double]$m.powerPct }
        }
    }
    try {
        $all = @(Get-CimInstance -ClassName Win32_PerfFormattedData_Counters_ProcessorInformation -ErrorAction Stop)
        $p = $all | Where-Object { $_.Name -eq '_Total' } | Select-Object -First 1
        $s.cpuUtil = [double]$p.PercentProcessorUtility
        if ($p.ProcessorFrequency -and $p.PercentProcessorPerformance) { $s.cpuMHz = [math]::Round([double]$p.ProcessorFrequency * [double]$p.PercentProcessorPerformance / 100) }
        $s.cpuPerfLimitPct = [double]$p.PercentPerformanceLimit
        $s.cpuLimitFlags = [int64]$p.PerformanceLimitFlags
        # Each logical processor: effective clock (MHz) and load (%), in the helper's order ("group,index")
        $byName = @{}
        foreach ($c in $all) { if ($c.Name -notmatch '_Total') { $byName[$c.Name] = $c } }
        $order = $(if ($script:cpuTopo -and $script:cpuTopo.lp) { @($script:cpuTopo.lp | ForEach-Object { $_.id }) } else { @($byName.Keys | Sort-Object { [int](($_ -split ',')[0]) * 1000 + [int](($_ -split ',')[1]) }) })
        $mhz = @(); $util = @()
        foreach ($n in $order) {
            $c = $byName[$n]
            if ($c) { $mhz += [int][math]::Round([double]$c.ProcessorFrequency * [double]$c.PercentProcessorPerformance / 100); $util += [int][double]$c.PercentProcessorUtility }
            else { $mhz += 0; $util += 0 }
        }
        if ($mhz.Count) { $s.coreMHz = $mhz; $s.coreUtil = $util }
    } catch {}
    try {
        $tz = @(Get-CimInstance -ClassName Win32_PerfFormattedData_Counters_ThermalZoneInformation -ErrorAction Stop)
        if ($tz.Count) {
            $temps = @($tz | ForEach-Object { if ($_.HighPrecisionTemperature) { $_.HighPrecisionTemperature / 10.0 - 273.15 } elseif ($_.Temperature) { $_.Temperature - 273.15 } } | Where-Object { $_ -gt 0 -and $_ -lt 130 })
            if ($temps.Count) { $s.tzMaxC = [math]::Round((Max $temps), 1) }
            $pl = @($tz | ForEach-Object { $_.PercentPassiveLimit } | Where-Object { $null -ne $_ })
            if ($pl.Count) { $s.tzPassive = [double](Min $pl) }
        }
    } catch {}
    # CPU package power from the Windows Energy Meter counters (Intel/AMD RAPL, Windows 10 1809+). Not on every laptop.
    if ($script:EmiOk -ne $false) {
        try {
            $em = @(Get-CimInstance -ClassName Win32_PerfFormattedData_Counters_EnergyMeter -ErrorAction Stop)
            $pk = $em | Where-Object { $_.Name -match 'PKG' } | Select-Object -First 1
            if ($pk -and $null -ne $pk.Power) {
                $w = [double]$pk.Power; if ($w -gt 400) { $w = $w / 1000.0 }   # counter is in milliwatts
                if ($w -gt 0 -and $w -lt 400) { $s.cpuW = [math]::Round($w, 1) }
                $script:EmiOk = $true
            } elseif ($null -eq $script:EmiOk) { $script:EmiOk = $false }
        } catch { $script:EmiOk = $false }
    }
    try {
        $b = Get-CimInstance -Namespace root\wmi -ClassName BatteryStatus -ErrorAction Stop | Select-Object -First 1
        if ($b) {
            $s.ac = [bool]$b.PowerOnline; $s.discharging = [bool]$b.Discharging
            if ($b.Discharging -and $b.DischargeRate) { $s.battW = [math]::Round($b.DischargeRate / 1000.0, 1) }
            elseif ($b.Charging -and $b.ChargeRate) { $s.battW = - [math]::Round($b.ChargeRate / 1000.0, 1) }
        }
    } catch {}
    return $s
}

function Show-Live($name, $elapsed, $total, $s, $extra) {
    if ($Gui) { Emit @{ t = 'live'; phase = $name; elapsed = [math]::Round($elapsed, 1); total = $total; s = $s }; return }
    $pct = [math]::Min(100, [int](100 * $elapsed / [math]::Max(1, $total)))
    $parts = @()
    if ($null -ne $s.gpuW) { $parts += (Fmt 'GPU {0}W {1}C {2}MHz' (Round0 $s.gpuW) $s.gpuT $s.gpuClk) }
    if ($null -ne $s.cpuMHz) { $parts += (Fmt 'CPU {0}MHz' $s.cpuMHz) }
    if ($null -ne $s.gpuUtil) { $parts += (Fmt 'GPU load {0}%' $s.gpuUtil) }
    if ($s.discharging -and $s.ac) { $parts += 'ON AC BUT DISCHARGING' }
    if ($extra) { $parts += $extra }
    $rem = [math]::Max(0, [int]($total - $elapsed))
    Write-Progress -Activity $name -Status ($parts -join ' | ') -PercentComplete $pct -SecondsRemaining $rem
}

# Runs helper processes while sampling sensors. Returns samples + helper output.
function Invoke-LoadPhase([string]$Name, [object[]]$Jobs, [int]$Seconds) {
    $start = Get-Date
    Emit @{ t = 'phase'; name = $Name; seconds = $Seconds }
    $running = @()
    foreach ($j in $Jobs) { $running += [pscustomobject]@{ Name = $j.Name; H = (Start-Helper $j.Args) } }
    $samples = New-Object System.Collections.Generic.List[object]
    $phaseT0 = Get-Date
    while ($true) {
        $alive = @($running | Where-Object { -not $_.H.Proc.HasExited })
        $el = ((Get-Date) - $phaseT0).TotalSeconds
        if ($alive.Count -eq 0) { break }
        if ($el -gt $Seconds + 90) { foreach ($a in $alive) { try { $a.H.Proc.Kill() } catch {} }; break }
        $s = Get-Sample
        $s.pt = [math]::Round($el, 1)
        $samples.Add($s)
        Show-Live $Name $el $Seconds $s ''
        Start-Sleep -Milliseconds 1200
    }
    Write-Progress -Activity $Name -Completed
    Emit @{ t = 'phaseEnd'; name = $Name }
    $res = [ordered]@{ name = $Name; start = $start; end = (Get-Date); samples = $samples.ToArray(); out = @{}; exit = @{} }
    foreach ($r in $running) {
        $res.out[$r.Name] = Read-HelperOutput $r.H.Out
        $res.exit[$r.Name] = $r.H.Proc.ExitCode
    }
    return $res
}

function Get-Window($samples, [double]$fromFrac, [double]$toFrac = 1.0) {
    $arr = @($samples)
    if ($arr.Count -eq 0) { return @() }
    $tmax = ($arr | ForEach-Object { $_.pt } | Measure-Object -Maximum).Maximum
    return @($arr | Where-Object { $_.pt -ge $tmax * $fromFrac -and $_.pt -le $tmax * $toFrac })
}

function Get-SystemEvents([datetime]$from, [datetime]$to) {
    $r = [ordered]@{ tdr = 0; nvlddmkm = 0; amdkmdag = 0; whea = 0; kernelPower41 = 0; bugcheck = 0; list = @() }
    $filters = @(
        @{ key = 'tdr'; f = @{ LogName = 'System'; ProviderName = 'Display'; Id = 4101 } },
        @{ key = 'nvlddmkm'; f = @{ LogName = 'System'; ProviderName = 'nvlddmkm'; Level = 1, 2, 3 } },
        @{ key = 'amdkmdag'; f = @{ LogName = 'System'; ProviderName = 'amdkmdag', 'amdwddmg'; Level = 1, 2 } },
        @{ key = 'whea'; f = @{ LogName = 'System'; ProviderName = 'Microsoft-Windows-WHEA-Logger'; Level = 1, 2, 3 } },
        @{ key = 'kernelPower41'; f = @{ LogName = 'System'; ProviderName = 'Microsoft-Windows-Kernel-Power'; Id = 41 } },
        @{ key = 'bugcheck'; f = @{ LogName = 'System'; Id = 1001; ProviderName = 'Microsoft-Windows-WER-SystemErrorReporting' } }
    )
    $list = @()
    foreach ($x in $filters) {
        $f = $x.f.Clone(); $f.StartTime = $from; $f.EndTime = $to
        try {
            $ev = @(Get-WinEvent -FilterHashtable $f -ErrorAction Stop -MaxEvents 200)
            $r[$x.key] = $ev.Count
            $list += @($ev | Select-Object -First 5 | ForEach-Object { [ordered]@{ time = (DT $_.TimeCreated 'yyyy-MM-dd HH:mm'); source = $_.ProviderName; id = $_.Id } })
        } catch {}
    }
    $r.list = $list
    return $r
}

# ----------------------------------------------------------------------------- reference data
# Laptop GPUs. tgp = official TGP range (W) without Dynamic Boost; db = Dynamic Boost headroom.
# vram = the sizes this GPU ships with (GB). cores = CUDA cores / stream processors / Xe ALUs.
# rank = rough gaming performance order (higher is faster). Turing (GTX 16 / RTX 20) has no Dynamic Boost 2.0.
$script:GpuTable = @{
    'GTX 1650'       = @{ vram = @(4); cores = 1024; tgpMin = 35; tgpMax = 50; db = 0; rank = 12 }
    'GTX 1650 Ti'    = @{ vram = @(4); cores = 1024; tgpMin = 35; tgpMax = 55; db = 0; rank = 14 }
    'GTX 1660 Ti'    = @{ vram = @(6); cores = 1536; tgpMin = 60; tgpMax = 80; db = 0; rank = 21 }
    'RTX 2050'       = @{ vram = @(4); cores = 2048; tgpMin = 30; tgpMax = 45; db = 0; rank = 13 }
    'RTX 2060'       = @{ vram = @(6, 12); cores = 1920; tgpMin = 60; tgpMax = 115; db = 0; rank = 24 }
    'RTX 2070'       = @{ vram = @(8); cores = 2304; tgpMin = 80; tgpMax = 115; db = 0; rank = 28 }
    'RTX 2070 SUPER' = @{ vram = @(8); cores = 2560; tgpMin = 80; tgpMax = 115; db = 0; rank = 30 }
    'RTX 2080'       = @{ vram = @(8); cores = 2944; tgpMin = 80; tgpMax = 150; db = 0; rank = 33 }
    'RTX 2080 SUPER' = @{ vram = @(8); cores = 3072; tgpMin = 80; tgpMax = 150; db = 0; rank = 35 }
    'RTX 3050'       = @{ vram = @(4, 6); cores = 2048; tgpMin = 35; tgpMax = 80; db = 15; rank = 20 }
    'RTX 3050 A'     = @{ vram = @(4); cores = 1792; tgpMin = 35; tgpMax = 50; db = 0; rank = 19 }
    'RTX 3050 Ti'    = @{ vram = @(4); cores = 2560; tgpMin = 35; tgpMax = 80; db = 15; rank = 22 }
    'RTX 3060'       = @{ vram = @(6); cores = 3840; tgpMin = 60; tgpMax = 115; db = 15; rank = 32 }
    'RTX 3070'       = @{ vram = @(8); cores = 5120; tgpMin = 80; tgpMax = 125; db = 15; rank = 38 }
    'RTX 3070 Ti'    = @{ vram = @(8); cores = 5888; tgpMin = 80; tgpMax = 125; db = 25; rank = 40 }
    'RTX 3080'       = @{ vram = @(8, 16); cores = 6144; tgpMin = 80; tgpMax = 150; db = 15; rank = 42 }
    'RTX 3080 Ti'    = @{ vram = @(16); cores = 7424; tgpMin = 80; tgpMax = 150; db = 25; rank = 46 }
    'RTX 4050'       = @{ vram = @(6); cores = 2560; tgpMin = 35; tgpMax = 115; db = 25; rank = 35 }
    'RTX 4060'       = @{ vram = @(8); cores = 3072; tgpMin = 35; tgpMax = 115; db = 25; rank = 40 }
    'RTX 4070'       = @{ vram = @(8); cores = 4608; tgpMin = 35; tgpMax = 115; db = 25; rank = 44 }
    'RTX 4080'       = @{ vram = @(12); cores = 7424; tgpMin = 60; tgpMax = 150; db = 25; rank = 58 }
    'RTX 4090'       = @{ vram = @(16); cores = 9728; tgpMin = 80; tgpMax = 150; db = 25; rank = 65 }
    'RTX 5050'       = @{ vram = @(8); cores = 2560; tgpMin = 45; tgpMax = 100; db = 15; rank = 38 }
    'RTX 5060'       = @{ vram = @(8); cores = 3328; tgpMin = 45; tgpMax = 100; db = 15; rank = 44 }
    'RTX 5070'       = @{ vram = @(8); cores = 4608; tgpMin = 50; tgpMax = 100; db = 15; rank = 47 }
    'RTX 5070 Ti'    = @{ vram = @(12); cores = 5888; tgpMin = 60; tgpMax = 115; db = 25; rank = 54 }
    'RTX 5080'       = @{ vram = @(16); cores = 7680; tgpMin = 80; tgpMax = 150; db = 25; rank = 62 }
    'RTX 5090'       = @{ vram = @(24); cores = 10496; tgpMin = 95; tgpMax = 150; db = 25; rank = 70 }
    # AMD Radeon laptop GPUs (stream processors; TGP is the maker's typical range)
    'RX 5500M'       = @{ vram = @(4, 8); cores = 1408; tgpMin = 50; tgpMax = 85; db = 0; rank = 16 }
    'RX 5600M'       = @{ vram = @(6); cores = 2304; tgpMin = 60; tgpMax = 60; db = 0; rank = 24 }
    'RX 5700M'       = @{ vram = @(8); cores = 2304; tgpMin = 85; tgpMax = 120; db = 0; rank = 27 }
    'RX 6500M'       = @{ vram = @(4); cores = 1024; tgpMin = 35; tgpMax = 50; db = 0; rank = 17 }
    'RX 6550M'       = @{ vram = @(4); cores = 1024; tgpMin = 60; tgpMax = 80; db = 0; rank = 19 }
    'RX 6600S'       = @{ vram = @(4, 8); cores = 1792; tgpMin = 50; tgpMax = 80; db = 0; rank = 28 }
    'RX 6600M'       = @{ vram = @(8); cores = 1792; tgpMin = 50; tgpMax = 100; db = 0; rank = 31 }
    'RX 6650M'       = @{ vram = @(8); cores = 1792; tgpMin = 100; tgpMax = 120; db = 0; rank = 33 }
    'RX 6650M XT'    = @{ vram = @(8); cores = 2048; tgpMin = 100; tgpMax = 120; db = 0; rank = 34 }
    'RX 6700S'       = @{ vram = @(8); cores = 1792; tgpMin = 50; tgpMax = 80; db = 0; rank = 30 }
    'RX 6700M'       = @{ vram = @(10); cores = 2304; tgpMin = 100; tgpMax = 135; db = 0; rank = 37 }
    'RX 6800S'       = @{ vram = @(8); cores = 2048; tgpMin = 80; tgpMax = 100; db = 0; rank = 34 }
    'RX 6800M'       = @{ vram = @(12); cores = 2560; tgpMin = 145; tgpMax = 145; db = 0; rank = 41 }
    'RX 6850M XT'    = @{ vram = @(12); cores = 2560; tgpMin = 165; tgpMax = 165; db = 0; rank = 43 }
    'RX 7600S'       = @{ vram = @(8); cores = 1792; tgpMin = 50; tgpMax = 75; db = 0; rank = 35 }
    'RX 7700S'       = @{ vram = @(8); cores = 2048; tgpMin = 75; tgpMax = 100; db = 0; rank = 39 }
    'RX 7600M'       = @{ vram = @(8); cores = 1792; tgpMin = 75; tgpMax = 90; db = 0; rank = 38 }
    'RX 7600M XT'    = @{ vram = @(8); cores = 2048; tgpMin = 75; tgpMax = 120; db = 0; rank = 40 }
    'RX 7800M'       = @{ vram = @(12); cores = 3840; tgpMin = 145; tgpMax = 180; db = 0; rank = 46 }
    'RX 7900M'       = @{ vram = @(16); cores = 4608; tgpMin = 180; tgpMax = 180; db = 0; rank = 55 }
    # Intel Arc laptop GPUs (Xe cores x 128 ALUs)
    'Arc A350M'      = @{ vram = @(4); cores = 768; tgpMin = 25; tgpMax = 35; db = 0; rank = 10 }
    'Arc A370M'      = @{ vram = @(4); cores = 1024; tgpMin = 35; tgpMax = 50; db = 0; rank = 13 }
    'Arc A530M'      = @{ vram = @(4, 8); cores = 1536; tgpMin = 65; tgpMax = 95; db = 0; rank = 18 }
    'Arc A550M'      = @{ vram = @(8); cores = 2048; tgpMin = 60; tgpMax = 80; db = 0; rank = 20 }
    'Arc A570M'      = @{ vram = @(8); cores = 2048; tgpMin = 75; tgpMax = 95; db = 0; rank = 21 }
    'Arc A730M'      = @{ vram = @(12); cores = 3072; tgpMin = 80; tgpMax = 120; db = 0; rank = 29 }
    'Arc A770M'      = @{ vram = @(16); cores = 4096; tgpMin = 120; tgpMax = 150; db = 0; rank = 32 }
}
$script:TargetGpuRank = 35  # RTX 4050

# PCI device IDs (vendor 10DE) of GeForce laptop GPUs, generated from the public pci.ids database.
# AMD and Intel share device IDs between desktop and laptop chips, so those are identified by name.
$script:GpuIds = @{
    '1E90' = 'RTX 2080'; '1E91' = 'RTX 2070 SUPER'; '1E93' = 'RTX 2080 SUPER'; '1ED0' = 'RTX 2080'; '1ED1' = 'RTX 2070 SUPER'
    '1ED3' = 'RTX 2080 SUPER'; '1F10' = 'RTX 2070'; '1F11' = 'RTX 2060'; '1F12' = 'RTX 2060'; '1F14' = 'RTX 2070'; '1F15' = 'RTX 2060'
    '1F50' = 'RTX 2070'; '1F51' = 'RTX 2060'; '1F54' = 'RTX 2070'; '1F55' = 'RTX 2060'; '1F91' = 'GTX 1650'; '1F92' = 'GTX 1650'; '1F94' = 'GTX 1650'
    '1F95' = 'GTX 1650 Ti'; '1F96' = 'GTX 1650'; '1F99' = 'GTX 1650'; '1F9D' = 'GTX 1650'; '1FD9' = 'GTX 1650'; '1FDD' = 'GTX 1650'
    '2191' = 'GTX 1660 Ti'; '2192' = 'GTX 1650 Ti'; '21D1' = 'GTX 1660 Ti'; '2420' = 'RTX 3080 Ti'; '2460' = 'RTX 3080 Ti'; '249C' = 'RTX 3080'
    '249D' = 'RTX 3070'; '24A0' = 'RTX 3070 Ti'; '24DC' = 'RTX 3080'; '24DD' = 'RTX 3070'; '24E0' = 'RTX 3070 Ti'; '2520' = 'RTX 3060'
    '2521' = 'RTX 3060'; '2523' = 'RTX 3050 Ti'; '2560' = 'RTX 3060'; '2561' = 'RTX 3060'; '2563' = 'RTX 3050 Ti'; '25A0' = 'RTX 3050 Ti'
    '25A2' = 'RTX 3050'; '25A5' = 'RTX 3050'; '25A9' = 'RTX 2050'; '25AB' = 'RTX 3050'; '25AC' = 'RTX 3050'; '25AD' = 'RTX 2050'; '25E0' = 'RTX 3050 Ti'
    '25E2' = 'RTX 3050'; '25E5' = 'RTX 3050'; '25EC' = 'RTX 3050'; '25ED' = 'RTX 2050'; '2717' = 'RTX 4090'; '2757' = 'RTX 4090'; '27A0' = 'RTX 4080'; '27E0' = 'RTX 4080'
    '2820' = 'RTX 4070'; '2822' = 'RTX 3050 A'; '2860' = 'RTX 4070'; '28A0' = 'RTX 4060'; '28A1' = 'RTX 4050'; '28A3' = 'RTX 3050 A'
    '28E0' = 'RTX 4060'; '28E1' = 'RTX 4050'; '28E3' = 'RTX 3050 A'; '2C18' = 'RTX 5090'; '2C19' = 'RTX 5080'; '2C58' = 'RTX 5090'
    '2C59' = 'RTX 5080'; '2D18' = 'RTX 5070'; '2D19' = 'RTX 5060'; '2D58' = 'RTX 5070'; '2D59' = 'RTX 5060'; '2D98' = 'RTX 5050'; '2DD8' = 'RTX 5050'
    '2F18' = 'RTX 5070 Ti'; '2F58' = 'RTX 5070 Ti'
}

# Model key from a GPU name: "RTX 4060", "RTX 2070 SUPER", "GTX 1660 Ti", "RX 7600M XT", "Arc A730M".
# Workstation chips (Quadro, RTX A2000, RTX 2000 Ada, RTX PRO) return $null so they are not mistaken for GeForce.
function Get-GpuKey([string]$name) {
    if ($name -match 'Quadro|Ada Generation|RTX\s*PRO|RTX\s*A\d|Blackwell Generation') { return $null }
    if ($name -match '(RTX|GTX)\s*(\d{4})\s*(Ti)?\s*(SUPER)?') {
        $k = $Matches[1].ToUpper() + ' ' + $Matches[2]
        if ($Matches[3]) { $k += ' Ti' }
        if ($Matches[4]) { $k += ' SUPER' }
        elseif ($name -cmatch '\d{4}\s+A(\s|$)') { $k += ' A' }
        return $k
    }
    if ($name -match '\bRX\s*(\d{4})\s*([MS])?\s*(XT)?') {
        $k = 'RX ' + $Matches[1] + $(if ($Matches[2]) { $Matches[2].ToUpper() } else { '' }) + $(if ($Matches[3]) { ' XT' } else { '' })
        return $k
    }
    if ($name -match '\bArc\b.*?\b(A\d{3}M)\b') { return 'Arc ' + $Matches[1].ToUpper() }
    return $null
}
# Architecture: typical boost clock under full load in a well-cooled laptop, and the clock below which
# the GPU is clearly held back (low TGP, heat, quiet mode).
function Get-GpuArch([string]$key) {
    switch -Regex ($key) {
        '^(GTX 16|RTX 20)' { return @{ name = 'Turing'; boost = 1600; floor = 1200 } }
        '^RTX 30' { return @{ name = 'Ampere'; boost = 1700; floor = 1300 } }
        '^RTX 40' { return @{ name = 'Ada Lovelace'; boost = 2300; floor = 1500 } }
        '^RTX 50' { return @{ name = 'Blackwell'; boost = 2300; floor = 1500 } }
        '^RX 5' { return @{ name = 'RDNA'; boost = 1500; floor = 1100 } }
        '^RX 6' { return @{ name = 'RDNA 2'; boost = 2300; floor = 1600 } }
        '^RX 7' { return @{ name = 'RDNA 3'; boost = 2400; floor = 1600 } }
        '^Arc' { return @{ name = 'Arc Alchemist'; boost = 1800; floor = 1300 } }
    }
    return @{ name = ''; boost = 2000; floor = 1400 }
}
# Temperature limits differ by maker: NVIDIA reports the core sensor (slows down near 87 C);
# AMD and Intel run hotter by design (Windows shows their hottest sensor for AMD).
function Get-GpuTempLimits {
    if ($script:gpuVendor -and $script:gpuVendor -ne 'NVIDIA') {
        return @{ ok = 90; hot = 100; text = "$($script:gpuVendor) laptop GPUs are designed to run hotter than NVIDIA ones: up to 90 C is normal, 90-100 C is hot, above 100 C points to a cooling problem. Windows may report the hottest spot of the chip for AMD." }
    }
    return @{ ok = 83; hot = 87; text = 'Under 80 C is good, 80-87 C is common in thin gaming laptops, 87 C and above is the limit where the GPU slows itself down.' }
}
function Test-VramMatch($ref, $vramMB) {
    foreach ($g in @($ref.vram)) { if ($vramMB -ge $g * 1024 * 0.85 -and $vramMB -le $g * 1024 * 1.15) { return $true } }
    return $false
}

# CPU tier for the "13th-gen i7 or better" target. Returns pass / warn / fail + text.
function Get-CpuTier([string]$name) {
    $n = $name -replace '\(R\)|\(TM\)|CPU|Processor|\s+@.*$', '' -replace '\s+', ' '
    if ($n -match 'Core\(?.*Ultra ([3579]) (\d)(\d{2})([A-Z]*)') {
        $lvl = [int]$Matches[1]
        if ($lvl -ge 7) { return @('pass', "Core Ultra $lvl - at or above an i7 13th gen") }
        return @('warn', "Core Ultra $lvl - a step below your i7 target")
    }
    if ($n -match 'i([3579])-(\d{4,5})([A-Z]*)') {
        $lvl = [int]$Matches[1]; $num = $Matches[2]
        $gen = $(if ($num.Length -eq 5) { [int]$num.Substring(0, 2) } else { [int]$num.Substring(0, 1) })
        if ($num.Length -eq 4 -and $num.StartsWith('1')) { $gen = [int]$num.Substring(0, 2) } # 10xxx handled as 5 digits; 4-digit 1xxx = 10th+? keep simple
        if ($lvl -ge 7 -and $gen -ge 13) { return @('pass', "i$lvl gen $gen - meets your i7 13th gen target") }
        if (($lvl -ge 7 -and $gen -eq 12) -or ($lvl -eq 5 -and $gen -ge 13)) { return @('warn', "i$lvl gen $gen - close to, but below, your i7 13th gen target") }
        return @('fail', "i$lvl gen $gen - clearly below your i7 13th gen target")
    }
    if ($n -match 'Ryzen AI (\d+)') {
        $lvl = [int]$Matches[1]
        if ($lvl -ge 7) { return @('pass', "Ryzen AI $lvl - comparable to or faster than an i7 13th gen") }
        return @('warn', "Ryzen AI $lvl - a step below your target")
    }
    if ($n -match 'Ryzen ([3579])(?: PRO)? (\d)(\d)(\d)(\d)([A-Z]*)') {
        $lvl = [int]$Matches[1]; $arch = [int]$Matches[4]; $suffix = $Matches[6]
        if ($lvl -ge 7 -and $arch -ge 4 -and $suffix -match 'H') { return @('pass', "Ryzen $lvl (Zen $arch, $suffix) - comparable to an i7 13th gen") }
        if ($lvl -ge 7 -and $arch -ge 3) { return @('warn', "Ryzen $lvl (Zen $arch) - somewhat below an i7 13th gen") }
        return @('fail', "Ryzen $lvl (Zen $arch) - below your target")
    }
    return @('warn', 'Unknown CPU family - compare it manually')
}

# ----------------------------------------------------------------------------- report + USB helpers
function Write-Report($report, [string]$base) {
    $json = $report | ConvertTo-Json -Depth 12 -Compress
    $json = $json -replace '</', '<\/'
    $utf8 = New-Object System.Text.UTF8Encoding($false)
    [IO.File]::WriteAllText($base + '.json', $json, $utf8)
    $tpl = [IO.File]::ReadAllText($script:Template, $utf8)
    $html = $tpl.Replace('/*__LQC_DATA__*/null', $json)
    [IO.File]::WriteAllText($base + '.html', $html, $utf8)
}

function Get-UsbRoots {
    $h = @{}
    $list = @()
    if (-not $script:UsbUseCim) {
        try { $list = @(Get-PnpDevice -PresentOnly -ErrorAction Stop) } catch { $script:UsbUseCim = $true; $script:UsbErr = "$_" }
    }
    if ($script:UsbUseCim -or -not $list.Count) {
        # Fallback: WMI sees the same devices (Name instead of FriendlyName, DeviceID instead of InstanceId)
        try { $list = @(Get-CimInstance Win32_PnPEntity -Filter "DeviceID LIKE 'USB\\VID%'" -ErrorAction Stop | ForEach-Object { [pscustomobject]@{ InstanceId = $_.DeviceID; FriendlyName = $_.Name } }) } catch { $script:UsbErr = "$_" }
    }
    foreach ($d in $list) {
        if ($d.InstanceId -match '^USB\\VID_[0-9A-F]{4}&PID_[0-9A-F]{4}\\' -and $d.InstanceId -notmatch '&MI_') { $h[$d.InstanceId.ToUpper()] = $d }
    }
    return $h
}

# Watches for USB devices being plugged in. Ends on Q (console), when $stop appears (GUI) or after 10 min.
function Invoke-UsbTest([string]$stop) {
    $base = Get-UsbRoots
    $baseCount = $base.Count
    $ports = [ordered]@{}
    $events = @()
    if (-not $Gui) { Write-Host '   Waiting for devices... (Q = finish)' -ForegroundColor Gray }
    Emit @{ t = 'usbStart'; baseline = $baseCount }
    $deadline = (Get-Date).AddMinutes(10)
    $polls = 0
    while ((Get-Date) -lt $deadline) {
        if ($stop) { if (Test-Path $stop) { break } }
        else { try { if ([Console]::KeyAvailable) { $k = [Console]::ReadKey($true); if ($k.Key -eq 'Q' -or $k.Key -eq 'S' -or $k.Key -eq 'Escape') { break } } } catch {} }
        $now = Get-UsbRoots
        foreach ($id in $now.Keys) {
            if (-not $base.ContainsKey($id)) {
                $d = $now[$id]
                $loc = $null; $path = $null
                try { $loc = (Get-PnpDeviceProperty -InstanceId $id -KeyName 'DEVPKEY_Device_LocationInfo' -ErrorAction Stop).Data } catch {}
                try { $path = @((Get-PnpDeviceProperty -InstanceId $id -KeyName 'DEVPKEY_Device_LocationPaths' -ErrorAction Stop).Data)[0] } catch {}
                $key = $(if ($path) { $path } elseif ($loc) { $loc } else { $id })
                $isNew = -not $ports.Contains($key)
                if ($isNew) { $ports[$key] = [ordered]@{ location = $loc; path = $path; device = $d.FriendlyName; n = $ports.Count + 1 } }
                $n = $ports[$key].n
                Emit @{ t = 'usbDevice'; isNew = $isNew; n = $n; device = $d.FriendlyName; location = $loc; ports = $ports.Count }
                if (-not $Gui) {
                    $label = $(if ($isNew) { "NEW PORT #$n" } else { "port already seen (#$n)" })
                    Write-Host ("   + {0}: {1} [{2}]" -f $label, $d.FriendlyName, $loc) -ForegroundColor $(if ($isNew) { 'Green' } else { 'Gray' })
                }
                $events += "$($d.FriendlyName) @ $loc"
            }
        }
        $base = $now
        $polls++; if ($Gui) { if ($polls % 3 -eq 1) { Emit @{ t = 'usbPoll'; present = $now.Count } } }
        $left = [int]($deadline - (Get-Date)).TotalSeconds
        if (-not $Gui) { Write-Progress -Activity 'USB port test' -Status ("Ports found so far: {0}. Plug a device into the next port, wait for the green line, then unplug it. Press Q when done." -f $ports.Count) -SecondsRemaining $left }
        Start-Sleep -Milliseconds 700
    }
    if (-not $Gui) { Write-Progress -Activity 'USB port test' -Completed }
    $script:UsbResult = [ordered]@{ ports = @($ports.Values); events = $events; baselineDevices = $baseCount; polls = $polls; usedWmi = [bool]$script:UsbUseCim; error = $script:UsbErr }
    $n = $ports.Count
    Add-Check 'Ports' 'usb' 'USB ports that worked' $(if ($n -gt 0) { 'info' } else { 'warn' }) "$n port(s) detected a device" 'Compare with the number of USB ports on the laptop (count USB-A and USB-C). A port that never showed a device is dead or only charges. Ports on the same internal hub can show as one entry.' 'measured' $script:UsbResult
    $script:Facts.usbPortsWorking = $n
}

# ----------------------------------------------------------------------------- USB-only mode (windowed app, after the main run)
if ($UsbOnly) {
    # The app keeps the result in the open report itself (saved with the user's answers)
    Invoke-UsbTest $StopFile
    Emit @{ t = 'usbDone'; usb = $script:UsbResult }
    exit 0
}

# ============================================================================= start
if (-not $Gui) { Clear-Host }
Write-Host ''
Write-Host '  LAPTOP QUALITY CHECKER' -ForegroundColor Cyan -NoNewline
Write-Host "  v$script:Version" -ForegroundColor DarkGray
Write-Host '  Checks a used gaming laptop and writes one report (pass / warn / fail).' -ForegroundColor Gray
Write-Host ''

$isAdmin = $false
try { $isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator) } catch {}
if (-not $isAdmin) {
    Write-Host '  Not running as administrator. Some checks (SSD health, BIOS, battery) will be limited.' -ForegroundColor Yellow
    Write-Host '  Close this window and start Start-Investigator.cmd, then click Yes on the admin prompt.' -ForegroundColor Yellow
    Write-Host ''
}

if ($Mode -eq 'Ask' -and $Gui) { $Mode = 'Standard' }
if ($Mode -eq 'Ask') {
    Write-Host '  Choose a test length:' -ForegroundColor White
    Write-Host '    1) Quick       about 10 minutes  (short stress tests)'
    Write-Host '    2) Standard    about 22 minutes  (recommended)'
    Write-Host '    3) Thorough    about 40 minutes  (long cooling test)'
    Write-Host '    4) Info only   about 2 minutes   (no stress tests)'
    $ans = Read-Host '  Type 1, 2, 3 or 4 and press Enter [2]'
    $Mode = @{ '1' = 'Quick'; '2' = 'Standard'; '3' = 'Thorough'; '4' = 'InfoOnly' }[$ans.Trim()]
    if (-not $Mode) { $Mode = 'Standard' }
}
$Dur = @{
    Quick    = @{ st = 10; mt = 15; sustain = 120; gpu = 120; combined = 120; disk = 2048; vram = $true }
    Standard = @{ st = 15; mt = 20; sustain = 300; gpu = 300; combined = 300; disk = 4096; vram = $true }
    Thorough = @{ st = 15; mt = 20; sustain = 600; gpu = 600; combined = 900; disk = 8192; vram = $true }
    InfoOnly = @{ st = 0; mt = 0; sustain = 0; gpu = 0; combined = 0; disk = 0; vram = $false }
}[$Mode]
$stress = $Mode -ne 'InfoOnly'

if ($stress) {
    Write-Host ''
    Write-Host '  Before the stress tests:' -ForegroundColor White
    Write-Host '   - Plug in the laptop''s own charger (the tests check whether it is strong enough).'
    Write-Host '   - Switch the laptop to its Performance / Turbo mode (Lenovo Vantage, Armoury Crate,'
    Write-Host '     Omen Gaming Hub, MSI Center, Fn+Q on many Lenovos...). TGP depends on this mode.'
    Write-Host '   - Close games and heavy apps. Keep the laptop on a hard, flat surface.'
    Write-Host '   - Listen to the fans while the tests run: you will be asked about them in the report.'
    Write-Host '  After you press Enter, every check runs by itself. You only need the keyboard again' -ForegroundColor White
    Write-Host '  at the end, for the optional USB port test.' -ForegroundColor White
    if (-not $Gui) { Read-Host '  Press Enter to start' | Out-Null }
}

$script:T0 = Get-Date
$runStart = Get-Date
$script:Raw.meta = [ordered]@{
    app = "Investigator $script:Version"; mode = $Mode; started = (DT $runStart 'yyyy-MM-dd HH:mm')
    admin = $isAdmin; computer = $env:COMPUTERNAME; psVersion = $PSVersionTable.PSVersion.ToString()
}

# ============================================================================= system
Write-Title 'System'
$cs = Get-CimInstance Win32_ComputerSystem -ErrorAction SilentlyContinue
$csp = Get-CimInstance Win32_ComputerSystemProduct -ErrorAction SilentlyContinue
$bios = Get-CimInstance Win32_BIOS -ErrorAction SilentlyContinue
$os = Get-CimInstance Win32_OperatingSystem -ErrorAction SilentlyContinue
# Only Lenovo puts the marketing name in Win32_ComputerSystemProduct.Version ("Legion Pro 5 16IRX8"; Model is
# the machine type "82WM"). ASUS, MSI, Acer, Gigabyte and Razer put a revision there ("1.0", "REV:1.0", "V1.08").
$friendly = "$($csp.Version)".Trim()
if (-not $friendly -or $friendly -notmatch '[A-Za-z]{3}' -or $friendly -match '^(None|System Version|To be filled|Default string|Not Applicable|N/A|Type1|Standard|Rev(ision)?\b|REV:|V?\d+(\.\d+)*$)' -or ($cs.Manufacturer -notmatch 'Lenovo' -and $cs.Model -match '[A-Za-z]{3}')) { $friendly = "$($cs.Model)".Trim() }
if ($friendly -match '^(.*\b([A-Za-z0-9]+))_([A-Za-z0-9]+)$' -and $Matches[2] -eq $Matches[3]) { $friendly = $Matches[1].Trim() }   # ASUS "ROG Strix G614JV_G614JV"
$brandMap = [ordered]@{ 'ASUSTeK|^ASUS' = 'ASUS'; 'Micro-Star|^MSI' = 'MSI'; 'Hewlett|^HP' = 'HP'; '^Dell' = 'Dell'; 'Alienware' = 'Alienware'; '^LENOVO' = 'Lenovo'; '^Acer' = 'Acer'; 'GIGABYTE|AORUS' = 'Gigabyte'; 'Razer' = 'Razer'; 'Samsung' = 'Samsung'; 'Microsoft' = 'Microsoft'; 'Timi|Xiaomi' = 'Xiaomi'; 'HUAWEI' = 'Huawei'; 'Notebook|CLEVO|TongFang|Tongfang|SchenkerTech|XMG|Eluktronics|Machenike|Mechrevo' = '' }
$brand = "$($cs.Manufacturer)".Trim()
foreach ($k in $brandMap.Keys) { if ($brand -match $k) { $brand = $brandMap[$k]; break } }   # '' = white-label maker (Clevo, Tongfang...)
$script:Facts.brand = $brand
$script:Facts.manufacturer = $cs.Manufacturer
$script:Facts.model = $friendly
$script:Facts.modelCode = $cs.Model
$script:Facts.serial = $bios.SerialNumber
Add-Check 'System' 'model' 'Laptop model' 'info' $(if (-not $brand -or $friendly -match ('\b' + [regex]::Escape($brand) + '\b')) { $friendly } else { "$brand $friendly".Trim() }) ("Model code: $($cs.Model). Serial number: $($bios.SerialNumber). Compare the serial with the sticker on the bottom of the laptop and the box; a mismatch means a replaced motherboard.") 'reported'
if ($os) {
    $inst = $os.InstallDate
    if ($inst) {
        $age = [int]((Get-Date) - $inst).TotalDays
        Add-Check 'System' 'os' 'Windows' 'info' ("$($os.Caption) $($os.Version)") ("Installed $(DT $inst 'yyyy-MM-dd') ($age days ago). A very recent install means the event-log history below says little about past crashes.") 'reported'
        $script:Facts.osInstallDays = $age
    } else {
        Add-Check 'System' 'os' 'Windows' 'info' ("$($os.Caption) $($os.Version)") 'Windows did not report its install date.' 'reported'
    }
}
if (-not $isAdmin) {
    Add-Check 'System' 'admin' 'Administrator rights' 'warn' 'Not running as administrator' 'Without administrator rights Windows hides some data: SSD wear, Secure Boot, the TPM chip, BitLocker and some battery details may show as not readable. Start Investigator again and click Yes on the Windows prompt to get everything.' 'reported'
}
$script:HelperOk = Test-Path $script:Helper
if (-not $script:HelperOk) {
    Add-Check 'System' 'helper' 'Measurement tool' 'warn' 'lqc-helper.exe is missing' "The file app\lqc-helper.exe is not there, usually because antivirus removed it (it is new and unsigned). Without it the stress tests, SSD speed, SSD health and some details cannot run. Restore it from the antivirus quarantine or unzip Investigator again, then run again." 'reported'
}

# ============================================================================= performance mode (vendor quirks)
# Gaming laptops cap GPU and CPU power in quiet/balanced modes, so stress results depend on the mode.
# Read-only queries: Windows power mode, Lenovo Legion/LOQ GameZone, ASUS ROG/TUF ACPI. Others: maker's app only.
$script:AsusEco = $null; $script:AsusMux = $null
Invoke-Safe 'Power' 'perf-mode' {
    $modes = @(); $low = $false
    try {
        $pp = Get-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Control\Power\User\PowerSchemes' -ErrorAction Stop
        $ov = "$($pp.ActiveOverlayAcPowerScheme)".ToLower()
        $ovName = @{ 'ded574b5-45a0-4f42-8737-46345c09c238' = 'Best performance'; '3af9b8d9-7c97-431d-ad78-34a8bfea439f' = 'Better performance'; '00000000-0000-0000-0000-000000000000' = 'Balanced'; '961cc777-2547-4f9d-8174-7d86181b8a7a' = 'Best power efficiency' }[$ov]
        if ($ov -and -not $ovName) { $ovName = 'Balanced' }
        if ($ovName) { $modes += "Windows power mode (plugged in): $ovName"; if ($ovName -match 'efficiency') { $low = $true } }
    } catch {}
    $script:Facts.vendorMode = $null
    if ($script:Facts.brand -eq 'Lenovo') {
        try {
            $gz = Get-CimInstance -Namespace root\WMI -ClassName LENOVO_GAMEZONE_DATA -ErrorAction Stop | Select-Object -First 1
            $r = Invoke-CimMethod -InputObject $gz -MethodName GetSmartFanMode -ErrorAction Stop
            $v = [int]$r.Data
            $n = @{ 1 = 'Quiet'; 2 = 'Balanced'; 3 = 'Performance'; 224 = 'Extreme'; 225 = 'Extreme'; 255 = 'Custom' }[$v]
            if (-not $n) { $n = "mode $v" }
            $script:Facts.vendorMode = $n; $modes += "Lenovo Vantage / Legion mode: $n (Fn+Q)"
            if ($v -in 1, 2) { $low = $true }
        } catch {}
    }
    if ($script:Facts.brand -eq 'ASUS') {
        try {
            $atk = Get-CimInstance -Namespace root\wmi -ClassName AsusAtkWmi_WMNB -ErrorAction Stop | Select-Object -First 1
            $get = { param($id) $o = Invoke-CimMethod -InputObject $atk -MethodName DSTS -Arguments @{ Device_ID = [uint32]$id } -ErrorAction Stop; $x = [int64]$o.device_status; if ($x -band 0x10000) { return [int]($x -band 0xFF) }; return $null }
            $v = & $get 0x00120075
            if ($null -ne $v) {
                $n = @{ 0 = 'Performance (Balanced)'; 1 = 'Turbo'; 2 = 'Silent' }[$v]; if (-not $n) { $n = "mode $v" }
                $script:Facts.vendorMode = $n; $modes += "Armoury Crate operating mode: $n"
                if ($v -eq 2) { $low = $true }
            }
            $script:AsusEco = & $get 0x00090020
            $script:AsusMux = & $get 0x00090016
            if ($script:AsusEco -eq 1) { $modes += 'GPU mode: Eco (graphics card switched OFF)' }
            if ($null -ne $script:AsusMux) { $modes += 'GPU MUX: ' + $(if ($script:AsusMux -eq 0) { 'Ultimate (graphics card drives the screen)' } else { 'Optimus / Standard' }) }
        } catch {}
    }
    $app = @{ Lenovo = 'Lenovo Vantage or Legion Space (Fn+Q)'; ASUS = 'Armoury Crate (Fn+F5)'; HP = 'OMEN Gaming Hub / HP Command Center'; MSI = 'MSI Center'; Dell = 'Alienware Command Center / Dell Power Manager'; Alienware = 'Alienware Command Center'; Acer = 'PredatorSense / NitroSense'; Gigabyte = 'Gigabyte Control Center'; Razer = 'Razer Synapse' }[$script:Facts.brand]
    if (-not $app) { $app = "the maker's control app" }
    $script:Facts.perfModeLow = $low
    $val = $(if ($script:Facts.vendorMode) { $script:Facts.vendorMode } elseif ($modes.Count) { ($modes[0] -replace '^.*: ', '') } else { 'Not readable' })
    $det = ($modes -join '. ') + $(if ($modes.Count) { '. ' } else { '' })
    if ($low) { $det += "A quiet or balanced mode limits GPU and CPU power, so the stress tests below will show lower numbers than this laptop can reach. Switch to Performance / Turbo in $app and run again." }
    else { $det += "Make sure $app is set to Performance / Turbo before the stress tests: graphics power (TGP) depends on it." }
    Add-Check 'Power' 'perf-mode' 'Performance mode' $(if ($low) { 'warn' } else { 'info' }) $val $det 'reported'
}

# ============================================================================= GPU identity
Write-Title 'Graphics card'
$gpuKey = $null; $gpuRef = $null; $gpuName = $null
$script:gpuVendor = $null; $script:gpuLuid = $null; $script:gpuDevId = $null
Invoke-Safe 'GPU' 'gpu-identity' {
    $vcs = @(Get-CimInstance Win32_VideoController)
    # A dedicated GPU: NVIDIA; AMD Radeon RX; Intel Arc A-series laptop chip (DG2, device 56xx).
    # Integrated Radeon (680M/780M/890M/8060S) and Intel Arc 130V/140V graphics are NOT dedicated GPUs.
    $isNv = { param($v) $v.PNPDeviceID -match 'VEN_10DE' }
    $isAmdD = { param($v) $v.PNPDeviceID -match 'VEN_1002' -and $v.Name -match '\bRX\s*\d{4}|Radeon Pro W?\d{4}M' }
    $isArcD = { param($v) $v.PNPDeviceID -match 'VEN_8086&DEV_56[9A]' -or $v.Name -match '\bArc\b.*\bA\d{3}M\b' }
    $nv = $vcs | Where-Object { & $isNv $_ } | Select-Object -First 1
    $amd = $vcs | Where-Object { & $isAmdD $_ } | Select-Object -First 1
    $arc = $vcs | Where-Object { & $isArcD $_ } | Select-Object -First 1
    $dxgi = Invoke-Helper @('gpulist') 30
    $script:Raw.dxgi = $dxgi.Last
    $script:Raw.videoControllers = @($vcs | ForEach-Object { [ordered]@{ name = $_.Name; pnp = $_.PNPDeviceID; driver = $_.DriverVersion; driverDate = $(if ($_.DriverDate) { DT $_.DriverDate 'yyyy-MM-dd' }); error = $_.ConfigManagerErrorCode } })
    $igpu = $vcs | Where-Object { -not ((& $isNv $_) -or (& $isAmdD $_) -or (& $isArcD $_)) -and $_.PNPDeviceID -match 'VEN_(8086|1002)' } | Select-Object -First 1
    if ($igpu) { $script:Facts.igpu = $igpu.Name }
    $dGpu = $nv; if (-not $dGpu) { $dGpu = $amd }; if (-not $dGpu) { $dGpu = $arc }
    if (-not $dGpu) {
        # The GPU can be switched off by the maker's app (ASUS "Eco" mode) or disabled in Device Manager
        $hidden = @(); try { $hidden = @(Get-CimInstance Win32_PnPEntity -Filter "PNPClass='Display'" -ErrorAction Stop | Where-Object { $_.DeviceID -match 'VEN_10DE|VEN_1002' -and $_.Name -notmatch 'Radeon\(TM\) Graphics|Radeon Graphics|\d{3}M Graphics|\d{4}S Graphics' }) } catch {}
        $why = ''
        if ($script:AsusEco -eq 1) { $why = ' ASUS GPU "Eco" mode is ON: it switches the graphics card off. Set GPU mode to Standard or Ultimate in Armoury Crate / G-Helper and run again.' }
        elseif ($hidden.Count) { $why = " Windows lists '$($hidden[0].Name)' but it is not working (error code $($hidden[0].ConfigManagerErrorCode)). It may be disabled in Device Manager or missing its driver." }
        $strong = $(if ($script:Facts.igpu -match '8060S|8050S|8040S') { ' This processor has unusually strong built-in graphics (Ryzen AI Max), roughly in the class of a laptop RTX 4060-4070.' } else { '' })
        Add-Check 'GPU' 'gpu-model' 'Graphics' $(if ($why) { 'warn' } else { 'info' }) 'Integrated graphics only (no NVIDIA, AMD or Intel Arc dedicated GPU)' ('Graphics adapters present: ' + (($vcs | ForEach-Object { $_.Name }) -join ', ') + '.' + $strong + $why + ' If the seller says it has an RTX card, it may be switched off, disabled in BIOS, missing a driver, or not there.') 'reported'
        return
    }
    $script:gpuVendor = $(if ($nv) { 'NVIDIA' } elseif ($amd) { 'AMD' } else { 'Intel' })
    $script:Facts.gpuVendor = $script:gpuVendor
    $venId = $(if ($dGpu.PNPDeviceID -match 'VEN_([0-9A-F]{4})') { $Matches[1] } else { '' })
    $wmiName = $dGpu.Name
    $devId = $null
    if ($dGpu.PNPDeviceID -match 'DEV_([0-9A-F]{4})') { $devId = $Matches[1] }
    $script:gpuDevId = $devId
    $script:gpuName = $wmiName
    $smiName = $null; $smiVram = $null; $smiId = $null
    if ($nv -and $script:Smi) {
        $q = Get-SmiQuery @('name', 'memory.total', 'pci.device_id', 'driver_version', 'vbios_version', 'pcie.link.gen.max', 'pcie.link.width.max')
        if ($q) {
            $smiName = $q['name']; $smiVram = Num $q['memory.total']; $smiId = $q['pci.device_id']
            $script:Raw.smiBasic = $q
        }
        if (-not (Get-SmiQuery @($script:ThrottleField))) { $script:ThrottleField = 'clocks_event_reasons.active' }
        $script:Raw.smiFull = ((Invoke-Smi @('-q')) -join "`n")
    }
    $idModel = $null
    if ($nv -and $devId -and $script:GpuIds.ContainsKey($devId)) { $idModel = $script:GpuIds[$devId] }
    $nameKey = Get-GpuKey $wmiName
    $smiKey = $(if ($smiName) { Get-GpuKey $smiName } else { $null })
    $script:gpuKey = $(if ($idModel) { $idModel } elseif ($smiKey) { $smiKey } else { $nameKey })
    $script:gpuRef = $(if ($script:gpuKey) { $script:GpuTable[$script:gpuKey] } else { $null })
    $script:Facts.gpu = $wmiName
    $script:Facts.gpuKey = $script:gpuKey

    $dxAd = $null
    if ($dxgi.Last -and $dxgi.Last.adapters) { $dxAd = @($dxgi.Last.adapters) | Where-Object { $_.deviceId -eq $devId -and $_.vendorId -eq $venId } | Select-Object -First 1 }
    if ($dxAd -and $dxAd.luid) { $script:gpuLuid = $dxAd.luid }

    # VRAM: registry qwMemorySize (64-bit) > nvidia-smi > DXGI
    $vramMB = $null
    try {
        $cls = Get-ChildItem 'HKLM:\SYSTEM\CurrentControlSet\Control\Class\{4d36e968-e325-11ce-bfc1-08002be10318}' -ErrorAction Stop
        foreach ($k in $cls) {
            $p = Get-ItemProperty $k.PSPath -ErrorAction SilentlyContinue
            if ($p.MatchingDeviceId -and $dGpu.PNPDeviceID -like ($p.MatchingDeviceId.ToUpper() + '*') -and $p.'HardwareInformation.qwMemorySize') {
                $vramMB = [math]::Round([double]$p.'HardwareInformation.qwMemorySize' / 1MB); break
            }
        }
    } catch {}
    if (-not $vramMB -and $smiVram) { $vramMB = $smiVram }
    if (-not $vramMB -and $dxAd) { $vramMB = $dxAd.dedicatedMB }
    $script:Facts.vramGB = $(if ($vramMB) { [math]::Round($vramMB / 1024, 0) } else { $null })

    # Identity verdict
    $problems = @()
    if ($idModel -and $nameKey -and $idModel -ne $nameKey) { $problems += "Windows shows the name '$wmiName' but the chip's hardware ID ($devId) belongs to an $idModel Laptop GPU." }
    if ($idModel -and $smiKey -and $idModel -ne $smiKey) { $problems += "nvidia-smi reports '$smiName' but the hardware ID ($devId) is an $idModel." }
    if ($smiKey -and $nameKey -and $smiKey -ne $nameKey) { $problems += "The driver name ($smiName) and the Device Manager name ($wmiName) disagree." }
    if ($script:gpuRef -and $vramMB -and -not (Test-VramMatch $script:gpuRef $vramMB)) {
        $problems += "VRAM is $([math]::Round($vramMB/1024,1)) GB but an $($script:gpuKey) laptop GPU has $((@($script:gpuRef.vram) | ForEach-Object { "$_ GB" }) -join ' or ')."
    }
    $idText = "Device Manager: $wmiName. Hardware ID: VEN_$venId DEV_$devId" + $(if ($idModel) { " = $idModel Laptop GPU" } elseif ($nv) { ' (not in the built-in ID list)' } else { '' })
    if ($smiName) { $idText += ". nvidia-smi: $smiName" }
    $err = [int]$dGpu.ConfigManagerErrorCode
    if ($err -eq 43) {
        Add-Check 'GPU' 'gpu-error' 'GPU working in Windows' 'fail' 'Windows stopped the GPU (Code 43)' 'Device Manager reports error 43 for the graphics card: Windows found a problem and stopped it. It can be a driver fault, but on a used laptop it often means a failing GPU or VRAM. Reinstall the driver (DDU + fresh driver) in front of the seller; if Code 43 remains, do not buy.' 'reported'
    } elseif ($err -eq 22) {
        Add-Check 'GPU' 'gpu-error' 'GPU working in Windows' 'warn' 'Disabled in Device Manager' 'The graphics card is disabled in Device Manager. Enable it (right-click > Enable device) and run again; until then games run on the integrated graphics.' 'reported'
    } elseif ($err -in 28, 31, 18) {
        Add-Check 'GPU' 'gpu-error' 'GPU working in Windows' 'warn' "Driver problem (Code $err)" "The graphics card has no working driver. Install the latest driver from the GPU maker or the laptop maker and run again; tests below cannot load the GPU without it." 'reported'
    } elseif ($err -ne 0) {
        Add-Check 'GPU' 'gpu-error' 'GPU working in Windows' 'warn' "Device Manager error code $err" 'Windows reports a problem with the graphics card. Look it up in Device Manager.' 'reported'
    }
    if ($problems.Count) {
        Add-Check 'GPU' 'gpu-model' 'GPU is genuine' 'fail' 'Name does not match the hardware' (($problems -join ' ') + ' ' + $idText) 'reported'
    } elseif ($idModel) {
        Add-Check 'GPU' 'gpu-model' 'GPU is genuine' 'pass' "$idModel Laptop GPU (hardware ID matches the name)" $idText 'reported'
    } elseif ($script:gpuRef -and -not $nv) {
        Add-Check 'GPU' 'gpu-model' 'GPU model' 'info' "$($script:gpuKey) ($($script:gpuVendor))" ($idText + '. AMD and Intel use the same chip IDs in several models, so the model comes from the driver name; video memory is checked against it below.') 'reported'
    } else {
        Add-Check 'GPU' 'gpu-model' 'GPU is genuine' 'warn' $wmiName ($idText + '. This ID is not in the built-in list, so the name could not be cross-checked. Search the ID online to confirm the model.') 'reported'
    }
    $vText = $(if ($vramMB) { Fmt '{0} GB' ([math]::Round($vramMB / 1024, 1)) } else { 'unknown' })
    $vStatus = 'info'
    if ($script:gpuRef -and $vramMB) { $vStatus = $(if (Test-VramMatch $script:gpuRef $vramMB) { 'pass' } else { 'fail' }) }
    Add-Check 'GPU' 'gpu-vram' 'Video memory (VRAM)' $vStatus $vText $(if ($script:gpuRef) { "Expected for $($script:gpuKey) laptop GPU: $((@($script:gpuRef.vram) | ForEach-Object { "$_ GB" }) -join ' or ')." } else { '' }) 'reported'

    # Driver
    $drvDate = $dGpu.DriverDate
    $drvAge = $(if ($drvDate) { [int]((Get-Date) - $drvDate).TotalDays } else { $null })
    $drvVer = $dGpu.DriverVersion
    if ($script:Raw.smiBasic) { $drvVer = $script:Raw.smiBasic['driver_version'] + " (Windows $($dGpu.DriverVersion))" }
    $dst = $(if ($null -eq $drvAge) { 'info' } elseif ($drvAge -gt 540) { 'warn' } else { 'pass' })
    $site = @{ NVIDIA = 'nvidia.com'; AMD = 'amd.com (or the laptop maker)'; Intel = 'intel.com' }[$script:gpuVendor]
    Add-Check 'GPU' 'gpu-driver' 'GPU driver' $dst $drvVer $(if ($drvDate) { "Driver date $(DT $drvDate 'yyyy-MM-dd') ($drvAge days old). " + $(if ($dst -eq 'warn') { "Old driver: update it from $site before judging game performance." } else { '' }) }) 'reported'
    if ($nv -and -not $script:Smi) {
        Add-Check 'GPU' 'gpu-smi' 'NVIDIA tools' 'warn' 'nvidia-smi not found' 'Power limit and throttle reasons cannot be read without the NVIDIA driver; load, clock and temperature are read from Windows instead. Install the latest driver from nvidia.com and run again.' 'reported'
    }
    if (-not $nv) {
        Add-Check 'GPU' 'gpu-sensors' 'GPU sensors' 'info' 'Read from Windows' "$($script:gpuVendor) graphics have no command-line tool like NVIDIA's, so this app reads load, clock and temperature the way Task Manager does. The power limit (TGP) is not exposed; typical for $($script:gpuKey): $(if ($script:gpuRef) { "$($script:gpuRef.tgpMin)-$($script:gpuRef.tgpMax) W" } else { 'unknown' }). Check it in AMD Software / Intel Arc Control or the maker's app." 'reported'
    }
}

# ---- TGP (static)
$script:tgpLimit = $null
Invoke-Safe 'GPU' 'tgp' {
    if (-not $script:Smi -or -not $script:gpuRef) { return }
    $q = Get-SmiQuery @('power.limit', 'enforced.power.limit', 'power.default_limit', 'power.max_limit', 'power.min_limit', 'clocks.max.gr', 'clocks.max.mem')
    $script:Raw.smiPower = $q
    $lim = Num $q['power.limit']; $enf = Num $q['enforced.power.limit']; $def = Num $q['power.default_limit']; $mx = Num $q['power.max_limit']
    # also parse the text output (some laptop drivers only fill these)
    $txt = Invoke-Smi @('-q', '-d', 'POWER')
    if ($txt) {
        $script:Raw.smiPowerText = ($txt -join "`n")
        foreach ($l in $txt) {
            if (-not $mx -and $l -match 'Max Power Limit\s*:\s*([\d.]+)\s*W') { $mx = [double]$Matches[1] }
            if (-not $lim -and $l -match 'Current Power Limit\s*:\s*([\d.]+)\s*W') { $lim = [double]$Matches[1] }
            if (-not $def -and $l -match 'Default Power Limit\s*:\s*([\d.]+)\s*W') { $def = [double]$Matches[1] }
        }
    }
    $best = Max @($lim, $enf, $def, $mx)
    $script:tgpLimit = $best
    $script:Facts.tgpW = $best
    $r = $script:gpuRef
    $top = $r.tgpMax + $r.db
    $rangeText = "NVIDIA range for $($script:gpuKey) Laptop GPU: $($r.tgpMin)-$($r.tgpMax) W, plus up to $($r.db) W Dynamic Boost (max $top W)."
    if (-not $best) {
        Add-Check 'GPU' 'gpu-tgp' 'GPU power limit (TGP)' 'warn' 'Not reported by the driver' ($rangeText + ' The stress test below still measures the real power draw.') 'reported'
        return
    }
    $ratio = $best / $top
    $st = $(if ($ratio -ge 0.75) { 'pass' } elseif ($ratio -ge 0.55) { 'warn' } else { 'fail' })
    $words = @{ pass = 'High-power version: full performance for this GPU.'; warn = 'Mid-power version: expect roughly 10-25% less performance than the full-power version of the same GPU.'; fail = 'Low-power (thin-and-light) version: can be much slower than the same GPU in a thicker laptop.' }[$st]
    $modeNote = ''
    if ($lim -and $best -and $lim -lt 0.85 * $best) { $modeNote = " Right now the driver limits it to $lim W, which usually means a quiet/balanced mode is active: switch to Performance/Turbo mode for full power." }
    Add-Check 'GPU' 'gpu-tgp' 'GPU power limit (TGP)' $st (Fmt '{0} W' (Round0 $best)) ("$words$modeNote $rangeText Driver values: current $lim W, default $def W, max $mx W. The value depends on the laptop's performance mode, so re-run in Turbo/Performance mode if it looks low.") 'reported' @{ limit = $best; min = $r.tgpMin; max = $r.tgpMax; db = $r.db }
}

# ============================================================================= CPU identity
Write-Title 'Processor'
$script:cpu = $null; $script:cpuTopo = $null
Invoke-Safe 'CPU' 'cpu-identity' {
    $p = Get-CimInstance Win32_Processor | Select-Object -First 1
    $script:cpu = $p
    $name = ($p.Name -replace '\s+', ' ').Trim()
    $script:Facts.cpu = $name
    $topo = (Invoke-Helper @('cpuinfo') 30).Last
    $script:cpuTopo = $topo
    $script:Raw.cpuTopo = $topo
    $cores = $p.NumberOfCores; $threads = $p.NumberOfLogicalProcessors
    $pe = ''
    if ($topo -and $topo.hybrid) { $pe = $(if ($name -match 'AMD|Ryzen') { " ($($topo.pCores) full + $($topo.eCores) compact cores)" } else { " ($($topo.pCores) performance + $($topo.eCores) efficient cores)" }) }
    $tier = Get-CpuTier $name
    Add-Check 'CPU' 'cpu-model' 'Processor' 'info' $name ("$cores cores / $threads threads$pe. Base clock $($p.MaxClockSpeed) MHz.") 'reported'

    $script:Facts.cpuCores = $cores; $script:Facts.cpuThreads = $threads
}

# ============================================================================= memory
Write-Title 'Memory (RAM)'
Invoke-Safe 'Memory' 'ram' {
    $sticks = @(); try { $sticks = @(Get-CimInstance Win32_PhysicalMemory -ErrorAction Stop | Where-Object { $_.Capacity -gt 0 }) } catch {}
    $arrays = @(); try { $arrays = @(Get-CimInstance Win32_PhysicalMemoryArray -ErrorAction Stop | Where-Object { $_.Use -eq 3 -or $null -eq $_.Use }) } catch {}
    $slots = ($arrays | Measure-Object -Property MemoryDevices -Sum).Sum
    $totalGB = [math]::Round((($sticks | Measure-Object -Property Capacity -Sum).Sum) / 1GB, 0)
    if (-not $totalGB) { $totalGB = [math]::Round($cs.TotalPhysicalMemory / 1GB, 0) }
    $script:Facts.ramGB = $totalGB
    $typeNames = @{ 20 = 'DDR'; 21 = 'DDR2'; 24 = 'DDR3'; 26 = 'DDR4'; 27 = 'LPDDR'; 28 = 'LPDDR2'; 29 = 'LPDDR3'; 30 = 'LPDDR4'; 34 = 'DDR5'; 35 = 'LPDDR5' }
    $list = @()
    $solderedCount = 0
    foreach ($s in $sticks) {
        $t = $typeNames[[int]$s.SMBIOSMemoryType]; if (-not $t) { $t = "type $($s.SMBIOSMemoryType)" }
        $socketed = ([int]$s.FormFactor -eq 12 -or [int]$s.FormFactor -eq 8)
        if ($t -like 'LPDDR*') { $socketed = $false }
        if (-not $socketed) { $solderedCount++ }
        $list += [ordered]@{ slot = "$($s.DeviceLocator) $($s.BankLabel)".Trim(); sizeGB = [math]::Round($s.Capacity / 1GB, 0); type = $t; speed = $s.Speed; configured = $s.ConfiguredClockSpeed; maker = "$($s.Manufacturer)".Trim(); part = "$($s.PartNumber)".Trim(); formFactor = [int]$s.FormFactor; soldered = (-not $socketed) }
    }
    $script:Raw.ramSticks = $list
    $type = $(if ($list.Count) { $list[0].type } else { '' })
    $speed = Max ($list | ForEach-Object { $_.configured })
    if (-not $speed) { $speed = Max ($list | ForEach-Object { $_.speed }) }
    $script:Facts.ramType = $type; $script:Facts.ramSpeed = $speed
    Add-Check 'Memory' 'ram-total' 'RAM size' 'info' ("$totalGB GB" + $(if ($type) { " $type" + $(if ($speed) { "-$speed" }) } else { '' })) (($list | ForEach-Object { "$($_.slot): $($_.sizeGB) GB $($_.maker) $($_.part)" }) -join '; ') 'reported'

    $empty = $(if ($slots) { [math]::Max(0, $slots - $sticks.Count) } else { $null })
    $layout = $(if ($sticks.Count) { "$($sticks.Count) module(s) installed" } else { 'Modules not listed by the BIOS' })
    if ($slots) { $layout += ", firmware lists $slots slot(s), $empty empty" }
    $sold = ''
    if ($sticks.Count -eq 0) { $sold = 'The BIOS did not list the memory modules, so slots and upgradeability are unknown.' }
    elseif ($solderedCount -eq $sticks.Count) { $sold = 'All memory looks soldered (not upgradeable).' }
    elseif ($solderedCount -gt 0) { $sold = "$solderedCount module(s) look soldered; the rest are SO-DIMM slots." }
    else { $sold = 'Modules are SO-DIMMs (removable, upgradeable).' }
    $ust = $(if ($sticks.Count -gt 0 -and $solderedCount -eq $sticks.Count -and $totalGB -lt 32) { 'warn' } else { 'info' })
    Add-Check 'Memory' 'ram-layout' 'RAM slots and upgradeability' $ust $layout ("$sold Soldered memory is detected from the module form factor and type reported by the BIOS (SMBIOS); some BIOSes report it wrongly, so confirm by opening the back cover or checking the service manual.") 'estimated' @{ modules = $sticks.Count; slots = $slots; empty = $empty; soldered = $solderedCount }
    $script:Facts.ramModules = $sticks.Count; $script:Facts.ramSlots = $slots

    # Bandwidth (measured) -> dual channel
    # Test block = a quarter of the RAM (2 GB on 8 GB, 4 GB on 16 GB+), far bigger than any CPU cache
    $bwMB = [int][math]::Min(4096, [math]::Max(1024, [math]::Floor($totalGB / 4) * 1024))
    $bw = (Invoke-Helper @('membw', '5', "$bwMB") 120).Last
    $script:Raw.memBandwidth = $bw
    $perChannel = $(if ($speed) { $speed * 8 / 1000.0 } else { $null })   # GB/s of one 64-bit channel
    $sizes = @($list | ForEach-Object { $_.sizeGB })
    $guess = $(if ($sticks.Count -ge 2) { 'dual' } elseif ($type -like 'LPDDR*') { 'dual' } else { 'single' })
    if ($bw -and $bw.readGBs -and $perChannel) {
        $ratio = $bw.readGBs / $perChannel
        if ($ratio -ge 0.9) { $mode = 'dual' } elseif ($ratio -lt 0.65) { $mode = 'single' } else { $mode = $guess }
        $mst = $(if ($mode -eq 'dual') { 'pass' } else { 'warn' })
        $txt = "Measured read bandwidth $([math]::Round($bw.readGBs,1)) GB/s. One channel of $type-$speed can deliver at most $([math]::Round($perChannel,1)) GB/s, so this result points to $mode-channel."
        if ($mode -eq 'single') { $txt += ' Single-channel RAM costs a lot of gaming performance with integrated graphics and some with an RTX GPU. Adding a matching second module usually fixes it.' }
        if ($sticks.Count -ge 2 -and $sizes[0] -ne $sizes[-1]) { $txt += ' The modules have different sizes, so only part of the memory runs in dual-channel.' }
        Add-Check 'Memory' 'ram-channel' 'Dual-channel memory' $mst ($mode + '-channel') $txt 'measured' @{ gbs = $bw.readGBs; perChannel = $perChannel }
        $script:Facts.ramChannel = $mode
    } elseif ($sticks.Count -eq 0) {
        Add-Check 'Memory' 'ram-channel' 'Dual-channel memory' 'info' 'Unknown' 'Neither the bandwidth test nor the module list was available. Task Manager > Performance > Memory shows "Slots used".' 'estimated'
    } else {
        Add-Check 'Memory' 'ram-channel' 'Dual-channel memory' $(if ($guess -eq 'dual') { 'info' } else { 'warn' }) ($guess + '-channel (guess)') 'The bandwidth test did not run, so this is guessed from the module count.' 'estimated'
    }
}

# ============================================================================= storage
Write-Title 'Storage'
Invoke-Safe 'Storage' 'storage' {
    $busNames = @{ '1' = 'SCSI'; '3' = 'ATA'; '7' = 'USB'; '8' = 'RAID'; '10' = 'SAS'; '11' = 'SATA'; '12' = 'SD'; '13' = 'MMC'; '14' = 'Virtual'; '15' = 'File Backed Virtual'; '17' = 'NVMe' }
    $pd = @(); try { $pd = @(Get-PhysicalDisk -ErrorAction Stop) } catch { $script:Raw.physicalDiskError = "$_" }
    if (-not $pd.Count) {
        # Storage service off or the Storage module missing: the older WMI class still lists the drives
        try {
            $pd = @(Get-CimInstance Win32_DiskDrive -ErrorAction Stop | ForEach-Object {
                    $bus = $(if ("$($_.PNPDeviceID)" -match 'NVME' -or "$($_.Model)" -match 'NVMe') { 'NVMe' } elseif ("$($_.InterfaceType)" -eq 'USB' -or "$($_.MediaType)" -match 'External|Removable') { 'USB' } else { "$($_.InterfaceType)" })
                    [pscustomobject]@{ DeviceId = "$($_.Index)"; FriendlyName = "$($_.Model)".Trim(); BusType = $bus; Size = [double]$_.Size; HealthStatus = $(if ("$($_.Status)" -eq 'OK') { 'Healthy' } else { "$($_.Status)" }) }
                })
        } catch {}
    }
    $disks = @($pd | ForEach-Object {
            $bn = "$($_.BusType)"; if ($busNames.ContainsKey($bn)) { $bn = $busNames[$bn] }
            $_ | Add-Member -NotePropertyName BusName -NotePropertyValue $bn -Force -PassThru
        } | Where-Object { $_.BusName -notmatch 'USB|^SD$|MMC|Virtual' })
    $totalGB = 0
    $nvmeCount = 0
    foreach ($d in $disks) {
        $sizeGB = [math]::Round($d.Size / 1e9, 0)
        $totalGB += $sizeGB
        if ("$($d.BusName)" -eq 'NVMe') { $nvmeCount++ }
        $rc = $null
        try { $rc = $d | Get-StorageReliabilityCounter -ErrorAction Stop } catch {}
        $smart = $null
        if ("$($d.BusName)" -eq 'NVMe') {
            $smart = (Invoke-Helper @('nvme', "$($d.DeviceId)") 30).Last
            if ($smart -and $smart.error) { $smart = $null }
        }
        $name = "$($d.FriendlyName) ($sizeGB GB, $($d.BusName))"
        $issues = @(); $warns = @(); $info = @()
        if ("$($d.HealthStatus)" -ne 'Healthy') { $issues += "Windows reports health: $($d.HealthStatus)." }
        $wear = $null; $tbw = $null; $hours = $null
        if ($smart) {
            $wear = $smart.percentageUsed; $tbw = $smart.dataWrittenTB; $hours = $smart.powerOnHours
            if ($smart.criticalWarning -ne 0) { $issues += "The drive raises a critical warning (code $($smart.criticalWarning))." }
            if ($smart.availableSparePct -lt $smart.spareThresholdPct) { $issues += 'Spare blocks are below the safe threshold.' }
            if ($smart.mediaErrors -gt 0) { $warns += "$($smart.mediaErrors) media (data integrity) errors recorded." }
            if ($smart.unsafeShutdowns -gt 200) { $info += "$($smart.unsafeShutdowns) unsafe shutdowns (power cuts or forced power-offs)." }
            $info += "Data written: $([math]::Round($tbw,1)) TB. Data read: $([math]::Round($smart.dataReadTB,1)) TB. Power-on time: $hours h. Spare: $($smart.availableSparePct)%. Temperature now: $($smart.temperatureC) C."
        } elseif ($rc) {
            $wear = $rc.Wear; $hours = $rc.PowerOnHours
            if ($rc.ReadErrorsUncorrected -gt 0) { $warns += "$($rc.ReadErrorsUncorrected) uncorrected read errors." }
            $info += "Power-on time: $hours h. Temperature now: $($rc.Temperature) C. (Data-written counter not available for this drive.)"
        }
        if ($null -ne $wear) {
            if ($wear -ge 90) { $issues += "Wear level $wear% (the drive is near the end of its rated life)." }
            elseif ($wear -ge 50) { $warns += "Wear level $wear% (heavily used)." }
            else { $info = @("Wear level $wear% of rated life.") + $info }
        }
        $st = $(if ($issues.Count) { 'fail' } elseif ($warns.Count) { 'warn' } elseif ($null -ne $wear -or $smart) { 'pass' } else { 'info' })
        $val = $(if ($null -ne $wear) { "$name - $(100 - $wear)% life left" } else { $name })
        $det = (($issues + $warns + $info) -join ' ')
        if (-not $smart -and -not $rc) { $det += $(if ($det) { ' ' } else { '' }) + $(if (-not $isAdmin) { 'SMART data could not be read without administrator rights. ' } else { '' }) + 'SMART data could not be read (common with Intel RST/VMD storage drivers). Check with CrystalDiskInfo if needed.' }
        Add-Check 'Storage' ("disk-" + $d.DeviceId) "Drive health: $($d.FriendlyName)" $st $val $det 'reported' @{ wear = $wear; tbw = $tbw; hours = $hours; smart = $smart }
        if ($null -ne $hours) { $script:Facts.ssdHours = $hours }
    }
    $script:Facts.storageGB = $totalGB
    $script:Facts.storageCount = $disks.Count
    if ($disks.Count) { Add-Check 'Storage' 'storage-total' 'Storage size' 'info' "$totalGB GB in $($disks.Count) internal drive(s)" 'Sizes in decimal GB, as printed on the box. Windows shows a smaller number (GiB).' 'reported' }
    else { Add-Check 'Storage' 'storage-total' 'Storage size' 'warn' 'No internal drive listed' 'Windows did not list any internal drive. The Storage service may be turned off, or an Intel RST/VMD driver hides the drives. Check Disk Management (right-click Start > Disk Management).' 'reported' }

    # M.2 slots from SMBIOS
    $slots = @(Get-CimInstance Win32_SystemSlot -ErrorAction SilentlyContinue | Where-Object { $_.SlotDesignation -match 'M\.?2|SSD|NVMe|PCIe ?SSD|Storage' })
    $script:Raw.systemSlots = @(Get-CimInstance Win32_SystemSlot -ErrorAction SilentlyContinue | ForEach-Object { [ordered]@{ name = $_.SlotDesignation; usage = $_.CurrentUsage } })
    if ($slots.Count) {
        $free = @($slots | Where-Object { $_.CurrentUsage -eq 3 }).Count
        $names = ($slots | ForEach-Object { "$($_.SlotDesignation) (" + @{ 3 = 'empty'; 4 = 'in use' }[[int]$_.CurrentUsage] + ')' }) -join ', '
        Add-Check 'Storage' 'm2-slots' 'M.2 SSD slots' $(if ($slots.Count -ge 2) { 'pass' } else { 'info' }) "$($slots.Count) slot(s) listed, $free free" ("Firmware lists: $names. $nvmeCount NVMe drive(s) installed. Firmware slot tables are sometimes incomplete; confirm in the service manual.") 'reported'
        $script:Facts.m2Slots = $slots.Count
    } else {
        Add-Check 'Storage' 'm2-slots' 'M.2 SSD slots' 'info' "Not listed by firmware ($nvmeCount NVMe drive(s) installed)" 'Most laptops do not list M.2 slots in the BIOS tables. Search "<model> service manual" or open the back cover to see whether a second M.2 slot exists.' 'reported'
    }

    # Speed test on the system drive
    if ($Dur.disk -gt 0 -and $script:HelperOk) {
        $dir = [IO.Path]::GetTempPath().TrimEnd('\')
        Write-Info "Running a $([math]::Round($Dur.disk/1024)) GB speed test on drive $($dir.Substring(0,2)) ..."
        $r = (Invoke-Helper @('disk', ('"' + $dir + '"'), "$($Dur.disk)") 900).Last
        if ($r -and $r.error -match 'free space') {
            Write-Info 'Not much free space: using a 1 GB test file instead.'
            $r = (Invoke-Helper @('disk', ('"' + $dir + '"'), '1024') 600).Last
        }
        $script:Raw.diskSpeed = $r
        if ($r -and -not $r.error) {
            $sr = $r.seqReadMBs; $sw = $r.seqWriteMBs
            $st = $(if ($sr -ge 1500) { 'pass' } elseif ($sr -ge 450) { 'warn' } else { 'fail' })
            $note = @{ pass = 'Normal for an NVMe SSD.'; warn = 'Slow for an NVMe SSD (SATA-class speed). Fine for games but loads slower.'; fail = 'Very slow: a hard drive, a failing SSD, or a very cheap one.' }[$st]
            $wf = [double]$r.writeFirstMBs; $wl = [double]$r.writeLastMBs
            $val = Fmt 'read {0} MB/s, write {1} MB/s' (Round0 $sr) (Round0 $sw)
            if ($wf -gt 0 -and $wl -gt 0 -and $wl -lt 0.5 * $wf) {
                $val = Fmt 'read {0} MB/s, write {1} MB/s, then {2} MB/s once its cache filled' (Round0 $sr) (Round0 $wf) (Round0 $wl)
                $note += (Fmt ' Writing slowed from {0} MB/s to {1} MB/s during the test. Most cheaper SSDs write fast only into a small cache and slow down after it fills, and smaller drives have smaller caches. This matters for copying large files and installing big games, not for daily use.' (Round0 $wf) (Round0 $wl))
                if ($wl -lt 150 -and $st -eq 'pass') { $st = 'warn' }
            }
            Add-Check 'Storage' 'disk-speed' 'System drive speed' $st $val ("$note Random 4K reads: $([int]$r.rand4kQ1T1Iops) IOPS (1 thread), $([int]$r.rand4kQ1T8Iops) IOPS (8 threads). Typical NVMe: 2000-7000 MB/s read.") 'measured' $r
        } else {
            Add-Check 'Storage' 'disk-speed' 'System drive speed' 'skip' 'Not run' ("$($r.error)") 'measured'
        }
    }
}

# ============================================================================= battery
Write-Title 'Battery'
Invoke-Safe 'Battery' 'battery' {
    $xmlPath = Join-Path $script:Tmp 'battery.xml'
    $bats = @()
    # 1) Straight from the battery driver (works even when the Diagnostic Policy Service is off)
    try {
        $hb = (Invoke-Helper @('battery') 20).Last
        $script:Raw.batteryDriver = $hb
        foreach ($d in @($hb.batteries)) {
            if ($d -and [double]$d.designMWh -gt 0 -and [double]$d.fullMWh -gt 0 -and -not $d.relative) {
                $bats += [pscustomobject]@{ DesignCapacity = [double]$d.designMWh; FullChargeCapacity = [double]$d.fullMWh; CycleCount = $d.cycles; Manufacturer = "$($d.maker)".Trim(); Chemistry = "$($d.chem)".Trim(); Name = "$($d.name)".Trim(); Via = 'battery driver' }
            }
        }
    } catch { $script:Raw.batteryDriverError = "$_" }
    # 2) powercfg battery report
    if (-not $bats.Count) {
        $pcOut = (& powercfg.exe /batteryreport /xml /output "$xmlPath" 2>&1 | Out-String).Trim()
        $script:Raw.powercfgBattery = $pcOut
        if (Test-Path $xmlPath) {
            try { [xml]$x = Get-Content $xmlPath -Raw; $bats = @($x.BatteryReport.Batteries.Battery | Where-Object { $_ }) } catch {}
        }
    }
    if (-not $bats.Count) {
        # Fallback: the battery driver's WMI classes
        try {
            $sd = @(Get-CimInstance -Namespace root\wmi -ClassName BatteryStaticData -ErrorAction Stop)
            $fc = @(Get-CimInstance -Namespace root\wmi -ClassName BatteryFullChargedCapacity -ErrorAction Stop)
            $cc = @(); try { $cc = @(Get-CimInstance -Namespace root\wmi -ClassName BatteryCycleCount -ErrorAction Stop) } catch {}
            for ($i = 0; $i -lt $sd.Count; $i++) {
                $bats += [pscustomobject]@{ DesignCapacity = $sd[$i].DesignedCapacity; FullChargeCapacity = $(if ($i -lt $fc.Count) { $fc[$i].FullChargedCapacity }); CycleCount = $(if ($i -lt $cc.Count) { $cc[$i].CycleCount }); Manufacturer = "$($sd[$i].ManufactureName)".Trim(); Chemistry = "$($sd[$i].Chemistry)" }
            }
        } catch {}
    }
    if (-not $bats.Count) {
        $w32 = @(Get-CimInstance Win32_Battery -ErrorAction SilentlyContinue)
        if ($w32.Count) {
            Add-Check 'Battery' 'battery' 'Battery health' 'warn' 'Battery found, health not readable' "Windows sees the battery ($($w32[0].Name), $($w32[0].EstimatedChargeRemaining)% charged) but did not report its capacity. The battery driver, the battery report and WMI all returned no capacity. Check the battery in the maker's app (Lenovo Vantage, HP Support Assistant, MyASUS) instead." 'reported'
            return
        }
    }
    if (-not $bats.Count -or -not $bats[0]) {
        Add-Check 'Battery' 'battery' 'Battery health' 'fail' 'No battery detected' 'Windows sees no battery. It may be disconnected, dead or removed.' 'reported'
        return
    }
    foreach ($b in $bats) {
        $design = [double]$b.DesignCapacity; $full = [double]$b.FullChargeCapacity; $cycles = $b.CycleCount
        $pct = $(if ($design -gt 0) { [math]::Round(100 * $full / $design, 0) } else { $null })
        $st = $(if ($null -eq $pct) { 'info' } elseif ($pct -ge 80) { 'pass' } elseif ($pct -ge 60) { 'warn' } else { 'fail' })
        $det = "Design capacity $([math]::Round($design/1000,1)) Wh, now holds $([math]::Round($full/1000,1)) Wh."
        if ($cycles -and [int]$cycles -gt 0) { $det += " Charge cycles: $cycles" + $(if ([int]$cycles -gt 500) { ' (high: most laptop batteries are rated for 500-1000 cycles).' } else { '.' }) }
        else { $det += ' Cycle count not reported by this battery.' }
        $det += " Manufacturer: $($b.Manufacturer), chemistry $($b.Chemistry). Below 80% you get noticeably shorter battery life; below 60% plan to replace it. Also look for a swollen battery: a lifted touchpad or a bulging bottom cover."
        Add-Check 'Battery' 'battery' 'Battery health' $st $(if ($null -ne $pct) { "$pct% of original capacity" } else { 'unknown' }) $det 'reported' @{ design = $design; full = $full; cycles = $cycles; pct = $pct }
        $script:Facts.batteryPct = $pct; $script:Facts.batteryWh = [math]::Round($design / 1000, 0)
    }
}

# ============================================================================= display
Write-Title 'Display'
Invoke-Safe 'Display' 'display' {
    $ids = @(); try { $ids = @(Get-CimInstance -Namespace root\wmi -ClassName WmiMonitorID -ErrorAction Stop) } catch {}
    $conn = @(); try { $conn = @(Get-CimInstance -Namespace root\wmi -ClassName WmiMonitorConnectionParams -ErrorAction Stop) } catch {}
    $basic = @(); try { $basic = @(Get-CimInstance -Namespace root\wmi -ClassName WmiMonitorBasicDisplayParams -ErrorAction Stop) } catch {}
    $disp = (Invoke-Helper @('displays') 30).Last
    $script:Raw.displays = $disp
    function Dec($arr) { if (-not $arr) { return '' }; return (-join ($arr | Where-Object { $_ -gt 0 } | ForEach-Object { [char]$_ })).Trim() }
    $panels = @()
    foreach ($m in $ids) {
        $inst = $m.InstanceName -replace '_\d+$', ''
        $c = $conn | Where-Object { $_.InstanceName -eq $m.InstanceName } | Select-Object -First 1
        $tech = $(if ($c) { [int64]$c.VideoOutputTechnology } else { -1 })
        $internal = ($tech -eq 2147483648 -or $tech -eq -2147483648 -or $tech -eq 11 -or $tech -eq 6 -or $tech -eq 13)
        $bp = $basic | Where-Object { $_.InstanceName -eq $m.InstanceName } | Select-Object -First 1
        $diag = $null
        if ($bp -and $bp.MaxHorizontalImageSize -gt 0) { $diag = [math]::Round([math]::Sqrt([math]::Pow($bp.MaxHorizontalImageSize, 2) + [math]::Pow($bp.MaxVerticalImageSize, 2)) / 2.54, 1) }
        # EDID
        $edidInfo = [ordered]@{}
        try {
            $edid = (Get-ItemProperty -Path ("HKLM:\SYSTEM\CurrentControlSet\Enum\" + $inst + "\Device Parameters") -Name EDID -ErrorAction Stop).EDID
            if ($edid -and $edid.Length -ge 128) {
                $e = [int[]]$edid
                $texts = @()
                $maxHz = 0; $nativeW = 0; $nativeH = 0
                foreach ($o in 54, 72, 90, 108) {
                    if ($e[$o] -eq 0 -and $e[$o + 1] -eq 0) {
                        $tag = $e[$o + 3]
                        if ($tag -eq 0xFE -or $tag -eq 0xFC -or $tag -eq 0xFF) {
                            $s = (-join ($e[($o + 5)..($o + 17)] | ForEach-Object { if ($_ -ge 32 -and $_ -lt 127) { [char]$_ } })).Trim()
                            if ($s) { $texts += $s }
                        }
                    } else {
                        $pclk = ($e[$o] + 256 * $e[$o + 1]) * 10000.0
                        $ha = $e[$o + 2] + (($e[$o + 4] -shr 4) -shl 8); $hb = $e[$o + 3] + (($e[$o + 4] -band 0xF) -shl 8)
                        $va = $e[$o + 5] + (($e[$o + 7] -shr 4) -shl 8); $vb = $e[$o + 6] + (($e[$o + 7] -band 0xF) -shl 8)
                        if (($ha + $hb) -gt 0 -and ($va + $vb) -gt 0) {
                            $hz = $pclk / (($ha + $hb) * ($va + $vb))
                            if ($hz -gt $maxHz) { $maxHz = $hz }
                            if ($ha * $va -gt $nativeW * $nativeH) { $nativeW = $ha; $nativeH = $va }
                        }
                    }
                }
                $c10 = { param($hi, $lo) (($hi -shl 2) -bor $lo) / 1024.0 }
                $edidInfo.chroma = [ordered]@{
                    rx = & $c10 $e[27] (($e[25] -shr 6) -band 3); ry = & $c10 $e[28] (($e[25] -shr 4) -band 3)
                    gx = & $c10 $e[29] (($e[25] -shr 2) -band 3); gy = & $c10 $e[30] ($e[25] -band 3)
                    bx = & $c10 $e[31] (($e[26] -shr 6) -band 3); by = & $c10 $e[32] (($e[26] -shr 4) -band 3)
                    wx = & $c10 $e[33] (($e[26] -shr 2) -band 3); wy = & $c10 $e[34] ($e[26] -band 3)
                }
                $edidInfo.texts = @($texts | Select-Object -Unique)
                $edidInfo.edidMaxHz = $(if ($maxHz -ge 24 -and $maxHz -le 600) { [math]::Round($maxHz, 0) } else { $null })
                $edidInfo.native = "$nativeW x $nativeH"
                $edidInfo.year = 1990 + $e[17]
                $edidInfo.bitDepth = $(if ($e[20] -band 0x80) { @{ 1 = 6; 2 = 8; 3 = 10; 4 = 12 }[(($e[20] -shr 4) -band 7)] } else { $null })
            }
        } catch {}
        $mfr = Dec $m.ManufacturerName; $code = Dec $m.ProductCodeID; $fname = Dec $m.UserFriendlyName
        # match to helper output (adapter + modes)
        $match = $null; $adapter = $null; $target = $null
        $toInst = { param($x) ("$x" -replace '^\\\\\?\\', '' -replace '#\{.*$', '' -replace '#', '\').ToUpper() }
        if ($disp -and $disp.displays) {
            foreach ($dd in $disp.displays) {
                foreach ($mon in $dd.monitors) {
                    $iface = & $toInst $mon.interface
                    if ($iface -and $inst -and $iface -eq $inst.ToUpper()) { $match = $dd; $adapter = $dd.adapter }
                }
            }
        }
        if ($disp -and $disp.targets) {
            $target = @($disp.targets) | Where-Object { $inst -and (& $toInst $_.monitorPath) -eq $inst.ToUpper() } | Select-Object -First 1
            if ($target -and $null -ne $target.tech) { $t2 = [int64]$target.tech; if ($t2 -eq 2147483648 -or $t2 -eq -2147483648 -or $t2 -eq 11 -or $t2 -eq 6 -or $t2 -eq 13) { $internal = $true } }
        }
        $panels += [ordered]@{ internal = $internal; maker = $mfr; code = $code; name = $fname; diag = $diag; edid = $edidInfo; modes = $match; adapter = $adapter; instance = $inst; target = $target }
    }
    $script:Raw.panels = $panels
    $int = $panels | Where-Object { $_.internal } | Select-Object -First 1
    if (-not $int -and $panels.Count) { $int = $panels[0] }
    if (-not $int -and $disp -and $disp.displays) {
        # Windows gave no monitor IDs (basic display driver, some panels): use the screen modes the helper read
        $dd = @($disp.displays | Where-Object { $_.primary }) + @($disp.displays) | Select-Object -First 1
        $int = [ordered]@{ internal = $true; maker = ''; code = ''; name = ''; diag = $null; edid = [ordered]@{}; modes = $dd; adapter = $dd.adapter; instance = '' }
    }
    if (-not $int) {
        Add-Check 'Display' 'display' 'Built-in screen' 'warn' 'Could not identify the panel' '' 'reported'
        return
    }
    $panelModel = ((@($int.edid.texts) | Where-Object { $_ -ne $int.maker }) -join ' ').Trim()
    $label = "$($int.maker) $($int.code)".Trim()
    if (-not $label) { $label = 'Panel model not reported by Windows' }
    if ($panelModel) { $label += " - $panelModel" }
    $res = $null; $rates = @(); $curHz = $null; $dsrNote = ''
    # The panel's own resolution: Windows' preferred mode for it, else the EDID. NVIDIA DSR / AMD VSR add
    # larger "virtual" resolutions, so the largest mode in the list is not always the panel's.
    $nw = 0; $nh = 0
    if ($int.target -and $int.target.preferred -and $int.target.preferred.w) { $nw = [int]$int.target.preferred.w; $nh = [int]$int.target.preferred.h }
    elseif ($int.edid.native -match '^(\d+) x (\d+)$' -and [int]$Matches[1] -gt 0) { $nw = [int]$Matches[1]; $nh = [int]$Matches[2] }
    if ($int.modes) {
        $curHz = $int.modes.current.hz
        if ($nw -and $int.modes.modes) {
            $rates = @(@($int.modes.modes) | Where-Object { [int]$_[0] -eq $nw -and [int]$_[1] -eq $nh } | ForEach-Object { [int]$_[2] } | Where-Object { $_ -gt 1 } | Sort-Object -Unique)
            if ([int]$int.modes.native.w * [int]$int.modes.native.h -gt $nw * $nh) { $dsrNote = " Windows also offers $($int.modes.native.w) x $($int.modes.native.h), a virtual resolution (NVIDIA DSR or AMD VSR); the panel itself is $nw x $nh." }
        }
        if (-not $rates.Count) { $rates = @($int.modes.rates | Sort-Object -Unique) }
        $res = $(if ($nw) { "$nw x $nh" } else { "$($int.modes.native.w) x $($int.modes.native.h)" })
    }
    if (-not $res -and $int.edid.native) { $res = $int.edid.native }
    $maxHz = Max @($rates)
    if (-not $maxHz) { $maxHz = $int.edid.edidMaxHz }
    $script:Facts.screenRes = $res; $script:Facts.screenHz = $maxHz; $script:Facts.screenInch = $int.diag; $script:Facts.panel = $label
    Add-Check 'Display' 'panel' 'Screen panel' 'info' $label ($(if ($int.diag) { "Size about $($int.diag) inch. " } else { '' }) + $(if ($int.maker) { "Panel maker code '$($int.maker)' (BOE, AUO, CSO/CSOT, LGD, SHP, SDC, CMN/Innolux, NE (BOE)...). " } else { 'Windows did not report the panel ID; the maker''s spec sheet or a sticker behind the screen bezel names it. ' }) + "Search the panel model online to see its real brightness, colour gamut and response time." + $(if ($int.edid.year) { " Manufactured $($int.edid.year)." } else { '' })) 'reported' @{ chroma = $int.edid.chroma; bitDepth = $int.edid.bitDepth }
    # The rate itself is compared with the user's target in the app; here only "is Windows using it"
    $hst = $(if ($curHz -and $maxHz -and $curHz -lt $maxHz) { 'warn' } else { 'pass' })
    $rtxt = "Supported at native resolution: $((@($rates) | ForEach-Object { "$_ Hz" }) -join ', '). Currently set to $curHz Hz.$dsrNote"
    if ($curHz -and $maxHz -and $curHz -lt $maxHz) { $rtxt += " Windows is not using the panel's highest refresh rate; set it in Settings > Display > Advanced display." }
    $rval = $(if ($hst -eq 'warn') { "$maxHz Hz panel, but Windows is set to $curHz Hz" } elseif ($maxHz) { "$maxHz Hz max" + $(if ($res) { ", $res" } else { '' }) } else { 'Not reported' })
    if (-not $maxHz) { $hst = 'info'; $rtxt = 'Windows did not report the refresh rates. See Settings > Display > Advanced display.' }
    Add-Check 'Display' 'refresh' 'Refresh rate' $hst $rval $rtxt 'reported' @{ rates = $rates; current = $curHz; max = $maxHz }
    if ($int.adapter -or ($int.target -and $script:gpuLuid)) {
        # Which GPU drives the built-in screen: compare the adapter of the screen with the dedicated GPU
        $dgpuDrives = $null
        if ($int.target -and $int.target.adapterLuid -and $script:gpuLuid) { $dgpuDrives = ($int.target.adapterLuid -eq $script:gpuLuid) }
        elseif ($int.modes -and $int.modes.adapterId -and $script:gpuDevId) { $dgpuDrives = ("$($int.modes.adapterId)" -match "DEV_$($script:gpuDevId)") }
        else { $dgpuDrives = ("$($int.adapter)" -match 'NVIDIA|Radeon\(TM\) RX|Radeon RX|Arc\(TM\) A\d{3}M|Arc A\d{3}M') }
        $script:Facts.screenOnDgpu = $dgpuDrives
        $gname = $(if ($script:gpuKey) { $script:gpuKey } else { 'dedicated' })
        $noIgpu = (-not $script:Facts.igpu -and $script:gpuName)
        $txt = $(if (-not $script:gpuName) { 'This laptop has only integrated graphics.' }
            elseif ($dgpuDrives) { "The $gname GPU drives the built-in screen directly (MUX switch in dGPU / Ultimate mode, or Advanced Optimus switched over). Best for games: lower latency and a few % more FPS." + $(if ($noIgpu) { ' The integrated GPU is hidden from Windows, which is what a MUX set to dGPU-only does.' } else { '' }) }
            else { 'The integrated GPU drives the built-in screen (Optimus / hybrid mode). Normal and saves battery; games still run on the dedicated GPU. If the laptop has a MUX switch you can set "dGPU only" / "Ultimate" in its control app for a few % more FPS.' })
        Add-Check 'Display' 'mux' 'Screen connected to' 'info' $(if ($int.adapter) { $int.adapter } else { 'unknown adapter' }) $txt 'reported'
    }
    try {
        $br = Get-CimInstance -Namespace root\wmi -ClassName WmiMonitorBrightness -ErrorAction Stop | Select-Object -First 1
        if ($br) { $script:Facts.brightnessNow = $br.CurrentBrightness }
    } catch {}
}

# ============================================================================= BIOS & ownership
Write-Title 'BIOS, security and ownership'
Invoke-Safe 'BIOS' 'bios' {
    $bdate = $bios.ReleaseDate
    $bage = $(if ($bdate) { [int]((Get-Date) - $bdate).TotalDays } else { $null })
    Add-Check 'BIOS' 'bios-version' 'BIOS version' 'info' ("$($bios.SMBIOSBIOSVersion)" + $(if ($bdate) { " ($(DT $bdate 'yyyy-MM-dd'))" } else { '' })) ("Maker: $($bios.Manufacturer). " + $(if ($bage -gt 730) { 'More than two years old: check the maker''s support page for BIOS updates (they often fix fan, power and stability issues).' } else { 'Check the maker''s support page for newer versions.' })) 'reported'
    $script:Facts.bios = $bios.SMBIOSBIOSVersion
}
Invoke-Safe 'BIOS' 'secureboot' {
    $sb = $null
    $sbErr = $null
    try { $sb = Confirm-SecureBootUEFI -ErrorAction Stop } catch { $sb = $null; $sbErr = $_.Exception }
    if ($null -eq $sb) {
        # Readable without administrator rights; missing on legacy-BIOS installs
        try { $v = (Get-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Control\SecureBoot\State' -ErrorAction Stop).UEFISecureBootEnabled; if ($null -ne $v) { $sb = ([int]$v -eq 1) } } catch {}
    }
    if ($null -eq $sb -and ($sbErr -is [UnauthorizedAccessException] -or -not $isAdmin)) { Add-Check 'BIOS' 'secureboot' 'Secure Boot' 'info' 'Not readable without administrator rights' 'Start Investigator with administrator rights to check it, or look in System Information (msinfo32): "Secure Boot State".' 'reported' }
    elseif ($sb -eq $true) { Add-Check 'BIOS' 'secureboot' 'Secure Boot' 'pass' 'On' 'Normal for Windows 11.' 'reported' }
    elseif ($sb -eq $false) { Add-Check 'BIOS' 'secureboot' 'Secure Boot' 'warn' 'Off' 'Some games with anti-cheat (Valorant, Battlefield 6, Call of Duty) require Secure Boot. It can be turned on in the BIOS if the BIOS is not locked.' 'reported' }
    else { Add-Check 'BIOS' 'secureboot' 'Secure Boot' 'warn' 'Not supported or legacy BIOS mode' 'Windows 11 normally runs in UEFI mode with Secure Boot.' 'reported' }
    try {
        $tpm = Get-Tpm -ErrorAction Stop
        Add-Check 'BIOS' 'tpm' 'TPM security chip' $(if ($tpm.TpmPresent -and $tpm.TpmReady) { 'pass' } else { 'warn' }) $(if ($tpm.TpmPresent) { 'Present' + $(if ($tpm.TpmReady) { ', ready' } else { ', not ready' }) } else { 'Not found' }) 'Needed by Windows 11.' 'reported'
    } catch {
        Add-Check 'BIOS' 'tpm' 'TPM security chip' 'info' $(if ($isAdmin) { 'Not readable' } else { 'Not readable without administrator rights' }) 'Check it with tpm.msc (press Win+R, type tpm.msc). Windows 11 needs TPM 2.0.' 'reported'
    }
}
Invoke-Safe 'BIOS' 'biospw' {
    $found = @(); $known = $false
    $map = @{ 0 = 'disabled'; 1 = 'enabled'; 2 = 'not implemented'; 3 = 'unknown' }
    $aps = $cs.AdminPasswordStatus; $pps = $cs.PowerOnPasswordStatus
    $detail = "Firmware hardware-security flags: admin password $($map[[int]$aps]), power-on password $($map[[int]$pps])."
    if ([int]$aps -eq 1) { $found += 'admin/supervisor password' }
    if ([int]$pps -eq 1) { $found += 'power-on password' }
    if ($null -ne $aps -and [int]$aps -in 0, 1) { $known = $true }
    # Lenovo
    try {
        $l = Get-CimInstance -Namespace root\wmi -ClassName Lenovo_BiosPasswordSettings -ErrorAction Stop | Select-Object -First 1
        if ($l) {
            $known = $true
            $ps = [int]$l.PasswordState
            $detail += " Lenovo BIOS password state: $ps."
            if ($ps -band 2) { $found += 'supervisor password (Lenovo)' }
            if ($ps -band 1) { $found += 'power-on password (Lenovo)' }
            if ($ps -band 4) { $found += 'hard-disk password (Lenovo)' }
            if ($ps -band 64) { $found += 'system-management password (Lenovo)' }
        }
    } catch {}
    # Dell
    try {
        $dl = @(Get-CimInstance -Namespace root\dcim\sysman\wmisecurity -ClassName PasswordObject -ErrorAction Stop)
        if ($dl.Count) {
            $known = $true
            foreach ($o in $dl) { if ($o.IsPasswordSet -eq 1) { $found += "$($o.NameId) password (Dell)" } }
        }
    } catch {}
    # HP
    try {
        $hp = @(Get-CimInstance -Namespace root\HP\InstrumentedBIOS -ClassName HP_BIOSPassword -ErrorAction Stop)
        if ($hp.Count) {
            $known = $true
            foreach ($o in $hp) { if ($o.IsSet -eq 1) { $found += "$($o.Name) (HP)" } }
        }
    } catch {}
    if ($found.Count) {
        Add-Check 'BIOS' 'bios-password' 'BIOS password' 'fail' ('Set: ' + ($found -join ', ')) ($detail + ' Ask the seller to remove it in front of you. A supervisor password you cannot remove blocks BIOS changes (MUX, Secure Boot, boot order) and is expensive to clear on many laptops.') 'reported'
    } elseif ($known) {
        Add-Check 'BIOS' 'bios-password' 'BIOS password' 'pass' 'None detected' ($detail + ' Still confirm: restart, press the BIOS key (F2, Del or F1) and check that setup opens without a password prompt.') 'reported'
    } else {
        Add-Check 'BIOS' 'bios-password' 'BIOS password' 'warn' 'Cannot be read on this model' ($detail + ' Restart, press the BIOS key (F2, Del or F1) and check that setup opens without a password prompt.') 'reported'
    }
}
Invoke-Safe 'BIOS' 'ownership' {
    $issues = @(); $warns = @(); $notes = @()
    if ($cs.PartOfDomain) { $issues += "Joined to the company domain '$($cs.Domain)'." }
    $ds = & dsregcmd.exe /status 2>$null
    $script:Raw.dsreg = ($ds -join "`n")
    $kv = @{}
    foreach ($l in $ds) { if ($l -match '^\s*([A-Za-z]+)\s*:\s*(.+?)\s*$') { $kv[$Matches[1]] = $Matches[2] } }
    if ($kv['AzureAdJoined'] -eq 'YES') { $issues += "Joined to a work/school Microsoft Entra (Azure AD) organisation" + $(if ($kv['TenantName']) { " '$($kv['TenantName'])'" }) + '.' }
    if ($kv['EnterpriseJoined'] -eq 'YES') { $issues += 'Enterprise-joined.' }
    if ($kv['WorkplaceJoined'] -eq 'YES') { $warns += 'A work or school account is added to Windows (Access work or school).' }
    # MDM enrollments
    $mdm = @()
    try {
        foreach ($k in (Get-ChildItem 'HKLM:\SOFTWARE\Microsoft\Enrollments' -ErrorAction Stop)) {
            $p = Get-ItemProperty $k.PSPath -ErrorAction SilentlyContinue
            if ($p.ProviderID -and $p.ProviderID -ne 'WMI_Bridge_SCCM_Server' -and ($p.UPN -or $p.ProviderID -match 'MS DM Server|Intune|AirWatch|Workspace|MobileIron|Jamf|Kaseya')) {
                $mdm += "$($p.ProviderID)" + $(if ($p.UPN) { " ($($p.UPN))" })
            }
        }
    } catch {}
    if ($mdm.Count) { $issues += ('Enrolled in device management (MDM): ' + (($mdm | Select-Object -Unique) -join ', ') + '.') }
    # Autopilot
    try {
        $ap = Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Provisioning\Diagnostics\Autopilot' -ErrorAction Stop
        if ($ap.CloudAssignedTenantDomain -or $ap.CloudAssignedTenantId) {
            $issues += "Registered in Windows Autopilot to '$($ap.CloudAssignedTenantDomain)'. After a reset it will ask for that company's login."
        }
    } catch {}
    # Anti-theft agents
    $svc = @(Get-Service -ErrorAction SilentlyContinue | Where-Object { $_.Name -match '^(rpcnet|CTESPII|AbsoluteAgent|Absolute)' -or $_.DisplayName -match 'Absolute|Computrace|LoJack' })
    if ($svc.Count) { $warns += ('Anti-theft agent found: ' + (($svc | ForEach-Object { $_.DisplayName }) -join ', ') + '. Ask the seller to have it released by the owner.') }
    # Windows license
    try {
        $lic = Get-CimInstance SoftwareLicensingProduct -Filter "PartialProductKey IS NOT NULL AND ApplicationID='55c92734-d682-4d71-983e-d6ec3f16059f'" -ErrorAction Stop | Where-Object { $_.Name -like 'Windows*' } | Select-Object -First 1
        if ($lic) {
            $ch = "$($lic.Description)"
            $chText = $(if ($ch -match 'OEM_DM') { 'OEM licence stored in the BIOS (stays with the laptop)' } elseif ($ch -match 'VOLUME_KMSCLIENT') { 'company volume licence (KMS) - will stop activating outside the company' } elseif ($ch -match 'VOLUME_MAK') { 'company volume licence (MAK)' } elseif ($ch -match 'RETAIL') { 'retail licence' } else { $ch })
            $licensed = ($lic.LicenseStatus -eq 1)
            if (-not $licensed) { $warns += 'Windows is not activated.' }
            if ($ch -match 'VOLUME_KMSCLIENT') { $warns += 'Windows uses a company KMS licence.' }
            $notes += "Windows licence: $chText" + $(if ($licensed) { ', activated.' } else { ', NOT activated.' })
        }
    } catch {}
    # BitLocker
    try {
        $bl = Get-BitLockerVolume -MountPoint $env:SystemDrive -ErrorAction Stop
        if ("$($bl.ProtectionStatus)" -eq 'On') { $notes += "Drive $env:SystemDrive is BitLocker-encrypted. If you keep this Windows install, make sure the recovery key is saved to YOUR Microsoft account, or reset Windows after buying." }
    } catch {}
    $st = $(if ($issues.Count) { 'fail' } elseif ($warns.Count) { 'warn' } else { 'pass' })
    $val = $(if ($issues.Count) { 'Linked to an organisation' } elseif ($warns.Count) { 'Check the notes' } else { 'No company or MDM links found' })
    Add-Check 'BIOS' 'ownership' 'Ownership and management locks' $st $val ((@($issues) + @($warns) + @($notes)) -join ' ') 'reported'
}

# ============================================================================= stability history
Invoke-Safe 'Stability' 'history' {
    $ev = Get-SystemEvents ((Get-Date).AddDays(-60)) (Get-Date)
    $script:Raw.eventHistory = $ev
    $parts = @()
    if ($ev.bugcheck) { $parts += "$($ev.bugcheck) blue-screen crash(es)" }
    if ($ev.tdr) { $parts += "$($ev.tdr) GPU driver reset(s)" }
    if ($ev.nvlddmkm) { $parts += "$($ev.nvlddmkm) NVIDIA driver error(s)" }
    if ($ev.amdkmdag) { $parts += "$($ev.amdkmdag) AMD graphics driver error(s)" }
    if ($ev.whea) { $parts += "$($ev.whea) hardware error report(s) (WHEA)" }
    if ($ev.kernelPower41) { $parts += "$($ev.kernelPower41) unexpected shutdown(s)" }
    $st = $(if ($ev.bugcheck -ge 3 -or $ev.whea -ge 5 -or $ev.tdr -ge 3) { 'warn' } else { 'pass' })
    $val = $(if ($parts.Count) { $parts -join ', ' } else { 'No crashes logged' })
    $det = 'From the Windows System event log, last 60 days.'
    if ($null -ne $script:Facts.osInstallDays -and $script:Facts.osInstallDays -lt 14) { $det += ' Windows was installed recently, so there is little history to look at.' }
    $det += ' Unexpected shutdowns also happen when someone holds the power button, so a few are normal.'
    Add-Check 'Stability' 'history' 'Crash history (last 60 days)' $st $val $det 'reported' $ev
}

# ============================================================================= power adapter (static)
Invoke-Safe 'Power' 'adapter' {
    $s = Get-Sample
    $script:Facts.acOnline = $s.ac
    if ($s.ac -eq $false) {
        Add-Check 'Power' 'ac' 'Charger connected' 'warn' 'Running on battery' 'Plug in the charger. Stress test results on battery are not meaningful, and the charger test needs it.' 'measured'
    } elseif ($s.ac) {
        Add-Check 'Power' 'ac' 'Charger connected' 'pass' 'Yes' 'Windows does not report the charger''s wattage on most laptops. Read it from the label on the brick and type it into the report; the stress test checks whether it can keep up.' 'measured'
    }
}

# ============================================================================= stress tests
if ($stress -and $script:HelperOk) {
    Write-Title 'Performance and stress tests'
    Write-Info 'The fans will get loud. That is expected. Do not use the laptop until this finishes.'
    $script:GpuMon = $null; $script:GpuMonOut = $null
    if ($script:gpuName -and ($script:gpuVendor -ne 'NVIDIA' -or -not $script:Smi) -and (Test-Path $script:Helper)) {
        try {
            $script:GpuMon = Start-Helper @('gpumon', '7200', $(if ($script:gpuLuid) { $script:gpuLuid } else { 'auto' }), '1000')
            $script:GpuMonOut = $script:GpuMon.Out
        } catch {}
    }

    # ---- wait for background activity (antivirus scans, updates) to calm down
    $busy = $null
    for ($i = 0; $i -lt 12; $i++) {
        $u = @(); for ($k = 0; $k -lt 3; $k++) { try { $u += [double](Get-CimInstance Win32_PerfFormattedData_Counters_ProcessorInformation -Filter "Name='_Total'" -ErrorAction Stop).PercentProcessorUtility } catch {}; Start-Sleep -Milliseconds 700 }
        $busy = Avg $u
        if ($null -eq $busy -or $busy -lt 15) { break }
        if ($i -eq 0) { Write-Info "Windows is busy in the background ($([math]::Round($busy))% CPU). Waiting up to 1 minute for it to settle..." }
        Start-Sleep -Seconds 3
    }
    if ($null -ne $busy -and $busy -ge 15) {
        Add-Check 'CPU' 'background' 'Background activity before tests' 'warn' "$([math]::Round($busy))% CPU in use while idle" 'Something was using the CPU before the benchmarks started (Windows Update, antivirus scan, an app). Benchmark and speed-test results may be lower than normal. Close apps, wait a few minutes and run again if results look low; check Task Manager for what is busy.' 'measured'
    }

    # ---- CPU benchmark
    Invoke-Safe 'CPU' 'cpu-bench' {
        Write-Info "CPU single-thread benchmark ($($Dur.st) s)..."
        $st1 = (Invoke-Helper @('cpu', '1', "$($Dur.st)", '1000') ($Dur.st + 60)).Last
        Start-Sleep -Seconds 3
        Write-Info "CPU multi-thread benchmark ($($Dur.mt) s)..."
        $mt = (Invoke-Helper @('cpu', '0', "$($Dur.mt)", '1000') ($Dur.mt + 60)).Last
        $script:Raw.cpuBench = [ordered]@{ single = $st1; multi = $mt }
        if (-not $st1 -or -not $mt -or -not $st1.avg) { throw 'benchmark did not return results' }
        $scaling = $mt.max / $st1.max
        $topo = $script:cpuTopo
        $pC = $(if ($topo) { $topo.pCores } else { $script:Facts.cpuCores }); $eC = $(if ($topo) { $topo.eCores } else { 0 })
        # Throughput of each core relative to one P-core: SMT adds about 25%. Intel E-cores are about 55% of
        # a P-core; AMD's compact cores (Zen 4c / Zen 5c, e.g. Ryzen AI 300) are the same design at lower
        # clocks, about 80%. Laptops cannot hold full clocks on all cores, hence the 0.85.
        $amdCpu = ("$($script:Facts.cpu)" -match 'AMD|Ryzen')
        $pSmt = $(if ($topo -and $null -ne $topo.pSmt) { [int]$topo.pSmt } elseif ($topo -and $topo.smtCores -gt 0) { $pC } else { 0 })
        $eSmt = $(if ($topo -and $null -ne $topo.eSmt) { [int]$topo.eSmt } elseif ($amdCpu -and $topo -and $topo.smtCores -gt 0) { $eC } else { 0 })
        $eW = $(if ($amdCpu) { 0.8 } else { 0.55 })
        $expected = (($pC + 0.25 * $pSmt) + ($eC + 0.25 * $eSmt) * $eW) * 0.85
        $smt = $(if ($pC -gt 0) { 1 + 0.25 * $pSmt / $pC } else { 1 })
        $ratio = $scaling / $expected
        $st = $(if ($ratio -ge 0.8) { 'pass' } elseif ($ratio -ge 0.6) { 'warn' } else { 'fail' })
        $script:Facts.cpuScaling = [math]::Round($scaling, 1)
        Add-Check 'CPU' 'cpu-scaling' 'CPU all-core performance' $st (Fmt '{0}x single-core speed (expected about {1}x)' ([math]::Round($scaling, 1)) ([math]::Round($expected, 1))) ("A healthy CPU with $pC performance and $eC efficient cores should run about $([math]::Round($expected,1)) times faster on all cores than on one. A much lower number means the CPU is held back by power limits, heat or a background process. Single-core score $([int]$st1.max), multi-core $([int]$mt.max) (this app's own units, not comparable with Cinebench; you can type a Cinebench score into the report to compare with typical values).") 'estimated' @{ single = $st1.max; multi = $mt.max; scaling = $scaling; expected = $expected }
    }

    # ---- CPU sustained
    $script:cpuSolo = $null
    Invoke-Safe 'Cooling' 'cpu-sustain' {
        Start-Sleep -Seconds 5
        $ph = Invoke-LoadPhase 'CPU sustained load' @(@{ Name = 'cpu'; Args = @('cpu', '0', "$($Dur.sustain)", '2000') }) $Dur.sustain
        $script:cpuSolo = $ph
        $lines = @($ph.out['cpu'] | Where-Object { $null -ne $_.rate })
        $script:Series.cpu = [ordered]@{ samples = $ph.samples; rate = @($lines | ForEach-Object { [ordered]@{ t = $_.t; rate = [math]::Round($_.rate, 0) } }) }
        if ($lines.Count -lt 5) { throw 'not enough samples' }
        $tmax = ($lines | ForEach-Object { $_.t } | Measure-Object -Maximum).Maximum
        $early = @($lines | Where-Object { $_.t -le [math]::Max(20, $tmax * 0.3) } | ForEach-Object { $_.rate } | Sort-Object -Descending | Select-Object -First 3)
        $firstAvg = Avg $early
        $lastAvg = Avg (@($lines | Where-Object { $_.t -ge $tmax * 0.6 }) | ForEach-Object { $_.rate })
        $drop = [math]::Max(0, 1 - $lastAvg / $firstAvg)
        $late = Get-Window $ph.samples 0.6
        $clkFirst = Avg (@(Get-Window $ph.samples 0 0.1) | ForEach-Object { $_.cpuMHz })
        $clkLate = Avg ($late | ForEach-Object { $_.cpuMHz })
        $tz = Max ($ph.samples | ForEach-Object { $_.tzMaxC })
        $passive = Min ($ph.samples | ForEach-Object { $_.tzPassive })
        $st = $(if ($drop -le 0.25) { 'pass' } elseif ($drop -le 0.4) { 'warn' } else { 'fail' })
        $det = "Best early speed vs the average of the last 40% of the test: $([math]::Round($drop*100))% drop. Laptop CPUs normally drop 10-25% after the first burst (short boost power limit ends). A bigger drop points to heat: dust, dried thermal paste or a weak fan."
        if ($clkFirst -and $clkLate) { $det += " Average clock: $([int]$clkFirst) MHz at the start, $([int]$clkLate) MHz at the end." }
        if ($tz) { $det += " The firmware's ACPI thermal sensor peaked at $([math]::Round($tz)) C. Windows cannot read the CPU's own core sensor without installing a driver, and this firmware sensor can read several degrees higher or lower than Omen Gaming Hub, Lenovo Vantage or HWiNFO, so this app judges cooling by the speed drop, not by this number. You can type the CPU temperature from the maker's app into the report." }
        if ($null -ne $passive -and $passive -lt 100) { $det += " Windows reported passive thermal throttling (down to $passive% of max speed)." }
        Add-Check 'Cooling' 'cpu-sustain' 'CPU under sustained load' $st $(if ($drop -lt 0.02) { Fmt 'No speed drop over {0} min' ([math]::Round($Dur.sustain / 60, 1)) } else { Fmt '{0}% speed drop over {1} min' ([math]::Round($drop * 100)) ([math]::Round($Dur.sustain / 60, 1)) }) $det 'measured' @{ drop = $drop; clkStart = $clkFirst; clkEnd = $clkLate }
        $script:cpuSustainRate = $lastAvg
        $script:cpuSoloW = Avg ($late | ForEach-Object { $_.cpuW })
    }

    # ---- GPU stress
    $script:gpuSolo = $null
    if ($script:gpuName -or $script:gpuKey) {
        Invoke-Safe 'GPU' 'gpu-stress' {
            Write-Info 'Cooling down for 20 s...'
            Start-Sleep -Seconds 20
            # Which DXGI adapter is the NVIDIA/AMD card? (used if 'auto' fails or loads the wrong GPU)
            $altIdx = $null
            if ($script:Raw.dxgi -and $script:Raw.dxgi.adapters) {
                $cand = @($script:Raw.dxgi.adapters | Where-Object { ($script:gpuDevId -and $_.deviceId -eq $script:gpuDevId) -or $_.vendorId -eq '10DE' -or ($_.vendorId -in '1002', '8086' -and $_.dedicatedMB -gt 2048) } | Sort-Object @{ e = { $_.deviceId -eq $script:gpuDevId } }, dedicatedMB -Descending)
                if ($cand.Count) { $altIdx = "$($cand[0].index)" }
            }
            $sel = 'auto'
            for ($attempt = 1; $attempt -le 2; $attempt++) {
                $secs = $(if ($attempt -eq 1) { $Dur.gpu } else { [math]::Max(60, [int]($Dur.gpu / 2)) })
                $ph = Invoke-LoadPhase 'GPU stress test' @(@{ Name = 'gpu'; Args = @('gpu', "$secs", $sel) }) $secs
                $lines = @($ph.out['gpu'])
                $u = Avg ((Get-Window $ph.samples 0.3) | ForEach-Object { $_.gpuUtil })
                $started = @($lines | Where-Object { $null -ne $_.gflops }).Count -gt 0
                $ok = $started -and ($null -eq $u -or $u -ge 50)
                if ($ok -or $attempt -eq 2 -or -not $altIdx -or $sel -eq $altIdx) { break }
                Write-Info "The GPU was not loaded on the first try (GPU load $([math]::Round([double]$u))%). Retrying on adapter $altIdx..."
                $sel = $altIdx
                Start-Sleep -Seconds 5
            }
            $script:gpuSolo = $ph
            $script:Raw.gpuHelper = @($lines | Where-Object { $null -eq $_.gflops })
            $script:Raw.gpuHelperExit = $ph.exit['gpu']
            $done = $lines | Where-Object { $_.done } | Select-Object -First 1
            $adapter = $lines | Where-Object { $_.adapter } | Select-Object -First 1
            $errLine = $lines | Where-Object { $_.error } | Select-Object -First 1
            $script:Series.gpu = [ordered]@{ samples = $ph.samples; gflops = @($lines | Where-Object { $null -ne $_.gflops } | ForEach-Object { [ordered]@{ t = $_.t; g = $_.gflops } }) }
            $ev = Get-SystemEvents $ph.start ((Get-Date).AddSeconds(5))
            if ($errLine -and -not $done) { throw ("GPU test could not start: " + $errLine.error) }
            $late = Get-Window $ph.samples 0.4
            $avgW = Avg ($late | ForEach-Object { $_.gpuW }); $maxW = Max ($ph.samples | ForEach-Object { $_.gpuW })
            $maxT = Max ($ph.samples | ForEach-Object { $_.gpuT }); $avgClk = Avg ($late | ForEach-Object { $_.gpuClk })
            $avgPct = Avg ($late | ForEach-Object { $_.gpuPowerPct })
            $avgUtil = Avg ($late | ForEach-Object { $_.gpuUtil }); $limW = Max ($ph.samples | ForEach-Object { $_.gpuLimW })
            $thrAll = 0; foreach ($s in $late) { if ($s.gpuThr) { $thrAll = $thrAll -bor [int64]$s.gpuThr } }
            $thrCount = @{}
            foreach ($s in $late) { foreach ($b in 4, 8, 32, 64, 128) { if ($s.gpuThr -band $b) { $thrCount[$b] = 1 + [int]$thrCount[$b] } } }
            $n = [math]::Max(1, $late.Count)
            # Did the test really load the GPU? Without this, an idle GPU would look "cool and stable".
            if ($null -ne $avgUtil -and $avgUtil -lt 50) {
                $info = @($lines | Where-Object { $_.adapter -or $_.error -or $_.calibrated_iters } | ForEach-Object { ($_ | ConvertTo-Json -Compress) }) -join ' '
                Add-Check 'GPU' 'gpu-load' 'GPU stress test reached full load' 'fail' "Only $([math]::Round($avgUtil))% GPU load" ("The stress test could not keep the graphics card busy, so the power, temperature and stability results below are NOT valid. Possible causes: the GPU is disabled or running in a power-saving mode, the graphics driver is broken, or the test used the wrong adapter. Run 3DMark or FurMark to load it instead. Test output: $info") 'measured'
                $script:gpuNotLoaded = $true
                return
            }
            $script:Facts.gpuPowerW = Round0 $avgW; $script:Facts.gpuMaxTemp = $maxT; $script:Facts.gpuClock = Round0 $avgClk

            # Stability
            $lost = ($done -and $done.deviceLost) -or ($ph.exit['gpu'] -eq 3) -or ($lines | Where-Object { $_.event -eq 'device_error' })
            $mism = $(if ($done) { $done.mismatches } else { 0 })
            if ($lost -or $ev.tdr -gt 0) {
                Add-Check 'GPU' 'gpu-stability' 'GPU stability under load' 'fail' 'Driver crashed / reset during the test' ("The GPU stopped responding during the stress test (driver resets logged: $($ev.tdr)). This is a serious fault: bad VRAM, overheating, power delivery or a damaged GPU.") 'measured' $ev
            } elseif ($mism -gt 0) {
                Add-Check 'GPU' 'gpu-stability' 'GPU stability under load' 'fail' "$mism calculation errors" 'The GPU returned wrong results under load. This usually means unstable or damaged hardware (or an overclock).' 'measured'
            } elseif ($done) {
                Add-Check 'GPU' 'gpu-stability' 'GPU stability under load' 'pass' ("No crashes, {0} result checks correct" -f $done.checks) ("Ran $([math]::Round($done.seconds/60,1)) min on $($adapter.adapter). No driver resets in the event log during the test.") 'measured'
            } else {
                Add-Check 'GPU' 'gpu-stability' 'GPU stability under load' 'warn' 'The test ended early' "Exit code $($ph.exit['gpu'])." 'measured'
            }

            if ($null -eq $avgW -and $null -ne $avgPct) {
                Add-Check 'GPU' 'gpu-power' 'GPU power under load' 'info' (Fmt 'about {0}% of its power limit' ([math]::Round($avgPct))) ("Windows reports the graphics card's power as a share of its own limit, not in watts, for $($script:gpuVendor) GPUs. Average in the second half of the test: $([math]::Round($avgPct))%. GPU load $([math]::Round([double]$avgUtil))%, clock $([math]::Round([double]$avgClk)) MHz. A value far below 100% at full load means a quiet mode or a power-limited design.") 'estimated' @{ avgPct = $avgPct }
            }
            if ($null -ne $avgW) {
                # Power vs limit
                $lim = $(if ($limW) { $limW } else { $script:tgpLimit })
                $maxClk = $(if ($script:Raw.smiPower) { Num $script:Raw.smiPower['clocks.max.gr'] } else { $null })
                $reasons = @()
                if ($thrCount[4]) { $reasons += 'power limit reached (normal)' }
                if ($thrCount[32] -or $thrCount[64]) { $reasons += 'THERMAL slowdown' }
                if ($thrCount[8]) { $reasons += 'hardware slowdown' }
                if ($thrCount[128]) { $reasons += 'power-brake slowdown (often a weak or non-original charger)' }
                $ratio = $(if ($lim) { $avgW / $lim } else { $null })
                $clockBound = ($maxClk -and $avgClk -ge 0.95 * $maxClk)
                $powerCapped = ([int]$thrCount[4] -ge 0.5 * $n)
                $st = $(if ($null -eq $ratio) { 'info' } elseif ($ratio -ge 0.85 -or $clockBound -or ($powerCapped -and $ratio -ge 0.75)) { 'pass' } elseif ($ratio -ge 0.65) { 'warn' } else { 'fail' })
                if ($thrCount[32] -or $thrCount[64] -or $thrCount[128]) { if ($st -eq 'pass') { $st = 'warn' } }
                $refTxt = ''
                if ($script:gpuRef) { $refTxt = " Full-power $($script:gpuKey) laptops run at $($script:gpuRef.tgpMax)-$($script:gpuRef.tgpMax + $script:gpuRef.db) W." }
                $det = "Average power in the second half of the test: $([math]::Round($avgW)) W (peak $([math]::Round($maxW)) W) against a limit of $lim W. GPU load $([math]::Round($avgUtil))%. Average clock $([math]::Round($avgClk)) MHz" + $(if ($maxClk) { " (max $maxClk MHz)" }) + '.' + $refTxt
                if ($reasons.Count) { $det += ' Slowdown reasons seen: ' + ($reasons -join ', ') + '.' }
                if ($st -ne 'pass') { $det += ' If the laptop was not in Performance/Turbo mode, switch it and run again before blaming the hardware.' }
                Add-Check 'GPU' 'gpu-power' 'GPU reaches its power limit' $st (Fmt '{0} W of {1} W' ([math]::Round($avgW)) $lim) $det 'measured' @{ avgW = $avgW; maxW = $maxW; limit = $lim; throttle = $thrAll }

            }
            if ($null -ne $maxT) {
                # Temperature
                $lim = Get-GpuTempLimits
                $tst = $(if ($maxT -le $lim.ok) { 'pass' } elseif ($maxT -le $lim.hot) { 'warn' } else { 'fail' })
                $tdet = "Highest GPU temperature during the test: $maxT C. $($lim.text)"
                if ($thrCount[32] -or $thrCount[64]) { $tdet += " Thermal slowdown was active in $([math]::Round(100*([int]$thrCount[32]+[int]$thrCount[64])/$n))% of samples." ; if ($tst -eq 'pass') { $tst = 'warn' } }
                Add-Check 'Cooling' 'gpu-temp' 'GPU temperature under load' $tst "$maxT C max" $tdet 'measured' @{ maxT = $maxT }
            }
            if ($true) {

                # Throughput vs theoretical
                if ($done -and $done.avgGflops -and $script:gpuRef -and $avgClk) {
                    $theo = $script:gpuRef.cores * 2 * $avgClk / 1000.0
                    $eff = $done.avgGflops / $theo
                    $tf = [math]::Round($done.avgGflops / 1000, 1)
                    $arch = Get-GpuArch $script:gpuKey
                    $full = [math]::Round($script:gpuRef.cores * 2 * $arch.boost / 1000, 0) / 1000
                    $pst = $(if ($avgClk -ge $arch.floor) { 'pass' } elseif ($avgClk -ge 0.75 * $arch.floor) { 'warn' } else { 'fail' })
                    Add-Check 'GPU' 'gpu-perf' 'GPU compute performance' $pst (Fmt '{0} TFLOPS at {1} MHz' $tf ([math]::Round($avgClk))) ("Measured FP32 throughput $tf TFLOPS = $([math]::Round($eff*100))% of the theoretical $([math]::Round($theo/1000,1)) TFLOPS for $($script:gpuRef.cores) shader cores at the clock it actually ran. A full-power $($script:gpuKey) holding about $($arch.boost) MHz would reach about $([math]::Round($full,1)) TFLOPS theoretical. For this $($arch.name) GPU a clock under $($arch.floor) MHz under load means a low TGP, a quiet mode or overheating. For a gaming score, run 3DMark Time Spy and type the graphics score into the report.") 'measured' @{ gflops = $done.avgGflops; clock = $avgClk }
                    $script:Facts.gpuTflops = $tf
                }
            }
        }

        # ---- VRAM test
        if ($Dur.vram) {
            Invoke-Safe 'GPU' 'vram-test' {
                $mb = 2048
                if ($script:Facts.vramGB) { $mb = [int]([math]::Max(512, $script:Facts.vramGB * 1024 - 1024)) }
                Write-Info "Video memory test ($mb MB)..."
                $r = Invoke-Helper @('vram', "$mb", 'auto') 300
                $v = $r.Lines | Where-Object { $_.done } | Select-Object -First 1
                $script:Raw.vram = $v
                if (-not $v) { throw 'VRAM test did not finish' }
                $st = $(if ($v.deviceLost -or $v.errors -gt 0) { 'fail' } elseif ($v.testedMB -lt $mb * 0.7) { 'warn' } else { 'pass' })
                Add-Check 'GPU' 'vram-test' 'Video memory test' $st $(if ($v.errors -gt 0) { "$($v.errors) errors" } elseif ($v.deviceLost) { 'GPU crashed' } else { "No errors in $($v.testedMB) MB" }) "Wrote and read back two patterns across $($v.testedMB) MB of video memory. Errors mean faulty VRAM (artifacts and crashes in games)." 'measured' $v
            }
        }
    }

    # ---- Combined CPU + GPU
    if ($script:gpuName -or $script:gpuKey) {
        Invoke-Safe 'Cooling' 'combined' {
            Write-Info 'Cooling down for 20 s...'
            Start-Sleep -Seconds 20
            $ph = Invoke-LoadPhase 'CPU + GPU combined load (like a demanding game)' @(
                @{ Name = 'cpu'; Args = @('cpu', '0', "$($Dur.combined)", '2000') },
                @{ Name = 'gpu'; Args = @('gpu', "$($Dur.combined)", 'auto') }
            ) $Dur.combined
            $cpuL = @($ph.out['cpu'] | Where-Object { $null -ne $_.rate })
            $gpuL = @($ph.out['gpu'])
            $script:Series.combined = [ordered]@{ samples = $ph.samples; rate = @($cpuL | ForEach-Object { [ordered]@{ t = $_.t; rate = [math]::Round($_.rate, 0) } }) }
            $late = Get-Window $ph.samples 0.5
            $gW = Avg ($late | ForEach-Object { $_.gpuW }); $gT = Max ($ph.samples | ForEach-Object { $_.gpuT })
            $tmax = ($cpuL | ForEach-Object { $_.t } | Measure-Object -Maximum).Maximum
            $cRate = Avg (@($cpuL | Where-Object { $_.t -ge $tmax * 0.5 }) | ForEach-Object { $_.rate })
            $gSoloW = $(if ($script:gpuSolo) { Avg ((Get-Window $script:gpuSolo.samples 0.4) | ForEach-Object { $_.gpuW }) } else { $null })
            $cpuKeep = $(if ($script:cpuSustainRate -and $cRate) { $cRate / $script:cpuSustainRate } else { $null })
            $gpuKeep = $(if ($gSoloW -and $gW) { $gW / $gSoloW } else { $null })
            $thr = 0; foreach ($s in $late) { if ($s.gpuThr) { $thr = $thr -bor [int64]$s.gpuThr } }
            $ev = Get-SystemEvents $ph.start ((Get-Date).AddSeconds(5))
            $gpuDone = $gpuL | Where-Object { $_.done } | Select-Object -First 1
            $problems = @(); $warns = @()
            if (($gpuDone -and $gpuDone.deviceLost) -or $ev.tdr -gt 0 -or $ev.whea -gt 0) { $problems += 'A GPU driver reset or hardware error happened under combined load.' }
            if ($null -ne $gpuKeep -and $gpuKeep -lt 0.7) { $problems += "GPU power fell to $([math]::Round($gpuKeep*100))% of its solo level." }
            elseif ($null -ne $gpuKeep -and $gpuKeep -lt 0.85) { $warns += "GPU power fell to $([math]::Round($gpuKeep*100))% of its solo level (shared cooling or power budget)." }
            if ($null -ne $cpuKeep -and $cpuKeep -lt 0.45) { $warns += "CPU speed fell to $([math]::Round($cpuKeep*100))% of its solo level." }
            if ($gT -gt (Get-GpuTempLimits).hot) { $problems += "GPU reached $gT C." }
            if ($thr -band 96) { $warns += 'GPU thermal slowdown was active.' }
            $st = $(if ($problems.Count) { 'fail' } elseif ($warns.Count) { 'warn' } elseif ($null -eq $gW -and $null -eq $gT -and $null -eq $cpuKeep) { 'info' } else { 'pass' })
            $gTxt = $(if ($null -ne $gW) { "GPU averaged $([math]::Round($gW)) W" + $(if ($gSoloW) { " (alone: $([math]::Round($gSoloW)) W)" }) + $(if ($null -ne $gT) { ", max $gT C" }) + '.' } else { 'GPU power and temperature are not readable on this laptop, so only crashes and CPU speed are checked.' })
            $det = "Ran CPU and GPU at full load together for $([math]::Round($Dur.combined/60,1)) min, like a demanding game. $gTxt" + " CPU kept " + $(if ($cpuKeep) { "$([math]::Round($cpuKeep*100))%" } else { '?' }) + ' of its solo sustained speed. In most gaming laptops the CPU gives up some power when the GPU is busy; that is normal.'
            Add-Check 'Cooling' 'combined' 'Cooling under combined CPU + GPU load' $st $(if ($problems.Count) { 'Problems found' } elseif ($warns.Count) { 'Some throttling' } elseif ($st -eq 'info') { 'Ran without crashes (sensors not readable)' } else { 'Handled well' }) ((((@($problems) + @($warns)) -join ' ') + ' ' + $det).Trim()) 'measured' @{ gpuKeep = $gpuKeep; cpuKeep = $cpuKeep; gpuW = $gW; gpuT = $gT }

            # Power budget: can the laptop feed the GPU and CPU together?
            $cW = Avg ($late | ForEach-Object { $_.cpuW })
            $acS = @($ph.samples | Where-Object { $_.ac }); $disS = @($acS | Where-Object { $_.discharging })
            $dFrac = $(if ($acS.Count) { $disS.Count / $acS.Count } else { $null })
            $drainW = Max ($disS | ForEach-Object { $_.battW })
            $limW = Max ($ph.samples | ForEach-Object { $_.gpuLimW })
            $bwhy = @(); $bst = 'pass'
            if ($null -ne $dFrac -and $dFrac -gt 0.2) { $bst = 'fail'; $bwhy += "The battery drained while plugged in ($([math]::Round($dFrac*100))% of the time, up to $drainW W): the charger cannot supply everything." }
            elseif ($null -ne $dFrac -and $dFrac -gt 0) { $bst = 'warn'; $bwhy += "The battery drained a little while plugged in (up to $drainW W)." }
            if ($null -ne $gpuKeep -and $gpuKeep -lt 0.85) { if ($bst -eq 'pass') { $bst = 'warn' }; $bwhy += "With the CPU busy, the GPU got $([math]::Round($gpuKeep*100))% of the power it used alone." }
            if ($limW -and $gW -and $gW -lt 0.8 * $limW) { if ($bst -eq 'pass') { $bst = 'warn' }; $bwhy += "The GPU ran at $([math]::Round($gW)) W under load together, below its $([math]::Round($limW)) W limit." }
            if (-not $acS.Count) { $bst = 'skip'; $bwhy = @('Run the test with the charger plugged in to check this.') }
            elseif ($bst -eq 'pass' -and $null -eq $gW -and $null -eq $cW) { $bst = 'info' }
            $bval = 'GPU ' + $(if ($gW) { "$([math]::Round($gW)) W" } else { '?' }) + ' + CPU ' + $(if ($cW) { "$([math]::Round($cW)) W" } else { 'not readable' }) + ' together'
            $bdet = "Measured during the combined load. Alone, the GPU used " + $(if ($gSoloW) { "$([math]::Round($gSoloW)) W" } else { '?' }) + " and the CPU " + $(if ($script:cpuSoloW) { "$([math]::Round($script:cpuSoloW)) W" } else { '?' }) + ". Gaming laptops usually share one power and cooling budget, so each part gets a bit less when both are busy; that is normal. The screen, memory, SSD and fans need roughly 20-30 W more on top. " + $(if (-not $cW) { 'This laptop does not expose CPU power to Windows, so only the GPU part is measured. ' }) + ($bwhy -join ' ')
            Add-Check 'Power' 'power-budget' 'Power for GPU and CPU together' $bst $bval $bdet 'measured' @{ gpuW = $gW; cpuW = $cW; gpuSoloW = $gSoloW; cpuSoloW = $script:cpuSoloW; gpuLimW = $limW; drainFrac = $dFrac; drainW = $drainW; gpuKeep = $gpuKeep; cpuKeep = $cpuKeep }

            # Charger: discharging on AC
            $dis = @($ph.samples | Where-Object { $_.ac -and $_.discharging })
            $acSamples = @($ph.samples | Where-Object { $_.ac })
            if ($acSamples.Count -gt 5) {
                $frac = $dis.Count / $acSamples.Count
                $dW = Max ($dis | ForEach-Object { $_.battW })
                $pst = $(if ($frac -gt 0.2) { 'fail' } elseif ($frac -gt 0) { 'warn' } else { 'pass' })
                $pdet = $(if ($pst -eq 'pass') { 'The battery did not drain while plugged in under full load, so the charger delivers enough power.' } else { "The battery drained while plugged in during $([math]::Round($frac*100))% of the test (up to $dW W). The charger is too weak or not the original one, or the charging port/cable is faulty. Games will slowly run the battery down even when plugged in." })
                if ($thr -band 128) { $pdet += ' The GPU also reported power-brake slowdowns, which often come from an under-powered charger.' }
                Add-Check 'Power' 'charger-load' 'Charger keeps up under full load' $pst $(if ($pst -eq 'pass') { 'Yes' } else { 'Battery drained while plugged in' }) $pdet 'measured' @{ fraction = $frac }
            } elseif ($ph.samples.Count) {
                Add-Check 'Power' 'charger-load' 'Charger keeps up under full load' 'skip' $(if (@($ph.samples | Where-Object { $_.ac -eq $false }).Count) { 'Not tested (laptop was on battery)' } else { 'Not enough data' }) 'Run the test with the charger plugged in.' 'measured'
            }
        }
    }
    # No separate GPU: report the processor's power under full load instead
    if (-not ($script:gpuName -or $script:gpuKey) -and $script:cpuSolo) {
        Invoke-Safe 'Power' 'power-budget' {
            $sm = @($script:cpuSolo.samples); $late = Get-Window $sm 0.6
            $cW = Avg ($late | ForEach-Object { $_.cpuW }); $peak = Max ($sm | ForEach-Object { $_.cpuW })
            $acS = @($sm | Where-Object { $_.ac }); $disS = @($acS | Where-Object { $_.discharging })
            $dFrac = $(if ($acS.Count) { $disS.Count / $acS.Count } else { $null }); $drainW = Max ($disS | ForEach-Object { $_.battW })
            $bst = $(if (-not $acS.Count) { 'skip' } elseif ($dFrac -gt 0.2) { 'fail' } elseif ($dFrac -gt 0) { 'warn' } elseif ($cW) { 'pass' } else { 'info' })
            $bval = $(if ($cW) { "CPU $([math]::Round($cW)) W under full load" + $(if ($peak) { " (peak $([math]::Round($peak)) W)" }) } else { 'CPU power not readable' })
            $bdet = 'This laptop has no separate graphics card, so only the processor (with its built-in graphics) is measured, during the long processor load. ' + $(if ($peak -and $cW -and $peak -gt $cW * 1.3) { 'The higher peak is the short boost at the start; laptops then settle to a lower sustained power, which is normal. ' }) + $(if (-not $cW) { 'This laptop does not expose CPU power to Windows. ' }) + $(if (-not $acS.Count) { 'Run the test with the charger plugged in to check the charger. ' } elseif ($dFrac -gt 0) { "The battery drained while plugged in (up to $drainW W): the charger is too weak or faulty. " } else { 'The battery did not drain while plugged in, so the charger keeps up. ' })
            Add-Check 'Power' 'power-budget' 'Power under full load' $bst $bval $bdet 'measured' @{ cpuW = $cW; cpuSoloW = $cW; cpuPeakW = $peak; drainFrac = $dFrac; drainW = $drainW; noGpu = $true }
        }
    }
    if ($script:GpuMon) {
        try { if (-not $script:GpuMon.Proc.HasExited) { $script:GpuMon.Proc.Kill() } } catch {}
        $script:Raw.gpuMonFirst = @(Read-HelperOutput $script:GpuMon.Out | Select-Object -First 2)
        $script:GpuMonOut = $null
    }
} elseif ($stress) {
    Add-Check 'Cooling' 'stress-skipped' 'Stress tests' 'skip' 'Could not run (lqc-helper.exe is missing)' 'The stress tests need app\lqc-helper.exe, which is missing (often removed by antivirus). Restore it and run again.' 'measured'
} else {
    Add-Check 'Cooling' 'stress-skipped' 'Stress tests' 'skip' 'Skipped (Info only mode)' 'Run again in Quick or Standard mode to test cooling, GPU power and stability.' 'measured'
}

# ============================================================================= fans
Invoke-Safe 'Cooling' 'fans' {
    $fans = @(); try { $fans = @(Get-CimInstance Win32_Fan -ErrorAction Stop) } catch {}
    $smiFan = $null
    if ($script:Smi) { $q = Get-SmiQuery @('fan.speed'); if ($q) { $smiFan = Num $q['fan.speed'] } }
    if ($fans.Count -or $null -ne $smiFan) {
        Add-Check 'Cooling' 'fans' 'Fans' 'info' $(if ($fans.Count) { "$($fans.Count) fan(s) reported by firmware" } else { "GPU fan at $smiFan%" }) 'Fan details are reported by firmware; most laptops expose very little. Use the fan question in the report.' 'reported'
    } else {
        Add-Check 'Cooling' 'fans' 'Fans' 'info' 'Fan speed not readable' 'Windows cannot read fan speed on most laptops without the maker''s app. Use the fan question in the interactive checks (listen for two fans and feel the air from each vent during the stress test).' 'reported'
    }
}

# ============================================================================= USB port test
$script:UsbResult = $null
if (-not $SkipUsbTest -and -not $Gui) {
    Write-Title 'USB port test (optional)'
    Write-Host '   Plug a USB device (mouse, phone, flash drive) into each USB port in turn,'
    Write-Host '   including USB-C ports. Every new port is listed. Press Q when done, or S to skip.'
    $go = Read-Host '   Start the USB test now? (Y/n)'
    if ($go -notmatch '^[nNsS]') { Invoke-UsbTest $null } else {
        Add-Check 'Ports' 'usb' 'USB ports' 'skip' 'Skipped' 'Test each port by hand: plug in a mouse or flash drive and check that it works.' 'manual'
    }
}

# ============================================================================= write report
Write-Title 'Report'
$script:Raw.meta.finished = DT (Get-Date) 'yyyy-MM-dd HH:mm'
$script:Raw.meta.minutes = [math]::Round(((Get-Date) - $runStart).TotalMinutes, 1)
$report = [ordered]@{
    meta = $script:Raw.meta; facts = $script:Facts; checks = $script:Checks; series = $script:Series
    raw = $script:Raw; usb = $script:UsbResult
}
$reportsDir = Join-Path $script:RootDir 'Results'
try { New-Item -ItemType Directory -Path $reportsDir -Force -ErrorAction Stop | Out-Null; [IO.File]::WriteAllText((Join-Path $reportsDir '.write-test'), 'x'); Remove-Item (Join-Path $reportsDir '.write-test') -Force }
catch { $reportsDir = Join-Path ([Environment]::GetFolderPath('Desktop')) 'Investigator-Results'; New-Item -ItemType Directory -Path $reportsDir -Force | Out-Null }
$safeModel = ("$($script:Facts.manufacturer)-$($script:Facts.model)" -replace '[^A-Za-z0-9\-]+', '_').Trim('_')
if ($safeModel.Length -gt 40) { $safeModel = $safeModel.Substring(0, 40) }
$stamp = DT (Get-Date) 'yyyyMMdd-HHmm'
$base = Join-Path $reportsDir ("Investigator_{0}_{1}" -f $safeModel, $stamp)
Write-Report $report $base
Remove-Item -Path $script:Tmp -Recurse -Force -ErrorAction SilentlyContinue
Emit @{ t = 'done'; report = ($base + '.html'); base = $base }

$fails = @($script:Checks | Where-Object { $_.status -eq 'fail' }).Count
$warns = @($script:Checks | Where-Object { $_.status -eq 'warn' }).Count
Write-Host ''
Write-Host ("   Automated checks finished: {0} fail, {1} warn." -f $fails, $warns) -ForegroundColor $(if ($fails) { 'Red' } elseif ($warns) { 'Yellow' } else { 'Green' })
Write-Host "   Report: $base.html" -ForegroundColor White
Write-Host '   The report opens in your browser. Do the interactive tests there (screen, keyboard,'
Write-Host '   touchpad, webcam, mic, speakers), type in the advertised specs, then press "Save report".'
if (-not $NoOpen) { try { Start-Process ($base + '.html') } catch { Write-Host '   Open the file above in Edge or Chrome.' } }
Write-Host ''
if (-not $Gui) { Read-Host '   Press Enter to close this window' | Out-Null }
try { if ($null -ne $script:OrigConsoleMode) { [void][LQC.Con]::SetConsoleMode([LQC.Con]::GetStdHandle(-10), [uint32]$script:OrigConsoleMode) } } catch {}
