function global:Confirm-SecureBootUEFI { param($ErrorAction) throw [System.UnauthorizedAccessException]::new('Access was denied.') }
function global:Get-Tpm { param($ErrorAction) throw [System.UnauthorizedAccessException]::new('Access denied') }
function global:Get-StorageReliabilityCounter { param($ErrorAction) throw 'Access denied' }
