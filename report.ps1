# ============================================================
#  report.ps1 — отчёт по собранным данным мониторинга
#  Показывает: список и статистику обрывов, распределение по часам,
#  потери пакетов, связанные события Windows и итоговый вывод.
#  Запуск: show_report.bat  или  powershell -File report.ps1 -Days 7
# ============================================================
param(
    [int]$Days = 7,        # за сколько последних дней строить отчёт
    [switch]$NoEvents      # пропустить анализ журналов Windows (быстрее)
)

$ErrorActionPreference = 'Continue'
try { [Console]::OutputEncoding = [System.Text.Encoding]::UTF8 } catch {}

$LogDir = Join-Path $PSScriptRoot 'logs'
$OutagesCsv = Join-Path $LogDir 'outages.csv'
$cutoff = (Get-Date).AddDays(-$Days)

function Format-Dur([double]$sec) {
    if ($sec -lt 60)   { return ("{0:N0} сек" -f $sec) }
    if ($sec -lt 3600) { return ("{0:N0} мин {1:N0} сек" -f [math]::Floor($sec/60), ($sec % 60)) }
    return ("{0:N0} ч {1:N0} мин" -f [math]::Floor($sec/3600), [math]::Floor(($sec % 3600)/60))
}

Write-Host ''
Write-Host ("=== ОТЧЁТ ПО СТАБИЛЬНОСТИ ИНТЕРНЕТА (последние {0} дн., до {1}) ===" -f $Days, (Get-Date -Format 'yyyy-MM-dd HH:mm')) -ForegroundColor Cyan
Write-Host ''

# ---------- 1. Обрывы ----------
$outages = @()
if (Test-Path $OutagesCsv) {
    $outages = @(Import-Csv -Path $OutagesCsv -Delimiter ';' | ForEach-Object {
        $st = $null
        try { $st = [datetime]::ParseExact($_.start, 'yyyy-MM-dd HH:mm:ss', $null) } catch {}
        if ($st -and $st -ge $cutoff) {
            $_ | Add-Member -NotePropertyName StartDt -NotePropertyValue $st -PassThru
        }
    } | Where-Object { $_ })
}

