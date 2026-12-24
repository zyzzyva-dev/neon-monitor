function Get-NetLink {
    # the adapter that carries the internet traffic: kind, speed, router, DNS servers
    $local = ''
    try {
        $sock = New-Object System.Net.Sockets.Socket -ArgumentList @([System.Net.Sockets.AddressFamily]::InterNetwork, [System.Net.Sockets.SocketType]::Dgram, [System.Net.Sockets.ProtocolType]::Udp)
        $sock.Connect([System.Net.IPAddress]::Parse('1.1.1.1'), 53)
        $local = $sock.LocalEndPoint.Address.ToString()
        $sock.Close()
    } catch {}
    $found = $null
    $first = $null
    try {
        foreach ($nic in [System.Net.NetworkInformation.NetworkInterface]::GetAllNetworkInterfaces()) {
            if ($nic.OperationalStatus -ne 'Up') { continue }
            if (@('Loopback', 'Tunnel', 'Ppp') -contains [string]$nic.NetworkInterfaceType) { continue }
            $props = $nic.GetIPProperties()
            $gate = ''
            foreach ($entry in $props.GatewayAddresses) {
                if ($entry.Address.AddressFamily -eq 'InterNetwork' -and $entry.Address.ToString() -ne '0.0.0.0') { $gate = $entry.Address.ToString(); break }
            }
            if (-not $gate) { continue }
            $mine = $false
            foreach ($unicast in $props.UnicastAddresses) {
                if ($unicast.Address.ToString() -eq $local) { $mine = $true }
            }
            $dns = @()
            foreach ($server in $props.DnsAddresses) {
                if ($server.AddressFamily -eq 'InterNetwork') { $dns += $server.ToString() }
            }
            $kind = 'wired'
            if ($nic.NetworkInterfaceType -eq 'Wireless80211') { $kind = 'wifi' }
            $index = 0
            try { $index = [int]$props.GetIPv4Properties().Index } catch {}
            $item = @{ Name = [string]$nic.Name; Kind = $kind; Speed = [double]$nic.Speed; Gateway = $gate; Dns = $dns; Index = $index }
            if ($mine) { $found = $item; break }
            if ($first -eq $null -and [string]$nic.Description -notmatch 'Virtual|VMware|Hyper-V|VPN|TAP|TUN|Bluetooth|Npcap|WireGuard|Hamachi|ZeroTier') { $first = $item }
        }
    } catch {}
    if ($found -ne $null) { return $found }
    return $first
}

function Ping-Host([string]$target, [int]$timeout) {
    try {
        $pinger = New-Object System.Net.NetworkInformation.Ping
        $reply = $pinger.Send($target, $timeout)
        if ($reply.Status -eq 'Success') { return [double]$reply.RoundtripTime }
    } catch {}
    return -1.0
}

# a real DNS question over UDP straight to the server: the time of its answer in ms, or -1
function Test-DnsReply([string]$server, [string]$name, [int]$timeout) {
    $udp = $null
    $answerTime = -1.0
    try {
        $udp = New-Object System.Net.Sockets.UdpClient
        $udp.Client.ReceiveTimeout = $timeout
        $udp.Client.SendTimeout = $timeout
        $id = Get-Random -Minimum 1 -Maximum 65000
        $bytes = New-Object 'System.Collections.Generic.List[byte]'
        $bytes.Add([byte]($id -shr 8))
        $bytes.Add([byte]($id -band 255))
        $bytes.AddRange([byte[]](1, 0, 0, 1, 0, 0, 0, 0, 0, 0))
        foreach ($label in $name.Split('.')) {
            $raw = [System.Text.Encoding]::ASCII.GetBytes($label)
            $bytes.Add([byte]$raw.Length)
            $bytes.AddRange($raw)
        }
        $bytes.AddRange([byte[]](0, 0, 1, 0, 1))
        $packet = $bytes.ToArray()
        $endpoint = New-Object System.Net.IPEndPoint -ArgumentList @([System.Net.IPAddress]::Parse($server), 53)
        $watch = [System.Diagnostics.Stopwatch]::StartNew()
        [void]$udp.Send($packet, $packet.Length, $endpoint)
        $remote = New-Object System.Net.IPEndPoint -ArgumentList @([System.Net.IPAddress]::Any, 0)
        $answer = $udp.Receive([ref]$remote)
        $watch.Stop()
        if ($answer.Length -ge 12 -and $answer[0] -eq $packet[0] -and $answer[1] -eq $packet[1]) { $answerTime = [double]$watch.Elapsed.TotalMilliseconds }
    } catch {
    } finally {
        if ($udp -ne $null) { $udp.Close() }
    }
    return $answerTime
}

