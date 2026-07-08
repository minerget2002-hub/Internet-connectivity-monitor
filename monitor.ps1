# ============================================================
#  monitor.ps1 — мониторинг стабильности интернета
#  Каждую секунду пингует: шлюз (роутер), 8.8.8.8, 1.1.1.1.
#  Периодически проверяет DNS и сигнал Wi-Fi.
#  Фиксирует каждый обрыв: время, длительность, тип проблемы.
#  Логи: папка .\logs (outages.csv, samples_ДАТА.csv, journal.log)
# ============================================================
param(
    [int]$IntervalMs      = 1000,  # период замера
    [int]$PingTimeoutMs   = 900,   # таймаут одного пинга
    [int]$FailThreshold   = 2,     # сколько неудачных замеров подряд = обрыв
    [int]$OkThreshold     = 2,     # сколько удачных подряд = восстановление
    [int]$DnsCheckEverySec  = 15,  # как часто проверять DNS
    [int]$WifiCheckEverySec = 5,   # как часто опрашивать Wi-Fi
    [int]$MaxSeconds      = 0      # 0 = работать бесконечно (для тестов можно ограничить)
)

$ErrorActionPreference = 'Continue'
try { [Console]::OutputEncoding = [System.Text.Encoding]::UTF8 } catch {}

$LogDir = Join-Path $PSScriptRoot 'logs'
New-Item -ItemType Directory -Force -Path $LogDir | Out-Null
$OutagesCsv = Join-Path $LogDir 'outages.csv'
$JournalLog = Join-Path $LogDir 'journal.log'

$Utf8Bom = New-Object System.Text.UTF8Encoding($true)
if (-not (Test-Path $OutagesCsv)) {
    [System.IO.File]::WriteAllLines($OutagesCsv,
        @('start;end;duration_s;type;type_ru;gateway;ssid;signal;details'), $Utf8Bom)
}

function Write-Journal([string]$Msg, [string]$Color = 'Gray') {
    $line = "{0}  {1}" -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Msg
    Add-Content -Path $JournalLog -Value $line -Encoding UTF8
    Write-Host $line -ForegroundColor $Color
}

function Get-DefaultGateway {
    try {
        $r = Get-NetRoute -DestinationPrefix '0.0.0.0/0' -ErrorAction Stop |
             Sort-Object RouteMetric, ifMetric | Select-Object -First 1
        if ($r) { return [string]$r.NextHop }
    } catch {}
    return $null
}

function Get-WifiInfo {
    $info = @{ SSID = ''; Signal = $null }
    try {
        $out = netsh wlan show interfaces 2>$null
        foreach ($line in $out) {
            if ($line -match '^\s+SSID\s*:\s*(.+)$')        { $info.SSID   = $Matches[1].Trim() }
            elseif ($line -match ':\s*(\d{1,3})\s*%\s*$')   { $info.Signal = [int]$Matches[1] }
        }
    } catch {}
    return $info
}

$DnsHosts = @('www.google.com', 'ya.ru', 'www.wikipedia.org', 'www.cloudflare.com')
function Test-Dns {
    $dnsHost = $DnsHosts[(Get-Random -Maximum $DnsHosts.Count)]
    try {
        $t = [System.Net.Dns]::GetHostAddressesAsync($dnsHost)
        if ($t.Wait(2500) -and $t.Result.Count -gt 0) { return $true }
    } catch {}
    return $false
}

# Параллельный пинг нескольких целей за один заход
function Invoke-PingRound {
    param([string[]]$Targets)
    $jobs = @()
    foreach ($t in $Targets) {
        $p = New-Object System.Net.NetworkInformation.Ping
        $task = $null
        try { $task = $p.SendPingAsync($t, $PingTimeoutMs) } catch {}
        $jobs += [pscustomobject]@{ Ping = $p; Task = $task; Target = $t }
    }
    $tasks = @($jobs | Where-Object { $_.Task } | ForEach-Object { $_.Task })
    if ($tasks.Count -gt 0) {
        try { [void][System.Threading.Tasks.Task]::WaitAll($tasks, $PingTimeoutMs + 500) } catch {}
    }
    foreach ($j in $jobs) {
        $ok = $false; $ms = $null
        if ($j.Task -and $j.Task.IsCompleted -and -not $j.Task.IsFaulted) {
            try {
                if ($j.Task.Result.Status -eq [System.Net.NetworkInformation.IPStatus]::Success) {
                    $ok = $true; $ms = [long]$j.Task.Result.RoundtripTime
                }
            } catch {}
            try { $j.Ping.Dispose() } catch {}
        }
        [pscustomobject]@{ Target = $j.Target; Ok = $ok; Ms = $ms }
    }
}

