$global:pnpN = 0
function global:Get-PnpDevice { param([switch]$PresentOnly,$ErrorAction) $global:pnpN++; if ($global:pnpN -gt 2) { [pscustomobject]@{InstanceId='USB\VID_0781&PID_5591\ABC';FriendlyName='SanDisk USB'} } }
function global:Get-PnpDeviceProperty { param($InstanceId,$KeyName,$ErrorAction) if ($KeyName -like '*LocationInfo') { [pscustomobject]@{Data='Port_#0002.Hub_#0001'} } else { [pscustomobject]@{Data=@('PCIROOT(0)#PCI(1400)#USBROOT(0)#USB(2)')} } }
