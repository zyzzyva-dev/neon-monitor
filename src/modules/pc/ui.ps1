function Show-PcReport([string]$text, [string]$title) {
    [void][System.Windows.MessageBox]::Show($text, $title)
}

# Checks run in their own runspace, so the widget never freezes.
# $pcJob is a check started from the menu, $dhJob is the quiet disk check that feeds the widget block.
function Start-PcJob($slot, [string]$kind, [string]$title, [string]$body, $argument, [bool]$quiet) {
    if ($slot.Handle -ne $null) {
        if (-not $quiet) { Show-PcReport 'Предыдущая проверка ещё идёт. Подождите, пожалуйста.' 'Neon Monitor' }
        return
    }
    $rs = [System.Management.Automation.Runspaces.RunspaceFactory]::CreateRunspace()
    $rs.Open()
    $rs.SessionStateProxy.SetVariable('NeonArg', $argument)
    $ps = [System.Management.Automation.PowerShell]::Create()
    $ps.Runspace = $rs
    [void]$ps.AddScript($pcLib + "`r`n" + $body)
    $slot.Rs = $rs
    $slot.Ps = $ps
    $slot.Kind = $kind
    $slot.Title = $title
    $slot.Quiet = $quiet
    $slot.Started = Get-Date
    $slot.Handle = $ps.BeginInvoke()
    if (-not $quiet -and $netJob.Handle -eq $null) {
        $netStatus.Text = $title + '...'
        $netStatus.Visibility = 'Visible'
    }
}

function Step-PcJob($slot) {
    if ($slot.Handle -eq $null) { return }
    $secs = [int]((Get-Date) - $slot.Started).TotalSeconds
    if (-not $slot.Handle.IsCompleted) {
        if (-not $slot.Quiet -and $netJob.Handle -eq $null) { $netStatus.Text = ('{0}... {1} с' -f $slot.Title, $secs) }
        $limit = 180
        if ([string]$slot.Kind -eq 'sensorinstall') { $limit = 300 }
        if ($secs -gt $limit) { try { $slot.Ps.Stop() } catch {} }
        return
    }
    $kind = [string]$slot.Kind
    $quiet = [bool]$slot.Quiet
    $out = $null
    $failed = ''
    try { $out = $slot.Ps.EndInvoke($slot.Handle) }
    catch {
        $failed = $_.Exception.Message
        Write-Log 'pc-job' ($kind + ': ' + $failed) 0
    }
    try { $slot.Ps.Dispose() } catch {}
    try { $slot.Rs.Close(); $slot.Rs.Dispose() } catch {}
    $slot.Ps = $null
    $slot.Rs = $null
    $slot.Handle = $null
    if (-not $quiet -and $netJob.Handle -eq $null) { $netStatus.Visibility = 'Collapsed' }
    Finish-PcJob $kind $out $failed
}

function Update-PcJobs {
    Step-PcJob $pcJob
    Step-PcJob $dhJob
    # the quiet disk check: every 5 minutes, only while something needs its result
    $needed = $state.Cfg.AlertOn -or ($ui.ContainsKey('dhList') -and -not $state.Cfg.Compact)
    if ($needed -and $dhJob.Handle -eq $null -and (Get-Date) -ge $pcData.NextAt) {
        $pcData.NextAt = (Get-Date).AddMinutes(5)
        Start-PcJob $dhJob 'dhcache' '' $pcDiskBody $null $true
    }
    # the sensor program that the user installed from the menu starts once, a few seconds after the widget
    if ($pcAdmin -and -not $pcData.SensorTried -and (Get-Date) -ge $pcData.SensorAt) {
        $pcData.SensorTried = $true
        [void](Start-SensorApp)
    }
}

