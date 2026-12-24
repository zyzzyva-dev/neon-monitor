$ErrorActionPreference = 'SilentlyContinue'
$snap = $NeonArg
$logical = [Math]::Max(1, [int]$env:NUMBER_OF_PROCESSORS)

function Read-Procs {
    $names = @{}
    $mem = @{}
    $cpu = @{}
    foreach ($proc in [System.Diagnostics.Process]::GetProcesses()) {
        try {
            $names[$proc.Id] = $proc.ProcessName
            $mem[$proc.Id] = [double]$proc.WorkingSet64
            $cpu[$proc.Id] = $proc.TotalProcessorTime.TotalSeconds
        } catch {}
        $proc.Dispose()
    }
    $io = @{}
    try {
        foreach ($item in @(Get-WmiObject -Class Win32_Process)) {
            $io[[int]$item.ProcessId] = [double]$item.ReadTransferCount + [double]$item.WriteTransferCount
        }
    } catch {}
    return @{ At = [DateTime]::UtcNow; Names = $names; Mem = $mem; Cpu = $cpu; Io = $io }
}

function Get-Top($table, [double]$divisor, [int]$count) {
    # the biggest entries of a name -> amount table, without the helper processes of this check itself
    $skip = @('idle', 'system idle process', '_total', 'powershell', 'wmiprvse', 'conhost')
    $items = @()
    $sorted = @($table.GetEnumerator() | Sort-Object -Property Value -Descending)
    foreach ($entry in $sorted) {
        if ($items.Count -ge $count) { break }
        if ($skip -contains ([string]$entry.Key).ToLower()) { continue }
        $items += (New-Object PSObject -Property @{ Name = [string]$entry.Key; Value = ([double]$entry.Value / $divisor) })
    }
    return ,$items
}

function Join-Top($items, [int]$count, [string]$kind) {
    $parts = @()
    foreach ($entry in @($items | Select-Object -First $count)) {
        if ($kind -eq 'pct') { $parts += ([string]$entry.Name + ' ' + ('{0:N0}%' -f $entry.Value)) }
        elseif ($kind -eq 'rate') { $parts += ([string]$entry.Name + ' ' + (Format-Size $entry.Value) + '/с') }
        else { $parts += ([string]$entry.Name + ' ' + (Format-Size $entry.Value)) }
    }
    return ($parts -join ', ')
}

# ----- measure: about 5 seconds -----
$first = Read-Procs
$cpuLoad = New-Object System.Collections.ArrayList
$busy = New-Object System.Collections.ArrayList
$queue = New-Object System.Collections.ArrayList
$pages = New-Object System.Collections.ArrayList
$perfs = New-Object System.Collections.ArrayList
for ($i = 0; $i -lt 5; $i++) {
    Start-Sleep -Milliseconds 900
    try {
        $sum = 0.0
        $count = 0
        foreach ($chip in @(Get-WmiObject -Class Win32_Processor)) {
            if ($chip.LoadPercentage -ne $null) { $sum += [double]$chip.LoadPercentage; $count++ }
        }
        if ($count -gt 0) { [void]$cpuLoad.Add($sum / $count) }
    } catch {}
    if ($i -ge 1) {
        try {
            $disk = @(Get-WmiObject -Class Win32_PerfFormattedData_PerfDisk_PhysicalDisk -Filter "Name='_Total'")
            if ($disk.Count -gt 0) {
                [void]$busy.Add([Math]::Min(100.0, [double]$disk[0].PercentDiskTime))
                [void]$queue.Add([double]$disk[0].AvgDiskQueueLength)
            }
        } catch {}
        try {
            $memory = @(Get-WmiObject -Class Win32_PerfFormattedData_PerfOS_Memory)
            if ($memory.Count -gt 0) { [void]$pages.Add([double]$memory[0].PagesInputPersec) }
        } catch {}
        try {
            $total = @(Get-WmiObject -Class Win32_PerfFormattedData_Counters_ProcessorInformation -Filter "Name='_Total'")
            if ($total.Count -gt 0 -and [double]$total[0].PercentProcessorPerformance -gt 0) { [void]$perfs.Add([double]$total[0].PercentProcessorPerformance) }
        } catch {}
    }
}
$last = Read-Procs

