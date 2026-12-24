function Get-NetVerdict($g) {
    $gray = '#8A96B8'
    $red = '#FF3B5C'
    $orange = '#FFB347'
    $green = '#4ADE80'
    if ($g -eq $null -or $g.PingCount -eq 0) { return @('идёт опрос...', $gray) }
    if (-not $g.NetKind) { return @('нет активного подключения к сети', $red) }
    if ($g.GwCount -ge 3 -and $g.GwLoss -ge 60) { return @('нет связи с роутером: проверьте кабель, Wi-Fi и сам роутер', $red) }
    if ($g.PingCount -ge 3 -and $g.PingLoss -ge 60) { return @('роутер отвечает, а интернета нет: проблема у провайдера или на кабеле до него', $red) }
    if ($g.NetKind -eq 'wifi' -and $g.WifiSignal -ge 0 -and $g.WifiSignal -lt 40) { return @('слабый сигнал Wi-Fi: подойдите ближе, перейдите на 5 ГГц или подключитесь кабелем', $orange) }
    if ($g.GwMs -gt 30 -or $g.GwLoss -ge 10) { return @('сбои между компьютером и роутером: виноват Wi-Fi или кабель', $orange) }
    if ($g.PingLoss -ge 5 -or $g.PingMs -gt 120) { return @('с роутером всё хорошо, задержки и потери дальше: скорее всего у провайдера', $orange) }
    if ($g.Jitter -gt 30) { return @('связь «скачет» (нестабильная задержка): мешает играм и видеозвонкам', $orange) }
    if ($g.DnsMs -gt 100) { return @('медленный DNS: попробуйте «Подобрать быстрый DNS» в меню «Интернет»', $orange) }
    if ($g.NetKind -eq 'wired' -and $g.NetSpeed -gt 0 -and $g.NetSpeed -le 100) { return @('кабель или порт работает на 100 Мбит/с: это ограничивает скорость', $orange) }
    return @('связь в порядке', $green)
}

function Show-NetBlock {
    if (-not $ui.ContainsKey('nqGw')) { return }
    $g = $probe.Data
    if ($g -eq $null -or $g.PingCount -eq 0) {
        Set-Row $ui.nqGw 0 'опрос...'
        Set-Row $ui.nqNet 0 'опрос...'
        $ui.nqLink.Text = ''
        $ui.nqExtra.Text = ''
        $ui.nqVerdict.Text = ''
        return
    }
    if ($g.GwHost) {
        if ($g.GwMs -ge 0) { Set-Row $ui.nqGw ($g.GwMs * 2) ('{0:N0} мс' -f $g.GwMs) }
        else { Set-Row $ui.nqGw 100 'нет ответа' }
    } else {
        Set-Row $ui.nqGw 0 'нет сети'
    }
    if ($g.PingMs -ge 0) { Set-Row $ui.nqNet ($g.PingMs / 2) ('{0:N0} мс' -f $g.PingMs) }
    else { Set-Row $ui.nqNet 100 'нет ответа' }

    $parts = @()
    if ($g.NetKind -eq 'wifi') {
        if ($g.WifiSignal -ge 0) { $parts += ('Wi-Fi {0}%' -f $g.WifiSignal) } else { $parts += 'Wi-Fi' }
        if ($g.WifiChannel -gt 0) {
            if ($g.WifiChannel -le 14) { $parts += '2,4 ГГц' } else { $parts += '5 ГГц' }
        }
        if ($g.WifiRate -gt 0) { $parts += ('{0:N0} Мбит/с' -f $g.WifiRate) }
    } elseif ($g.NetKind -eq 'wired') {
        $parts += 'кабель'
        if ($g.NetSpeed -gt 0) { $parts += ('{0:N0} Мбит/с' -f $g.NetSpeed) }
    } else {
        $parts += 'сеть не найдена'
    }
    $ui.nqLink.Text = $parts -join ' · '

    $extra = @()
    if ($g.Jitter -ge 0) { $extra += ('джиттер {0:N0} мс' -f $g.Jitter) }
    if ($g.DnsMs -ge 0) { $extra += ('DNS {0:N0} мс' -f $g.DnsMs) }
    elseif ($g.DnsHost) { $extra += 'DNS не отвечает' }
    $extra += ('потери {0:N0}%' -f $g.PingLoss)
    $ui.nqExtra.Text = $extra -join ' · '

    $verdict = Get-NetVerdict $g
    $ui.nqVerdict.Text = [string]$verdict[0]
    $ui.nqVerdict.Foreground = Get-Brush ([string]$verdict[1])
}

