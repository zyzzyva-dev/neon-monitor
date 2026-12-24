function Format-Size([double]$bytes) {
    if ($bytes -ge 1GB) { return ('{0:N1} ГБ' -f ($bytes / 1GB)) }
    if ($bytes -ge 1MB) { return ('{0:N0} МБ' -f ($bytes / 1MB)) }
    return ('{0:N0} КБ' -f ($bytes / 1KB))
}

function Get-Mean($list) {
    $items = @($list)
    if ($items.Count -eq 0) { return -1.0 }
    $sum = 0.0
    foreach ($value in $items) { $sum += [double]$value }
    return ($sum / $items.Count)
}

function Get-Peak($list) {
    $best = -1.0
    foreach ($value in @($list)) { if ([double]$value -gt $best) { $best = [double]$value } }
    return $best
}

function Test-Protected([string]$name) {
    # system programs and the console windows that are never offered for closing
    $list = @('system', 'idle', 'registry', 'smss', 'csrss', 'wininit', 'winlogon', 'services', 'lsass', 'svchost', 'dwm', 'explorer',
        'fontdrvhost', 'msmpeng', 'tiworker', 'trustedinstaller', 'searchindexer', 'powershell', 'pwsh', 'conhost', 'windowsterminal',
        'cmd', 'audiodg', 'sihost', 'taskhostw', 'ctfmon', 'runtimebroker', 'shellexperiencehost', 'startmenuexperiencehost',
        'searchhost', 'textinputhost', 'securityhealthservice', 'spoolsv', 'nvdisplay.container', 'memory compression', 'taskmgr', 'wmiprvse')
    return ($list -contains $name.ToLower())
}

function Test-Closable([string]$name) {
    # only a program with its own window can be closed from the widget
    if (-not $name) { return $false }
    if (Test-Protected $name) { return $false }
    $found = $false
    foreach ($proc in @([System.Diagnostics.Process]::GetProcessesByName($name))) {
        try { if ($proc.MainWindowHandle -ne [IntPtr]::Zero) { $found = $true } } catch {}
        $proc.Dispose()
    }
    return $found
}

function Get-ProcAdvice([string]$name) {
    $key = $name.ToLower()
    if ($key -match '^(msmpeng|mpdefendercoreservice|nissrv)$') { return 'Это Защитник Windows: он проверяет файлы. Обычно проверка заканчивается сама за несколько минут.' }
    if ($key -match '^(tiworker|trustedinstaller|usoclient|wuauclt)$') { return 'Windows устанавливает обновления. Дождитесь окончания и перезагрузите ПК.' }
    if ($key -match '^(searchindexer|searchprotocolhost|searchfilterhost)$') { return 'Это индексация поиска Windows. Нагрузка временная, после завершения пройдёт.' }
    if ($key -match '^(chrome|msedge|firefox|opera|browser|brave|vivaldi)$') { return 'Это браузер: закройте лишние вкладки и отключите ненужные расширения.' }
    if ($key -eq 'onedrive') { return 'OneDrive синхронизирует файлы. Нагрузка пройдёт после окончания синхронизации.' }
    if ($key -match '^(vmmem|vmmemwsl|virtualboxvm|vmware-vmx|vmware)$') { return 'Это виртуальная машина или WSL: остановите её, если она сейчас не нужна.' }
    if ($key -eq 'svchost') { return 'Это системная служба Windows: в Диспетчере задач раскройте svchost, чтобы увидеть, какая именно.' }
    if ($key -eq 'system') { return 'Это системные операции Windows (подкачка, обновления, антивирус).' }
    if ($key -match '^(steam|steamwebhelper|epicgameslauncher|battle\.net|origin)$') { return 'Это игровой магазин: он часто качает или обновляет игры в фоне. Поставьте загрузку на паузу.' }
    if ($key -match '^(qbittorrent|utorrent|bittorrent)$') { return 'Это торрент-клиент: приостановите раздачи и загрузки.' }
    return ''
}

