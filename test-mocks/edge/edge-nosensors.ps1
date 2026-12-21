$global:__orig = ${function:global:Get-CimInstance}
function global:Get-CimInstance { param([string]$ClassName, [string]$Namespace, [string]$Filter, $ErrorAction)
  switch -regex ($ClassName) {
    '^(BatteryStatus|Win32_PerfFormattedData.*|WmiMonitor.*|Win32_PhysicalMemory|Win32_PhysicalMemoryArray|Win32_Battery|BatteryStaticData)$' { throw "Invalid class $ClassName" }
    'Win32_BIOS' { return [pscustomobject]@{SerialNumber='Default string';SMBIOSBIOSVersion='1.0';ReleaseDate=$null;Manufacturer='AMI'} }
    'Win32_OperatingSystem' { return [pscustomobject]@{Caption='Microsoft Windows 10 Pro';Version='10.0.19045';InstallDate=$null} }
    'Win32_VideoController' { return [pscustomobject]@{Name='AMD Radeon RX 7600S';PNPDeviceID='PCI\VEN_1002&DEV_7480';DriverVersion='31.0';DriverDate=$null} }
    default { & $global:__orig -ClassName $ClassName -Namespace $Namespace -Filter $Filter }
  }
}
function global:Get-PhysicalDisk { }
function global:powercfg.exe { 'error' }
