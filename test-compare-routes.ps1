# ==============================================================================
# test-compare-routes.ps1
# Сравнивает AllowedIPs из warp-ru.conf с:
#   1) активными allowed-ips в драйвере WireGuard (wg show),
#   2) реальной таблицей маршрутизации Windows (Get-NetRoute).
# ==============================================================================

param([string]$ScriptDir = "")

$ProgramFiles64 = if ($env:ProgramW6432) { $env:ProgramW6432 } else { $env:ProgramFiles }
$WGDir      = "$ProgramFiles64\WireGuard"
$WgExe      = "$WGDir\wg.exe"
$ConfDir    = if ($ScriptDir -and (Test-Path "$ScriptDir\warp-ru.conf")) { $ScriptDir } else { "C:\WireGuardProject" }
$FinalConf  = "$ConfDir\warp-ru.conf"
$TunnelName = "warp-ru"

function Write-Header { param([string]$t) Write-Host "`n=== $t ===" -ForegroundColor Cyan }
function Write-OK     { param([string]$t) Write-Host "  $t" -ForegroundColor Green }
function Write-Warn   { param([string]$t) Write-Host "  $t" -ForegroundColor Yellow }
function Write-Err    { param([string]$t) Write-Host "  $t" -ForegroundColor Red }
function Write-Dim    { param([string]$t) Write-Host "  $t" -ForegroundColor DarkGray }

Write-Host ""
Write-Host "  WARP-RU Route Comparison" -ForegroundColor White
Write-Host "  -----------------------------" -ForegroundColor DarkGray

# --- Предварительные проверки ---
Write-Header "Предварительные проверки"

if (-not (Test-Path $WgExe)) {
    Write-Err "wg.exe не найден: $WgExe"
    Write-Err "Установите WireGuard: https://www.wireguard.com/install/"
    pause; exit 1
}
Write-OK "wg.exe найден"

if (-not (Test-Path $FinalConf)) {
    Write-Err "warp-ru.conf не найден: $FinalConf"
    Write-Err "Запустите run-update.cmd для генерации конфига"
    pause; exit 1
}
Write-OK "warp-ru.conf найден: $FinalConf"

# --- Статус туннеля ---
Write-Header "Статус туннеля"

$wgOut = & $WgExe show $TunnelName 2>&1
$tunnelUp = ($LASTEXITCODE -eq 0 -and (($wgOut -join "`n") -match "interface:"))

if (-not $tunnelUp) {
    Write-Warn "Туннель $TunnelName не запущен"
    Write-Warn "Для сравнения активных маршрутов туннель должен быть запущен"
    Write-Dim  "Запустите run-update.cmd и повторите"

    Write-Header "Содержимое warp-ru.conf (туннель не активен)"
    $confIPs = @()
    $inPeer  = $false
    foreach ($line in (Get-Content $FinalConf)) {
        $t = $line.Trim()
        if ($t -eq "[Peer]") { $inPeer = $true; continue }
        if ($t -match '^\[') { $inPeer = $false }
        if ($inPeer -and $t -match "^AllowedIPs\s*=\s*(.+)") {
            $confIPs = @($Matches[1] -split "," | ForEach-Object { $_.Trim() } | Where-Object { $_ -match "^\d" })
            break
        }
    }
    Write-OK   "Блоков в конфиге: $($confIPs.Count)"
    $dnsEntries = @($confIPs | Where-Object { $_ -match "/32$" })
    Write-Dim  "DNS /32 записей: $($dnsEntries.Count) — $($dnsEntries -join ', ')"
    pause; exit 0
}

Write-OK "Туннель $TunnelName активен"

# --- Читаем AllowedIPs из конфига ---
Write-Header "Разбор warp-ru.conf"

$confIPs = @()
$inPeer  = $false
foreach ($line in (Get-Content $FinalConf)) {
    $t = $line.Trim()
    if ($t -eq "[Peer]") { $inPeer = $true; continue }
    if ($t -match '^\[') { $inPeer = $false }
    if ($inPeer -and $t -match "^AllowedIPs\s*=\s*(.+)") {
        $confIPs = @($Matches[1] -split "," | ForEach-Object { $_.Trim() } | Where-Object { $_ })
        break
    }
}

$confIPv4 = @($confIPs | Where-Object { $_ -match "^\d+\.\d+\.\d+\.\d+/\d+$" })
$confIPv6 = @($confIPs | Where-Object { $_ -match ":" })

Write-OK  "Всего записей в конфиге: $($confIPs.Count)"
Write-Dim "  IPv4: $($confIPv4.Count)"
Write-Dim "  IPv6: $($confIPv6.Count)"

$dnsInConf = @($confIPv4 | Where-Object { $_ -match "/32$" })
if ($dnsInConf.Count -gt 0) {
    Write-OK "DNS /32 записи: $($dnsInConf -join ', ')"
} else {
    Write-Warn "DNS /32 записи отсутствуют — DNS может идти мимо туннеля"
}

# --- 1. Читаем активные AllowedIPs из wg show ---
Write-Header "Драйвер WireGuard (wg show allowed-ips)"

