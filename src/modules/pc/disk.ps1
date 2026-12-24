$ErrorActionPreference = 'SilentlyContinue'
$disks = @(Get-DiskHealth)
$volumes = @(Get-VolumeHealth)
$alert = ''
foreach ($d in $disks) {
    if ($alert -eq '' -and $d.Level -ge 2) {
        $where = [string]$d.Letters
        if (-not $where) { $where = [string]$d.Name }
        $alert = 'Диск ' + $where + ': ' + [string]$d.Short
    }
}
New-Object PSObject -Property @{
    Text = (Format-DiskReport $disks $volumes)
    Disks = $disks
    Volumes = $volumes
    Alert = $alert
}
