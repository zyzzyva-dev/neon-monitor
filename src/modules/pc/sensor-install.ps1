$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
$arg = $NeonArg
$folder = ''
if ($arg -ne $null) { $folder = [string]$arg.Folder }

$lhmApi = 'https://api.github.com/repos/LibreHardwareMonitor/LibreHardwareMonitor/releases/latest'
$lhmDirect = 'https://github.com/LibreHardwareMonitor/LibreHardwareMonitor/releases/latest/download/LibreHardwareMonitor.zip'
$lhmPrefix = 'https://github.com/LibreHardwareMonitor/LibreHardwareMonitor/releases/download/'
$pawnUrl = 'https://github.com/namazso/PawnIO.Setup/releases/latest/download/PawnIO_setup.exe'

function Get-Bytes([string]$url, [int]$maxBytes, [string]$accept) {
    # downloads into memory (never into a folder that ordinary programs can write to), with time limits
    $req = [System.Net.HttpWebRequest]::Create($url)
    $req.UserAgent = 'NeonMonitor'
    $req.Timeout = 30000
    $req.ReadWriteTimeout = 30000
    $req.AllowAutoRedirect = $true
    if ($accept) { $req.Accept = $accept }
    $resp = $req.GetResponse()
    try {
        $in = $resp.GetResponseStream()
        $mem = New-Object System.IO.MemoryStream
        $buf = New-Object byte[] 65536
        while (($n = $in.Read($buf, 0, $buf.Length)) -gt 0) {
            $mem.Write($buf, 0, $n)
            if ($mem.Length -gt $maxBytes) { throw 'файл слишком большой' }
        }
        return , $mem.ToArray()
    } finally { $resp.Close() }
}

function Test-PawnIo {
    try { if (Get-Service -Name 'PawnIO' -ErrorAction SilentlyContinue) { return $true } } catch {}
    foreach ($key in @('HKLM:\SYSTEM\CurrentControlSet\Services\PawnIO', 'HKLM:\SOFTWARE\PawnIO')) {
        try { if (Test-Path -LiteralPath $key) { return $true } } catch {}
    }
    try { if (Test-Path -LiteralPath (Join-Path $env:ProgramFiles 'PawnIO')) { return $true } } catch {}
    return $false
}

function Get-FileSha256([byte[]]$data) {
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try { return ([BitConverter]::ToString($sha.ComputeHash($data))).Replace('-', '').ToLowerInvariant() }
    finally { $sha.Dispose() }
}

