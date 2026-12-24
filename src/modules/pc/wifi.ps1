$ErrorActionPreference = 'SilentlyContinue'
$arg = $NeonArg
$knownPath = ''
if ($arg -ne $null) { try { $knownPath = [string]$arg.Path } catch {} }

function ConvertTo-Number([string]$address) {
    $b = [System.Net.IPAddress]::Parse($address).GetAddressBytes()
    return ([int64]$b[0] * 16777216) + ([int64]$b[1] * 65536) + ([int64]$b[2] * 256) + [int64]$b[3]
}

function ConvertTo-Address([int64]$n) {
    return ('{0}.{1}.{2}.{3}' -f (($n -shr 24) -band 255), (($n -shr 16) -band 255), (($n -shr 8) -band 255), ($n -band 255))
}

function Get-DeviceKind([string]$name, [string]$mac) {
    $n = $name.ToLower()
    if ($n -match 'iphone|ipad') { return 'iPhone или iPad' }
    if ($n -match 'android|galaxy|redmi|xiaomi|poco|honor|huawei|oppo|realme|pixel|oneplus') { return 'телефон на Android' }
    if ($n -match 'macbook|imac|mac-?mini') { return 'Mac' }
    if ($n -match 'desktop|laptop|^pc') { return 'компьютер с Windows' }
    if ($n -match 'tv|bravia|webos|roku|chromecast') { return 'телевизор или приставка' }
    if ($n -match 'printer|epson|canon|brother|^npi[0-9a-f]{6}|^hp[0-9a-f]{6}') { return 'принтер' }
    if ($n -match 'playstation|ps4|ps5|xbox|nintendo') { return 'игровая приставка' }
    if ($mac -match '^[0-9A-F][26AE]-') { return 'телефон или планшет (частный адрес)' }
    return ''
}

# 1) which network this PC is in
$myIp = ''
$mask = ''
$gateway = ''
$myMac = ''
$cfgs = @(Get-WmiObject -Class Win32_NetworkAdapterConfiguration -Filter 'IPEnabled = TRUE') | Sort-Object { [int]$_.IPConnectionMetric }
foreach ($cfg in $cfgs) {
    if ($myIp) { break }
    $gw = @($cfg.DefaultIPGateway) | Where-Object { [string]$_ -match '^\d+\.\d+\.\d+\.\d+$' } | Select-Object -First 1
    if (-not $gw) { continue }
    $ips = @($cfg.IPAddress)
    $masks = @($cfg.IPSubnet)
    for ($i = 0; $i -lt $ips.Count; $i++) {
        if (-not $myIp -and [string]$ips[$i] -match '^\d+\.\d+\.\d+\.\d+$') {
            $myIp = [string]$ips[$i]
            $mask = [string]$masks[$i]
            $gateway = [string]$gw
            $myMac = ([string]$cfg.MACAddress).ToUpper() -replace ':', '-'
        }
    }
}
if (-not $myIp -or -not $mask) {
    New-Object PSObject -Property @{
        Text = 'Не удалось определить домашнюю сеть. Проверьте, что компьютер подключён к роутеру (по кабелю или через Wi-Fi).'
        Devices = @()
        NewCount = 0
        Baseline = $false
    }
    return
}

$ipN = ConvertTo-Number $myIp
$maskN = ConvertTo-Number $mask
$prefix = 0
for ($bit = 31; $bit -ge 0; $bit--) {
    if ((($maskN -shr $bit) -band 1) -eq 1) { $prefix++ } else { break }
}
# only the /24 around this PC is checked, even if the network is bigger
if ($prefix -lt 24) { $prefix = 24 }
if ($prefix -gt 30) { $prefix = 30 }
$netMask = (4294967295 -shl (32 - $prefix)) -band 4294967295
$network = $ipN -band $netMask
$size = [int64]1 -shl (32 - $prefix)
$first = $network + 1
$last = $network + $size - 2
$cidr = (ConvertTo-Address $network) + '/' + $prefix