# ----- the temperature sensor (LibreHardwareMonitor) that the widget installs and starts itself -----
function Test-ProtectedHome {
    # an elevated program may only be started from a folder that ordinary programs cannot change
    $self = [string]$env:NM_SELF
    if (-not $self) { return $false }
    $root = (Join-Path $env:ProgramFiles 'NeonMonitor').TrimEnd('\') + '\'
    return $self.StartsWith($root, [System.StringComparison]::OrdinalIgnoreCase)
}

function Get-SensorProcess {
    # only the copy that lives in the widget's own sensor folder
    $exe = Join-Path $sensorDir 'LibreHardwareMonitor.exe'
    $found = New-Object System.Collections.ArrayList
    foreach ($p in @([System.Diagnostics.Process]::GetProcessesByName('LibreHardwareMonitor'))) {
        $path = ''
        try { $path = [string]$p.MainModule.FileName } catch {}
        if ($path -and ($path -ieq $exe)) { [void]$found.Add($p) } else { $p.Dispose() }
    }
    return $found.ToArray()
}

# the options of the sensor program are kept in an xml file next to it: the widget switches on its local data server (127.0.0.1:8085)
function Test-SensorConfig {
    try {
        $config = Join-Path $sensorDir 'LibreHardwareMonitor.config'
        if (-not (Test-Path -LiteralPath $config)) { return $false }
        $xml = New-Object System.Xml.XmlDocument
        $xml.Load($config)
        $node = $xml.SelectSingleNode("/configuration/appSettings/add[@key='runWebServerMenuItem']")
        if ($node -eq $null -or $node.GetAttribute('value') -ne 'true') { return $false }
        $port = $xml.SelectSingleNode("/configuration/appSettings/add[@key='listenerPort']")
        if ($port -ne $null -and $port.GetAttribute('value') -ne '8085') { return $false }
        return $true
    } catch { return $false }
}

function Set-SensorConfig {
    $config = Join-Path $sensorDir 'LibreHardwareMonitor.config'
    $xml = New-Object System.Xml.XmlDocument
    $loaded = $false
    if (Test-Path -LiteralPath $config) {
        try { $xml.Load($config); $loaded = ($xml.DocumentElement -ne $null) } catch { $loaded = $false }
    }
    if (-not $loaded) { $xml.LoadXml('<?xml version="1.0" encoding="utf-8"?><configuration><appSettings></appSettings></configuration>') }
    $settings = $xml.SelectSingleNode('/configuration/appSettings')
    if ($settings -eq $null) {
        $settings = $xml.CreateElement('appSettings')
        [void]$xml.DocumentElement.AppendChild($settings)
    }
    # name, value, whether the widget insists on the value (the first two are only defaults)
    $wanted = @(
        @('startMinMenuItem', 'true', $false),
        @('minTrayMenuItem', 'true', $false),
        @('runWebServerMenuItem', 'true', $true),
        @('listenerPort', '8085', $true)
    )
    foreach ($w in $wanted) {
        $node = $settings.SelectSingleNode("add[@key='" + $w[0] + "']")
        if ($node -eq $null) {
            $node = $xml.CreateElement('add')
            $node.SetAttribute('key', $w[0])
            $node.SetAttribute('value', $w[1])
            [void]$settings.AppendChild($node)
        } elseif ($w[2]) {
            $node.SetAttribute('value', $w[1])
        }
    }
    $ws = New-Object System.Xml.XmlWriterSettings
    $ws.Encoding = New-Object System.Text.UTF8Encoding($false)
    $ws.Indent = $true
    $writer = [System.Xml.XmlWriter]::Create($config, $ws)
    try { $xml.Save($writer) } finally { $writer.Close() }
}

function Start-SensorApp {
    try {
        $exe = Join-Path $sensorDir 'LibreHardwareMonitor.exe'
        if (-not (Test-Path -LiteralPath $exe)) { return $false }
        if (-not $pcAdmin -or -not (Test-ProtectedHome)) { return $false }
        $ours = @(Get-SensorProcess)
        $oursCount = $ours.Count
        foreach ($o in $ours) { $o.Dispose() }
        if ($oursCount -gt 0) {
            # the widget's own copy is already running: leave it, unless it was started before the data server was switched on
            if (Test-SensorConfig) { return $true }
            Stop-SensorApp
        } else {
            # a copy that the user started himself is left alone
            $others = @([System.Diagnostics.Process]::GetProcessesByName('LibreHardwareMonitor'))
            $count = $others.Count
            foreach ($o in $others) { $o.Dispose() }
            if ($count -gt 0) { return $true }
        }
        Set-SensorConfig
        [void](Start-Process -FilePath $exe -WorkingDirectory $sensorDir -WindowStyle Minimized -PassThru)
        return $true
    } catch {
        Write-Log 'pc-action' ('sensor-start: ' + $_.Exception.Message) 0
        return $false
    }
}

function Stop-SensorApp {
    try {
        foreach ($p in @(Get-SensorProcess)) {
            try { if (-not $p.HasExited) { $p.Kill(); [void]$p.WaitForExit(3000) } } catch {}
            $p.Dispose()
        }
    } catch { Write-Log 'pc-action' ('sensor-stop: ' + $_.Exception.Message) 0 }
}

function Install-Sensor {
    $title = 'Датчик температуры процессора'
    if (-not $pcAdmin) {
        Show-PcReport ("Чтобы прочитать температуру процессора, датчику нужны права администратора.`n`nОткройте меню, Права администратора, «Дать права администратора навсегда», перезапустите виджет и выберите этот пункт ещё раз.") $title
        return
    }
    if (-not (Test-ProtectedHome)) {
        Show-PcReport ("Виджет запущен с правами администратора, но не из защищённой папки. Ставить программу, которая сама работает с правами администратора, из такого места небезопасно.`n`nОткройте меню, Права администратора, «Дать права администратора навсегда» (или «Обновить копию...»), перезапустите виджет и выберите этот пункт ещё раз.") $title
        return
    }
    $exe = Join-Path $sensorDir 'LibreHardwareMonitor.exe'
    if (Test-Path -LiteralPath $exe) {
        if (-not (Confirm-Action "Датчик уже установлен.`n`nПроверить драйвер PawnIO (если его нет, он будет скачан и установлен) и перезапустить датчик?")) { return }
    } else {
        $question = "Включить датчик температуры процессора?`n`n" +
            "Что произойдёт:`n" +
            "• с официальной страницы проекта LibreHardwareMonitor на GitHub скачается бесплатная программа с открытым кодом и распакуется в защищённую папку «" + $sensorDir + "»;`n" +
            "• если в Windows ещё нет драйвера PawnIO (он нужен, чтобы читать датчик процессора), он скачается с GitHub (проект namazso/PawnIO.Setup) и установится в систему. Установщик должен иметь действительную цифровую подпись, иначе я его не запущу;`n" +
            "• программа будет запускаться свёрнутой в трей вместе с виджетом, с правами администратора, и закрываться вместе с ним. Данные виджету она отдаёт на этом же компьютере (адрес 127.0.0.1:8085); если Windows спросит про брандмауэр, доступ из сети разрешать не нужно.`n`n" +
            "Антивирусы иногда ругаются на такие программы: они читают железо через драйвер. Убрать датчик можно в любой момент: «Убрать датчик температуры».`n`n" +
            "Продолжить?"
        if (-not (Confirm-Action $question)) { return }
    }
    Start-PcJob $pcJob 'sensorinstall' 'Установка датчика' $pcSensorInstallBody @{ Folder = $sensorDir } $false
}

function Remove-Sensor {
    $title = 'Датчик температуры процессора'
    if (-not (Test-Path -LiteralPath $sensorDir)) {
        Show-PcReport 'Датчик не установлен, убирать нечего.' $title
        return
    }
    if (-not $pcAdmin) {
        Show-PcReport 'Папка датчика защищена. Чтобы её удалить, виджет должен работать с правами администратора (меню, Права администратора).' $title
        return
    }
    $question = "Убрать датчик температуры?`n`nПрограмма LibreHardwareMonitor будет закрыта, а папка «" + $sensorDir + "» удалена. Температура процессора в виджете пропадёт.`n`nДрайвер PawnIO останется в Windows: им могут пользоваться другие программы. Удалить его можно в «Параметры, Приложения»."
    if (-not (Confirm-Action $question)) { return }
    Stop-SensorApp
    $full = [System.IO.Path]::GetFullPath($sensorDir).TrimEnd('\')
    if ($full -notlike '*\NeonMonitor\sensor') {
        Show-PcReport 'Неожиданный путь к папке датчика, ничего не удалено.' $title
        return
    }
    $gone = $false
    for ($attempt = 0; $attempt -lt 4 -and -not $gone; $attempt++) {
        try {
            Start-Sleep -Milliseconds 700
            if (Test-Path -LiteralPath $full) { Remove-Item -LiteralPath $full -Recurse -Force }
            $gone = -not (Test-Path -LiteralPath $full)
        } catch { Write-Log 'pc-action' ('sensor-remove: ' + $_.Exception.Message) 0 }
    }
    if ($gone) { Show-PcReport 'Готово: датчик убран.' $title }
    else { Show-PcReport 'Не получилось удалить папку датчика целиком. Закройте LibreHardwareMonitor в трее и повторите.' $title }
}

function Show-DiskBlock {
    if (-not $ui.ContainsKey('dhList')) { return }
    if ($ui.dhShown -eq $pcData.Stamp) { return }
    $ui.dhShown = $pcData.Stamp
    $box = $ui.dhList
    $box.Children.Clear()
    $data = $pcData.Disks
    if ($data -eq $null) {
        $wait = New-Text 'проверка...' '#8A96B8'
        [void]$box.Children.Add($wait)
        return
    }
    $worst = 0
    foreach ($d in @($data.Disks)) {
        $label = [string]$d.Letters
        if (-not $label) { $label = [string]$d.Name }
        $parts = @($label, [string]$d.Kind)
        if ($d.Temp -ge 0) { $parts += ([string]$d.Temp + ' °C') }
        if ($d.Wear -ge 0) { $parts += ('износ ' + [string]$d.Wear + '%') }
        if ($d.Temp -lt 0 -and $d.Wear -lt 0) { $parts += [string]$d.HealthText }
        $color = '#D7E0FF'
        if ($d.Level -eq 1) { $color = '#FFB347' }
        elseif ($d.Level -ge 2) { $color = '#FF3B5C' }
        $line = New-Text ($parts -join ' · ') $color
        $line.TextWrapping = 'Wrap'
        $tip = [string]$d.Name + ': ' + [string]$d.HealthText
        foreach ($note in @($d.Notes)) { $tip += ("`n" + [string]$note) }
        $line.ToolTip = $tip
        [void]$box.Children.Add($line)
        if ($d.Level -gt $worst) { $worst = $d.Level }
    }
    $space = 0
    foreach ($v in @($data.Volumes)) {
        if ($v.Level -ge 1) {
            $color = '#FFB347'
            if ($v.Level -ge 2) { $color = '#FF3B5C' }
            $line = New-Text (([string]$v.Letter) + ' мало места: ' + ('{0:N0}' -f $v.FreeGb) + ' ГБ') $color
            $line.TextWrapping = 'Wrap'
            [void]$box.Children.Add($line)
            if ($v.Level -gt $space) { $space = $v.Level }
        }
    }
    if (@($data.Disks).Count -eq 0) {
        $line = New-Text 'нет данных о дисках' '#8A96B8'
        [void]$box.Children.Add($line)
    } elseif ($worst -ge 2) {
        $line = New-Text 'диск в опасном состоянии: сделайте резервную копию' '#FF3B5C'
        $line.TextWrapping = 'Wrap'
        [void]$box.Children.Add($line)
    } elseif ($worst -eq 1 -or $space -ge 1) {
        $line = New-Text 'есть замечания: меню, Диагностика ПК, Здоровье дисков' '#FFB347'
        $line.TextWrapping = 'Wrap'
        [void]$box.Children.Add($line)
    } else {
        $line = New-Text 'все диски в порядке' '#4ADE80'
        [void]$box.Children.Add($line)
    }
}

function Close-Program([string]$name) {
    if ($name -notmatch '^[\w .\-]+$' -or (Test-Protected $name)) {
        Show-PcReport 'Эту программу нельзя закрыть автоматически. Закройте её сами.' 'Neon Monitor'
        return
    }
    $list = @([System.Diagnostics.Process]::GetProcessesByName($name))
    if ($list.Count -eq 0) {
        Show-PcReport ('«' + $name + '» уже закрыта.') 'Neon Monitor'
        return
    }
    foreach ($proc in $list) {
        try { if ($proc.MainWindowHandle -ne [IntPtr]::Zero) { [void]$proc.CloseMainWindow() } } catch {}
    }
    Start-Sleep -Seconds 3
    $forced = 0
    foreach ($proc in $list) {
        try {
            $proc.Refresh()
            if (-not $proc.HasExited) { $proc.Kill(); $forced++ }
        } catch {}
        $proc.Dispose()
    }
    if ($forced -gt 0) { Show-PcReport ('«' + $name + '» не закрылась сама и была завершена принудительно.') 'Neon Monitor' }
    else { Show-PcReport ('Готово: «' + $name + '» закрыта.') 'Neon Monitor' }
}

# the devices the owner has marked as their own are kept in devices.json (MAC address -> name)
function Save-KnownDevices($devices) {
    try {
        $table = [ordered]@{}
        if (Test-Path -LiteralPath $devicesFile) {
            $old = (Get-Content -LiteralPath $devicesFile -Raw -Encoding UTF8) | ConvertFrom-Json
            foreach ($prop in $old.PSObject.Properties) { $table[[string]$prop.Name] = $prop.Value }
        }
        foreach ($d in $devices) {
            $mac = [string]$d.Mac
            if ($mac) { $table[$mac] = @{ Name = [string]$d.Name; Kind = [string]$d.Kind; Added = (Get-Date).ToString('yyyy-MM-dd') } }
        }
        if (-not (Test-Path -LiteralPath $configDir)) { [void](New-Item -ItemType Directory -Path $configDir) }
        [System.IO.File]::WriteAllText($devicesFile, ($table | ConvertTo-Json -Depth 3), [System.Text.Encoding]::UTF8)
        Show-PcReport 'Готово: устройства запомнены как ваши. В следующий раз я отмечу только новые.' 'Кто в моём Wi-Fi'
    } catch { Write-Log 'pc-action' ('wifi-save: ' + $_.Exception.Message) 0 }
}

function Finish-PcJob([string]$kind, $out, [string]$failed) {
    if ($kind -eq 'dhcache') {
        if (-not $failed -and $out -ne $null -and $out.Count -gt 0) {
            $pcData.Disks = $out[0]
            $pcData.Stamp = $pcData.Stamp + 1
        }
        return
    }
    if ($failed) {
        Show-PcReport ('Проверка не удалась: ' + $failed) 'Neon Monitor'
        return
    }
    if ($out -eq $null -or $out.Count -eq 0) {
        Show-PcReport 'Проверка не вернула результата.' 'Neon Monitor'
        return
    }
    switch ($kind) {
        { $_ -eq 'pcdiag' -or $_ -eq 'who' } {
            $res = $out[0]
            $text = [string]$res.Text
            $name = [string]$res.Culprit
            $title = 'Почему тормозит ПК'
            if ($kind -eq 'who') { $title = 'Кто качает интернет' }
            if ($name) {
                $question = $text + "`n`nЗакрыть «" + $name + "»?`nНесохранённые данные в ней могут пропасть. Если программа не закроется сама, она будет завершена принудительно."
                if (Confirm-Action $question) { Close-Program $name }
            } else {
                Show-PcReport $text $title
            }
        }
        'disks' {
            $pcData.Disks = $out[0]
            $pcData.Stamp = $pcData.Stamp + 1
            Show-PcReport ([string]$out[0].Text) 'Здоровье дисков'
        }
        'wifi' {
            $res = $out[0]
            $text = [string]$res.Text
            $devices = @($res.Devices)
            if ($devices.Count -eq 0) {
                Show-PcReport $text 'Кто в моём Wi-Fi'
            } elseif ([bool]$res.Baseline) {
                if (Confirm-Action ($text + "`n`nЗапомнить все эти устройства как свои? В следующий раз я отмечу только новые.")) { Save-KnownDevices $devices }
            } elseif ([int]$res.NewCount -gt 0) {
                if (Confirm-Action ($text + "`n`nОтметить новые устройства как свои? Нажмите «Нет», если не узнаёте их.")) { Save-KnownDevices $devices }
            } else {
                Show-PcReport $text 'Кто в моём Wi-Fi'
            }
        }
        'sensorinstall' {
            $res = $out[$out.Count - 1]
            $text = [string]$res.Text
            if ([bool]$res.Ok) {
                # restart the program so that it sees the new driver
                Stop-SensorApp
                if (-not [bool]$res.Reboot) { [void](Start-SensorApp) }
                $pcData.SensorTried = $true
            } else {
                Write-Log 'pc-action' ('sensorinstall: ' + [string]$res.Detail) 0
            }
            Show-PcReport $text 'Датчик температуры процессора'
        }
        'sensor' {
            $res = $out[0]
            $text = [string]$res.Text
            if ([bool]$res.Open) {
                if (Confirm-Action ($text + "`n`nОткрыть в браузере официальную страницу загрузки LibreHardwareMonitor?")) {
                    try { Start-Process 'https://github.com/LibreHardwareMonitor/LibreHardwareMonitor/releases' }
                    catch { Write-Log 'pc-action' ('sensor-open: ' + $_.Exception.Message) 0 }
                }
            } else {
                Show-PcReport $text 'Датчик температуры процессора'
            }
        }
    }
}

function Invoke-PcAction([string]$action) {
    try {
        switch ($action) {
            'pcdiag' {
                $g = $probe.Data
                $snap = @{ CpuTemp = -1.0; CpuApprox = $false; GpuTemp = -1.0; GpuLoad = -1.0 }
                if ($g -ne $null) {
                    $snap.CpuTemp = [double]$g.CpuTemp
                    $snap.CpuApprox = [bool]$g.CpuApprox
                    $snap.GpuTemp = [double]$g.Temp
                    $snap.GpuLoad = [double]$g.Load
                }
                Start-PcJob $pcJob 'pcdiag' 'Проверка ПК' $pcDiagBody $snap $false
            }
            'disks' { Start-PcJob $pcJob 'disks' 'Проверка дисков' $pcDiskBody $null $false }
            'wifi' { Start-PcJob $pcJob 'wifi' 'Поиск устройств в сети' $pcWifiBody @{ Path = $devicesFile } $false }
            'sensor' {
                $g = $probe.Data
                $snap = @{ Admin = [bool]$pcAdmin; CpuTemp = -1.0; CpuApprox = $false; SensorDir = [string]$sensorDir }
                if ($g -ne $null) {
                    $snap.CpuTemp = [double]$g.CpuTemp
                    $snap.CpuApprox = [bool]$g.CpuApprox
                }
                Start-PcJob $pcJob 'sensor' 'Поиск датчика температуры' $pcSensorBody $snap $false
            }
            'sensorinstall' { Install-Sensor }
            'sensoroff' { Remove-Sensor }
            'who' { Start-PcJob $pcJob 'who' 'Кто качает интернет' $pcWhoBody @{ Admin = [bool]$pcAdmin } $false }
            'adminon' { Install-AdminMode }
            'adminoff' { Remove-AdminMode }
            'adminrun' { Restart-AsAdmin }
        }
    } catch { Write-Log 'pc-action' ($action + ': ' + $_.Exception.Message) 0 }
}

# ----- administrator rights for good: a scheduled task that starts the widget elevated at every logon -----
function Invoke-PcElevated([string]$command) {
    try {
        $encoded = [Convert]::ToBase64String([System.Text.Encoding]::Unicode.GetBytes($command))
        $arguments = '-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -EncodedCommand ' + $encoded
        $proc = Start-Process -FilePath 'powershell.exe' -ArgumentList $arguments -Verb RunAs -PassThru -Wait
        return [int]$proc.ExitCode
    } catch {
        Write-Log 'pc-elevate' $_.Exception.Message 0
        return -1
    }
}

function ConvertTo-B64([string]$text) {
    return [Convert]::ToBase64String([System.Text.Encoding]::UTF8.GetBytes($text))
}

function Test-AdminTask {
    try {
        & schtasks.exe /query /tn $pcTask 2>$null | Out-Null
        return ($LASTEXITCODE -eq 0)
    } catch { return $false }
}

function Remove-AutostartShortcut {
    try { if (Test-Path -LiteralPath $shortcutFile) { Remove-Item -LiteralPath $shortcutFile } } catch {}
}

function Start-AdminTaskLater {
    # starts the elevated copy a few seconds later, when this window has closed and freed the single-instance lock
    $line = '/c ping -n 6 127.0.0.1 >nul & schtasks.exe /run /tn "' + $pcTask + '"'
    [void](Start-Process -FilePath 'cmd.exe' -ArgumentList $line -WindowStyle Hidden -PassThru)
}

function Install-AdminMode {
    $self = [string]$env:NM_SELF
    if (-not $self -or -not (Test-Path -LiteralPath $self)) {
        Show-PcReport 'Не удалось определить файл виджета.' 'Neon Monitor'
        return
    }
    $folder = [System.IO.Path]::GetDirectoryName($self)
    $target = Join-Path $env:ProgramFiles 'NeonMonitor'
    if ($folder.TrimEnd('\') -ieq $target) {
        Show-PcReport 'Виджет уже запущен из защищённой папки. Чтобы обновить версию, закройте виджет, запустите новый файл NeonMonitor.bat обычным двойным щелчком и повторите эту команду.' 'Neon Monitor'
        return
    }
    $question = "Дать виджету права администратора навсегда?`n`n" +
        "Что произойдёт:`n" +
        "• файлы NeonMonitor, NeonEditor и NeonTools скопируются в «" + $target + "». Эта папка защищена: обычные программы не могут её менять, поэтому вредоносная программа не сможет подменить виджет;`n" +
        "• при каждом входе в Windows виджет будет запускаться с правами администратора без вопросов;`n" +
        "• обычный ярлык автозапуска будет убран.`n`n" +
        "Windows один раз попросит подтверждение. Когда выйдет новая версия, запустите её обычным способом и повторите эту команду. Отменить можно в любой момент: «Убрать права администратора».`n`n" +
        "Продолжить?"
    if (-not (Confirm-Action $question)) { return }
    $user = [System.Security.Principal.WindowsIdentity]::GetCurrent().Name
    $lines = @(
        '$ErrorActionPreference = "Stop"',
        'try {',
        ('    $src = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String("' + (ConvertTo-B64 $folder) + '"))'),
        ('    $user = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String("' + (ConvertTo-B64 $user) + '"))'),
        '    $dir = Join-Path $env:ProgramFiles "NeonMonitor"',
        '    if (-not (Test-Path -LiteralPath $dir)) { [void](New-Item -ItemType Directory -Path $dir) }',
        '    foreach ($name in "NeonMonitor.bat", "NeonEditor.bat", "NeonTools.bat") {',
        '        $from = Join-Path $src $name',
        '        if (Test-Path -LiteralPath $from) { Copy-Item -LiteralPath $from -Destination (Join-Path $dir $name) -Force }',
        '    }',
        '    $main = Join-Path $dir "NeonMonitor.bat"',
        '    if (-not (Test-Path -LiteralPath $main)) { exit 2 }',
        '    try { & icacls.exe $dir /inheritance:r /grant:r "*S-1-5-32-544:(OI)(CI)F" "*S-1-5-18:(OI)(CI)F" "*S-1-5-32-545:(OI)(CI)RX" | Out-Null } catch {}',
        '    $quote = [string][char]34',
        '    $arg = "/c " + $quote + $quote + $main + $quote + $quote',
        '    $action = New-ScheduledTaskAction -Execute "cmd.exe" -Argument $arg -WorkingDirectory $dir',
        '    $trigger = New-ScheduledTaskTrigger -AtLogOn -User $user',
        '    $trigger.Delay = "PT20S"',
        '    $principal = New-ScheduledTaskPrincipal -UserId $user -LogonType Interactive -RunLevel Highest',
        '    $settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -ExecutionTimeLimit ([TimeSpan]::Zero) -MultipleInstances IgnoreNew -StartWhenAvailable',
        ('    [void](Register-ScheduledTask -TaskName "' + $pcTask + '" -Action $action -Trigger $trigger -Principal $principal -Settings $settings -Force)'),
        '    exit 0',
        '} catch { exit 1 }'
    )
    $code = Invoke-PcElevated ($lines -join "`r`n")
    if ($code -eq 0 -and (Test-AdminTask)) {
        Remove-AutostartShortcut
        if (Confirm-Action "Готово: права администратора включены.`n`nПерезапустить виджет с этими правами прямо сейчас?") {
            Start-AdminTaskLater
            $window.Close()
        } else {
            Show-PcReport 'Хорошо. С правами администратора виджет запустится при следующем входе в Windows.' 'Neon Monitor'
        }
    } elseif ($code -eq -1) {
        Show-PcReport 'Не получилось: подтверждение Windows отклонено. Ничего не изменено.' 'Neon Monitor'
    } else {
        Show-PcReport ('Не получилось включить права администратора (код ' + $code + '). Попробуйте ещё раз. Если не помогло, пришлите журнал ошибок.') 'Neon Monitor'
    }
}

function Remove-AdminMode {
    $question = "Убрать права администратора у виджета?`n`nЗадача автозапуска и защищённая копия файлов будут удалены. Уже запущенный виджет продолжит работать. Обычный автозапуск потом можно включить пунктом «Запускать вместе с Windows».`n`nWindows попросит подтверждение."
    if (-not (Confirm-Action $question)) { return }
    $lines = @(
        '$ErrorActionPreference = "SilentlyContinue"',
        ('Unregister-ScheduledTask -TaskName "' + $pcTask + '" -Confirm:$false'),
        '$dir = Join-Path $env:ProgramFiles "NeonMonitor"',
        'if (Test-Path -LiteralPath $dir) { Remove-Item -LiteralPath $dir -Recurse -Force }',
        'exit 0'
    )
    $code = Invoke-PcElevated ($lines -join "`r`n")
    if ($code -eq 0 -and -not (Test-AdminTask)) {
        Show-PcReport 'Готово: права администратора убраны. Чтобы виджет снова запускался вместе с Windows, включите «Запускать вместе с Windows».' 'Neon Monitor'
    } elseif ($code -eq -1) {
        Show-PcReport 'Не получилось: подтверждение Windows отклонено. Ничего не изменено.' 'Neon Monitor'
    } else {
        Show-PcReport 'Не получилось убрать права администратора до конца. Попробуйте ещё раз.' 'Neon Monitor'
    }
}

function Restart-AsAdmin {
    if (-not (Test-AdminTask)) {
        Show-PcReport 'Права администратора ещё не включены. Сначала выберите «Дать права администратора навсегда».' 'Neon Monitor'
        return
    }
    if ($pcAdmin) {
        Show-PcReport 'Виджет уже работает с правами администратора.' 'Neon Monitor'
        return
    }
    if (Confirm-Action 'Перезапустить виджет с правами администратора?') {
        Start-AdminTaskLater
        $window.Close()
    }
}

function Update-AdminMenu {
    $exists = Test-AdminTask
    $caption = 'Сейчас: обычный режим'
    if ($pcAdmin) { $caption = 'Сейчас: с правами администратора' }
    if ($exists) { $caption = $caption + ' · автозапуск с правами включён' }
    $itemAdminState.Header = $caption
    if ($exists) { $itemAdminOn.Header = 'Обновить копию и права администратора...' }
    else { $itemAdminOn.Header = 'Дать права администратора навсегда...' }
    $itemAdminRun.IsEnabled = ($exists -and -not $pcAdmin)
    $itemAdminOff.IsEnabled = $exists
    if ($exists) {
        $itemAuto.IsChecked = $true
        $itemAuto.IsEnabled = $false
    } else {
        $itemAuto.IsEnabled = $true
    }
}