function Show-Report([string]$text, [string]$title) {
    [void][System.Windows.MessageBox]::Show($text, $title)
}

# Long checks run in their own runspace, the widget never freezes
function Start-NetJob([string]$kind, [string]$title, [string]$body, $argument) {
    if ($netJob.Handle -ne $null) {
        Show-Report 'Предыдущая проверка ещё идёт. Подождите, пожалуйста.' 'Neon Monitor'
        return
    }
    $rs = [System.Management.Automation.Runspaces.RunspaceFactory]::CreateRunspace()
    $rs.Open()
    $rs.SessionStateProxy.SetVariable('NeonArg', $argument)
    $ps = [System.Management.Automation.PowerShell]::Create()
    $ps.Runspace = $rs
    [void]$ps.AddScript($netLib + "`r`n" + $body)
    $netJob.Rs = $rs
    $netJob.Ps = $ps
    $netJob.Kind = $kind
    $netJob.Title = $title
    $netJob.Started = Get-Date
    $netJob.Handle = $ps.BeginInvoke()
    $netStatus.Text = $title + '...'
    $netStatus.Visibility = 'Visible'
}

function Update-NetJob {
    if ($netJob.Handle -eq $null) { return }
    $secs = [int]((Get-Date) - $netJob.Started).TotalSeconds
    if (-not $netJob.Handle.IsCompleted) {
        $netStatus.Text = ('{0}... {1} с' -f $netJob.Title, $secs)
        if ($secs -gt 180) { try { $netJob.Ps.Stop() } catch {} }
        return
    }
    $kind = [string]$netJob.Kind
    $out = $null
    $failed = ''
    try { $out = $netJob.Ps.EndInvoke($netJob.Handle) }
    catch {
        $failed = $_.Exception.Message
        Write-Log 'net-job' ($kind + ': ' + $failed) 0
    }
    try { $netJob.Ps.Dispose() } catch {}
    try { $netJob.Rs.Close(); $netJob.Rs.Dispose() } catch {}
    $netJob.Ps = $null
    $netJob.Rs = $null
    $netJob.Handle = $null
    $netStatus.Visibility = 'Collapsed'
    Finish-NetJob $kind $out $failed
}

function Invoke-Elevated([string]$command) {
    try {
        $encoded = [Convert]::ToBase64String([System.Text.Encoding]::Unicode.GetBytes($command))
        $arguments = '-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -EncodedCommand ' + $encoded
        $proc = Start-Process -FilePath 'powershell.exe' -ArgumentList $arguments -Verb RunAs -PassThru -Wait
        return [int]$proc.ExitCode
    } catch {
        Write-Log 'net-elevate' $_.Exception.Message 0
        return -1
    }
}

function Set-DnsServers([int]$index, $servers, [string]$name) {
    $list = @($servers)
    $valid = ($index -gt 0 -and $list.Count -ge 1)
    foreach ($address in $list) {
        if ([string]$address -notmatch '^\d{1,3}(\.\d{1,3}){3}$') { $valid = $false }
    }
    if (-not $valid) {
        Show-Report 'Не удалось определить сетевой адаптер или адреса DNS.' 'Neon Monitor'
        return
    }
    $quoted = (@($list | ForEach-Object { "'" + [string]$_ + "'" })) -join ','
    $command = 'try { Set-DnsClientServerAddress -InterfaceIndex ' + $index + ' -ServerAddresses (' + $quoted + '); ipconfig /flushdns | Out-Null; exit 0 } catch { exit 1 }'
    $code = Invoke-Elevated $command
    if ($code -eq 0) { Show-Report ('Готово: DNS переключён на «' + $name + '». Проверьте результат через «Диагностика».') 'Neon Monitor' }
    else { Show-Report 'Не получилось: подтверждение Windows отклонено или произошла ошибка. Изменения не применены.' 'Neon Monitor' }
}

function Finish-NetJob([string]$kind, $out, [string]$failed) {
    if ($failed) {
        Show-Report ('Проверка не удалась: ' + $failed) 'Neon Monitor'
        return
    }
    if ($out -eq $null -or $out.Count -eq 0) {
        Show-Report 'Проверка не вернула результата.' 'Neon Monitor'
        return
    }
    switch ($kind) {
        'diag'  { Show-Report ([string]$out[0]) 'Диагностика сети' }
        'speed' { Show-Report ([string]$out[0]) 'Тест скорости' }
        'dns' {
            $res = $out[0]
            $text = [string]$res.Text
            if ($res.Recommend) {
                $question = $text + "`n`nПереключить DNS на «" + [string]$res.BestName + "»?`nWindows попросит подтверждение (права администратора). Вернуть как было можно в меню «Интернет → Вернуть DNS по умолчанию»."
                if (Confirm-Action $question) { Set-DnsServers ([int]$res.Index) @($res.BestServers) ([string]$res.BestName) }
            } else {
                Show-Report $text 'Подбор DNS'
            }
        }
    }
}

