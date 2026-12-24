$ErrorActionPreference = 'SilentlyContinue'
$arg = $NeonArg
$isAdmin = $false
$shown = -1.0
$shownApprox = $false
$sensorDir = ''
if ($arg -ne $null) {
    try { $sensorDir = [string]$arg.SensorDir } catch {}
    try { $isAdmin = [bool]$arg.Admin } catch {}
    try { $shown = [double]$arg.CpuTemp } catch {}
    try { $shownApprox = [bool]$arg.CpuApprox } catch {}
}

function ConvertTo-Degrees([string]$text) {
    # "45,0 °C" or "45.0 °C" -> 45.0, anything else -> -1
    $m = [regex]::Match($text, '^\s*(-?\d+(?:[.,]\d+)?)\s*\S{0,2}C\s*$')
    if ($m.Success) {
        $v = 0.0
        $clean = ([string]$m.Groups[1].Value) -replace ',', '.'
        if ([double]::TryParse($clean, [System.Globalization.NumberStyles]::Float, [System.Globalization.CultureInfo]::InvariantCulture, [ref]$v)) { return $v }
    }
    return -1.0
}

function Find-LhmTemps($node, [bool]$inCpu, $list) {
    # walks the LibreHardwareMonitor sensor tree (data.json) and collects processor temperatures
    if ($node -eq $null) { return }
    $here = $inCpu
    if ([string]$node.ImageURL -like '*cpu*') { $here = $true }
    $text = [string]$node.Text
    $degrees = ConvertTo-Degrees ([string]$node.Value)
    if ($degrees -gt 0 -and $degrees -lt 120 -and $text -notmatch 'Distance|TjMax|Limit') {
        if ($here -or $text -match '^CPU') { [void]$list.Add(($text + ': ' + ('{0:N0}' -f $degrees) + ' °C')) }
    }
    foreach ($child in @($node.Children)) { Find-LhmTemps $child $here $list }
}

function Get-LhmHardware($tree, $names, $cpuGroups) {
    # the first level under the root is the computer, the second one is its hardware (processor, video card, ...)
    foreach ($pc in @($tree.Children)) {
        foreach ($hw in @($pc.Children)) {
            [void]$names.Add([string]$hw.Text)
            if ([string]$hw.ImageURL -like '*cpu*') {
                foreach ($g in @($hw.Children)) { [void]$cpuGroups.Add([string]$g.Text) }
            }
        }
    }
}

function Test-PawnDriver {
    if (Get-Service -Name 'PawnIO' -ErrorAction SilentlyContinue) { return $true }
    foreach ($key in @('HKLM:\SYSTEM\CurrentControlSet\Services\PawnIO', 'HKLM:\SOFTWARE\PawnIO')) {
        if (Test-Path -LiteralPath $key) { return $true }
    }
    if (Test-Path -LiteralPath (Join-Path $env:ProgramFiles 'PawnIO')) { return $true }
    return $false
}

function Join-Few($items, [int]$count) {
    $take = @($items | Select-Object -First $count)
    $text = $take -join ', '
    if (@($items).Count -gt $count) { $text += ', ...' }
    return $text
}

$cpuName = ''
foreach ($c in @(Get-WmiObject -Class Win32_Processor)) {
    if (-not $cpuName) { $cpuName = ([string]$c.Name).Trim() }
}

# 1) programs that can read the sensors
$lhmNames = @('LibreHardwareMonitor', 'OpenHardwareMonitor')
$otherNames = @('HWiNFO64', 'HWiNFO32', 'HWMonitor', 'Core Temp', 'CoreTemp', 'AIDA64', 'SpeedFan')
$lhmRunning = @()
$otherRunning = @()
foreach ($p in @(Get-Process)) {
    $n = [string]$p.ProcessName
    if ($lhmNames -contains $n) { $lhmRunning += $n }
    elseif ($otherNames -contains $n) { $otherRunning += $n }
}
$lhmRunning = @($lhmRunning | Sort-Object -Unique)
$otherRunning = @($otherRunning | Sort-Object -Unique)

