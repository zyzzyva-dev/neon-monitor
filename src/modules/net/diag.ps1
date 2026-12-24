$ErrorActionPreference = 'SilentlyContinue'
$link = Get-NetLink
if ($link -eq $null) {
    return ("Активного подключения к сети нет.`nПроверьте кабель или Wi-Fi и повторите проверку.")
}

function Measure-Host([string]$target, [int]$count) {
    $list = @()
    for ($i = 0; $i -lt $count; $i++) {
        $list += (Ping-Host $target 1000)
        Start-Sleep -Milliseconds 250
    }
    $good = @($list | Where-Object { $_ -ge 0 })
    $res = @{ Loss = 100.0 * ($list.Count - $good.Count) / $list.Count; Avg = -1.0; Max = -1.0 }
    if ($good.Count -gt 0) {
        $m = $good | Measure-Object -Average -Maximum
        $res.Avg = [double]$m.Average
        $res.Max = [double]$m.Maximum
    }
    return $res
}

function Format-Stat([string]$title, $s) {
    if ($s.Avg -lt 0) { return ($title + ': нет ответа') }
    return ('{0}: в среднем {1:N0} мс, максимум {2:N0} мс, потери {3:N0}%' -f $title, $s.Avg, $s.Max, $s.Loss)
}

$lines = New-Object System.Collections.ArrayList
$kindText = 'кабель'
if ($link.Kind -eq 'wifi') { $kindText = 'Wi-Fi' }
[void]$lines.Add(('Подключение: {0} ({1})' -f $kindText, $link.Name))
$wifi = $null
if ($link.Kind -eq 'wifi') {
    $wifi = Get-WifiInfo
    $band = ''
    if ($wifi.Channel -gt 0) {
        if ($wifi.Channel -le 14) { $band = ', 2,4 ГГц' } else { $band = ', 5 ГГц' }
    }
    if ($wifi.Signal -ge 0) {
        [void]$lines.Add(('Wi-Fi: сигнал {0}%, канал {1}{2}, скорость {3:N0} Мбит/с' -f $wifi.Signal, $wifi.Channel, $band, $wifi.Rate))
    }
} else {
    [void]$lines.Add(('Скорость порта: {0:N0} Мбит/с' -f ($link.Speed / 1000000)))
}

$gw = Measure-Host $link.Gateway 8
$a = Measure-Host '1.1.1.1' 8
$b = Measure-Host '77.88.8.8' 8
[void]$lines.Add(([string](Format-Stat ('Роутер ' + $link.Gateway) $gw)))
[void]$lines.Add(([string](Format-Stat 'Интернет (1.1.1.1)' $a)))
[void]$lines.Add(([string](Format-Stat 'Интернет (77.88.8.8)' $b)))

$dnsBad = $false
$dnsSlow = $false
foreach ($server in @($link.Dns)) {
    $times = @()
    for ($i = 0; $i -lt 3; $i++) {
        $t = Test-DnsReply ([string]$server) 'yandex.ru' 1500
        if ($t -ge 0) { $times += $t }
    }
    if ($times.Count -eq 0) {
        [void]$lines.Add(('DNS {0}: не отвечает' -f $server))
        $dnsBad = $true
    } else {
        $sorted = @($times | Sort-Object)
        $med = [double]$sorted[[int][Math]::Floor($sorted.Count / 2)]
        [void]$lines.Add(('DNS {0}: {1:N0} мс' -f $server, $med))
        if ($med -gt 100) { $dnsSlow = $true }
    }
}
if (@($link.Dns).Count -eq 0) { [void]$lines.Add('DNS: серверы не назначены') }

$gwDown = ($gw.Avg -lt 0)
$netDown = ($a.Avg -lt 0 -and $b.Avg -lt 0)
$netAvg = $a.Avg
if ($netAvg -lt 0) { $netAvg = $b.Avg }
$netLoss = [Math]::Min($a.Loss, $b.Loss)
$verdict = ''
$advice = ''
if ($gwDown) {
    $verdict = 'Нет связи с роутером.'
    $advice = 'Проверьте кабель или Wi-Fi и перезагрузите роутер.'
} elseif ($netDown) {
    $verdict = 'Роутер отвечает, а интернета нет.'
    $advice = 'Проблема у провайдера или на кабеле до него. Выключите роутер на 30 секунд; если не помогло, позвоните провайдеру.'
} elseif ($wifi -ne $null -and $wifi.Signal -ge 0 -and $wifi.Signal -lt 40) {
    $verdict = 'Слабый сигнал Wi-Fi.'
    $advice = 'Подойдите ближе к роутеру, переключитесь на 5 ГГц или подключитесь кабелем.'
} elseif ($gw.Avg -gt 30 -or $gw.Loss -ge 5) {
    $verdict = 'Сбои между компьютером и роутером.'
    $advice = 'Скорее всего виноват Wi-Fi (помехи, расстояние) или плохой кабель. Надёжнее всего подключиться кабелем.'
} elseif ($netLoss -ge 3 -or $netAvg -gt 120) {
    $verdict = 'С роутером всё хорошо, задержки и потери появляются дальше.'
    $advice = 'Скорее всего проблема у провайдера или на стороне сайта. Подождите или перезагрузите роутер.'
} elseif ($dnsBad -or $dnsSlow) {
    $verdict = 'DNS отвечает медленно или не отвечает.'
    $advice = 'Страницы начинают открываться с задержкой. Запустите «Подобрать быстрый DNS» в меню «Интернет».'
} elseif ($link.Kind -eq 'wired' -and $link.Speed -gt 0 -and $link.Speed -le 100000000) {
    $verdict = 'Порт или кабель работает только на 100 Мбит/с.'
    $advice = 'Это ограничит скорость на быстром тарифе. Проверьте кабель (нужна витая пара категории 5e и выше) и порт роутера.'
} else {
    $verdict = 'Связь в порядке.'
    $advice = 'Если страницы всё равно грузятся медленно, сделайте тест скорости.'
}
[void]$lines.Add('')
[void]$lines.Add('Вывод: ' + $verdict)
[void]$lines.Add($advice)
return ($lines -join "`n")