function Close-Outage {
    param([datetime]$End, [string]$Note = '')
    $dur = [math]::Round(($End - $script:outageFirstFail).TotalSeconds)
    $type = 'PROVIDER'; $typeRu = 'Провайдер (роутер отвечал, интернета не было)'
    if ($script:outageSamples -gt 0 -and ($script:outageGwFail / $script:outageSamples) -gt 0.5) {
        if ($script:gwEverOk) {
            $type = 'LOCAL';   $typeRu = 'Локальная сеть (роутер/Wi-Fi не отвечал)'
        } else {
            $type = 'UNKNOWN'; $typeRu = 'Не определено (роутер вообще не отвечает на ping)'
        }
    }
    $details = "неудачных замеров: $($script:outageSamples)"
    if ($Note) { $details += "; $Note" }
    $sig = ''; if ($null -ne $script:outageMinSignal) { $sig = $script:outageMinSignal }
    $line = "{0};{1};{2};{3};{4};{5};{6};{7};{8}" -f `
        $script:outageFirstFail.ToString('yyyy-MM-dd HH:mm:ss'),
        $End.ToString('yyyy-MM-dd HH:mm:ss'),
        $dur, $type, $typeRu, $script:gateway, $script:wifi.SSID, $sig, $details
    Add-Content -Path $OutagesCsv -Value $line -Encoding UTF8
    $script:outagesTotal++
    Write-Journal (">>> ИНТЕРНЕТ ВОССТАНОВИЛСЯ. Простой: {0} сек. Тип: {1}" -f $dur, $typeRu) 'Green'
}

# ---------- инициализация ----------
$gateway   = Get-DefaultGateway
$gwEverOk  = $false
$wifi      = Get-WifiInfo
$dnsOk     = $true
$dnsFailStreak = 0
$dnsEventOpen  = $false
$dnsEventStart = $null

$consecFail = 0; $consecOk = 0
$inOutage = $false
$outageFirstFail = $null
$outageGwFail = 0; $outageSamples = 0
$outageMinSignal = $null
$outagesTotal = 0
$streakStart = $null; $okStart = $null

$startTime = Get-Date
$lastLoop = $startTime; $lastGwRefresh = $startTime
$lastWifiCheck = $startTime; $lastHeartbeat = $startTime
$lastDnsCheck = $startTime.AddDays(-1)

Write-Host ''
Write-Host '=== МОНИТОРИНГ ИНТЕРНЕТА ЗАПУЩЕН ===' -ForegroundColor Cyan
$wifiTxt = 'нет (кабель?)'
if ($wifi.SSID) { $wifiTxt = "$($wifi.SSID) ($($wifi.Signal)%)" }
Write-Journal ("Мониторинг запущен. Шлюз: {0} | Wi-Fi: {1} | замер каждые {2} мс" -f `
    $(if ($gateway) { $gateway } else { 'не найден!' }), $wifiTxt, $IntervalMs) 'Cyan'
Write-Host 'Не закрывайте это окно. Отчёт: show_report.bat (можно смотреть в любой момент).' -ForegroundColor DarkGray
Write-Host ''

