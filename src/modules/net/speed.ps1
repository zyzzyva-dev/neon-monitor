$ErrorActionPreference = 'SilentlyContinue'
$custom = ''
try {
    if ($NeonArg -and (Test-Path -LiteralPath ([string]$NeonArg))) { $custom = ([System.IO.File]::ReadAllText([string]$NeonArg)).Trim() }
} catch {}
$urls = @()
if ($custom -match '^https?://\S+$') { $urls += $custom }
$urls += 'https://speed.cloudflare.com/__down?bytes=200000000'
$urls += 'http://speedtest.tele2.net/100MB.zip'
$urls += 'https://proof.ovh.net/files/100Mb.dat'
$urls += 'http://ipv4.download.thinkbroadband.com/100MB.zip'
try { [System.Net.ServicePointManager]::SecurityProtocol = [System.Net.SecurityProtocolType]::Tls12 } catch {}
try { [System.Net.ServicePointManager]::DefaultConnectionLimit = 16 } catch {}

$worker = {
    param($url, $seconds)
    $bytes = [long]0
    $secs = 0.0
    try {
        $req = [System.Net.HttpWebRequest]::Create($url)
        $req.Timeout = 8000
        $req.ReadWriteTimeout = 5000
        $req.UserAgent = 'NeonMonitor'
        $resp = $req.GetResponse()
        $stream = $resp.GetResponseStream()
        $buffer = New-Object byte[] 131072
        $watch = [System.Diagnostics.Stopwatch]::StartNew()
        while ($watch.Elapsed.TotalSeconds -lt $seconds) {
            $n = $stream.Read($buffer, 0, $buffer.Length)
            if ($n -le 0) { break }
            $bytes += $n
        }
        $secs = $watch.Elapsed.TotalSeconds
        try { $req.Abort() } catch {}
    } catch {}
    New-Object PSObject -Property @{ Bytes = $bytes; Seconds = $secs }
}

$pool = [System.Management.Automation.Runspaces.RunspaceFactory]::CreateRunspacePool(1, 4)
$pool.Open()
$mbit = 0.0
$used = ''
foreach ($url in $urls) {
    $jobs = @()
    for ($i = 0; $i -lt 4; $i++) {
        $p = [System.Management.Automation.PowerShell]::Create()
        $p.RunspacePool = $pool
        [void]$p.AddScript($worker.ToString()).AddArgument($url).AddArgument(8)
        $jobs += @{ Ps = $p; Handle = $p.BeginInvoke() }
    }
    $sum = 0.0
    $got = [long]0
    foreach ($j in $jobs) {
        try {
            $o = $j.Ps.EndInvoke($j.Handle)
            if ($o.Count -gt 0 -and $o[0].Seconds -gt 0.5) {
                $got += [long]$o[0].Bytes
                $sum += [double]$o[0].Bytes * 8.0 / [double]$o[0].Seconds / 1000000
            }
        } catch {}
        try { $j.Ps.Dispose() } catch {}
    }
    if ($got -ge 1000000) {
        $mbit = $sum
        $used = $url
        break
    }
}
try { $pool.Close() } catch {}

if (-not $used) {
    return ("Не удалось провести тест: ни один из тестовых серверов не ответил.`nВозможные причины: нет интернета или доступ к этим серверам ограничен.`nМожно задать свой адрес большого файла в меню «Интернет → Адрес файла для теста скорости».")
}
$server = ([System.Uri]$used).Host
return ('Скачивание: {0:N0} Мбит/с (около {1:N1} МБ/с)' -f $mbit, ($mbit / 8)) + "`nСервер: " + $server + "`nТест идёт 8 секунд в 4 потока." + "`n`nНа практике получается 85–95% от скорости тарифа. Если заметно меньше, посмотрите блок «Качество связи» и сделайте диагностику."