$elapsed = ($last.At - $first.At).TotalSeconds
if ($elapsed -lt 0.5) { $elapsed = 0.5 }
$cpuBy = @{}
$ioBy = @{}
$memBy = @{}
foreach ($id in @($last.Cpu.Keys)) {
    if ($first.Cpu.ContainsKey($id) -and $last.Names.ContainsKey($id)) {
        $delta = $last.Cpu[$id] - $first.Cpu[$id]
        if ($delta -gt 0) { $cpuBy[$last.Names[$id]] = [double]$cpuBy[$last.Names[$id]] + $delta }
    }
}
foreach ($id in @($last.Io.Keys)) {
    if ($first.Io.ContainsKey($id) -and $last.Names.ContainsKey($id)) {
        $delta = $last.Io[$id] - $first.Io[$id]
        if ($delta -gt 0) { $ioBy[$last.Names[$id]] = [double]$ioBy[$last.Names[$id]] + $delta }
    }
}
foreach ($id in @($last.Mem.Keys)) {
    if ($last.Names.ContainsKey($id)) { $memBy[$last.Names[$id]] = [double]$memBy[$last.Names[$id]] + $last.Mem[$id] }
}
$topCpu = Get-Top $cpuBy ($elapsed * $logical / 100.0) 3
$topIo = Get-Top $ioBy $elapsed 3
$topMem = Get-Top $memBy 1.0 3

$cpuAvg = Get-Mean $cpuLoad
$cpuMax = Get-Peak $cpuLoad
if ($cpuAvg -lt 0) {
    $guess = 0.0
    foreach ($entry in @($topCpu)) { $guess += $entry.Value }
    $cpuAvg = [Math]::Min(100.0, $guess)
    $cpuMax = $cpuAvg
}
$busyAvg = Get-Mean $busy
$queueAvg = Get-Mean $queue
$pagesAvg = Get-Mean $pages
$perfAvg = Get-Mean $perfs

$os = $null
$memTotal = 0.0
$memUsed = 0.0
$memPct = -1.0
$uptimeDays = -1.0
try {
    $os = @(Get-WmiObject -Class Win32_OperatingSystem)[0]
    if ($os -ne $null) {
        $memTotal = [double]$os.TotalVisibleMemorySize * 1KB
        $memUsed = $memTotal - ([double]$os.FreePhysicalMemory * 1KB)
        if ($memTotal -gt 0) { $memPct = 100.0 * $memUsed / $memTotal }
        $boot = [System.Management.ManagementDateTimeConverter]::ToDateTime([string]$os.LastBootUpTime)
        $uptimeDays = ((Get-Date) - $boot).TotalDays
    }
} catch {}

$sysKind = ''
try {
    $letter = $env:SystemDrive.Substring(0, 1)
    $part = Get-Partition -DriveLetter $letter
    $found = @(Get-PhysicalDisk | Where-Object { [string]$_.DeviceId -eq [string]$part.DiskNumber })
    if ($found.Count -gt 0) {
        if ([string]$found[0].MediaType -eq 'HDD') { $sysKind = 'HDD' }
        elseif ([string]$found[0].MediaType -eq 'SSD' -or [string]$found[0].BusType -eq 'NVMe') { $sysKind = 'SSD' }
    }
} catch {}

$cpuTemp = -1.0
$approx = $false
$gpuTemp = -1.0
$gpuLoad = -1.0
if ($snap -ne $null) {
    try {
        $cpuTemp = [double]$snap.CpuTemp
        $approx = [bool]$snap.CpuApprox
        $gpuTemp = [double]$snap.GpuTemp
        $gpuLoad = [double]$snap.GpuLoad
    } catch {}
}

# ----- reasoning -----
$findings = New-Object System.Collections.ArrayList
function Add-Finding([int]$level, [string]$short, [string]$text, [string]$culprit) {
    [void]$findings.Add((New-Object PSObject -Property @{ Level = $level; Short = $short; Text = $text; Culprit = $culprit; Order = $findings.Count }))
}

# 1) disk
if ($busyAvg -ge 85 -or ($busyAvg -ge 60 -and $queueAvg -ge 3)) {
    $level = 1
    if ($busyAvg -ge 95) { $level = 2 }
    $text = ('Диск занят на {0:N0}%: программы ждут чтения и записи, поэтому всё подтормаживает.' -f $busyAvg)
    if ($sysKind -eq 'HDD') { $text += ' Система стоит на HDD, и это самая частая причина тормозов. Перенос Windows на SSD заметно ускорит ПК.' }
    $culprit = ''
    if (@($topIo).Count -gt 0 -and $topIo[0].Value -ge 3MB) {
        $text += (' Больше всех обменивается данными: ' + $topIo[0].Name + ' (' + (Format-Size $topIo[0].Value) + '/с).')
        $advice = Get-ProcAdvice $topIo[0].Name
        if ($advice) { $text += ' ' + $advice }
        if (Test-Closable $topIo[0].Name) { $culprit = $topIo[0].Name }
    }
    Add-Finding $level 'перегружен диск' $text $culprit
}