function Expand-Sensor([byte[]]$bytes, [string]$stage) {
    Add-Type -AssemblyName System.IO.Compression
    $mem = New-Object System.IO.MemoryStream(, $bytes)
    $zip = New-Object System.IO.Compression.ZipArchive($mem, [System.IO.Compression.ZipArchiveMode]::Read)
    try {
        $prefix = $null
        foreach ($e in $zip.Entries) {
            $full = ([string]$e.FullName).Replace('\', '/')
            if ($full -imatch '(^|/)LibreHardwareMonitor\.exe$') {
                $prefix = $full.Substring(0, $full.Length - 'LibreHardwareMonitor.exe'.Length)
                break
            }
        }
        if ($prefix -eq $null) { throw 'в архиве нет файла LibreHardwareMonitor.exe' }
        $stageFull = [System.IO.Path]::GetFullPath($stage).TrimEnd('\') + '\'
        $total = 0L
        $count = 0
        foreach ($e in $zip.Entries) {
            $name = ([string]$e.FullName).Replace('\', '/')
            if ($name.EndsWith('/')) { continue }
            if (-not $name.StartsWith($prefix, [System.StringComparison]::OrdinalIgnoreCase)) { continue }
            $relative = $name.Substring($prefix.Length).Replace('/', '\')
            if (-not $relative) { continue }
            $count++
            $total += [long]$e.Length
            if ($count -gt 400 -or $total -gt 157286400) { throw 'архив слишком большой' }
            $target = [System.IO.Path]::GetFullPath((Join-Path $stage $relative))
            if (-not $target.StartsWith($stageFull, [System.StringComparison]::OrdinalIgnoreCase)) { throw 'в архиве небезопасный путь к файлу' }
            $dir = [System.IO.Path]::GetDirectoryName($target)
            if (-not (Test-Path -LiteralPath $dir)) { [void](New-Item -ItemType Directory -Path $dir -Force) }
            $in = $e.Open()
            try {
                $out = [System.IO.File]::Create($target)
                try { $in.CopyTo($out) } finally { $out.Close() }
            } finally { $in.Close() }
        }
    } finally {
        $zip.Dispose()
        $mem.Dispose()
    }
}

function New-Result([bool]$ok, [string]$text, [string]$detail, [bool]$reboot) {
    return (New-Object PSObject -Property @{ Ok = $ok; Text = $text; Detail = $detail; Reboot = $reboot })
}

$lines = New-Object System.Collections.ArrayList
$reboot = $false
try {
    # the target is always ...\Program Files\NeonMonitor\sensor: a folder that ordinary programs cannot change
    $root = [System.IO.Path]::GetFullPath((Join-Path $env:ProgramFiles 'NeonMonitor')).TrimEnd('\')
    if (-not $folder) { throw 'не задана папка установки' }
    $folder = [System.IO.Path]::GetFullPath($folder).TrimEnd('\')
    if ($folder -ine ($root + '\sensor')) { throw 'неожиданная папка установки' }
    $principal = New-Object System.Security.Principal.WindowsPrincipal([System.Security.Principal.WindowsIdentity]::GetCurrent())
    if (-not $principal.IsInRole([System.Security.Principal.WindowsBuiltInRole]::Administrator)) { throw 'нужны права администратора' }
    [System.Net.ServicePointManager]::SecurityProtocol = [System.Net.SecurityProtocolType]::Tls12
    if (-not (Test-Path -LiteralPath $root)) { [void](New-Item -ItemType Directory -Path $root -Force) }

    # 1) the sensor program
    $exePath = Join-Path $folder 'LibreHardwareMonitor.exe'
    $version = ''
    if (Test-Path -LiteralPath $exePath) {
        [void]$lines.Add('• LibreHardwareMonitor: уже был установлен.')
    } else {
        $url = ''
        $digest = ''
        $names = ''
        $release = $null
        try {
            $json = [System.Text.Encoding]::UTF8.GetString((Get-Bytes $lhmApi 3000000 'application/vnd.github+json'))
            $release = $json | ConvertFrom-Json
        } catch { $release = $null }
        if ($release -ne $null) {
            $version = [string]$release.tag_name
            $assets = @($release.assets | Where-Object { [string]$_.name -like '*.zip' })
            $names = (@($assets | ForEach-Object { [string]$_.name })) -join ', '
            $pick = $null
            foreach ($a in $assets) { if (-not $pick -and [string]$a.name -match '(?i)net472') { $pick = $a } }
            foreach ($a in $assets) { if (-not $pick -and [string]$a.name -ieq 'LibreHardwareMonitor.zip') { $pick = $a } }
            foreach ($a in $assets) { if (-not $pick -and [string]$a.name -notmatch '(?i)net[ ._-]?\d') { $pick = $a } }
            if ($pick -eq $null) { throw ('в релизе нет подходящего архива (есть: ' + $names + ')') }
            $url = [string]$pick.browser_download_url
            $digest = [string]$pick.digest
        } else {
            # the GitHub list did not answer (for example, too many requests): the fixed address of the latest release
            $url = $lhmDirect
        }
        if (-not ($url.StartsWith($lhmPrefix, [System.StringComparison]::OrdinalIgnoreCase) -or $url -ieq $lhmDirect)) { throw 'адрес загрузки не с официальной страницы проекта' }
        $bytes = Get-Bytes $url 60000000 ''
        if ($bytes.Length -lt 200000) { throw 'скачанный файл слишком маленький' }
        $m = [regex]::Match($digest, '^sha256:([0-9a-fA-F]{64})$')
        if ($m.Success -and (Get-FileSha256 $bytes) -ne $m.Groups[1].Value.ToLowerInvariant()) { throw 'контрольная сумма скачанного файла не совпала' }

        $stage = $folder + '.tmp'
        if (Test-Path -LiteralPath $stage) { Remove-Item -LiteralPath $stage -Recurse -Force }
        [void](New-Item -ItemType Directory -Path $stage -Force)
        try {
            Expand-Sensor $bytes $stage
            if (-not (Test-Path -LiteralPath (Join-Path $stage 'LibreHardwareMonitor.exe'))) { throw 'файл программы пропал после распаковки (возможно, его удалил антивирус)' }
            # the program starts minimized to the tray and serves its data on this computer (the widget reads http://127.0.0.1:8085/data.json)
            $config = Join-Path $stage 'LibreHardwareMonitor.config'
            if (-not (Test-Path -LiteralPath $config)) {
                $xml = '<?xml version="1.0" encoding="utf-8"?>' + "`r`n" +
                    '<configuration>' + "`r`n" +
                    '  <appSettings>' + "`r`n" +
                    '    <add key="startMinMenuItem" value="true" />' + "`r`n" +
                    '    <add key="minTrayMenuItem" value="true" />' + "`r`n" +
                    '    <add key="runWebServerMenuItem" value="true" />' + "`r`n" +
                    '    <add key="listenerPort" value="8085" />' + "`r`n" +
                    '  </appSettings>' + "`r`n" +
                    '</configuration>' + "`r`n"
                [System.IO.File]::WriteAllText($config, $xml, (New-Object System.Text.UTF8Encoding($false)))
            }
            if (Test-Path -LiteralPath $folder) { Remove-Item -LiteralPath $folder -Recurse -Force }
            $moved = $false
            for ($attempt = 0; $attempt -lt 4 -and -not $moved; $attempt++) {
                try { Move-Item -LiteralPath $stage -Destination $folder; $moved = $true }
                catch { Start-Sleep -Seconds 1 }
            }
            if (-not $moved) { throw 'не удалось переместить файлы в папку установки' }
        } finally {
            if (Test-Path -LiteralPath $stage) { try { Remove-Item -LiteralPath $stage -Recurse -Force } catch {} }
        }
        if (-not (Test-Path -LiteralPath $exePath)) { throw 'файл программы пропал после установки (возможно, его удалил антивирус)' }
        $label = 'LibreHardwareMonitor'
        if ($version) { $label += ' ' + $version }
        [void]$lines.Add('• ' + $label + ': установлен в «' + $folder + '».')
    }

    # 2) the driver that the program needs to read the processor sensor
    $pawnProblem = ''
    if (Test-PawnIo) {
        [void]$lines.Add('• Драйвер PawnIO: уже был установлен.')
    } else {
        $setupDir = $root + '\setup'
        try {
            if (-not (Test-Path -LiteralPath $setupDir)) { [void](New-Item -ItemType Directory -Path $setupDir -Force) }
            $setupExe = Join-Path $setupDir 'PawnIO_setup.exe'
            [System.IO.File]::WriteAllBytes($setupExe, (Get-Bytes $pawnUrl 40000000 ''))
            $sig = Get-AuthenticodeSignature -LiteralPath $setupExe
            if ([string]$sig.Status -ne 'Valid') { throw ('у установщика драйвера нет действительной цифровой подписи (' + [string]$sig.Status + '), поэтому я его не запускал') }
            $signer = ''
            try { $signer = [string]$sig.SignerCertificate.Subject } catch {}
            $proc = Start-Process -FilePath $setupExe -ArgumentList '-install', '-silent' -PassThru -WindowStyle Hidden
            if (-not $proc.WaitForExit(150000)) {
                try { $proc.Kill() } catch {}
                throw 'установщик драйвера не завершился за 2,5 минуты'
            }
            $code = [int]$proc.ExitCode
            if ($code -eq 3010) { $reboot = $true }
            elseif ($code -ne 0) { throw ('установщик драйвера вернул код ' + $code) }
            if (Test-PawnIo) {
                $note = '• Драйвер PawnIO: установлен.'
                if ($signer) { $note += ' Подпись установщика: ' + $signer + '.' }
                [void]$lines.Add($note)
            } elseif ($reboot) {
                [void]$lines.Add('• Драйвер PawnIO: установлен, Windows просит перезагрузку.')
            } else {
                throw 'установщик завершился, но драйвер в системе не найден'
            }
        } catch {
            $pawnProblem = $_.Exception.Message
            [void]$lines.Add('• Драйвер PawnIO не установился: ' + $pawnProblem + '.')
        } finally {
            if ((Test-Path -LiteralPath $setupDir) -and $setupDir -ieq ($root + '\setup')) { try { Remove-Item -LiteralPath $setupDir -Recurse -Force } catch {} }
        }
    }

    $text = ''
    if ($pawnProblem) {
        $text = "Датчик скачан, но без драйвера он не прочитает температуру процессора.`n`n" + ($lines -join "`n") +
            "`n`nДрайвер PawnIO можно поставить вручную со страницы https://github.com/namazso/PawnIO.Setup/releases (файл PawnIO_setup.exe). Потом снова выберите этот пункт меню: я проверю драйвер и запущу датчик."
    } elseif ($reboot) {
        $text = "Датчик установлен.`n`n" + ($lines -join "`n") +
            "`n`nWindows просит перезагрузить компьютер, чтобы драйвер заработал. После перезагрузки датчик запустится вместе с виджетом, и температура процессора появится сама."
    } else {
        $text = "Датчик установлен.`n`n" + ($lines -join "`n") +
            "`n`nСейчас я его запущу. Он работает свёрнутым в трее, пока открыт виджет, и сам стартует вместе с ним. Температура процессора появится в течение 10–30 секунд. Если нет, откройте меню, Диагностика ПК, Датчик температуры процессора: там будет видно, что не так."
    }
    New-Result $true $text $pawnProblem $reboot
} catch {
    $detail = $_.Exception.Message
    $text = "Не получилось установить датчик: " + $detail + ".`n`nНичего лишнего в системе не осталось. Проверьте интернет и попробуйте ещё раз. Если антивирус удалил файл, добавьте папку «" + $folder + "» в исключения."
    if ($lines.Count -gt 0) { $text = "Не получилось установить датчик до конца: " + $detail + ".`n`nЧто уже сделано:`n" + ($lines -join "`n") }
    New-Result $false $text $detail $false
}