function Invoke-NetAction([string]$action) {
    try {
        switch ($action) {
            'diag'  { Start-NetJob 'diag' 'Диагностика сети' $netDiagBody $null }
            'speed' { Start-NetJob 'speed' 'Тест скорости' $netSpeedBody $speedUrlFile }
            'dns'   { Start-NetJob 'dns' 'Подбор DNS' $netDnsBody $null }
            'flush' {
                $proc = Start-Process -FilePath 'ipconfig.exe' -ArgumentList '/flushdns' -WindowStyle Hidden -Wait -PassThru
                if ($proc.ExitCode -eq 0) { Show-Report 'Кэш DNS очищен.' 'Neon Monitor' }
                else { Show-Report 'Не удалось очистить кэш DNS.' 'Neon Monitor' }
            }
            'dnsreset' {
                $link = Get-NetLink
                if ($link -eq $null -or $link.Index -le 0) {
                    Show-Report 'Не удалось определить сетевой адаптер.' 'Neon Monitor'
                    return
                }
                if (Confirm-Action ('Вернуть автоматические DNS (от роутера или провайдера) для «' + $link.Name + "»?`nWindows попросит подтверждение (права администратора).")) {
                    $command = 'try { Set-DnsClientServerAddress -InterfaceIndex ' + [int]$link.Index + ' -ResetServerAddresses; ipconfig /flushdns | Out-Null; exit 0 } catch { exit 1 }'
                    $code = Invoke-Elevated $command
                    if ($code -eq 0) { Show-Report 'Готово: DNS снова назначаются автоматически.' 'Neon Monitor' }
                    else { Show-Report 'Не получилось: подтверждение Windows отклонено или произошла ошибка. Изменения не применены.' 'Neon Monitor' }
                }
            }
            'reset' {
                $question = "Сбросить сетевой стек Windows?`nЭто помогает при странных обрывах и «зависшем» интернете.`n`nВнимание: сбросятся настройки TCP/IP, в том числе вручную заданные IP-адрес и DNS; некоторые VPN-программы придётся настроить заново. После сброса нужна перезагрузка.`nWindows попросит подтверждение (права администратора)."
                if (Confirm-Action $question) {
                    $code = Invoke-Elevated 'netsh winsock reset | Out-Null; netsh int ip reset | Out-Null; ipconfig /flushdns | Out-Null; exit 0'
                    if ($code -eq 0) { Show-Report 'Готово. Перезагрузите компьютер, чтобы сброс вступил в силу.' 'Neon Monitor' }
                    else { Show-Report 'Не получилось: подтверждение Windows отклонено или произошла ошибка.' 'Neon Monitor' }
                }
            }
            'speedurl' {
                $current = ''
                if (Test-Path -LiteralPath $speedUrlFile) { $current = ([System.IO.File]::ReadAllText($speedUrlFile)).Trim() }
                $answer = ([string][Microsoft.VisualBasic.Interaction]::InputBox("Адрес большого файла для теста скорости (http:// или https://).`nЛучше всего подходит файл на сервере вашего провайдера.", 'Тест скорости', $current)).Trim()
                if ($answer -match '^https?://\S+$') {
                    if (-not (Test-Path -LiteralPath $configDir)) { [void](New-Item -ItemType Directory -Path $configDir) }
                    [System.IO.File]::WriteAllText($speedUrlFile, $answer)
                    Show-Report 'Адрес сохранён. Тест скорости будет использовать его первым.' 'Neon Monitor'
                } elseif ($answer -eq '' -and $current -ne '') {
                    if (Confirm-Action 'Вернуть стандартные серверы для теста скорости?') { Remove-Item -LiteralPath $speedUrlFile }
                } elseif ($answer -ne '') {
                    Show-Report 'Адрес должен начинаться с http:// или https://' 'Neon Monitor'
                }
            }
            'resmon' { Start-Process -FilePath 'resmon.exe' }
        }
    } catch { Write-Log 'net-action' ($action + ': ' + $_.Exception.Message) 0 }
}