# ---------- основной цикл ----------
try {
    while ($true) {
        $now = Get-Date
        if ($MaxSeconds -gt 0 -and ($now - $startTime).TotalSeconds -ge $MaxSeconds) { break }

        # обнаружение сна/зависания системы
        $gap = ($now - $lastLoop).TotalSeconds
        if ($gap -gt 10) {
            if ($inOutage) {
                Close-Outage -End $lastLoop -Note ("прервано паузой системы {0:N0} с" -f $gap)
                $inOutage = $false
            }
            Write-Journal ("Пауза в замерах {0:N0} с (сон/перегрузка системы) — счётчики сброшены" -f $gap) 'Yellow'
            $consecFail = 0; $consecOk = 0
        }
        $lastLoop = $now

        # периодическое обновление шлюза (смена сети)
        if (($now - $lastGwRefresh).TotalSeconds -ge 30) {
            $lastGwRefresh = $now
            $g2 = Get-DefaultGateway
            if ($g2 -ne $gateway) {
                Write-Journal ("Сменился шлюз: '{0}' -> '{1}' (переключение сети)" -f $gateway, $g2) 'Yellow'
                $gateway = $g2; $gwEverOk = $false
            }
        }

        # периодический опрос Wi-Fi
        if (($now - $lastWifiCheck).TotalSeconds -ge $WifiCheckEverySec) {
            $lastWifiCheck = $now
            $wifi = Get-WifiInfo
        }

        # пинги
        $targets = @('8.8.8.8', '1.1.1.1')
        if ($gateway) { $targets += $gateway }
        $res = @(Invoke-PingRound -Targets $targets)
        $p1 = $res[0]; $p2 = $res[1]
        $gw = $null
        if ($gateway -and $res.Count -ge 3) { $gw = $res[2] }
        if ($gw -and $gw.Ok) { $gwEverOk = $true }
        $netOk = ($p1.Ok -or $p2.Ok)

        # проверка DNS (только когда сеть по ICMP жива — иначе это обычный обрыв)
        if (($now - $lastDnsCheck).TotalSeconds -ge $DnsCheckEverySec) {
            $lastDnsCheck = $now
            $dnsOk = Test-Dns
            if (-not $dnsOk -and $netOk) {
                $dnsFailStreak++
                if (-not $dnsEventOpen -and $dnsFailStreak -ge 2) {
                    $dnsEventOpen = $true; $dnsEventStart = $now
                    Write-Journal '!!! ПРОБЛЕМА DNS: пинг по IP работает, но имена сайтов не разрешаются' 'Red'
                }
            } elseif ($dnsOk) {
                if ($dnsEventOpen) {
                    $durDns = [math]::Round(($now - $dnsEventStart).TotalSeconds)
                    $line = "{0};{1};{2};DNS;Проблема DNS (пинг работал, имена не разрешались);{3};{4};{5};" -f `
                        $dnsEventStart.ToString('yyyy-MM-dd HH:mm:ss'), $now.ToString('yyyy-MM-dd HH:mm:ss'),
                        $durDns, $gateway, $wifi.SSID, $wifi.Signal
                    Add-Content -Path $OutagesCsv -Value $line -Encoding UTF8
                    $outagesTotal++
                    Write-Journal (">>> DNS восстановился. Длительность проблемы ~{0} сек" -f $durDns) 'Green'
                }
                $dnsFailStreak = 0; $dnsEventOpen = $false
            }
        }

        # лог каждого замера (посекундный CSV, файл на день)
        $sampleFile = Join-Path $LogDir ("samples_{0}.csv" -f $now.ToString('yyyy-MM-dd'))
        if (-not (Test-Path $sampleFile)) {
            [System.IO.File]::WriteAllLines($sampleFile,
                @('time;gw_ok;gw_ms;p8888_ok;p8888_ms;p1111_ok;p1111_ms;dns_ok;wifi_signal;status'), $Utf8Bom)
        }
        $gwOkTxt = ''; $gwMsTxt = ''
        if ($gw) { $gwOkTxt = [int]$gw.Ok; $gwMsTxt = $gw.Ms }
        $status = 'OK'; if (-not $netOk) { $status = 'FAIL' }
        Add-Content -Path $sampleFile -Encoding UTF8 -Value ("{0};{1};{2};{3};{4};{5};{6};{7};{8};{9}" -f `
            $now.ToString('yyyy-MM-dd HH:mm:ss'), $gwOkTxt, $gwMsTxt,
            [int]$p1.Ok, $p1.Ms, [int]$p2.Ok, $p2.Ms, [int]$dnsOk, $wifi.Signal, $status)

        # логика обрыва/восстановления
        if (-not $netOk) {
            $consecOk = 0
            $consecFail++
            if ($consecFail -eq 1) { $streakStart = $now }
            if (-not $inOutage -and $consecFail -ge $FailThreshold) {
                $inOutage = $true
                $outageFirstFail = $streakStart
                $outageGwFail = 0; $outageSamples = 0; $outageMinSignal = $null
                $gwState = 'шлюз неизвестен'
                if ($gw -and $gw.Ok) { $gwState = 'роутер ОТВЕЧАЕТ — похоже на провайдера' }
                elseif ($gateway)    { $gwState = 'роутер НЕ отвечает — похоже на Wi-Fi/роутер' }
                Write-Journal ("!!! ПРОПАЛ ИНТЕРНЕТ ({0})" -f $gwState) 'Red'
            }
            if ($inOutage) {
                $outageSamples++
                if ($gateway -and $gw -and -not $gw.Ok) { $outageGwFail++ }
                if ($null -ne $wifi.Signal -and ($null -eq $outageMinSignal -or $wifi.Signal -lt $outageMinSignal)) {
                    $outageMinSignal = $wifi.Signal
                }
            }
        } else {
            $consecFail = 0
            $consecOk++
            if ($consecOk -eq 1) { $okStart = $now }
            if ($inOutage -and $consecOk -ge $OkThreshold) {
                Close-Outage -End $okStart
                $inOutage = $false
            }
        }

        # heartbeat в консоль раз в минуту
        if (($now - $lastHeartbeat).TotalSeconds -ge 60) {
            $lastHeartbeat = $now
            $f = { param($r) if ($r -and $r.Ok) { "$($r.Ms) мс" } else { 'нет ответа' } }
            $gwTxt = 'н/д'; if ($gateway) { $gwTxt = & $f $gw }
            $wTxt = '—'; if ($wifi.SSID) { $wTxt = "$($wifi.SSID) $($wifi.Signal)%" }
            $dTxt = 'ок'; if (-not $dnsOk) { $dTxt = 'СБОЙ' }
            Write-Host ("{0}  {1} | шлюз: {2} | 8.8.8.8: {3} | 1.1.1.1: {4} | DNS: {5} | Wi-Fi: {6} | обрывов за сеанс: {7}" -f `
                $now.ToString('HH:mm:ss'), $status, $gwTxt, (& $f $p1), (& $f $p2), $dTxt, $wTxt, $outagesTotal) -ForegroundColor DarkGray
        }

        # выдержать интервал
        $elapsed = ((Get-Date) - $now).TotalMilliseconds
        $sleepMs = [int]($IntervalMs - $elapsed)
        if ($sleepMs -gt 0) { Start-Sleep -Milliseconds $sleepMs }
    }
}
finally {
    if ($inOutage) { Close-Outage -End (Get-Date) -Note 'мониторинг остановлен во время обрыва' }
    Write-Journal ("Мониторинг остановлен. Обрывов за сеанс: {0}" -f $outagesTotal) 'Cyan'
}