if ($outages.Count -eq 0) {
    Write-Host 'Обрывов за этот период не зафиксировано (или мониторинг ещё не собрал данные).' -ForegroundColor Green
} else {
    $icmp = @($outages | Where-Object { $_.type -ne 'DNS' })
    $dns  = @($outages | Where-Object { $_.type -eq 'DNS' })
    $totalDown = ($icmp | Measure-Object -Property duration_s -Sum).Sum
    Write-Host ("Всего обрывов интернета: {0}   |   проблем DNS: {1}" -f $icmp.Count, $dns.Count) -ForegroundColor White
    if ($icmp.Count -gt 0) {
        $stats = $icmp | Measure-Object -Property duration_s -Average -Maximum
        $worst = $icmp | Sort-Object { [double]$_.duration_s } -Descending | Select-Object -First 1
        Write-Host ("Суммарный простой: {0}   |   средний обрыв: {1}   |   максимальный: {2} ({3})" -f `
            (Format-Dur $totalDown), (Format-Dur $stats.Average), (Format-Dur $stats.Maximum), $worst.start)
    }
    Write-Host ''
    Write-Host 'По типу проблемы:' -ForegroundColor White
    $outages | Group-Object type_ru | Sort-Object Count -Descending | ForEach-Object {
        Write-Host ("  {0,3} шт. ({1,3:N0}%)  {2}" -f $_.Count, (100 * $_.Count / $outages.Count), $_.Name)
    }

    Write-Host ''
    Write-Host 'В какие часы суток начинались обрывы:' -ForegroundColor White
    $byHour = $outages | Group-Object { $_.StartDt.Hour }
    $maxCnt = ($byHour | Measure-Object Count -Maximum).Maximum
    foreach ($g in ($byHour | Sort-Object { [int]$_.Name })) {
        $bar = '#' * [math]::Max(1, [math]::Round(30 * $g.Count / $maxCnt))
        Write-Host ("  {0:D2}:00–{1:D2}:59  {2,-30} {3}" -f [int]$g.Name, [int]$g.Name, $bar, $g.Count)
    }

    Write-Host ''
    Write-Host 'Последние обрывы (до 20):' -ForegroundColor White
    $outages | Sort-Object StartDt -Descending | Select-Object -First 20 |
        Select-Object @{n='Начало';e={$_.start}}, @{n='Длит., с';e={$_.duration_s}},
                      @{n='Тип';e={$_.type_ru}}, @{n='Wi-Fi';e={$_.ssid}}, @{n='Сигнал,%';e={$_.signal}} |
        Format-Table -AutoSize | Out-String | Write-Host
}

# ---------- 2. Потери пакетов по посекундным замерам ----------
Write-Host '--- Качество канала (по посекундным замерам) ---' -ForegroundColor Cyan
$total = 0; $gwTot = 0; $gwFail = 0; $p1Fail = 0; $p2Fail = 0
$rttSum = [double]0; $rttCnt = 0; $rttMax = 0; $rttHigh = 0
for ($d = 0; $d -le $Days; $d++) {
    $f = Join-Path $LogDir ("samples_{0}.csv" -f (Get-Date).AddDays(-$d).ToString('yyyy-MM-dd'))
    if (-not (Test-Path $f)) { continue }
    foreach ($line in [System.IO.File]::ReadLines($f)) {
        if ($line -match '^\W?time') { continue }
        $c = $line.Split(';')
        if ($c.Count -lt 10) { continue }
        $total++
        if ($c[1] -ne '') { $gwTot++; if ($c[1] -eq '0') { $gwFail++ } }
        if ($c[3] -eq '0') { $p1Fail++ }
        if ($c[5] -eq '0') { $p2Fail++ }
        if ($c[3] -eq '1' -and $c[4] -ne '') {
            $rtt = 0
            if ([double]::TryParse($c[4], [ref]$rtt)) {
                $rttSum += $rtt; $rttCnt++
                if ($rtt -gt $rttMax) { $rttMax = $rtt }
                if ($rtt -gt 200) { $rttHigh++ }
            }
        }
    }
}
if ($total -eq 0) {
    Write-Host 'Посекундных замеров пока нет.'
} else {
    Write-Host ("Замеров всего: {0} (~{1})" -f $total, (Format-Dur $total))
    if ($gwTot -gt 0) { Write-Host ("Потери до роутера:  {0:N2}%  ({1} из {2})" -f (100*$gwFail/$gwTot), $gwFail, $gwTot) }
    Write-Host ("Потери до 8.8.8.8:  {0:N2}%  ({1} из {2})" -f (100*$p1Fail/$total), $p1Fail, $total)
    Write-Host ("Потери до 1.1.1.1:  {0:N2}%  ({1} из {2})" -f (100*$p2Fail/$total), $p2Fail, $total)
    if ($rttCnt -gt 0) {
        Write-Host ("Пинг до 8.8.8.8: средний {0:N0} мс, максимум {1:N0} мс, замеров >200 мс: {2}" -f ($rttSum/$rttCnt), $rttMax, $rttHigh)
    }
}
Write-Host ''

# ---------- 3. События Windows рядом с обрывами ----------
$wifiDisconnects = 0
if (-not $NoEvents -and $outages.Count -gt 0) {
    Write-Host '--- События Windows во время обрывов (±2 мин) ---' -ForegroundColor Cyan
    $allEvents = @()
    try {
        $allEvents += Get-WinEvent -ErrorAction Stop -FilterHashtable @{
            LogName = 'Microsoft-Windows-WLAN-AutoConfig/Operational'; StartTime = $cutoff
        } | Where-Object { $_.Id -in 8000,8001,8002,8003,11001,11004,11005,11010,12011,12013 }
    } catch {}
    try {
        $allEvents += Get-WinEvent -ErrorAction Stop -MaxEvents 4000 -FilterHashtable @{
            LogName = 'System'; StartTime = $cutoff; Level = 1,2,3
        }
    } catch {}
    try {
        $allEvents += Get-WinEvent -ErrorAction Stop -FilterHashtable @{
            LogName = 'Microsoft-Windows-NetworkProfile/Operational'; StartTime = $cutoff; Id = 10000,10001
        }
    } catch {}

    $printed = 0
    foreach ($o in ($outages | Sort-Object StartDt -Descending | Select-Object -First 15)) {
        $from = $o.StartDt.AddSeconds(-120)
        $durS = 0; [void][double]::TryParse($o.duration_s, [ref]$durS)
        $to = $o.StartDt.AddSeconds($durS + 120)
        $near = @($allEvents | Where-Object { $_.TimeCreated -ge $from -and $_.TimeCreated -le $to })
        if ($near.Count -eq 0) { continue }
        $printed++
        Write-Host ("Обрыв {0} ({1} с, {2}):" -f $o.start, $o.duration_s, $o.type_ru) -ForegroundColor Yellow
        foreach ($e in ($near | Sort-Object TimeCreated | Select-Object -First 8)) {
            $msg = ($e.Message -replace '\s+', ' ')
            if ($msg.Length -gt 130) { $msg = $msg.Substring(0, 130) + '…' }
            Write-Host ("   {0:HH:mm:ss}  [{1} #{2}] {3}" -f $e.TimeCreated, $e.ProviderName, $e.Id, $msg)
            if ($e.Id -eq 8003) { $wifiDisconnects++ }
        }
        Write-Host ''
    }
    if ($printed -eq 0) { Write-Host 'Системных событий рядом с обрывами не найдено (значит, Windows не считала, что сеть отключалась — косвенно указывает на провайдера).'; Write-Host '' }
}

# ---------- 4. Вывод ----------
if ($outages.Count -gt 0) {
    Write-Host '--- ПРЕДВАРИТЕЛЬНЫЙ ВЫВОД ---' -ForegroundColor Cyan
    $icmp = @($outages | Where-Object { $_.type -ne 'DNS' })
    $local = @($icmp | Where-Object { $_.type -eq 'LOCAL' }).Count
    $prov  = @($icmp | Where-Object { $_.type -eq 'PROVIDER' }).Count
    $dnsN  = @($outages | Where-Object { $_.type -eq 'DNS' }).Count

    if ($icmp.Count -gt 0 -and $local / [math]::Max(1, $icmp.Count) -ge 0.6) {
        Write-Host '• Во время большинства обрывов НЕ ОТВЕЧАЛ ДАЖЕ РОУТЕР — проблема на вашей стороне (Wi-Fi/роутер/сетевой адаптер).' -ForegroundColor Yellow
        Write-Host '  Что проверить: перезагрузить/обновить роутер; в Диспетчере устройств у Wi-Fi адаптера снять галочку'
        Write-Host '  «Разрешить отключение этого устройства для экономии энергии»; обновить драйвер; попробовать кабель.'
        $sigs = @($icmp | Where-Object { $_.signal -ne '' } | ForEach-Object { [int]$_.signal })
        if ($sigs.Count -gt 0) {
            $avgSig = ($sigs | Measure-Object -Average).Average
            if ($avgSig -lt 55) { Write-Host ("  Сигнал Wi-Fi в моменты обрывов был слабым (в среднем {0:N0}%) — возможно, дело в расстоянии/помехах." -f $avgSig) -ForegroundColor Yellow }
        }
        if ($wifiDisconnects -ge 2) { Write-Host '  Windows фиксировала отключения Wi-Fi (событие 8003) — смотрите причину в событиях выше.' -ForegroundColor Yellow }
    } elseif ($icmp.Count -gt 0 -and $prov / [math]::Max(1, $icmp.Count) -ge 0.6) {
        Write-Host '• Роутер во время обрывов ОТВЕЧАЛ, а интернет пропадал — проблема у ПРОВАЙДЕРА или на линии до него.' -ForegroundColor Yellow
        Write-Host '  Обратитесь к провайдеру и приложите файл logs\outages.csv — там точное время и длительность каждого обрыва.'
    } elseif ($icmp.Count -gt 0) {
        Write-Host '• Картина смешанная — есть обрывы и локальные, и на стороне провайдера. Соберите данные ещё 2–3 дня.' -ForegroundColor Yellow
    }
    if ($dnsN -gt 0) {
        Write-Host ("• Зафиксировано проблем DNS: {0}. Можно сменить DNS на 8.8.8.8 / 1.1.1.1 в настройках адаптера." -f $dnsN) -ForegroundColor Yellow
    }
} else {
    Write-Host 'Совет: держите мониторинг запущенным минимум сутки, затем откройте отчёт снова.' -ForegroundColor DarkGray
}
Write-Host ''