# 2) LibreHardwareMonitor / OpenHardwareMonitor data through WMI
$wmiSeen = $false
$wmiTemps = New-Object System.Collections.ArrayList
foreach ($ns in @('root\LibreHardwareMonitor', 'root\OpenHardwareMonitor')) {
    $sensors = $null
    try { $sensors = @(Get-WmiObject -Namespace $ns -Class Sensor -ErrorAction Stop) } catch { $sensors = $null }
    if ($sensors -ne $null) {
        $wmiSeen = $true
        foreach ($s in $sensors) {
            if ($s.Value -eq $null) { continue }
            if ($s.SensorType -eq 'Temperature' -and [string]$s.Identifier -like '*cpu*' -and [string]$s.Name -notmatch 'Distance|TjMax') {
                [void]$wmiTemps.Add(([string]$s.Name + ': ' + ('{0:N0}' -f [double]$s.Value) + ' °C'))
            }
        }
    }
}

# 3) LibreHardwareMonitor remote web server
$webOpen = $false
$webTemps = New-Object System.Collections.ArrayList
$webHardware = New-Object System.Collections.ArrayList
$webCpuGroups = New-Object System.Collections.ArrayList
try {
    $request = [System.Net.HttpWebRequest]::Create('http://127.0.0.1:8085/data.json')
    $request.Timeout = 2000
    $request.ReadWriteTimeout = 2000
    $request.Proxy = $null
    $response = $request.GetResponse()
    $body = ''
    try {
        $reader = New-Object System.IO.StreamReader($response.GetResponseStream(), [System.Text.Encoding]::UTF8)
        $body = $reader.ReadToEnd()
        $reader.Close()
    } finally { $response.Close() }
    $webOpen = $true
    if ($body.Length -gt 2 -and $body.Length -lt 1500000) {
        $tree = $body | ConvertFrom-Json
        Find-LhmTemps $tree $false $webTemps
        Get-LhmHardware $tree $webHardware $webCpuGroups
    }
} catch {}

# 4) the thermal zones that Windows itself reports (usually the motherboard, not the processor)
$zones = New-Object System.Collections.ArrayList
foreach ($z in @(Get-WmiObject -Class Win32_PerfFormattedData_Counters_ThermalZoneInformation)) {
    $celsius = [double]$z.Temperature - 273.15
    if ($celsius -gt -50 -and $celsius -lt 150) { [void]$zones.Add(([string]$z.Name + ': ' + ('{0:N0}' -f $celsius) + ' °C')) }
}
$acpi = New-Object System.Collections.ArrayList
if ($isAdmin) {
    foreach ($z in @(Get-WmiObject -Namespace 'root\wmi' -Class MSAcpi_ThermalZoneTemperature)) {
        $celsius = [double]$z.CurrentTemperature / 10 - 273.15
        if ($celsius -gt -50 -and $celsius -lt 150) { [void]$acpi.Add(([string]$z.InstanceName + ': ' + ('{0:N0}' -f $celsius) + ' °C')) }
    }
}

# 5) the sensor that the widget installed itself, and the driver it needs
$pawn = Test-PawnDriver
$ownInstalled = $false
$ownWeb = ''
if ($sensorDir) {
    $ownInstalled = Test-Path -LiteralPath (Join-Path $sensorDir 'LibreHardwareMonitor.exe')
    if ($ownInstalled) {
        $cfg = Join-Path $sensorDir 'LibreHardwareMonitor.config'
        if (Test-Path -LiteralPath $cfg) {
            try {
                $xmlDoc = New-Object System.Xml.XmlDocument
                $xmlDoc.Load($cfg)
                $item = $xmlDoc.SelectSingleNode("/configuration/appSettings/add[@key='runWebServerMenuItem']")
                if ($item -ne $null -and $item.GetAttribute('value') -eq 'true') { $ownWeb = 'on' } else { $ownWeb = 'off' }
            } catch { $ownWeb = 'bad' }
        } else { $ownWeb = 'none' }
    }
}