# 2) memory
if ($memPct -ge 85) {
    $level = 1
    if ($memPct -ge 93) { $level = 2 }
    $text = ('Оперативная память занята на {0:N0}% ({1} из {2}). Когда она кончается, Windows сбрасывает данные на диск, и всё замедляется.' -f $memPct, (Format-Size $memUsed), (Format-Size $memTotal))
    if ($pagesAvg -ge 300) { $text += ' Прямо сейчас идёт активная подкачка с диска.'; $level = 2 }
    if (@($topMem).Count -gt 0) { $text += (' Больше всего занимают: ' + (Join-Top $topMem 3 'size') + '.') }
    $culprit = ''
    if (@($topMem).Count -gt 0) {
        $advice = Get-ProcAdvice $topMem[0].Name
        if ($advice) { $text += ' ' + $advice }
        if ($topMem[0].Value -ge 1GB -and (Test-Closable $topMem[0].Name)) { $culprit = $topMem[0].Name }
    }
    Add-Finding $level 'не хватает памяти' $text $culprit
}

# 3) processor
$hog = $null
if (@($topCpu).Count -gt 0) { $hog = $topCpu[0] }
if ($cpuAvg -ge 85) {
    $text = ('Процессор занят на {0:N0}% (пик {1:N0}%).' -f $cpuAvg, $cpuMax)
    if (@($topCpu).Count -gt 0) { $text += (' Больше всего берут: ' + (Join-Top $topCpu 3 'pct') + '.') }
    $culprit = ''
    if ($hog -ne $null) {
        $advice = Get-ProcAdvice $hog.Name
        if ($advice) { $text += ' ' + $advice }
        if ($hog.Value -ge 30 -and (Test-Closable $hog.Name)) { $culprit = $hog.Name }
    }
    Add-Finding 2 'перегружен процессор' $text $culprit
} elseif ($hog -ne $null -and $hog.Value -ge 35) {
    $text = ('Программа ' + $hog.Name + ' занимает ' + ('{0:N0}' -f $hog.Value) + '% мощности процессора.')
    $advice = Get-ProcAdvice $hog.Name
    if ($advice) { $text += ' ' + $advice }
    $culprit = ''
    if (Test-Closable $hog.Name) { $culprit = $hog.Name }
    Add-Finding 1 ('много ресурсов берёт ' + $hog.Name) $text $culprit
}

# 4) heat and lowered frequency
$tilde = ''
if ($approx) { $tilde = '~' }
if ($cpuTemp -ge 88 -or ($cpuTemp -ge 80 -and $cpuAvg -ge 50)) {
    $level = 1
    if ($cpuTemp -ge 88) { $level = 2 }
    $text = ('Процессор горячий: {0}{1:N0} °C. При перегреве он снижает частоту (троттлинг) и работает медленнее.' -f $tilde, $cpuTemp)
    if ($perfAvg -gt 0 -and $perfAvg -lt 60 -and $cpuAvg -ge 50) { $text += (' Сейчас он работает на {0:N0}% от максимальной частоты: похоже на сброс из-за нагрева.' -f $perfAvg) }
    $text += ' Проверьте кулер и обдув корпуса, уберите пыль, при необходимости замените термопасту.'
    Add-Finding $level 'перегрев процессора' $text ''
}
if ($gpuTemp -ge 83) {
    $level = 1
    if ($gpuTemp -ge 88) { $level = 2 }
    Add-Finding $level 'перегрев видеокарты' (('Видеокарта горячая: {0:N0} °C. При такой температуре она снижает частоту. Проверьте обдув корпуса и кулеры, уберите пыль.' -f $gpuTemp)) ''
}

# 5) power plan
try {
    $plan = (powercfg /getactivescheme | Out-String)
    if ($plan -match 'a1841308-3541-4fab-bc81-f71556f20b4a') {
        Add-Finding 1 'включена экономия энергии' 'Включена схема питания «Экономия энергии»: процессор работает вполсилы. Выберите «Сбалансированная» или «Высокая производительность» (Параметры, Система, Питание).' ''
    }
} catch {}

# 6) free space on the system drive
try {
    $root = New-Object System.IO.DriveInfo($env:SystemDrive)
    if ($root.IsReady -and $root.TotalSize -gt 0) {
        $freeGb = [double]$root.TotalFreeSpace / 1GB
        $freePct = 100.0 * [double]$root.TotalFreeSpace / [double]$root.TotalSize
        if ($freeGb -lt 20 -or $freePct -lt 10) {
            $level = 1
            if ($freeGb -lt 10 -or $freePct -lt 5) { $level = 2 }
            Add-Finding $level 'мало места на системном диске' (('На системном диске {0} свободно всего {1:N0} ГБ. Когда место кончается, Windows тормозит. Освободите место: Neon Tools, очистка.' -f $env:SystemDrive, $freeGb)) ''
        }
    }
} catch {}