$dumpOut = & $WgExe show $TunnelName allowed-ips 2>&1
$activeIPs = New-Object 'System.Collections.Generic.List[string]'
foreach ($line in $dumpOut) {
    $line.Trim() -split "\s+" | ForEach-Object {
        $entry = $_.Trim()
        if ($entry -match "^\d+\.\d+\.\d+\.\d+/\d+$" -or $entry -match "^[\da-f:]+/\d+$") {
            $activeIPs.Add($entry)
        }
    }
}

$activeIPv4 = @($activeIPs | Where-Object { $_ -match "^\d+\.\d+\.\d+\.\d+/\d+$" })
Write-OK  "Всего allowed-ips в драйвере: $($activeIPs.Count)"
Write-Dim "  IPv4: $($activeIPv4.Count)"

$confSet   = New-Object 'System.Collections.Generic.HashSet[string]'
foreach ($x in $confIPv4)   { [void]$confSet.Add($x) }
$activeSet = New-Object 'System.Collections.Generic.HashSet[string]'
foreach ($x in $activeIPv4) { [void]$activeSet.Add($x) }

$onlyInConf = @($confIPv4   | Where-Object { -not $activeSet.Contains($_) })
$onlyActive = @($activeIPv4 | Where-Object { -not $confSet.Contains($_) })
$matched    = @($confIPv4   | Where-Object { $activeSet.Contains($_) })

Write-OK "Совпадают с драйвером: $($matched.Count) из $($confIPv4.Count)"

if ($onlyInConf.Count -eq 0 -and $onlyActive.Count -eq 0) {
    Write-OK "Драйвер WireGuard полностью соответствует warp-ru.conf"
} else {
    if ($onlyInConf.Count -gt 0) {
        Write-Warn "В конфиге но НЕ в драйвере ($($onlyInConf.Count) блоков):"
        $onlyInConf | Select-Object -First 20 | ForEach-Object { Write-Dim "  - $_" }
        if ($onlyInConf.Count -gt 20) { Write-Dim "  ... и ещё $($onlyInConf.Count - 20)" }
    }
    if ($onlyActive.Count -gt 0) {
        Write-Warn "В драйвере но НЕ в конфиге ($($onlyActive.Count) блоков):"
        $onlyActive | Select-Object -First 20 | ForEach-Object { Write-Dim "  - $_" }
        if ($onlyActive.Count -gt 20) { Write-Dim "  ... и ещё $($onlyActive.Count - 20)" }
    }
}

# --- 2. Проверяем таблицу маршрутов Windows (Get-NetRoute) ---
Write-Header "Таблица маршрутизации Windows (Get-NetRoute)"

$osMismatch = 0
if (Get-Command Get-NetRoute -ErrorAction SilentlyContinue) {
    $osRoutes = @(Get-NetRoute -InterfaceAlias $TunnelName -AddressFamily IPv4 -ErrorAction SilentlyContinue |
        Select-Object -ExpandProperty DestinationPrefix)
    $osSet = New-Object 'System.Collections.Generic.HashSet[string]'
    foreach ($r in $osRoutes) { [void]$osSet.Add($r) }

    $missingInOs = @($confIPv4 | Where-Object { -not $osSet.Contains($_) })
    Write-OK "IPv4 маршрутов Windows на интерфейсе ${TunnelName}: $($osRoutes.Count)"
    if ($missingInOs.Count -eq 0) {
        Write-OK "Все IPv4 подсети из warp-ru.conf присутствуют в таблице маршрутов Windows"
    } else {
        $osMismatch = $missingInOs.Count
        Write-Warn "В warp-ru.conf есть, но ОТСУТСТВУЮТ в маршрутах Windows ($($missingInOs.Count) блоков):"
        $missingInOs | Select-Object -First 20 | ForEach-Object { Write-Dim "  - $_" }
        if ($missingInOs.Count -gt 20) { Write-Dim "  ... и ещё $($missingInOs.Count - 20)" }
        Write-Warn "Причина: маршруты ОС рассинхронизированы — перезапустите обновление через run-update.cmd"
    }
} else {
    Write-Dim "Командлет Get-NetRoute недоступен"
}

# --- Итог ---
Write-Header "Итог"

$confDate = if (Test-Path $FinalConf) { (Get-Item $FinalConf).LastWriteTime.ToString("yyyy-MM-dd HH:mm:ss") } else { "?" }
Write-Dim "warp-ru.conf последний раз изменён: $confDate"

$lastRunFile = "$ConfDir\ru-last-run.txt"
if (Test-Path $lastRunFile) {
    Write-Dim "Последний успешный запуск скрипта: $((Get-Content $lastRunFile -Raw).Trim())"
}

$totalMismatch = $onlyInConf.Count + $onlyActive.Count + $osMismatch
$syncStatus = if ($totalMismatch -eq 0) {
    "SYNC OK — конфиг, драйвер и таблица маршрутов Windows полностью синхронизированы"
} else {
    "SYNC MISMATCH — расхождение ($totalMismatch)"
}

Write-Host ""
Write-Host "  $syncStatus" -ForegroundColor $(if ($totalMismatch -eq 0) { "Green" } else { "Yellow" })
Write-Host ""

pause
