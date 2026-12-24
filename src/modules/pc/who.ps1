$ErrorActionPreference = 'SilentlyContinue'
$arg = $NeonArg
$isAdmin = $false
if ($arg -ne $null) { try { $isAdmin = [bool]$arg.Admin } catch {} }

function Test-Public([string]$address) {
    # only addresses outside the home network count as "the internet"
    if (-not $address) { return $false }
    if ($address -match '^(127\.|10\.|192\.168\.|169\.254\.|0\.0\.0\.0|22[4-9]\.|23\d\.|255\.)') { return $false }
    if ($address -match '^172\.(1[6-9]|2\d|3[01])\.') { return $false }
    if ($address -eq '::' -or $address -eq '::1' -or $address -match '^(fe80|fc|fd|ff)') { return $false }
    return $true
}

function Get-NicRate {
    # bytes per second received and sent by the busiest network adapter
    $best = $null
    foreach ($nic in @(Get-WmiObject -Class Win32_PerfFormattedData_Tcpip_NetworkInterface)) {
        $total = [double]$nic.BytesReceivedPersec + [double]$nic.BytesSentPersec
        if ($best -eq $null -or $total -gt $best.Total) {
            $best = New-Object PSObject -Property @{ Name = [string]$nic.Name; Down = [double]$nic.BytesReceivedPersec; Up = [double]$nic.BytesSentPersec; Total = $total }
        }
    }
    return $best
}

function Read-Io {
    # everything a program has moved through its input and output since it started
    $io = @{}
    foreach ($item in @(Get-WmiObject -Class Win32_Process)) {
        $io[[int]$item.ProcessId] = [double]$item.ReadTransferCount + [double]$item.WriteTransferCount + [double]$item.OtherTransferCount
    }
    return $io
}

function Add-To($table, [string]$key, [double]$value) {
    $table[$key] = [double]$table[$key] + $value
}

function Start-EtwTrace {
    # administrator rights: the Windows kernel network trace sees every program
    $dir = Join-Path $env:TEMP ('neonnet_' + [Guid]::NewGuid().ToString('N'))
    try {
        [void](New-Item -ItemType Directory -Path $dir)
        $etl = Join-Path $dir 'net.etl'
        & logman.exe stop NeonNetTrace -ets 2>&1 | Out-Null
        & logman.exe start NeonNetTrace -p Microsoft-Windows-Kernel-Network 0xFFFFFFFFFFFFFFFF 0xFF -o $etl -ets 2>&1 | Out-Null
        if ($LASTEXITCODE -ne 0) {
            Remove-Item -LiteralPath $dir -Recurse -Force
            return $null
        }
        return @{ Dir = $dir; Etl = $etl }
    } catch { return $null }
}

function Stop-EtwTrace($trace) {
    $result = @{ Ok = $false; Down = @{}; Up = @{}; Events = 0 }
    $reader = $null
    try {
        & logman.exe stop NeonNetTrace -ets 2>&1 | Out-Null
        $xml = Join-Path $trace.Dir 'net.xml'
        $quoted = @(('"' + $trace.Etl + '"'), '-of', 'XML', '-o', ('"' + $xml + '"'), '-y')
        $proc = Start-Process -FilePath 'tracerpt.exe' -ArgumentList $quoted -WorkingDirectory $trace.Dir -WindowStyle Hidden -PassThru
        if ($proc -eq $null) { return $result }
        if (-not $proc.WaitForExit(90000)) {
            try { $proc.Kill() } catch {}
            return $result
        }
        if (-not (Test-Path -LiteralPath $xml)) { return $result }

        $options = [System.Text.RegularExpressions.RegexOptions]::Singleline
        $eventRx = New-Object System.Text.RegularExpressions.Regex('<Event[ >].*?</Event>', $options)
        $idRx = New-Object System.Text.RegularExpressions.Regex('<EventID[^>]*>(\d+)</EventID>')
        $pidRx = New-Object System.Text.RegularExpressions.Regex('Name=[''"]PID[''"][^>]*>(\d+)<')
        $sizeRx = New-Object System.Text.RegularExpressions.Regex('Name=[''"]size[''"][^>]*>(\d+)<')
        $sendIds = @(10, 26, 42, 58)
        $recvIds = @(11, 27, 43, 59)
        $watch = [System.Diagnostics.Stopwatch]::StartNew()
        $reader = New-Object System.IO.StreamReader($xml)
        $buffer = New-Object char[] 4194304
        $tail = ''
        $count = 0
        while (($read = $reader.Read($buffer, 0, $buffer.Length)) -gt 0) {
            $text = $tail + [string]::new($buffer, 0, $read)
            $cut = $text.LastIndexOf('</Event>')
            if ($cut -lt 0) { $tail = $text; continue }
            $work = $text.Substring(0, $cut + 8)
            $tail = $text.Substring($cut + 8)
            foreach ($found in $eventRx.Matches($work)) {
                $one = $found.Value
                $idMatch = $idRx.Match($one)
                if (-not $idMatch.Success) { continue }
                $code = [int]$idMatch.Groups[1].Value
                $isSend = ($sendIds -contains $code)
                $isRecv = ($recvIds -contains $code)
                if (-not ($isSend -or $isRecv)) { continue }
                if ($one.Contains('>127.0.0.1<') -or $one.Contains('>::1<')) { continue }
                $pidMatch = $pidRx.Match($one)
                $sizeMatch = $sizeRx.Match($one)
                if (-not ($pidMatch.Success -and $sizeMatch.Success)) { continue }
                $owner = [int]$pidMatch.Groups[1].Value
                $bytes = [double]$sizeMatch.Groups[1].Value
                if ($isSend) { $result.Up[$owner] = [double]$result.Up[$owner] + $bytes }
                else { $result.Down[$owner] = [double]$result.Down[$owner] + $bytes }
                $count++
            }
            if ($watch.Elapsed.TotalSeconds -gt 70) { break }
        }
        $result.Events = $count
        $result.Ok = ($count -gt 0)
    } catch {
    } finally {
        if ($reader -ne $null) { try { $reader.Dispose() } catch {} }
        try { & logman.exe stop NeonNetTrace -ets 2>&1 | Out-Null } catch {}
        try { Remove-Item -LiteralPath $trace.Dir -Recurse -Force } catch {}
    }
    return $result
}

