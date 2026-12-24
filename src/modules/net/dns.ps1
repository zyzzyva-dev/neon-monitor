$ErrorActionPreference = 'SilentlyContinue'
$link = Get-NetLink
if ($link -eq $null) {
    return (New-Object PSObject -Property @{ Text = 'Активного подключения к сети нет.'; Recommend = $false; BestName = ''; BestServers = @(); Gain = 0.0; Index = 0 })
}
$current = @($link.Dns)
$candidates = @(
    @{ Name = 'Яндекс DNS'; Servers = @('77.88.8.8', '77.88.8.1') },
    @{ Name = 'Google'; Servers = @('8.8.8.8', '8.8.4.4') },
    @{ Name = 'Cloudflare'; Servers = @('1.1.1.1', '1.0.0.1') },
    @{ Name = 'Quad9'; Servers = @('9.9.9.9', '149.112.112.112') },
    @{ Name = 'AdGuard'; Servers = @('94.140.14.14', '94.140.15.15') }
)
$sites = @('yandex.ru', 'google.com', 'vk.com', 'youtube.com', 'wikipedia.org', 'microsoft.com')

function Measure-Dns([string]$server) {
    $times = @()
    $fail = 0
    foreach ($site in $sites) {
        $t = Test-DnsReply $server $site 1500
        if ($t -ge 0) { $times += $t } else { $fail++ }
    }
    $med = -1.0
    if ($times.Count -gt 0) {
        $sorted = @($times | Sort-Object)
        $med = [double]$sorted[[int][Math]::Floor($sorted.Count / 2)]
    }
    return @{ Ms = $med; Fail = $fail }
}

$rows = New-Object System.Collections.ArrayList
foreach ($c in $candidates) {
    $m = Measure-Dns ([string]$c.Servers[0])
    [void]$rows.Add(@{ Name = [string]$c.Name; Servers = $c.Servers; Ms = $m.Ms; Fail = $m.Fail; Mine = $false })
}
$curMs = -1.0
$curFail = 6
if ($current.Count -gt 0) {
    $m = Measure-Dns ([string]$current[0])
    $curMs = $m.Ms
    $curFail = $m.Fail
    [void]$rows.Add(@{ Name = ('Сейчас используется (' + $current[0] + ')'); Servers = $current; Ms = $m.Ms; Fail = $m.Fail; Mine = $true })
}

$lines = New-Object System.Collections.ArrayList
[void]$lines.Add('Время ответа DNS-серверов (меньше — лучше):')
$ordered = @($rows | Sort-Object { if ($_.Ms -lt 0 -or $_.Fail -ge 4) { 100000 } else { $_.Ms } })
foreach ($row in $ordered) {
    if ($row.Ms -lt 0 -or $row.Fail -ge 4) { $text = 'не отвечает' }
    elseif ($row.Fail -ge 2) { $text = ('{0:N0} мс, но с сбоями ({1} из 6)' -f $row.Ms, $row.Fail) }
    else { $text = ('{0:N0} мс' -f $row.Ms) }
    [void]$lines.Add(('  ' + $row.Name + ': ' + $text))
}

$best = $null
foreach ($row in $rows) {
    if ($row.Mine) { continue }
    if ($row.Fail -le 1 -and $row.Ms -ge 0) {
        if ($best -eq $null -or $row.Ms -lt $best.Ms) { $best = $row }
    }
}
$recommend = $false
$gain = 0.0
if ($best -ne $null) {
    if ($curMs -lt 0 -or $curFail -ge 3) {
        $recommend = $true
        $gain = 999.0
    } else {
        $gain = $curMs - $best.Ms
        if ($gain -ge 8) { $recommend = $true }
    }
}
[void]$lines.Add('')
if ($recommend) {
    [void]$lines.Add(('Лучший вариант: ' + $best.Name + ' (' + ($best.Servers -join ', ') + ').'))
} elseif ($best -eq $null) {
    [void]$lines.Add('Ни один из публичных DNS не ответил нормально. Скорее всего, доступ к ним ограничен, менять DNS не стоит.')
} else {
    [void]$lines.Add('Текущий DNS уже достаточно быстрый, менять его не нужно.')
}
$bestName = ''
$bestServers = @()
if ($best -ne $null) {
    $bestName = [string]$best.Name
    $bestServers = @($best.Servers)
}
New-Object PSObject -Property @{ Text = ($lines -join "`n"); Recommend = $recommend; BestName = $bestName; BestServers = $bestServers; Gain = $gain; Index = [int]$link.Index }