# 2) ping everyone at once; a device that answers is put into the ARP table, and so is one that only answers ARP
$targets = New-Object System.Collections.ArrayList
for ($n = $first; $n -le $last; $n++) {
    if ($n -ne $ipN) { [void]$targets.Add((ConvertTo-Address $n)) }
}
$pingers = New-Object System.Collections.ArrayList
$pingTasks = New-Object 'System.Collections.Generic.List[System.Threading.Tasks.Task]'
$byAddress = @{}
foreach ($address in $targets) {
    $pinger = New-Object System.Net.NetworkInformation.Ping
    [void]$pingers.Add($pinger)
    $task = $pinger.SendPingAsync($address, 900)
    $pingTasks.Add($task)
    $byAddress[$address] = $task
}
try { [void][System.Threading.Tasks.Task]::WaitAll($pingTasks.ToArray(), 7000) } catch {}
$replied = @{}
foreach ($address in $targets) {
    $task = $byAddress[$address]
    try {
        if ($task.Status -eq 'RanToCompletion' -and [string]$task.Result.Status -eq 'Success') { $replied[$address] = $true }
    } catch {}
}
foreach ($pinger in $pingers) { try { $pinger.Dispose() } catch {} }
Start-Sleep -Milliseconds 800

# 3) neighbours: address and hardware (MAC) address of everyone who answered
$macOf = @{}
function Add-Neighbour([string]$address, [string]$mac) {
    $mac = $mac.ToUpper() -replace ':', '-'
    if ($mac -notmatch '^([0-9A-F]{2}-){5}[0-9A-F]{2}$') { return }
    if ($mac -eq 'FF-FF-FF-FF-FF-FF' -or $mac -eq '00-00-00-00-00-00' -or $mac.StartsWith('01-00-5E')) { return }
    if ($address -notmatch '^\d+\.\d+\.\d+\.\d+$') { return }
    $number = ConvertTo-Number $address
    if ($number -lt $first -or $number -gt $last -or $number -eq $ipN) { return }
    $macOf[$address] = $mac
}
$neighbours = $null
try { $neighbours = @(Get-NetNeighbor -AddressFamily IPv4 -ErrorAction Stop) } catch { $neighbours = $null }
if ($neighbours -ne $null) {
    foreach ($item in $neighbours) {
        $state = [string]$item.State
        if ($state -eq 'Incomplete' -or $state -eq 'Unreachable' -or $state -eq 'Permanent') { continue }
        Add-Neighbour ([string]$item.IPAddress) ([string]$item.LinkLayerAddress)
    }
} else {
    foreach ($row in @(& arp.exe -a 2>$null)) {
        if ([string]$row -match '^\s*(\d+\.\d+\.\d+\.\d+)\s+([0-9a-fA-F]{2}(?:-[0-9a-fA-F]{2}){5})\s') { Add-Neighbour $Matches[1] $Matches[2] }
    }
}
$addresses = New-Object System.Collections.ArrayList
foreach ($address in @($macOf.Keys)) { [void]$addresses.Add($address) }
foreach ($address in @($replied.Keys)) {
    if (-not $macOf.ContainsKey($address)) { [void]$addresses.Add($address) }
}

# 4) names from the router's DNS (many devices have none)
$dnsTasks = New-Object 'System.Collections.Generic.List[System.Threading.Tasks.Task]'
$dnsBy = @{}
foreach ($address in $addresses) {
    try {
        $task = [System.Net.Dns]::GetHostEntryAsync($address)
        $dnsTasks.Add($task)
        $dnsBy[$address] = $task
    } catch {}
}
try { [void][System.Threading.Tasks.Task]::WaitAll($dnsTasks.ToArray(), 3500) } catch {}