# ----- measure -----
$seconds = 5
$io0 = Read-Io
$trace = $null
if ($isAdmin) { $trace = Start-EtwTrace }
$nics = New-Object System.Collections.ArrayList
for ($i = 0; $i -lt $seconds; $i++) {
    Start-Sleep -Milliseconds 1000
    if ($i -ge 1) {
        $sample = Get-NicRate
        if ($sample -ne $null) { [void]$nics.Add($sample) }
    }
}
$io1 = Read-Io
$etw = $null
if ($trace -ne $null) { $etw = Stop-EtwTrace $trace }

$names = @{}
foreach ($proc in [System.Diagnostics.Process]::GetProcesses()) {
    try { $names[$proc.Id] = $proc.ProcessName } catch {}
    $proc.Dispose()
}
function Get-PidName([int]$id) {
    if ($names.ContainsKey($id)) { return [string]$names[$id] }
    return ('PID ' + $id)
}

$nicDown = -1.0
$nicUp = -1.0
if ($nics.Count -gt 0) {
    $downs = @()
    $ups = @()
    foreach ($sample in $nics) { $downs += $sample.Down; $ups += $sample.Up }
    $nicDown = Get-Mean $downs
    $nicUp = Get-Mean $ups
}
$nicTotal = 0.0
if ($nicDown -ge 0) { $nicTotal = $nicDown + $nicUp }

# programs that hold connections to the internet right now
$connCount = @{}
$remotes = @{}
try {
    foreach ($conn in @(Get-NetTCPConnection -State Established)) {
        $address = [string]$conn.RemoteAddress
        if (Test-Public $address) {
            $name = Get-PidName ([int]$conn.OwningProcess)
            Add-To $connCount $name 1
            if (-not $remotes.ContainsKey($name)) { $remotes[$name] = New-Object System.Collections.ArrayList }
            if (-not $remotes[$name].Contains($address)) { [void]$remotes[$name].Add($address) }
        }
    }
} catch {}

# ----- decide: exact numbers or an estimate -----
$exact = $false
$down = @{}
$up = @{}
if ($etw -ne $null -and $etw.Ok) {
    $etwBytes = 0.0
    foreach ($id in @($etw.Down.Keys)) { Add-To $down (Get-PidName $id) ([double]$etw.Down[$id] / $seconds); $etwBytes += [double]$etw.Down[$id] }
    foreach ($id in @($etw.Up.Keys)) { Add-To $up (Get-PidName $id) ([double]$etw.Up[$id] / $seconds); $etwBytes += [double]$etw.Up[$id] }
    $etwRate = $etwBytes / $seconds
    if ($nicTotal -lt 100KB -or $etwRate -ge (0.25 * $nicTotal)) { $exact = $true }
    else { $down = @{}; $up = @{} }
}