function Get-DiskHealth {
    # one object per physical disk: type, state, temperature, wear, errors, drive letters
    $result = New-Object System.Collections.ArrayList
    $physical = @()
    try { $physical = @(Get-PhysicalDisk -ErrorAction Stop) } catch {}
    $smart = @{}
    try {
        foreach ($drive in @(Get-WmiObject -Class Win32_DiskDrive)) { $smart[[string]$drive.Index] = [string]$drive.Status }
    } catch {}
    foreach ($disk in $physical) {
        try {
            $id = [string]$disk.DeviceId
            $bus = [string]$disk.BusType
            $media = [string]$disk.MediaType
            if ($bus -match 'Virtual|Spaces') { continue }
            $kind = 'диск'
            $isHdd = $false
            if ($bus -eq 'NVMe') { $kind = 'NVMe SSD' }
            elseif ($media -eq 'SSD') { $kind = 'SSD' }
            elseif ($media -eq 'HDD') { $kind = 'HDD'; $isHdd = $true }
            elseif ($bus -eq 'USB') { $kind = 'USB-накопитель' }
            if ($bus -eq 'USB' -and $kind -ne 'USB-накопитель') { $kind = $kind + ' (USB)' }

            $temp = -1
            $wear = -1
            $hours = -1
            $badRead = 0
            $badWrite = 0
            try {
                $counter = $disk | Get-StorageReliabilityCounter -ErrorAction Stop
                if ($counter -ne $null) {
                    if ($counter.Temperature -ne $null -and [int]$counter.Temperature -gt 0) { $temp = [int]$counter.Temperature }
                    if ($counter.Wear -ne $null) { $wear = [int]$counter.Wear }
                    if ($counter.PowerOnHours -ne $null) { $hours = [int64]$counter.PowerOnHours }
                    if ($counter.ReadErrorsUncorrected -ne $null) { $badRead = [int64]$counter.ReadErrorsUncorrected }
                    if ($counter.WriteErrorsUncorrected -ne $null) { $badWrite = [int64]$counter.WriteErrorsUncorrected }
                }
            } catch {}

            $letters = ''
            try {
                $marks = @()
                foreach ($part in @(Get-Partition -DiskNumber ([int]$id))) {
                    if ([int]$part.DriveLetter -gt 0) { $marks += ([string]$part.DriveLetter + ':') }
                }
                $letters = $marks -join ' '
            } catch {}

            $healthText = 'нет данных'
            $health = [string]$disk.HealthStatus
            if ($health -eq 'Healthy') { $healthText = 'здоров' }
            elseif ($health -eq 'Warning') { $healthText = 'есть предупреждения' }
            elseif ($health -eq 'Unhealthy') { $healthText = 'неисправен' }

            $level = 0
            $short = ''
            $notes = New-Object System.Collections.ArrayList
            if ($health -eq 'Unhealthy' -or $smart[$id] -eq 'Pred Fail') {
                $level = 2
                $short = 'диск неисправен'
                [void]$notes.Add('Windows считает диск неисправным или предсказывает отказ. Срочно сделайте резервную копию важных файлов и замените диск.')
            } elseif ($health -eq 'Warning') {
                $level = 1
                $short = 'есть предупреждения'
                [void]$notes.Add('Windows видит проблемы с диском. Сделайте резервную копию и проверьте диск (в Проводнике: свойства диска, Сервис, Проверить).')
            }
            if ($temp -ge 0) {
                $hot = 70
                $burn = 80
                if ($isHdd) { $hot = 50; $burn = 60 }
                if ($temp -ge $burn) {
                    $level = 2
                    if (-not $short) { $short = ('перегрев ' + $temp + ' °C') }
                    [void]$notes.Add('Диск очень горячий. Улучшите обдув корпуса, а для SSD M.2 установите радиатор.')
                } elseif ($temp -ge $hot) {
                    if ($level -lt 1) { $level = 1 }
                    if (-not $short) { $short = ('жарко ' + $temp + ' °C') }
                    [void]$notes.Add('Диск тёплый, на грани нормы. Проверьте обдув корпуса.')
                }
            }
            if ($wear -ge 90) {
                $level = 2
                if (-not $short) { $short = ('износ ' + $wear + '%') }
                [void]$notes.Add('Ресурс SSD почти выработан. Держите свежую резервную копию и готовьте замену.')
            } elseif ($wear -ge 80) {
                if ($level -lt 1) { $level = 1 }
                if (-not $short) { $short = ('износ ' + $wear + '%') }
                [void]$notes.Add('Ресурс SSD заметно выработан. Заранее планируйте замену.')
            }
            if (($badRead + $badWrite) -gt 0) {
                if ($level -lt 1) { $level = 1 }
                if (-not $short) { $short = 'ошибки чтения или записи' }
                [void]$notes.Add(('Есть неисправленные ошибки диска: чтение ' + $badRead + ', запись ' + $badWrite + '.'))
            }

            $size = 0
            try { $size = [int][Math]::Round([double]$disk.Size / 1GB) } catch {}
            [void]$result.Add((New-Object PSObject -Property @{
                Name = ([string]$disk.FriendlyName).Trim()
                Kind = $kind
                IsHdd = $isHdd
                SizeGb = $size
                Letters = $letters
                HealthText = $healthText
                Temp = $temp
                Wear = $wear
                Hours = $hours
                Level = $level
                Short = $short
                Notes = @($notes.ToArray())
            }))
        } catch {}
    }
    return $result.ToArray()
}