$lines = New-Object System.Collections.ArrayList
[void]$lines.Add('Датчик температуры процессора')
if ($cpuName) { [void]$lines.Add('Процессор: ' + $cpuName) }
if ($isAdmin) { [void]$lines.Add('Виджет запущен с правами администратора.') } else { [void]$lines.Add('Виджет запущен в обычном режиме.') }
if ($shown -gt 0 -and $shownApprox) { [void]$lines.Add(('Сейчас в виджете: ~{0:N0} °C (приблизительно, по тепловой зоне Windows).' -f $shown)) }
elseif ($shown -gt 0) { [void]$lines.Add(('Сейчас в виджете: {0:N0} °C.' -f $shown)) }
else { [void]$lines.Add('Сейчас виджет температуру процессора не показывает.') }
[void]$lines.Add('')
[void]$lines.Add('Что найдено на этом компьютере:')

if ($lhmRunning.Count -gt 0) { [void]$lines.Add('  • Программа-датчик: ' + ($lhmRunning -join ', ') + ' запущена.') }
else { [void]$lines.Add('  • LibreHardwareMonitor и OpenHardwareMonitor не запущены.') }
if ($otherRunning.Count -gt 0) { [void]$lines.Add('  • Другие мониторы: ' + ($otherRunning -join ', ') + ' (виджет напрямую их данные не читает).') }

if (-not $wmiSeen) { [void]$lines.Add('  • Данные через WMI: нет.') }
elseif ($wmiTemps.Count -gt 0) { [void]$lines.Add('  • Данные через WMI: есть, температура процессора: ' + (Join-Few $wmiTemps 3) + '.') }
else { [void]$lines.Add('  • Данные через WMI: есть, но температуры процессора среди них нет.') }

if (-not $webOpen) { [void]$lines.Add('  • Веб-сервер LibreHardwareMonitor (127.0.0.1:8085): не отвечает.') }
elseif ($webTemps.Count -gt 0) { [void]$lines.Add('  • Веб-сервер LibreHardwareMonitor (127.0.0.1:8085): отвечает, температура процессора: ' + (Join-Few $webTemps 3) + '.') }
else { [void]$lines.Add('  • Веб-сервер (127.0.0.1:8085) отвечает, но температуры процессора в его данных нет.') }

if ($zones.Count -gt 0) { [void]$lines.Add('  • Тепловые зоны Windows: ' + (Join-Few $zones 3) + '. Обычно это материнская плата, а не процессор.') }
else { [void]$lines.Add('  • Тепловые зоны Windows: не найдены.') }
if ($webOpen -and $webHardware.Count -gt 0) {
    [void]$lines.Add('  • Оборудование в данных датчика: ' + (Join-Few $webHardware 6) + '.')
    if ($webCpuGroups.Count -gt 0) { [void]$lines.Add('  • Разделы процессора в этих данных: ' + (Join-Few $webCpuGroups 8) + '.') }
}
if ($pawn) { [void]$lines.Add('  • Драйвер PawnIO: найден.') } else { [void]$lines.Add('  • Драйвер PawnIO: не найден.') }
if ($ownInstalled) {
    $webText = 'настроек датчика нет'
    if ($ownWeb -eq 'on') { $webText = 'веб-сервер в его настройках включён' }
    elseif ($ownWeb -eq 'off') { $webText = 'веб-сервер в его настройках выключен' }
    elseif ($ownWeb -eq 'bad') { $webText = 'файл его настроек не читается' }
    [void]$lines.Add('  • Датчик, который поставил виджет: установлен, ' + $webText + '.')
}
if ($isAdmin) {
    if ($acpi.Count -gt 0) { [void]$lines.Add('  • Датчики ACPI: ' + (Join-Few $acpi 3) + '. Эти значения у многих плат неточные.') }
    else { [void]$lines.Add('  • Датчики ACPI: не найдены.') }
}
[void]$lines.Add('')

$source = ''
if ($wmiTemps.Count -gt 0) { $source = 'через WMI' }
elseif ($webTemps.Count -gt 0) { $source = 'через веб-сервер' }
$open = $false