function Get-WifiInfo {
    $w = @{ Signal = -1; Channel = 0; Rate = 0.0; Radio = ''; Ssid = '' }
    try {
        $rows = @(& netsh.exe wlan show interfaces 2>$null)
        foreach ($row in $rows) {
            $t = [string]$row
            if ($t -match '^\s*(Signal|Сигнал)\s*:\s*(\d+)\s*%') { $w.Signal = [int]$Matches[2] }
            elseif ($t -match '^\s*(Channel|Канал)\s*:\s*(\d+)') { $w.Channel = [int]$Matches[2] }
            elseif ($t -match '^\s*(Receive rate|Скорость приема|Скорость приёма)[^:]*:\s*([\d.,]+)') { $w.Rate = [double](([string]$Matches[2]) -replace ',', '.') }
            elseif ($t -match '^\s*(Radio type|Тип радио)\s*:\s*(.+)$') { $w.Radio = ([string]$Matches[2]).Trim() }
            elseif ($t -match '^\s*SSID\s*:\s*(.+)$') { $w.Ssid = ([string]$Matches[1]).Trim() }
        }
        if ($w.Signal -lt 0) {
            foreach ($row in $rows) {
                if (([string]$row) -match ':\s*(\d{1,3})\s*%\s*$') { $w.Signal = [int]$Matches[1]; break }
            }
        }
    } catch {}
    return $w
}

# one reading of the connection quality: the router, jitter, the DNS server, Wi-Fi
function Get-NetQuality {
    $q = @{}
    $when = Get-Date
    if ($global:NeonLink -eq $null -or ($when - $global:NeonLinkAt).TotalSeconds -gt 20) {
        $global:NeonLink = Get-NetLink
        $global:NeonLinkAt = $when
    }
    $link = $global:NeonLink
    if ($link -ne $null) {
        $q.NetKind = [string]$link.Kind
        $q.NetSpeed = [double]$link.Speed / 1000000
        $q.GwHost = [string]$link.Gateway
        if ($global:NeonGwHist -eq $null) { $global:NeonGwHist = New-Object System.Collections.ArrayList }
        [void]$global:NeonGwHist.Add((Ping-Host ([string]$link.Gateway) 800))
        while ($global:NeonGwHist.Count -gt 20) { $global:NeonGwHist.RemoveAt(0) }
        $lost = @($global:NeonGwHist | Where-Object { $_ -lt 0 }).Count
        $q.GwCount = $global:NeonGwHist.Count
        $q.GwLoss = 100.0 * $lost / $global:NeonGwHist.Count
        $q.GwMs = [double]$global:NeonGwHist[$global:NeonGwHist.Count - 1]
        if (@($link.Dns).Count -gt 0) {
            $q.DnsHost = [string]$link.Dns[0]
            $q.DnsMs = Test-DnsReply ([string]$link.Dns[0]) 'yandex.ru' 1000
        }
        if ($link.Kind -eq 'wifi') {
            $global:NeonWifiRun = [int]$global:NeonWifiRun + 1
            if ($global:NeonWifi -eq $null -or ($global:NeonWifiRun % 3) -eq 0) { $global:NeonWifi = Get-WifiInfo }
            $q.WifiSignal = [int]$global:NeonWifi.Signal
            $q.WifiChannel = [int]$global:NeonWifi.Channel
            $q.WifiRate = [double]$global:NeonWifi.Rate
            $q.WifiRadio = [string]$global:NeonWifi.Radio
        }
    }
    if ($global:NeonPingHist -ne $null) {
        $prev = -1.0
        $sum = 0.0
        $count = 0
        foreach ($value in $global:NeonPingHist) {
            if ($value -ge 0) {
                if ($prev -ge 0) { $sum += [Math]::Abs($value - $prev); $count++ }
                $prev = $value
            } else { $prev = -1.0 }
        }
        if ($count -gt 0) { $q.Jitter = $sum / $count }
    }
    return $q
}