# 7) long uptime
if ($uptimeDays -ge 7) {
    Add-Finding 1 'давно не было перезагрузки' (('Компьютер работает без перезагрузки {0:N0} дн. Перезагрузка очищает память и закрывает зависшие процессы. Нужна именно «Перезагрузка»: «Завершение работы» в Windows 10 и 11 может сохранять состояние.' -f $uptimeDays)) ''
}

# 8) a note, not a problem
if ($gpuLoad -ge 95) {
    Add-Finding 0 '' (('Видеокарта загружена на {0:N0}%. Если вы сейчас не играете и не рендерите, проверьте браузер и фоновые программы.' -f $gpuLoad)) ''
}

# ----- report -----
$sorted = @($findings | Sort-Object -Property @{ Expression = 'Level'; Descending = $true }, @{ Expression = 'Order'; Descending = $false })
$lines = New-Object System.Collections.ArrayList
[void]$lines.Add(('Проверка заняла около 5 секунд ({0}). Это снимок текущего момента.' -f (Get-Date).ToString('HH:mm')))
[void]$lines.Add('')

$cpuLine = ('Процессор: {0:N0}% (пик {1:N0}%)' -f $cpuAvg, $cpuMax)
if ($cpuTemp -ge 0) { $cpuLine += (' · {0}{1:N0} °C' -f $tilde, $cpuTemp) }
[void]$lines.Add($cpuLine)
if ($memPct -ge 0) { [void]$lines.Add(('Память: {0:N0}% ({1} из {2})' -f $memPct, (Format-Size $memUsed), (Format-Size $memTotal))) }
if ($busyAvg -ge 0) {
    $diskLine = ('Диск: занят на {0:N0}%' -f $busyAvg)
    if ($sysKind) { $diskLine += (', системный диск ' + $sysKind) }
    [void]$lines.Add($diskLine)
}
if ($gpuLoad -ge 0 -or $gpuTemp -ge 0) {
    $gpuLine = 'Видеокарта:'
    if ($gpuLoad -ge 0) { $gpuLine += (' {0:N0}%' -f $gpuLoad) }
    if ($gpuTemp -ge 0) { $gpuLine += (' · {0:N0} °C' -f $gpuTemp) }
    [void]$lines.Add($gpuLine)
}
if ($uptimeDays -ge 0) { [void]$lines.Add(('Без перезагрузки: {0:N1} дн.' -f $uptimeDays)) }
[void]$lines.Add('')

if ($sorted.Count -eq 0) {
    [void]$lines.Add('Явных причин тормозов не найдено.')
} else {
    [void]$lines.Add('Что нашлось:')
    foreach ($item in $sorted) {
        $mark = 'Заметка'
        if ($item.Level -ge 2) { $mark = 'ВАЖНО' }
        elseif ($item.Level -eq 1) { $mark = 'Стоит учесть' }
        [void]$lines.Add(('  • ' + $mark + ': ' + [string]$item.Text))
    }
}
[void]$lines.Add('')
if (@($topCpu).Count -gt 0) { [void]$lines.Add('Больше всего процессора: ' + (Join-Top $topCpu 3 'pct')) }
if (@($topMem).Count -gt 0) { [void]$lines.Add('Больше всего памяти: ' + (Join-Top $topMem 3 'size')) }
if (@($topIo).Count -gt 0 -and $topIo[0].Value -ge 1MB) { [void]$lines.Add('Больше всего обмена данными: ' + (Join-Top $topIo 3 'rate')) }
[void]$lines.Add('')

$serious = @($sorted | Where-Object { $_.Level -ge 1 })
if ($serious.Count -ge 2) { [void]$lines.Add('Вывод: главные причины: ' + [string]$serious[0].Short + '; ' + [string]$serious[1].Short + '.') }
elseif ($serious.Count -eq 1) { [void]$lines.Add('Вывод: главная причина: ' + [string]$serious[0].Short + '.') }
else { [void]$lines.Add('Вывод: сейчас перегрузки нет. Если ПК тормозит эпизодами, запустите проверку именно в момент тормозов. Если тормозит одна программа, обновите или перезапустите её.') }

$pick = ''
foreach ($item in $serious) {
    if ($pick -eq '' -and $item.Culprit) { $pick = [string]$item.Culprit }
}
$top = 0
if ($serious.Count -gt 0) { $top = [int]$serious[0].Level }

New-Object PSObject -Property @{
    Text = ($lines -join "`r`n")
    Culprit = $pick
    Level = $top
}
