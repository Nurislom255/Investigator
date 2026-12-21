# Loads a simulated laptop (profiles/<name>.json, path in $env:LQC_PROFILE) and replaces the Windows
# commands Investigator.ps1 calls with versions that return that laptop's data. Dot-source before the engine.
$global:MP = Get-Content -Raw $env:LQC_PROFILE | ConvertFrom-Json
$global:MPdate = { param($days) if ($null -eq $days) { return $null }; (Get-Date).AddDays(-[double]$days) }
function global:MPobj($o) { $h = [ordered]@{}; foreach ($p in $o.PSObject.Properties) { $h[$p.Name] = $p.Value }; [pscustomobject]$h }
function global:Get-CimInstance {
    param([Parameter(Position = 0)][string]$ClassName, [string]$Namespace, [string]$Filter)
    $P = $global:MP
    switch ($ClassName) {
        'Win32_ComputerSystem' { MPobj $P.cs }
        'Win32_ComputerSystemProduct' { MPobj $P.csp }
        'Win32_BIOS' { $o = MPobj $P.bios; $o | Add-Member -NotePropertyName ReleaseDate -NotePropertyValue (& $global:MPdate $P.bios.ageDays) -Force; $o }
        'Win32_OperatingSystem' { [pscustomobject]@{ Caption = 'Microsoft Windows 11 Home'; Version = '10.0.26100'; InstallDate = (Get-Date).AddDays(-200) } }
        'Win32_VideoController' { foreach ($g in $P.gpus) { [pscustomobject]@{ Name = $g.name; PNPDeviceID = $g.pnp; DriverVersion = $g.driver; DriverDate = (& $global:MPdate $g.driverAgeDays); ConfigManagerErrorCode = [int]$g.err } } }
        'Win32_PnPEntity' {
            if ($Filter -match 'Display') { foreach ($g in @($P.gpus) + @($P.hiddenGpus)) { if ($g) { [pscustomobject]@{ Name = $g.name; DeviceID = $g.pnp; ConfigManagerErrorCode = [int]$g.err } } } }
            else { throw 'no pnp' }
        }
        'Win32_Processor' { MPobj $P.cpu }
        'Win32_PhysicalMemory' { foreach ($m in $P.mem) { MPobj $m } }
        'Win32_PhysicalMemoryArray' { [pscustomobject]@{ MemoryDevices = $P.memSlots; Use = 3 } }
        'Win32_SystemSlot' { foreach ($x in @($P.slots)) { if ($x) { MPobj $x } } }
        'WmiMonitorID' { foreach ($m in $P.monitors) { [pscustomobject]@{ InstanceName = $m.inst + '_0'; ManufacturerName = [int[]][char[]]$m.mfr; ProductCodeID = [int[]][char[]]$m.code; UserFriendlyName = $null } } }
        'WmiMonitorConnectionParams' { foreach ($m in $P.monitors) { [pscustomobject]@{ InstanceName = $m.inst + '_0'; VideoOutputTechnology = [uint32]$m.tech } } }
        'WmiMonitorBasicDisplayParams' { foreach ($m in $P.monitors) { [pscustomobject]@{ InstanceName = $m.inst + '_0'; MaxHorizontalImageSize = $m.wcm; MaxVerticalImageSize = $m.hcm } } }
        'WmiMonitorBrightness' { [pscustomobject]@{ CurrentBrightness = 80 } }
        'BatteryStatus' { [pscustomobject]@{ PowerOnline = $true; Discharging = $false; Charging = $false; DischargeRate = 0; ChargeRate = 0 } }
        'Win32_PerfFormattedData_Counters_ProcessorInformation' {
            $u = $(if ($Filter -match '_Total') { 4 } else { 100 })
            [pscustomobject]@{ Name = '_Total'; PercentProcessorUtility = $u; ProcessorFrequency = $P.cpu.MaxClockSpeed; PercentProcessorPerformance = 170; PercentPerformanceLimit = 0; PerformanceLimitFlags = 0 }
            if (-not $Filter) { foreach ($lp in $P.helper.cpuinfo.lp) { [pscustomobject]@{ Name = $lp.id; PercentProcessorUtility = 100; ProcessorFrequency = $P.cpu.MaxClockSpeed; PercentProcessorPerformance = $(if ($lp.p) { 180 } else { 130 }) } } }
        }
        'Win32_PerfFormattedData_Counters_EnergyMeter' { if ($P.cpuW) { [pscustomobject]@{ Name = 'RAPL_Package0_PKG'; Power = [int]($P.cpuW * 1000) } } else { throw 'no class' } }
        'Win32_PerfFormattedData_Counters_ThermalZoneInformation' { [pscustomobject]@{ HighPrecisionTemperature = 3582; Temperature = 358; PercentPassiveLimit = 100 } }
        'SoftwareLicensingProduct' { [pscustomobject]@{ Name = 'Windows(R), Core edition'; Description = 'Windows(R) Operating System, OEM_DM channel'; LicenseStatus = 1 } }
        'LENOVO_GAMEZONE_DATA' { if ($null -ne $P.acpi.lenovoMode) { [pscustomobject]@{ Kind = 'lenovo' } } else { throw 'Invalid class' } }
        'AsusAtkWmi_WMNB' { if ($P.acpi.asus) { [pscustomobject]@{ Kind = 'asus' } } else { throw 'Invalid class' } }
        'Win32_Fan' { }
        default { throw "Invalid class $ClassName" }
    }
}
function global:Invoke-CimMethod { param($InputObject, [string]$MethodName, $Arguments, $ErrorAction)
    $P = $global:MP
    if ($InputObject.Kind -eq 'lenovo' -and $MethodName -eq 'GetSmartFanMode') { return [pscustomobject]@{ Data = [int]$P.acpi.lenovoMode } }
    if ($InputObject.Kind -eq 'asus' -and $MethodName -eq 'DSTS') {
        $id = '{0:X8}' -f [uint32]$Arguments.Device_ID
        $v = $P.acpi.asus.$id
        return [pscustomobject]@{ device_status = $(if ($null -ne $v) { 0x10000 + [int]$v } else { 0xFFFFFFFE }) }
    }
    throw 'method failed'
}
function global:Get-PhysicalDisk { foreach ($d in $global:MP.disks) { MPobj $d } }
function global:Get-StorageReliabilityCounter { [pscustomobject]@{ Wear = 3; PowerOnHours = 2100; Temperature = 38; ReadErrorsUncorrected = 0 } }
function global:Confirm-SecureBootUEFI { $true }
function global:Get-Tpm { [pscustomobject]@{ TpmPresent = $true; TpmReady = $true } }
function global:Get-WinEvent { @() }
function global:Get-Service { @() }
function global:dsregcmd.exe { '         AzureAdJoined : NO'; '      EnterpriseJoined : NO'; '        DomainJoined : NO'; '     WorkplaceJoined : NO' }
function global:powercfg.exe { 'Unable to perform operation.' }
function global:Start-Sleep { param([Parameter(Position = 0)][double]$Seconds, [int]$Milliseconds) [Threading.Thread]::Sleep([int][math]::Min(30, $Seconds * 1000 + $Milliseconds)) }
function global:Get-ItemProperty { param([Parameter(Position = 0)]$Path, $Name)
    $P = $global:MP
    if ("$Path" -like '*Device Parameters*') {
        foreach ($m in $P.monitors) { if ("$Path" -like ('*' + $m.inst + '*')) { return [pscustomobject]@{ EDID = [byte[]]($m.edid -split ',') } } }
        throw 'no edid'
    }
    if ("$Path" -like '*Power\User\PowerSchemes*' -and $P.powerOverlay) { return [pscustomobject]@{ ActiveOverlayAcPowerScheme = $P.powerOverlay } }
    throw 'no reg'
}