$rows = New-Object System.Collections.ArrayList
if ($exact) {
    $all = @{}
    foreach ($key in @($down.Keys)) { $all[$key] = $true }
    foreach ($key in @($up.Keys)) { $all[$key] = $true }
    foreach ($key in @($all.Keys)) {
        $rowDown = [double]$down[$key]
        $rowUp = [double]$up[$key]
        if (($rowDown + $rowUp) -ge 2KB) {
            [void]$rows.Add((New-Object PSObject -Property @{ Name = [string]$key; Down = $rowDown; Up = $rowUp; Total = ($rowDown + $rowUp); Share = 0.0 }))
        }
    }
} else {
    # an estimate: the busiest programs among those with internet connections, scaled to the adapter total
    $weight = @{}
    foreach ($proc in [System.Diagnostics.Process]::GetProcesses()) {
        try {
            $id = $proc.Id
            $name = [string]$proc.ProcessName
            if ($connCount.ContainsKey($name) -and $io0.ContainsKey($id) -and $io1.ContainsKey($id)) {
                $delta = $io1[$id] - $io0[$id]
                if ($delta -gt 0) { Add-To $weight $name $delta }
            }
        } catch {}
        $proc.Dispose()
    }
    $sum = 0.0
    foreach ($value in $weight.Values) { $sum += [double]$value }
    if ($sum -gt 0) {
        foreach ($key in @($weight.Keys)) {
            $share = [double]$weight[$key] / $sum
            if ($share -ge 0.03) {
                [void]$rows.Add((New-Object PSObject -Property @{ Name = [string]$key; Down = 0.0; Up = 0.0; Total = ($share * $nicTotal); Share = $share }))
            }
        }
    }
}
$sorted = @($rows | Sort-Object -Property Total -Descending | Select-Object -First 5)

# ----- report -----
$lines = New-Object System.Collections.ArrayList
[void]$lines.Add(('Замер около {0} секунд ({1}).' -f $seconds, (Get-Date).ToString('HH:mm')))
if ($nicDown -ge 0) {
    [void]$lines.Add(('Всего по сети сейчас: ↓ {0}/с   ↑ {1}/с' -f (Format-Size $nicDown), (Format-Size $nicUp)))
} else {
    [void]$lines.Add('Общую скорость сети Windows не отдала.')
}
if ($exact) { [void]$lines.Add('Способ: точный замер по программам (трассировка Windows).') }
elseif ($isAdmin) { [void]$lines.Add('Способ: оценка. Точный замер не получился, смотрите журнал ошибок или запустите проверку ещё раз.') }
else { [void]$lines.Add('Способ: оценка. Без прав администратора Windows не показывает трафик по программам.') }
[void]$lines.Add('')

if ($sorted.Count -eq 0) {
    if ($nicTotal -lt 50KB) { [void]$lines.Add('Сейчас сеть почти не занята, заметных загрузок нет.') }
    else { [void]$lines.Add('Программ с заметным интернет-трафиком не найдено. Возможно, нагрузка идёт по локальной сети или это системная служба.') }
} else {
    [void]$lines.Add('Кто использует интернет:')
    $number = 0
    foreach ($row in $sorted) {
        $number++
        $line = ('  {0}. {1}' -f $number, $row.Name)
        if ($exact) { $line += (' ↓ {0}/с  ↑ {1}/с' -f (Format-Size $row.Down), (Format-Size $row.Up)) }
        else { $line += (' около {0:N0}% (примерно {1}/с)' -f ($row.Share * 100), (Format-Size $row.Total)) }
        if ($connCount.ContainsKey($row.Name)) { $line += (' · соединений: ' + [string]$connCount[$row.Name]) }
        [void]$lines.Add($line)
        if ($number -le 3 -and $remotes.ContainsKey($row.Name)) {
            $where = @($remotes[$row.Name] | Select-Object -First 2)
            if ($where.Count -gt 0) { [void]$lines.Add('       адреса: ' + ($where -join ', ')) }
        }
    }
}
[void]$lines.Add('')

$pick = ''
$level = 0
if ($sorted.Count -gt 0) {
    $leader = $sorted[0]
    $verdict = ('Вывод: больше всего сети использует ' + $leader.Name + '.')
    if ($leader.Total -ge 1MB) { $level = 1 }
    $advice = Get-ProcAdvice $leader.Name
    if ($advice) { $verdict += ' ' + $advice }
    [void]$lines.Add($verdict)
    if ($level -ge 1 -and $leader.Total -ge 500KB -and (Test-Closable $leader.Name)) { $pick = [string]$leader.Name }
} elseif ($nicTotal -ge 50KB) {
    [void]$lines.Add('Вывод: сеть занята, но виновника по соединениям определить не удалось.')
} else {
    [void]$lines.Add('Вывод: сейчас сеть свободна.')
}
if (-not $exact -and -not $isAdmin) {
    [void]$lines.Add('Для точных цифр по каждой программе дайте виджету права администратора (правый клик, Права администратора).')
}

New-Object PSObject -Property @{
    Text = ($lines -join "`r`n")
    Culprit = $pick
    Level = $level
}