if ($source) {
    [void]$lines.Add('Вывод: датчик найден (' + $source + '). Виджет берёт температуру оттуда сам, обновление занимает до нескольких секунд.')
    if ($shown -le 0) { [void]$lines.Add('Если в виджете всё ещё пусто, закройте его и запустите заново.') }
} elseif ($lhmRunning.Count -gt 0) {
    [void]$lines.Add('Вывод: ' + ($lhmRunning -join ', ') + ' запущена, но температуру процессора не отдаёт.')
    if ($webOpen) {
        if (-not $pawn) {
            [void]$lines.Add('Данные датчика идут, но в разделе процессора температуры нет. Почти наверняка причина в драйвере PawnIO: его нет в системе, и без него датчик не может прочитать процессор. Выберите меню, Диагностика ПК, «Включить датчик температуры»: драйвер будет проверен и, с вашего согласия, установлен. Вручную: https://github.com/namazso/PawnIO.Setup/releases')
        } else {
            [void]$lines.Add('Данные датчика идут, драйвер PawnIO есть, но в разделе процессора температуры нет. Попробуйте перезагрузить компьютер (после установки драйверу иногда нужна перезагрузка) и повторите проверку. Если не поможет, пришлите мне этот текст целиком.')
        }
    } elseif ($ownInstalled) {
        if ($ownWeb -eq 'on') {
            [void]$lines.Add('В настройках датчика веб-сервер включён, но он не отвечает. Закройте виджет, подождите 10 секунд, откройте его снова и повторите проверку. Если Windows спросит про брандмауэр, доступ из сети разрешать не нужно.')
        } else {
            [void]$lines.Add('Веб-сервер датчика выключен, а через WMI эта версия данных не отдаёт. Виджет включает веб-сервер сам при запуске датчика: закройте виджет, откройте его снова, подождите 20 секунд и повторите проверку.')
        }
        if (-not $pawn) { [void]$lines.Add('Ещё не найден драйвер PawnIO: без него температуру процессора датчик не прочитает. Его ставит пункт меню «Включить датчик температуры».') }
    } else {
        [void]$lines.Add('Чаще всего так бывает, когда она запущена без прав администратора: без них она не может прочитать датчик. Закройте её и запустите заново через правую кнопку мыши, «Запуск от имени администратора».')
        [void]$lines.Add('Если не поможет: в её меню Options включите Remote web server, Run, и повторите эту проверку.')
        [void]$lines.Add('')
        [void]$lines.Add('Ещё одна частая причина: у новых версий (0.9.5 и выше) читать процессор можно только с драйвером PawnIO, а он ставится отдельно. Пункт меню «Включить датчик температуры» проверит драйвер и, с вашего согласия, поставит его. Вручную: https://github.com/namazso/PawnIO.Setup/releases')
    }
} else {
    if ($otherRunning.Count -gt 0) {
        [void]$lines.Add('Вывод: ' + ($otherRunning -join ', ') + ' запущена, но виджет умеет читать только LibreHardwareMonitor и OpenHardwareMonitor.')
    } else {
        [void]$lines.Add('Вывод: Windows сама температуру процессора не отдаёт (так бывает на многих ПК), и программы-датчика нет. Права администратора виджету здесь не помогают: нужен датчик.')
    }
    [void]$lines.Add('')
    [void]$lines.Add('Самый простой путь: меню, Диагностика ПК, «Включить датчик температуры». Виджет сам скачает датчик с официальной страницы проекта, поставит нужный драйвер (с вашего согласия) и запустит. Нужен режим «Права администратора».')
    [void]$lines.Add('')
    [void]$lines.Add('Если хотите вручную:')
    [void]$lines.Add('  1. Скачайте LibreHardwareMonitor (бесплатная, с открытым кодом) только со страницы релизов официального проекта на GitHub, взяв последнюю версию. Антивирус иногда ругается на драйвер таких программ, поэтому берите только официальную версию.')
    [void]$lines.Add('  2. Распакуйте архив в любую папку и запустите LibreHardwareMonitor.exe «от имени администратора» (правая кнопка мыши). Права администратора нужны самой программе, чтобы читать датчик.')
    [void]$lines.Add('  3. В её меню Options включите Run On Windows Startup и Start Minimized, чтобы она сама стартовала свёрнутой.')
    [void]$lines.Add('  4. Новым версиям (0.9.5 и выше) нужен ещё драйвер PawnIO: https://github.com/namazso/PawnIO.Setup/releases (файл PawnIO_setup.exe).')
    [void]$lines.Add('  5. Через несколько секунд температура появится в виджете. Если нет: Options, Remote web server, Run, и повторите эту проверку.')
    $open = $true
}

New-Object PSObject -Property @{
    Text = ($lines -join "`r`n")
    Open = $open
    Found = [bool]$source
}