function Get-VolumeHealth {
    # free space of every fixed drive
    $list = New-Object System.Collections.ArrayList
    foreach ($drive in [System.IO.DriveInfo]::GetDrives()) {
        try {
            if ($drive.DriveType -eq 'Fixed' -and $drive.IsReady -and $drive.TotalSize -gt 0) {
                $free = [double]$drive.TotalFreeSpace / 1GB
                $total = [double]$drive.TotalSize / 1GB
                $percent = 100.0 * [double]$drive.TotalFreeSpace / [double]$drive.TotalSize
                $level = 0
                if ($free -lt 20 -or $percent -lt 10) { $level = 1 }
                if ($free -lt 10 -or $percent -lt 5) { $level = 2 }
                [void]$list.Add((New-Object PSObject -Property @{
                    Letter = $drive.Name.Substring(0, 2)
                    FreeGb = $free
                    TotalGb = $total
                    Percent = $percent
                    Level = $level
                }))
            }
        } catch {}
    }
    return $list.ToArray()
}

function Format-DiskReport($disks, $volumes) {
    $lines = New-Object System.Collections.ArrayList
    $worst = 0
    $disks = @($disks)
    $volumes = @($volumes)
    if ($disks.Count -eq 0) {
        [void]$lines.Add('Windows не отдала сведения о накопителях (возможно, нужны права администратора).')
    }
    foreach ($d in $disks) {
        $title = [string]$d.Name + ' (' + [string]$d.Kind + ', ' + [string]$d.SizeGb + ' ГБ)'
        if ($d.Letters) { $title = $title + ' · ' + [string]$d.Letters }
        [void]$lines.Add($title)
        $parts = @('состояние: ' + [string]$d.HealthText)
        if ($d.Temp -ge 0) { $parts += ('температура ' + [string]$d.Temp + ' °C') }
        if ($d.Wear -ge 0) { $parts += ('износ ' + [string]$d.Wear + '%') }
        if ($d.Hours -ge 0) { $parts += ('наработка ' + ('{0:N0}' -f [double]$d.Hours) + ' ч') }
        [void]$lines.Add('   ' + ($parts -join ' · '))
        if ($d.Temp -lt 0 -and $d.Wear -lt 0) {
            [void]$lines.Add('   Этот диск не отдаёт температуру и износ (так бывает с некоторыми моделями и USB-дисками).')
        }
        foreach ($note in @($d.Notes)) { [void]$lines.Add('   ! ' + [string]$note) }
        [void]$lines.Add('')
        if ($d.Level -gt $worst) { $worst = $d.Level }
    }
    $spaceLevel = 0
    if ($volumes.Count -gt 0) {
        [void]$lines.Add('Свободное место:')
        foreach ($v in $volumes) {
            $row = '   ' + [string]$v.Letter + ' ' + ('{0:N0}' -f $v.FreeGb) + ' ГБ из ' + ('{0:N0}' -f $v.TotalGb) + ' ГБ (' + ('{0:N0}' -f $v.Percent) + '%)'
            if ($v.Level -eq 2) { $row = $row + ' — места почти нет' }
            elseif ($v.Level -eq 1) { $row = $row + ' — места маловато' }
            [void]$lines.Add($row)
            if ($v.Level -gt $spaceLevel) { $spaceLevel = $v.Level }
        }
        [void]$lines.Add('')
    }
    if ($worst -ge 2) { [void]$lines.Add('Вывод: есть диск в опасном состоянии. Сделайте резервную копию важных файлов прямо сейчас.') }
    elseif ($worst -eq 1 -or $spaceLevel -ge 1) {
        [void]$lines.Add('Вывод: есть замечания, они описаны выше.')
        if ($spaceLevel -ge 1) { [void]$lines.Add('Освободить место поможет Neon Tools (очистка временных файлов).') }
    }
    elseif ($disks.Count -gt 0) { [void]$lines.Add('Вывод: все диски в порядке.') }
    $anyData = $false
    foreach ($d in $disks) { if ($d.Temp -ge 0 -or $d.Wear -ge 0) { $anyData = $true } }
    if ($disks.Count -gt 0 -and -not $anyData) {
        $isAdmin = $false
        try { $isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator) } catch {}
        if (-not $isAdmin) { [void]$lines.Add('Температуру и износ Windows часто отдаёт только программам с правами администратора. Попробуйте запустить виджет от имени администратора.') }
    }
    [void]$lines.Add('')
    [void]$lines.Add('Температуру и износ диск сообщает сам (S.M.A.R.T.). Это оценка самого диска, а не гарантия.')
    return ($lines -join "`r`n")
}
