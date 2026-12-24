    $blockKeys    = 'cpu','graph','cores','ram','gpu','disks','diskio','dhealth','net','ping','netq','top','topcpu','info','uptime'
    $styleKeys    = 'Title','Theme','Custom','Opacity','Scale','OnTop','Clock','Order','Hidden','Compact','AlertOn','AlertSound','AlertCpu','AlertRam','AlertGpu','AlertDisk','AlertDelay','ForceOff','Deco','DecoLevel'

    function Get-Defaults {
        return @{ Title = 'NEON MONITOR'; Theme = 'neon'; Custom = '#00F0FF'; Opacity = '90'; Scale = '100'
                  OnTop = '0'; Clock = '1'; Order = ($blockKeys -join ','); Hidden = ''
                  Compact = '0'; AlertOn = '1'; AlertSound = '1'; AlertCpu = '95'; AlertRam = '90'
                  AlertGpu = '85'; AlertDisk = '10'; AlertDelay = '30'; ForceOff = '0'
                  Deco = 'off'; DecoLevel = '2' }
    }

    function Read-Style {
        $s = Get-Defaults
        if (Test-Path -LiteralPath $styleFile) {
            $lines = [System.IO.File]::ReadAllLines($styleFile, [System.Text.Encoding]::UTF8)
            if ($lines -notcontains 'End=1') { throw 'incomplete settings file' }
            foreach ($line in $lines) {
                $i = $line.IndexOf('=')
                if ($i -gt 0) { $s[$line.Substring(0, $i)] = $line.Substring($i + 1) }
            }
        }
        return $s
    }

    function Write-Style($s) {
        if (-not (Test-Path -LiteralPath $configDir)) { [void](New-Item -ItemType Directory -Path $configDir) }
        $lines = @(foreach ($key in $styleKeys) { $key + '=' + $s[$key] }) + 'End=1'
        [System.IO.File]::WriteAllLines($styleFile, [string[]]$lines, [System.Text.Encoding]::UTF8)
    }

    function Get-Int($value, [int]$default, [int]$min, [int]$max) {
        $n = 0
        if ([int]::TryParse([string]$value, [ref]$n)) { return [Math]::Max($min, [Math]::Min($max, $n)) }
        return $default
    }

    function Get-Order($s) {
        $list = New-Object System.Collections.ArrayList
        foreach ($key in ($s.Order -split ',')) {
            if (($blockKeys -contains $key) -and (-not $list.Contains($key))) { [void]$list.Add($key) }
        }
        # a block missing from a saved order goes right after the block that precedes it by default
        foreach ($key in $blockKeys) {
            if (-not $list.Contains($key)) {
                $at = $list.Count
                $before = [Array]::IndexOf($blockKeys, $key) - 1
                if ($before -ge 0) {
                    $found = $list.IndexOf($blockKeys[$before])
                    if ($found -ge 0) { $at = $found + 1 }
                }
                $list.Insert($at, $key)
            }
        }