# 5) devices the owner has already marked as their own
$known = @{}
$hasKnown = $false
if ($knownPath -and (Test-Path -LiteralPath $knownPath)) {
    try {
        $saved = (Get-Content -LiteralPath $knownPath -Raw -Encoding UTF8) | ConvertFrom-Json
        foreach ($prop in $saved.PSObject.Properties) { $known[[string]$prop.Name] = $true }
        $hasKnown = $true
    } catch {}
}

$devices = New-Object System.Collections.ArrayList
[void]$devices.Add((New-Object PSObject -Property @{ Ip = $myIp; Mac = $myMac; Name = [string]$env:COMPUTERNAME; Kind = 'этот компьютер'; Replied = $true; IsMe = $true; IsGateway = $false; IsNew = $false }))
foreach ($address in $addresses) {
    $name = ''
    $task = $dnsBy[$address]
    try {
        if ($task -ne $null -and $task.Status -eq 'RanToCompletion') {
            $host_ = [string]$task.Result.HostName
            if ($host_ -and $host_ -ne $address) { $name = ($host_ -split '\.')[0] }
        }
    } catch {}
    $mac = [string]$macOf[$address]
    $isGateway = ($address -eq $gateway)
    $kind = Get-DeviceKind $name $mac
    if ($isGateway) { $kind = 'роутер' }
    $isNew = $false
    if ($hasKnown -and $mac -and -not $isGateway -and -not $known.ContainsKey($mac)) { $isNew = $true }
    [void]$devices.Add((New-Object PSObject -Property @{ Ip = $address; Mac = $mac; Name = $name; Kind = $kind; Replied = [bool]$replied[$address]; IsMe = $false; IsGateway = $isGateway; IsNew = $isNew }))
}
$sorted = @($devices | Sort-Object { ConvertTo-Number ([string]$_.Ip) })
$newCount = @($sorted | Where-Object { $_.IsNew }).Count

$lines = New-Object System.Collections.ArrayList
[void]$lines.Add('Кто в моей сети')
[void]$lines.Add(('Сеть {0}, роутер {1}. Проверено адресов: {2}, найдено устройств: {3}.' -f $cidr, $gateway, $targets.Count, $sorted.Count))
[void]$lines.Add('')
foreach ($d in $sorted) {
    $parts = New-Object System.Collections.ArrayList
    if ($d.Name) { [void]$parts.Add([string]$d.Name) }
    if ($d.Kind) { [void]$parts.Add([string]$d.Kind) }
    if (-not $d.Replied) { [void]$parts.Add('не отвечает на пинг') }
    $what = '—'
    if ($parts.Count -gt 0) { $what = ($parts -join ', ') }
    $mark = ''
    if ($d.IsNew) { $mark = '   <<< НОВОЕ' }
    $macText = ''
    if ($d.Mac) { $macText = '   MAC ' + $d.Mac }
    [void]$lines.Add(('  • {0} — {1}{2}{3}' -f $d.Ip, $what, $macText, $mark))
}
[void]$lines.Add('')
if (-not $hasKnown) {
    [void]$lines.Add('Это первая проверка: я не знаю, какие устройства ваши. Если все из списка вам знакомы, запомните их, и в следующий раз я отмечу только новые.')
} elseif ($newCount -gt 0) {
    [void]$lines.Add(('Новых устройств: {0}. Если не узнаёте устройство, откройте в настройках роутера список подключённых устройств и сравните MAC-адрес. Если подозрение остаётся, смените пароль Wi-Fi.' -f $newCount))
    [void]$lines.Add('Телефоны с «частным» адресом иногда меняют его сами, поэтому ваш же телефон может появиться как новое устройство.')
} else {
    [void]$lines.Add('Незнакомых устройств нет.')
}
[void]$lines.Add('Устройства в спящем режиме или с защитой от пинга могут не показаться. Устройства из гостевой сети роутера здесь не видны.')

New-Object PSObject -Property @{
    Text = ($lines -join "`r`n")
    Devices = $sorted
    NewCount = $newCount
    Baseline = (-not $hasKnown)
}
