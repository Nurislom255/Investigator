function global:Get-CimInstance { param([string]$ClassName, [string]$Namespace, [string]$Filter, $ErrorAction)
  $P = { param($h) [pscustomobject]$h }
  switch ($ClassName) {
   'Win32_ComputerSystem' { & $P @{Manufacturer='LENOVO';Model='82WM';TotalPhysicalMemory=17000000000;PartOfDomain=$false;AdminPasswordStatus=3;PowerOnPasswordStatus=3} }
   'Win32_ComputerSystemProduct' { & $P @{Version='Legion Pro 5 16IRX8'} }
   'Win32_BIOS' { & $P @{SerialNumber='PF4ABCD';SMBIOSBIOSVersion='KWCN41WW';ReleaseDate=(Get-Date).AddDays(-800);Manufacturer='LENOVO'} }
   'Win32_OperatingSystem' { & $P @{Caption='Microsoft Windows 11 Home';Version='10.0.26100';InstallDate=(Get-Date).AddDays(-200)} }
   'Win32_VideoController' { & $P @{Name='Intel(R) UHD Graphics';PNPDeviceID='PCI\VEN_8086&DEV_A788';DriverVersion='31.0';DriverDate=(Get-Date).AddDays(-100)}; & $P @{Name='NVIDIA GeForce RTX 4060 Laptop GPU';PNPDeviceID='PCI\VEN_10DE&DEV_28A0&SUBSYS_3C1817AA&REV_A1\4&1';DriverVersion='32.0.15.6636';DriverDate=(Get-Date).AddDays(-90)} }
   'Win32_Processor' { & $P @{Name='13th Gen Intel(R) Core(TM) i7-13700HX';NumberOfCores=16;NumberOfLogicalProcessors=24;MaxClockSpeed=2100} }
   'Win32_PhysicalMemory' { foreach($i in 0,1){ & $P @{Capacity=8589934592;Speed=5600;ConfiguredClockSpeed=4800;Manufacturer='Samsung';PartNumber='M425R1GB4BB0';DeviceLocator="DIMM $i";BankLabel="BANK $i";FormFactor=12;SMBIOSMemoryType=34} } }
   'Win32_PhysicalMemoryArray' { & $P @{MemoryDevices=2;Use=3} }
   'Win32_SystemSlot' { }
   'WmiMonitorID' { & $P @{InstanceName='DISPLAY\CSO1604\4&abc&0&UID8388688_0';ManufacturerName=[int[]][char[]]'CSO';ProductCodeID=[int[]][char[]]'1604';UserFriendlyName=$null} }
   'WmiMonitorConnectionParams' { & $P @{InstanceName='DISPLAY\CSO1604\4&abc&0&UID8388688_0';VideoOutputTechnology=[uint32]2147483648} }
   'WmiMonitorBasicDisplayParams' { & $P @{InstanceName='DISPLAY\CSO1604\4&abc&0&UID8388688_0';MaxHorizontalImageSize=34;MaxVerticalImageSize=22} }
   'WmiMonitorBrightness' { & $P @{CurrentBrightness=80} }
   'BatteryStatus' { & $P @{PowerOnline=$true;Discharging=$false;Charging=$false;DischargeRate=0;ChargeRate=0} }
   'Win32_PerfFormattedData_Counters_ProcessorInformation' { & $P @{PercentProcessorUtility=100;ProcessorFrequency=2100;PercentProcessorPerformance=180;PercentPerformanceLimit=0;PerformanceLimitFlags=0} }
   'Win32_PerfFormattedData_Counters_ThermalZoneInformation' { & $P @{HighPrecisionTemperature=3532;Temperature=353;PercentPassiveLimit=100} }
   'SoftwareLicensingProduct' { & $P @{Name='Windows(R), Core edition';Description='Windows(R) Operating System, OEM_DM channel';LicenseStatus=1} }
   'BatteryStaticData' { & $P @{DesignedCapacity=38000;ManufactureName='SMP';Chemistry=1} }
   'BatteryFullChargedCapacity' { & $P @{FullChargedCapacity=30000} }
   'BatteryCycleCount' { & $P @{CycleCount=310} }
   default { throw "no class $ClassName" }
  }
}
function global:Get-PhysicalDisk { [pscustomobject]@{DeviceId='0';FriendlyName='SKHynix_HFS001TEJ9X115N';BusType='NVMe';Size=1024209543168;HealthStatus='Healthy'} }
function global:Get-StorageReliabilityCounter { [pscustomobject]@{Wear=3;PowerOnHours=2100;Temperature=38;ReadErrorsUncorrected=0} }
function global:Confirm-SecureBootUEFI { $true }
function global:Get-Tpm { [pscustomobject]@{TpmPresent=$true;TpmReady=$true} }
function global:Get-WinEvent { @() }
function global:Get-Service { @() }
function global:dsregcmd.exe { "         AzureAdJoined : NO"; "      EnterpriseJoined : NO"; "        DomainJoined : NO"; "     WorkplaceJoined : NO" }
function global:powercfg.exe { "Unable to perform operation." }
function global:Get-ItemProperty { param($Path, $Name, $ErrorAction) if ("$Path" -like '*Device Parameters*') { return [pscustomobject]@{ EDID = [byte[]]((Get-Content /tmp/claude-0/mock/edid.txt) -split ',') } }; throw 'no reg' }
