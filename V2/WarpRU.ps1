# ==============================================================================
# WarpRU.ps1 — WireGuard WARP-RU AutoStart v2
# Единственный скрипт. Все файлы хранятся рядом с ним.
#
# РЕЖИМЫ ЗАПУСКА:
#   .\WarpRU.ps1               — проверить/настроить всё кроме планировщика,
#                                сгенерировать cmd-скрипты, запустить основную логику
#   .\WarpRU.ps1 -Install      — то же самое + скрыть папку и создать задачу планировщика
#   .\WarpRU.ps1 -Uninstall    — удалить задачу планировщика (WireGuard не удаляется)
#   .\WarpRU.ps1 -Force        — принудительный запуск (игнорировать ru-last-run.txt)
#   .\WarpRU.ps1 -TestStatus   — показать статус туннелей warp-ru / warp-Inet и задачи
#   .\WarpRU.ps1 -TestRoutes   — сравнить warp-ru.conf с драйвером wg и маршрутами Windows
#   .\WarpRU.ps1 -TestSyncconf — (устаревший) диагностический тест wg syncconf
# ==============================================================================

param(
    [switch]$Install,
    [switch]$Uninstall,
    [switch]$Force,
    [switch]$TestStatus,
    [switch]$TestRoutes,
    [switch]$TestSyncconf
)

# ==============================================================================
# НАСТРОЙКИ
# ==============================================================================

$ScriptPath     = if ($MyInvocation.MyCommand.Path) { $MyInvocation.MyCommand.Path } else { Join-Path $PSScriptRoot "WarpRU.ps1" }
$WorkDir        = Split-Path $ScriptPath -Parent

$BaseConf       = Join-Path $WorkDir "warp-base.conf"
$InetTunnelName = "warp-Inet"
$InetConf       = Join-Path $WorkDir "$InetTunnelName.conf"
$FinalConf      = Join-Path $WorkDir "warp-ru.conf"
$PeerConf       = Join-Path $WorkDir "warp-peer.conf"
$TempRU         = Join-Path $WorkDir "ru-new.txt"
$LastRU         = Join-Path $WorkDir "ru-last.txt"
$LogFile        = Join-Path $WorkDir "warp.log"
$LastRunFile    = Join-Path $WorkDir "ru-last-run.txt"
$SourcesFile    = Join-Path $WorkDir "sources.txt"
$MaxLogLines    = 200
$MinCidrCount   = 100
$TestHosts      = @("1.1.1.1", "8.8.8.8")
$TunnelName     = "warp-ru"
$ServiceName    = 'WireGuardTunnel$warp-ru'
$InetServiceName = 'WireGuardTunnel$warp-Inet'
$TaskName       = "WireGuard-WARP-RU"

$ProgramFiles64 = if ($env:ProgramW6432) { $env:ProgramW6432 } else { $env:ProgramFiles }
$WGDir          = "$ProgramFiles64\WireGuard"
$ConfigsDir     = "$WGDir\Data\Configurations"
$DpapiFile      = "$ConfigsDir\$TunnelName.conf.dpapi"
$InetDpapiFile  = "$ConfigsDir\$InetTunnelName.conf.dpapi"
$WireGuardExe   = "$WGDir\wireguard.exe"
$WgExe          = "$WGDir\wg.exe"

$SourcesGitHubURL = "https://raw.githubusercontent.com/AlexandrVK/WireGuardProjectRu/main/sources.txt"
$WgcfReleasesUrl  = "https://api.github.com/repos/ViRb3/wgcf/releases/latest"

# Архитектура для выбора официального MSI установщика WireGuard (тихая установка)
$osArch = (Get-CimInstance Win32_OperatingSystem -ErrorAction SilentlyContinue).OSArchitecture
if (-not $osArch) { $osArch = $env:PROCESSOR_ARCHITECTURE }
if ($osArch -like "*ARM*") {
    $WireGuardMsiUrl = "https://download.wireguard.com/windows-client/wireguard-arm64-0.5.3.msi"
} elseif ([Environment]::Is64BitOperatingSystem) {
    $WireGuardMsiUrl = "https://download.wireguard.com/windows-client/wireguard-amd64-0.5.3.msi"
} else {
    $WireGuardMsiUrl = "https://download.wireguard.com/windows-client/wireguard-x86-0.5.3.msi"
}

[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

# ==============================================================================
# ВСПОМОГАТЕЛЬНЫЕ ФУНКЦИИ
# ==============================================================================

function Write-Log {
    param([string]$Text)
    $line = "$(Get-Date -Format 'yyyy-MM-dd HH:mm:ss') - $Text"
    if (Test-Path $WorkDir) {
        Add-Content -Path $LogFile -Value $line -Encoding UTF8 -ErrorAction SilentlyContinue
        $lines = Get-Content -Path $LogFile -Encoding UTF8 -ErrorAction SilentlyContinue
        if ($lines -and $lines.Count -gt $MaxLogLines) {
            $lines[-$MaxLogLines..-1] | Set-Content -Path $LogFile -Encoding UTF8 -ErrorAction SilentlyContinue
        }
    }
    Write-Host $line
}

function Test-IsInteractive {
    try {
        if (-not [Environment]::UserInteractive) { return $false }
        $identity = [System.Security.Principal.WindowsIdentity]::GetCurrent()
        if ($identity -and $identity.User -and $identity.User.Value -eq "S-1-5-18") {
            return $false
        }
        return $true
    } catch {
        return $false
    }
}

function Show-Error {
    param([string]$Text)
    Write-Log "ОШИБКА: $Text"
    if (Test-IsInteractive) {
        try {
            Add-Type -AssemblyName System.Windows.Forms -ErrorAction Stop
            [System.Windows.Forms.MessageBox]::Show(
                $Text, "WARP ошибка",
                [System.Windows.Forms.MessageBoxButtons]::OK,
                [System.Windows.Forms.MessageBoxIcon]::Error
            ) | Out-Null
        } catch {
            Write-Log "Не удалось отобразить диалог ошибки: $_"
        }
    }
}

function Show-Success {
    param([string]$Text)
    if (Test-IsInteractive) {
        try {
            Add-Type -AssemblyName System.Windows.Forms -ErrorAction Stop
            [System.Windows.Forms.MessageBox]::Show(
                $Text, "WARP — готово",
                [System.Windows.Forms.MessageBoxButtons]::OK,
                [System.Windows.Forms.MessageBoxIcon]::Information
            ) | Out-Null
        } catch {
            Write-Log "Не удалось отобразить диалог: $_"
        }
    }
}

function Confirm-Action {
    param([string]$Title, [string]$Message)
    if (-not (Test-IsInteractive)) { return $false }
    Add-Type -AssemblyName System.Windows.Forms -ErrorAction Stop
    $result = [System.Windows.Forms.MessageBox]::Show(
        $Message, $Title,
        [System.Windows.Forms.MessageBoxButtons]::YesNo,
        [System.Windows.Forms.MessageBoxIcon]::Question,
        [System.Windows.Forms.MessageBoxDefaultButton]::Button2
    )
    return ($result -eq [System.Windows.Forms.DialogResult]::Yes)
}

function Test-Admin {
    $identity  = [Security.Principal.WindowsIdentity]::GetCurrent()
    $principal = [Security.Principal.WindowsPrincipal]$identity
    return $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Exit-Success {
    param([string]$Reason, [switch]$ShowInstallSummary)
    Write-Log $Reason
    $today | Set-Content -Path $LastRunFile -Encoding ASCII
    Write-Log "Дата запуска сохранена: $today"
    if ($ShowInstallSummary -and $Install) {
        Show-Success "Установка завершена успешно!`n`n• Туннель $TunnelName установлен и запущен`n• Туннель $InetTunnelName (весь трафик через WARP) добавлен в список WireGuard`n• Задача планировщика '$TaskName' создана`n`nПапка: $WorkDir"
    }
    exit 0
}

function Exit-Fail {
    param([string]$Reason)
    Show-Error $Reason
    exit 1
}

function Test-TunnelActive {
    param([string]$Name)
    if (-not (Test-Path $WgExe)) { return $false }
    $out = & $WgExe show $Name 2>&1
    return ($LASTEXITCODE -eq 0 -and (($out -join "`n") -match "interface:"))
}

function Test-InternetAvailable {
    foreach ($h in $TestHosts) {
        if (Test-Connection -ComputerName $h -Count 1 -Quiet -ErrorAction SilentlyContinue) {
            return $true
        }
    }
    return $false
}

function Download-FileSafe {
    param([string]$Url, [string]$Destination)
    $wc = New-Object System.Net.WebClient
    try {
        $wc.Headers.Add("User-Agent", "WireGuardProjectRu")
        $wc.DownloadFile($Url, $Destination)
        return (Test-Path $Destination)
    } catch {
        Write-Log "Ошибка скачивания $Url : $_"
        return $false
    } finally {
        $wc.Dispose()
    }
}

function Invoke-DownloadText {
    param(
        [string]$Url,
        [int]$TimeoutMs = 15000
    )
    $req = [System.Net.HttpWebRequest]::Create($Url)
    $req.Timeout = $TimeoutMs
    $req.ReadWriteTimeout = $TimeoutMs
    $req.UserAgent = "WireGuardProjectRu"
    $resp = $null
    $stream = $null
    $reader = $null
    try {
        $resp = $req.GetResponse()
        $stream = $resp.GetResponseStream()
        $reader = New-Object System.IO.StreamReader($stream, [System.Text.Encoding]::UTF8)
        return $reader.ReadToEnd()
    } finally {
        if ($reader) { $reader.Dispose() }
        if ($stream) { $stream.Dispose() }
        if ($resp)   { $resp.Dispose() }
    }
}

function Get-ValidIpv4Cidrs {
    param([string]$FilePath)
    if (-not (Test-Path $FilePath)) { return @() }
    $seen = New-Object 'System.Collections.Generic.HashSet[string]'
    $result = New-Object 'System.Collections.Generic.List[string]'
    foreach ($raw in (Get-Content -Path $FilePath -ErrorAction SilentlyContinue)) {
        $t = $raw.Trim()
        if ($t -match '^(\d{1,3})\.(\d{1,3})\.(\d{1,3})\.(\d{1,3})/(\d{1,2})$') {
            $o1 = [int]$Matches[1]; $o2 = [int]$Matches[2]
            $o3 = [int]$Matches[3]; $o4 = [int]$Matches[4]
            $prefix = [int]$Matches[5]
            if ($o1 -le 255 -and $o2 -le 255 -and $o3 -le 255 -and $o4 -le 255 -and $prefix -le 32) {
                if ($seen.Add($t)) {
                    $result.Add($t)
                }
            }
        }
    }
    return $result.ToArray()
}

function New-CmdScript {
    param([string]$Path, [string]$Args, [string]$Comment)
    if (Test-Path $Path) { return }
    # Чистый ASCII + CRLF + UAC elevation через %~f0 и относительный путь %~dp0WarpRU.ps1
    $argPart = if ($Args) { " $Args" } else { "" }
    $lines = @(
        "@echo off",
        "setlocal",
        ":: $Comment",
        "net session >nul 2>&1",
        "if %errorlevel% neq 0 (",
        "    echo Requesting administrator privileges...",
        "    powershell -NoProfile -Command `"Start-Process -FilePath '%~f0' -Verb RunAs`"",
        "    exit /b",
        ")",
        'set "PS=%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe"',
        'set "PS1=%~dp0WarpRU.ps1"',
        'if not exist "%PS1%" (',
        '    echo [ERROR] WarpRU.ps1 not found in %~dp0',
        "    pause",
        "    exit /b 1",
        ")",
        "`"%PS%`" -NoProfile -ExecutionPolicy Bypass -File `"%PS1%`"$argPart",
        'set "RC=%errorlevel%"',
        "pause",
        "exit /b %RC%"
    )
    $content = ($lines -join "`r`n") + "`r`n"
    [System.IO.File]::WriteAllText($Path, $content, [System.Text.Encoding]::ASCII)
    Write-Log "Создан: $(Split-Path $Path -Leaf)"
}

function Ensure-WireGuardManager {
    $mgr = Get-Service -Name "WireGuardManager" -ErrorAction SilentlyContinue
    if (-not $mgr) {
        Write-Log "WireGuardManager не зарегистрирован — регистрируем..."
        $p = Start-Process $WireGuardExe -ArgumentList "/installmanagerservice" -WindowStyle Hidden -Wait -PassThru
        Write-Log "/installmanagerservice завершён (код: $($p.ExitCode))"
        Start-Sleep -Seconds 2
        $mgr = Get-Service -Name "WireGuardManager" -ErrorAction SilentlyContinue
    }
    if ($mgr -and $mgr.Status -ne "Running") {
        Write-Log "WireGuardManager остановлен — запускаем..."
        Start-Service -Name "WireGuardManager" -ErrorAction SilentlyContinue
        Start-Sleep -Seconds 2
        $mgr = Get-Service -Name "WireGuardManager" -ErrorAction SilentlyContinue
    }
    if (-not $mgr -or $mgr.Status -ne "Running") {
        Write-Log "ОШИБКА: WireGuardManager не запустился"
        return $false
    }
    Write-Log "WireGuardManager запущен — OK"

    if (-not (Test-Path $ConfigsDir)) {
        Write-Log "Создаём $ConfigsDir..."
        New-Item -ItemType Directory -Path $ConfigsDir -Force | Out-Null
        Write-Log "Папка создана — OK"
    }
    return $true
}

function Build-WarpInetConfig {
    param(
        [string]$SourceBaseConf,
        [string]$DestinationConf
    )
    $lines = @(Get-Content -Path $SourceBaseConf -ErrorAction Stop)
    $hasInterface = $false
    $hasPeer = $false
    foreach ($line in $lines) {
        $t = $line.Trim()
        if ($t -eq "[Interface]") { $hasInterface = $true }
        if ($t -eq "[Peer]")      { $hasPeer = $true }
    }
    if (-not $hasInterface -or -not $hasPeer) {
        throw "Файл $SourceBaseConf не содержит секции [Interface] или [Peer]"
    }

    $inetAllowed = "AllowedIPs = 0.0.0.0/1, 128.0.0.0/1, ::/1, 8000::/1"
    $out = New-Object 'System.Collections.Generic.List[string]'
    $inPeer = $false
    $peerDone = $false

    foreach ($line in $lines) {
        $t = $line.Trim()
        if ($t -eq "[Peer]") {
            $inPeer = $true
            $out.Add($line)
            continue
        }
        if ($inPeer -and $t -match '^\[') {
            if (-not $peerDone) {
                $out.Add($inetAllowed)
                $peerDone = $true
            }
            $inPeer = $false
        }
        if ($inPeer -and $t -match '^AllowedIPs\s*=') {
            continue
        }
        $out.Add($line)
    }
    if ($inPeer -and -not $peerDone) {
        $out.Add($inetAllowed)
    }

    $tmpOut = "$DestinationConf.tmp"
    $out.ToArray() | Set-Content -Path $tmpOut -Encoding ASCII
    Move-Item -Path $tmpOut -Destination $DestinationConf -Force
}

function Sync-DpapiForTunnel {
    param(
        [string]$TargetTunnelName,
        [string]$SourceConfPath,
        [bool]$ForceReplace = $false
    )
    $targetDpapi = "$ConfigsDir\$TargetTunnelName.conf.dpapi"
    $targetConf  = "$ConfigsDir\$TargetTunnelName.conf"

    if (-not $ForceReplace -and (Test-Path $targetDpapi)) {
        Write-Log "  [1/2] $TargetTunnelName.conf.dpapi уже существует — обновление не требуется"
        return $true
    }

    # Удаляем старый dpapi, иначе WireGuardManager (MigrateUnencryptedConfigs) может не перезаписать его
    if (Test-Path $targetDpapi) {
        Write-Log "  [1/2] Удаляем устаревший $targetDpapi..."
        Remove-Item -Path $targetDpapi -Force -ErrorAction Stop
    }
    if (Test-Path $targetConf) {
        Remove-Item -Path $targetConf -Force -ErrorAction SilentlyContinue
    }

    Write-Log "  [1/2] Копируем $SourceConfPath в $ConfigsDir для шифрования..."
    Copy-Item -Path $SourceConfPath -Destination $targetConf -Force

    Write-Log "  [1/2] Ждём шифрования $TargetTunnelName.conf службой WireGuardManager..."
    for ($i = 1; $i -le 30; $i++) {
        Start-Sleep -Seconds 1
        $dpapiExists = Test-Path $targetDpapi
        $confExists  = Test-Path $targetConf
        if ($dpapiExists -and -not $confExists) {
            Write-Log "  [1/2] $TargetTunnelName зашифрован в dpapi (через $i сек) — OK"
            return $true
        }
        if ($i -eq 10 -and $confExists) {
            Write-Log "  [1/2] Manager ещё не подхватил конфиг — перезапускаем WireGuardManager..."
            Restart-Service -Name "WireGuardManager" -Force -ErrorAction SilentlyContinue
        }
        Write-Log "  [1/2] Ожидание dpapi ($TargetTunnelName)... $i/30 (dpapi=$dpapiExists, conf=$confExists)"
    }

    # Не оставляем незашифрованный конфиг с приватным ключом в папке WireGuard
    Remove-Item -Path $targetConf -Force -ErrorAction SilentlyContinue
    Write-Log "ОШИБКА: WireGuardManager не зашифровал $TargetTunnelName.conf за 30 сек"
    return $false
}

function Build-Config {
    param(
        [string]$SourceListPath,
        [string]$OutputPath = $FinalConf
    )
    Write-Log "Генерация $OutputPath из $SourceListPath..."
    $ruCidrs = @(Get-ValidIpv4Cidrs -FilePath $SourceListPath)
    if ($ruCidrs.Count -lt $MinCidrCount) {
        Write-Log "ОШИБКА: список $SourceListPath содержит слишком мало корректных CIDR-блоков ($($ruCidrs.Count) < $MinCidrCount)"
        return $false
    }

    $baseLines = @(Get-Content -Path $BaseConf -ErrorAction SilentlyContinue)
    $hasInterface = $false
    $hasPeer = $false
    foreach ($line in $baseLines) {
        $t = $line.Trim()
        if ($t -eq "[Interface]") { $hasInterface = $true }
        if ($t -eq "[Peer]")      { $hasPeer = $true }
    }
    if (-not $hasInterface -or -not $hasPeer) {
        Write-Log "ОШИБКА: $BaseConf повреждён (нет секции [Interface] или [Peer])"
        return $false
    }

    # Извлекаем DNS IPv4 адреса из секции [Interface] warp-base.conf и добавляем как /32 в начало AllowedIPs
    $dnsIPs = @()
    $inInterface = $false
    foreach ($line in $baseLines) {
        $t = $line.Trim()
        if ($t -eq "[Interface]") { $inInterface = $true; continue }
        if ($t -match '^\[')      { $inInterface = $false }
        if ($inInterface -and $t -match '^DNS\s*=\s*(.+)$') {
            $Matches[1] -split "," | ForEach-Object {
                $addr = $_.Trim()
                if ($addr -match '^(\d{1,3})\.(\d{1,3})\.(\d{1,3})\.(\d{1,3})$') {
                    if ([int]$Matches[1] -le 255 -and [int]$Matches[2] -le 255 -and [int]$Matches[3] -le 255 -and [int]$Matches[4] -le 255) {
                        $dnsCidr = "$addr/32"
                        if ($dnsIPs -notcontains $dnsCidr) { $dnsIPs += $dnsCidr }
                    }
                }
            }
            break
        }
    }
    if ($dnsIPs.Count -gt 0) { Write-Log "DNS в AllowedIPs: $($dnsIPs -join ', ')" }

    $allowedSet = New-Object 'System.Collections.Generic.HashSet[string]'
    $allAllowed = New-Object 'System.Collections.Generic.List[string]'
    foreach ($entry in ($dnsIPs + $ruCidrs)) {
        if ($allowedSet.Add($entry)) {
            $allAllowed.Add($entry)
        }
    }
    $allowedLine = "AllowedIPs = " + ($allAllowed.ToArray() -join ", ")

    $out = New-Object 'System.Collections.Generic.List[string]'
    $inPeer = $false
    $peerDone = $false
    foreach ($line in $baseLines) {
        $t = $line.Trim()
        if ($t -eq "[Peer]") {
            $inPeer = $true
            $out.Add($line)
            continue
        }
        if ($inPeer -and $t -match '^\[') {
            if (-not $peerDone) {
                $out.Add($allowedLine)
                $out.Add("PersistentKeepalive = 25")
                $peerDone = $true
            }
            $inPeer = $false
        }
        if ($inPeer -and ($t -match '^AllowedIPs\s*=' -or $t -match '^PersistentKeepalive\s*=')) {
            continue
        }
        $out.Add($line)
    }
    if ($inPeer -and -not $peerDone) {
        $out.Add($allowedLine)
        $out.Add("PersistentKeepalive = 25")
    }

    $tmpOut = "$OutputPath.tmp"
    $out.ToArray() | Set-Content -Path $tmpOut -Encoding ASCII
    Move-Item -Path $tmpOut -Destination $OutputPath -Force
    Write-Log "Конфиг сгенерирован: $($ruCidrs.Count) RU блоков (+ $($dnsIPs.Count) DNS)"
    return $true
}

function Stop-TunnelService {
    $svc = Get-Service -Name $ServiceName -ErrorAction SilentlyContinue
    $active = Test-TunnelActive -Name $TunnelName
    if (-not $svc -and -not $active) {
        return $true
    }

    Write-Log "Деактивируем службу туннеля $TunnelName (/uninstalltunnelservice)..."
    $p = Start-Process $WireGuardExe -ArgumentList "/uninstalltunnelservice $TunnelName" -WindowStyle Hidden -Wait -PassThru
    Write-Log "/uninstalltunnelservice завершён (код: $($p.ExitCode))"

    for ($i = 1; $i -le 30; $i++) {
        Start-Sleep -Seconds 1
        $svcStill = Get-Service -Name $ServiceName -ErrorAction SilentlyContinue
        $stillActive = Test-TunnelActive -Name $TunnelName
        if (-not $svcStill -and -not $stillActive) {
            Write-Log "Служба туннеля остановлена (через $i сек) — OK"
            return $true
        }
        Write-Log "Ожидание остановки туннеля... $i/30"
    }

    Write-Log "ОШИБКА: не удалось остановить службу туннеля $TunnelName за 30 сек"
    return $false
}

function Start-TunnelService {
    if (Get-Service -Name $ServiceName -ErrorAction SilentlyContinue) {
        Write-Log "  [2/2] Обнаружена существующая служба $ServiceName — очищаем перед запуском..."
        if (-not (Stop-TunnelService)) {
            return $false
        }
    }

    if (-not (Test-Path $DpapiFile)) {
        Write-Log "ОШИБКА: $DpapiFile не найден перед запуском службы"
        return $false
    }

    Write-Log "  [2/2] Запуск /installtunnelservice `"$DpapiFile`"..."
    $p = Start-Process $WireGuardExe -ArgumentList "/installtunnelservice `"$DpapiFile`"" -WindowStyle Hidden -Wait -PassThru
    Write-Log "  [2/2] /installtunnelservice завершён (код: $($p.ExitCode))"

    Write-Log "  [2/2] Ждём подтверждения от wg show..."
    $running = $false
    for ($i = 1; $i -le 30; $i++) {
        Start-Sleep -Seconds 1
        if (Test-TunnelActive -Name $TunnelName) {
            Write-Log "  [2/2] wg show: туннель активен (через $i сек) — OK"
            $running = $true
            break
        }
        Write-Log "  [2/2] Ожидание туннеля... $i/30"
    }
    if (-not $running) {
        Write-Log "ОШИБКА: туннель $TunnelName не появился в wg show за 30 сек"
        return $false
    }

    # Сверяем количество маршрутов в драйвере и таблице маршрутизации Windows
    $wgAllowed = & $WgExe show $TunnelName allowed-ips 2>&1
    $wgCount = 0
    if ($LASTEXITCODE -eq 0) {
        foreach ($l in $wgAllowed) {
            foreach ($tok in ($l.Trim() -split '\s+')) {
                if ($tok -match '^\d+\.\d+\.\d+\.\d+/\d+$') { $wgCount++ }
            }
        }
    }
    $osRouteCount = -1
    if (Get-Command Get-NetRoute -ErrorAction SilentlyContinue) {
        for ($r = 1; $r -le 5; $r++) {
            $osRoutes = @(Get-NetRoute -InterfaceAlias $TunnelName -AddressFamily IPv4 -ErrorAction SilentlyContinue)
            $osRouteCount = $osRoutes.Count
            if ($osRouteCount -ge $wgCount -and $wgCount -gt 0) { break }
            Start-Sleep -Seconds 1
        }
    }
    if ($osRouteCount -ge 0) {
        Write-Log "  [2/2] Проверка маршрутов: wg allowed-ips=$wgCount | Windows routes=$osRouteCount"
    } else {
        Write-Log "  [2/2] Проверка маршрутов: wg allowed-ips=$wgCount"
    }
    return $true
}

function Get-RuList {
    param([string[]]$Urls)
    foreach ($rawUrl in $Urls) {
        $url = $rawUrl.Trim()
        if (-not $url) { continue }
        try {
            Write-Log "Скачивание RU списка: $url"
            $content = Invoke-DownloadText -Url $url -TimeoutMs 20000
            if (-not $content -or $content.Length -lt 1000) {
                Write-Log "Ответ слишком короткий: $url"
                continue
            }
            [System.IO.File]::WriteAllText($TempRU, $content, [System.Text.Encoding]::ASCII)
            $validCidrs = @(Get-ValidIpv4Cidrs -FilePath $TempRU)
            if ($validCidrs.Count -ge $MinCidrCount) {
                $sizeKb = [Math]::Round((Get-Item $TempRU).Length / 1KB)
                Write-Log "RU список скачан ($sizeKb КБ, $($validCidrs.Count) корректных CIDR)"
                return $true
            }
            Write-Log "Источник вернул некорректные данные ($($validCidrs.Count) CIDR < $MinCidrCount): $url"
        } catch {
            Write-Log "Недоступен: $url — $_"
        }
    }
    return $false
}

# ==============================================================================
# РЕЖИМ: -TestStatus
# ==============================================================================

if ($TestStatus) {
    Write-Host "=== Статус туннелей WireGuard WARP-RU v2 ===" -ForegroundColor Cyan

    foreach ($pair in @(
        @{ Name = $TunnelName;     Svc = $ServiceName;     Dpapi = $DpapiFile },
        @{ Name = $InetTunnelName; Svc = $InetServiceName; Dpapi = $InetDpapiFile }
    )) {
        $svc   = Get-Service -Name $pair.Svc -ErrorAction SilentlyContinue
        $dpapi = Test-Path $pair.Dpapi
        $up    = Test-TunnelActive -Name $pair.Name
        Write-Host "`n[$($pair.Name)]" -ForegroundColor White
        Write-Host "  Служба $($pair.Svc): $(if ($svc) { $svc.Status } else { 'не установлена' })" -ForegroundColor $(if ($svc -and $svc.Status -eq 'Running') { 'Green' } else { 'Yellow' })
        Write-Host "  Файл .dpapi: $(if ($dpapi) { 'присутствует' } else { 'отсутствует' })"
        Write-Host "  Активен (wg show): $up"
        if ($up -and (Get-Command Get-NetRoute -ErrorAction SilentlyContinue)) {
            $rc = @(Get-NetRoute -InterfaceAlias $pair.Name -AddressFamily IPv4 -ErrorAction SilentlyContinue).Count
            Write-Host "  IPv4 маршрутов Windows: $rc"
        }
    }

    if (Test-Path $WgExe) {
        Write-Host "`n--- wg show ---" -ForegroundColor Cyan
        & $WgExe show
    } else {
        Write-Host "`nwg.exe не найден: $WgExe" -ForegroundColor Red
    }

    $task = Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
    Write-Host "`nЗадача планировщика $TaskName`: $(if ($task) { $task.State } else { 'не найдена' })"
    exit 0
}

# ==============================================================================
# РЕЖИМ: -TestRoutes
# ==============================================================================

if ($TestRoutes) {
    Write-Host "=== Сравнение маршрутов warp-ru.conf / wg show / Windows ===" -ForegroundColor Cyan

    if (-not (Test-Path $WgExe))     { Write-Host "wg.exe не найден: $WgExe" -ForegroundColor Red; exit 1 }
    if (-not (Test-Path $FinalConf)) { Write-Host "warp-ru.conf не найден: $FinalConf" -ForegroundColor Red; exit 1 }

    if (-not (Test-TunnelActive -Name $TunnelName)) {
        Write-Host "Туннель $TunnelName не запущен — сравнение активных маршрутов невозможно" -ForegroundColor Yellow
        exit 1
    }

    $confIPs = @()
    $inPeer = $false
    foreach ($line in (Get-Content -Path $FinalConf)) {
        $t = $line.Trim()
        if ($t -eq "[Peer]") { $inPeer = $true; continue }
        if ($t -match '^\[') { $inPeer = $false }
        if ($inPeer -and $t -match '^AllowedIPs\s*=\s*(.+)') {
            $confIPs = @($Matches[1] -split "," | ForEach-Object { $_.Trim() } | Where-Object { $_ -match '^\d+\.\d+\.\d+\.\d+/\d+$' })
            break
        }
    }

    $dumpOut = & $WgExe show $TunnelName allowed-ips 2>&1
    $wgIPs = New-Object 'System.Collections.Generic.List[string]'
    foreach ($l in $dumpOut) {
        foreach ($tok in ($l.Trim() -split '\s+')) {
            if ($tok -match '^\d+\.\d+\.\d+\.\d+/\d+$') { $wgIPs.Add($tok) }
        }
    }

    $confSet = New-Object 'System.Collections.Generic.HashSet[string]'
    foreach ($x in $confIPs) { [void]$confSet.Add($x) }
    $wgSet = New-Object 'System.Collections.Generic.HashSet[string]'
    foreach ($x in $wgIPs) { [void]$wgSet.Add($x) }

    $onlyInConf = @($confIPs | Where-Object { -not $wgSet.Contains($_) })
    $onlyInWg   = @($wgIPs   | Where-Object { -not $confSet.Contains($_) })

    Write-Host "  В warp-ru.conf (IPv4):     $($confIPs.Count)" -ForegroundColor Green
    Write-Host "  В драйвере wg (IPv4):      $($wgIPs.Count)" -ForegroundColor Green
    Write-Host "  Расхождений с драйвером:   $($onlyInConf.Count + $onlyInWg.Count)" -ForegroundColor $(if (($onlyInConf.Count + $onlyInWg.Count) -eq 0) { 'Green' } else { 'Yellow' })

    $osMissingCount = 0
    if (Get-Command Get-NetRoute -ErrorAction SilentlyContinue) {
        $osRoutes = @(Get-NetRoute -InterfaceAlias $TunnelName -AddressFamily IPv4 -ErrorAction SilentlyContinue |
            Select-Object -ExpandProperty DestinationPrefix)
        $osSet = New-Object 'System.Collections.Generic.HashSet[string]'
        foreach ($r in $osRoutes) { [void]$osSet.Add($r) }
        $missingInOs = @($confIPs | Where-Object { -not $osSet.Contains($_) })
        $osMissingCount = $missingInOs.Count
        Write-Host "  Маршрутов Windows (IPv4):  $($osRoutes.Count)" -ForegroundColor Green
        Write-Host "  Отсутствует в Windows:     $osMissingCount" -ForegroundColor $(if ($osMissingCount -eq 0) { 'Green' } else { 'Yellow' })
        if ($osMissingCount -gt 0) {
            $missingInOs | Select-Object -First 15 | ForEach-Object { Write-Host "    - $_" -ForegroundColor DarkGray }
        }
    }

    $totalMismatch = $onlyInConf.Count + $onlyInWg.Count + $osMissingCount
    if ($totalMismatch -eq 0) {
        Write-Host "`nSYNC OK — конфиг, драйвер и таблица маршрутов Windows полностью синхронизированы" -ForegroundColor Green
        exit 0
    } else {
        Write-Host "`nSYNC MISMATCH — обнаружено расхождение ($totalMismatch). Запустите force.cmd" -ForegroundColor Yellow
        exit 1
    }
}

# ==============================================================================
# РЕЖИМ: -TestSyncconf (устаревший диагностический режим)
# ==============================================================================

if ($TestSyncconf) {
    Write-Host "=== Тест wg syncconf (устаревший метод) ===" -ForegroundColor Yellow
    Write-Host "ВНИМАНИЕ: WarpRU.ps1 больше не использует wg syncconf (на Windows он не обновляет маршруты ОС и .dpapi)." -ForegroundColor Yellow
    Write-Host "Для проверки синхронизации используйте: .\WarpRU.ps1 -TestRoutes" -ForegroundColor Cyan

    if (-not (Test-Path $WgExe))     { Write-Host "wg.exe не найден" -ForegroundColor Red; exit 1 }
    if (-not (Test-Path $BaseConf))  { Write-Host "warp-base.conf не найден" -ForegroundColor Red; exit 1 }
    if (-not (Test-Path $FinalConf)) { Write-Host "warp-ru.conf не найден" -ForegroundColor Red; exit 1 }

    if (-not (Test-TunnelActive -Name $TunnelName)) {
        Write-Host "Туннель не запущен — тест невозможен" -ForegroundColor Red; exit 1
    }

    Write-Host "`n--- До syncconf ---" -ForegroundColor Yellow
    & $WgExe show $TunnelName

    $peerLines = @()
    $inPeer = $false
    foreach ($line in (Get-Content -Path $BaseConf)) {
        if ($line.Trim() -eq "[Peer]") { $inPeer = $true }
        if ($inPeer) { $peerLines += $line }
    }
    $peerLines | Set-Content -Path $PeerConf -Encoding ASCII
    Write-Host "`nПрименяем peer из warp-base.conf..." -ForegroundColor Yellow
    & $WgExe syncconf $TunnelName $PeerConf

    Start-Sleep -Seconds 1
    Write-Host "`n--- После сброса ---" -ForegroundColor Yellow
    & $WgExe show $TunnelName

    $fullPeer = @()
    $inPeer = $false
    foreach ($line in (Get-Content -Path $FinalConf)) {
        if ($line.Trim() -eq "[Peer]") { $inPeer = $true }
        if ($inPeer) { $fullPeer += $line }
    }
    $fullPeer | Set-Content -Path $PeerConf -Encoding ASCII
    Write-Host "`nВосстанавливаем peer из warp-ru.conf..." -ForegroundColor Green
    & $WgExe syncconf $TunnelName $PeerConf
    Start-Sleep -Seconds 1
    Write-Host "`n--- После восстановления ---" -ForegroundColor Green
    & $WgExe show $TunnelName

    Remove-Item -Path $PeerConf -Force -ErrorAction SilentlyContinue
    exit 0
}

# ==============================================================================
# РЕЖИМ: -Uninstall
# ==============================================================================

if ($Uninstall) {
    Write-Host "=== Удаление задачи планировщика ===" -ForegroundColor Cyan

    if (-not (Test-Admin)) {
        Show-Error "Требуются права администратора.`nЗапустите uninstall.cmd от имени администратора."
        exit 1
    }

    if (-not (Confirm-Action "Удаление WARP-RU" "Удалить задачу планировщика '$TaskName'?`n`nАвтозапуск VPN при старте Windows будет отключён.`nWireGuard и рабочие файлы удалены не будут.")) {
        Write-Host "Отменено пользователем" -ForegroundColor Yellow
        exit 0
    }

    $task = Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
    if ($task) {
        Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false
        Write-Host "Задача '$TaskName' удалена" -ForegroundColor Green
        Show-Success "Задача планировщика '$TaskName' удалена.`n`nWireGuard не удалён. Для удаления используйте:`nПуск → Программы и компоненты → WireGuard → Удалить"
    } else {
        Write-Host "Задача '$TaskName' не найдена" -ForegroundColor Yellow
        Show-Success "Задача '$TaskName' не найдена — возможно уже была удалена."
    }

    exit 0
}

# ==============================================================================
# ОБЩАЯ ЧАСТЬ: проверки, подтверждение, мьютекс
# (для режимов: без параметров, -Install, -Force)
# ==============================================================================

# Проверка: запуск из корня диска запрещён — иначе файлы проекта засорят корень
$workDirParent = Split-Path $WorkDir -Parent
if ([string]::IsNullOrEmpty($workDirParent) -or $workDirParent -eq $WorkDir) {
    Show-Error "Скрипт запущен из корня диска ($WorkDir).`nПоложите WarpRU.ps1 в отдельную папку, например:`nC:\WarpRU\WarpRU.ps1"
    exit 1
}

# Проверка прав администратора ДО диалога подтверждения
if (-not (Test-Admin)) {
    Show-Error "Требуются права администратора.`nЗапустите скрипт от имени администратора."
    exit 1
}

# Подтверждение для -Install (до захвата мьютекса)
if ($Install) {
    if (-not (Confirm-Action "Установка WARP-RU v2" "Установить WireGuard WARP-RU?`n`nБудет выполнено:`n• Установка WireGuard (если не установлен)`n• Регистрация аккаунта Cloudflare WARP`n• Создание конфига warp-Inet.conf (полный WARP) и добавление в WireGuard`n• Создание задачи планировщика задач`n• Скрытие рабочей папки и запуск туннеля warp-ru`n`nПапка: $WorkDir")) {
        Write-Host "Отменено пользователем" -ForegroundColor Yellow
        exit 0
    }
}

Write-Log "=== Запуск WarpRU.ps1$(if ($Install) { ' -Install' })$(if ($Force) { ' -Force' }) ==="

$mutexName     = "Global\WireGuardWarpRU"
$mutex         = New-Object System.Threading.Mutex($false, $mutexName)
$mutexAcquired = $false

try {
    try {
        $mutexAcquired = $mutex.WaitOne(0)
    } catch [System.Threading.AbandonedMutexException] {
        Write-Log "Предыдущая копия завершилась аварийно (AbandonedMutex) — продолжаем"
        $mutexAcquired = $true
    }
    if (-not $mutexAcquired) {
        Write-Log "Другая копия скрипта уже выполняется — выходим"
        exit 0
    }

    # Проверка туннеля при каждом запуске — независимо от даты.
    # Обновление баз из интернета — только раз в сутки (или при -Force/-Install).
    $today = (Get-Date).ToString("yyyy-MM-dd")
    $SkipUpdate = $false

    if (-not $Force -and -not $Install -and (Test-Path $WireGuardExe) -and (Test-Path $BaseConf)) {
        $tunnelUpNow    = Test-TunnelActive -Name $TunnelName
        $altTunnelUpNow = Test-TunnelActive -Name $InetTunnelName

        if (Test-Path $LastRunFile) {
            $lastRunRaw = Get-Content -Path $LastRunFile -Raw -ErrorAction SilentlyContinue
            $lastRun = if ($lastRunRaw) { $lastRunRaw.Trim() } else { "" }
            if ($lastRun -eq $today) {
                if ($tunnelUpNow) {
                    Write-Log "Скрипт уже выполнялся сегодня, туннель $TunnelName запущен — выходим"
                    exit 0
                } elseif ($altTunnelUpNow) {
                    Write-Log "Скрипт уже выполнялся сегодня, активен туннель $InetTunnelName — не запускаем $TunnelName"
                    exit 0
                } else {
                    Write-Log "Скрипт уже выполнялся сегодня, но туннель не запущен — восстанавливаем"
                    $SkipUpdate = $true
                }
            }
        }
    }

    # ==============================================================================
    # ШАГ 1: Генерация cmd-скриптов (если отсутствуют)
    # ==============================================================================

    New-CmdScript (Join-Path $WorkDir "run.cmd")         ""            "Run WarpRU update/start"
    New-CmdScript (Join-Path $WorkDir "force.cmd")       "-Force"      "Force WarpRU update (ignore daily limit)"
    New-CmdScript (Join-Path $WorkDir "install.cmd")     "-Install"    "Install WarpRU and Task Scheduler job"
    New-CmdScript (Join-Path $WorkDir "uninstall.cmd")   "-Uninstall"  "Remove Task Scheduler job"
    New-CmdScript (Join-Path $WorkDir "test-status.cmd") "-TestStatus" "Show WireGuard tunnel status"
    New-CmdScript (Join-Path $WorkDir "test-routes.cmd") "-TestRoutes" "Compare warp-ru.conf with wg and Windows routes"

    # ==============================================================================
    # ШАГ 2: Установка WireGuard (если отсутствует)
    # ==============================================================================

    if (-not (Test-Path $WireGuardExe)) {
        Write-Log "WireGuard не установлен — скачиваем MSI: $WireGuardMsiUrl"
        $msiPath = Join-Path $env:TEMP "wireguard-installer.msi"
        if (-not (Download-FileSafe -Url $WireGuardMsiUrl -Destination $msiPath)) {
            Exit-Fail "Не удалось скачать WireGuard.`nСкачайте вручную: https://www.wireguard.com/install/"
        }
        Write-Log "Тихая установка WireGuard (msiexec /quiet)..."
        $msi = Start-Process "msiexec.exe" -ArgumentList "/i `"$msiPath`" /quiet /norestart DO_NOT_LAUNCH=1" -Wait -PassThru
        Write-Log "msiexec завершён (код: $($msi.ExitCode))"
        Remove-Item -Path $msiPath -Force -ErrorAction SilentlyContinue

        if (-not (Test-Path $WireGuardExe)) {
            Exit-Fail "WireGuard не установился (код: $($msi.ExitCode)).`nУстановите вручную: https://www.wireguard.com/install/"
        }
        Write-Log "WireGuard установлен — OK"
    }

    # ==============================================================================
    # ШАГ 3: Регистрация WARP аккаунта (если нет warp-base.conf)
    # ==============================================================================

    if (-not (Test-Path $BaseConf)) {
        Write-Log "warp-base.conf не найден — регистрируем WARP аккаунт..."

        $WgcfExe = Join-Path $WorkDir "wgcf.exe"
        if (-not (Test-Path $WgcfExe)) {
            Write-Log "Получение ссылки на wgcf через GitHub API..."
            $wgcfUrl = $null
            $wgcfArch = if ([Environment]::Is64BitOperatingSystem) { "amd64" } else { "386" }
            try {
                $release = Invoke-RestMethod -Uri $WgcfReleasesUrl `
                    -Headers @{"User-Agent" = "WireGuardProjectRu"} -ErrorAction Stop
                $asset = $release.assets | Where-Object { $_.name -like "*windows_$wgcfArch*" } | Select-Object -First 1
                if ($asset) { $wgcfUrl = $asset.browser_download_url }
            } catch {
                Write-Log "GitHub API недоступен: $_ — используем резервную ссылку v2.2.30"
            }

            if (-not $wgcfUrl) {
                $wgcfUrl = "https://github.com/ViRb3/wgcf/releases/download/v2.2.30/wgcf_2.2.30_windows_$wgcfArch.exe"
            }
            Write-Log "Скачиваем wgcf: $wgcfUrl"
            if (-not (Download-FileSafe -Url $wgcfUrl -Destination $WgcfExe)) {
                Exit-Fail "Не удалось скачать wgcf.`nСкачайте вручную: https://github.com/ViRb3/wgcf/releases"
            }
            Write-Log "wgcf загружен — OK"
        }

        Push-Location $WorkDir
        $savedPref = $ErrorActionPreference
        $ErrorActionPreference = "SilentlyContinue"
        try {
            if (-not (Test-Path (Join-Path $WorkDir "wgcf-account.toml"))) {
                Write-Log "wgcf register..."
                & $WgcfExe register --accept-tos 2>&1 | ForEach-Object { Write-Log "  wgcf: $_" }
                Write-Log "wgcf register завершён (код: $LASTEXITCODE)"
            } else {
                Write-Log "wgcf-account.toml уже существует — пропускаем wgcf register"
            }
            Write-Log "wgcf generate..."
            & $WgcfExe generate 2>&1 | ForEach-Object { Write-Log "  wgcf: $_" }
            Write-Log "wgcf generate завершён (код: $LASTEXITCODE)"
        } finally {
            $ErrorActionPreference = $savedPref
            Pop-Location
        }

        $WgcfConf = Join-Path $WorkDir "wgcf-profile.conf"
        if (Test-Path $WgcfConf) {
            Move-Item -Path $WgcfConf -Destination $BaseConf -Force
            Write-Log "warp-base.conf создан"
        } else {
            Exit-Fail "wgcf не создал конфиг. Проверьте подключение к интернету."
        }

        Remove-Item -Path $WgcfExe -Force -ErrorAction SilentlyContinue
        Remove-Item -Path (Join-Path $WorkDir "wgcf-account.toml") -Force -ErrorAction SilentlyContinue
        Write-Log "wgcf.exe удалён"
    } else {
        Write-Log "warp-base.conf найден — регистрацию пропускаем"
    }

    # ==============================================================================
    # ШАГ 4: WireGuardManager
    # ==============================================================================

    if (-not (Ensure-WireGuardManager)) {
        Exit-Fail "Не удалось запустить службу WireGuard Manager.`nПопробуйте переустановить WireGuard."
    }

    # ==============================================================================
    # ШАГ 5: Создание warp-Inet.conf и добавление в список WireGuard (без запуска)
    # ==============================================================================

    $needInetConf = (-not (Test-Path $InetConf)) -or ((Get-Item $BaseConf).LastWriteTimeUtc -gt (Get-Item $InetConf).LastWriteTimeUtc)
    $needInetDpapi = $needInetConf -or (-not (Test-Path $InetDpapiFile))

    if ($needInetConf) {
        Write-Log "Создание конфига $InetConf (полный WARP: 0.0.0.0/1, 128.0.0.0/1, ::/1, 8000::/1)..."
        try {
            Build-WarpInetConfig -SourceBaseConf $BaseConf -DestinationConf $InetConf
            Write-Log "Конфиг создан: $InetConf"
        } catch {
            Write-Log "ВНИМАНИЕ: не удалось создать $InetConf : $_"
            $needInetDpapi = $false
        }
    }

    if ($needInetDpapi -and (Test-Path $InetConf)) {
        if (Test-TunnelActive -Name $InetTunnelName) {
            Write-Log "Туннель $InetTunnelName активен — пропускаем перезапись dpapi чтобы не разорвать соединение"
        } else {
            if (Sync-DpapiForTunnel -TargetTunnelName $InetTunnelName -SourceConfPath $InetConf -ForceReplace $true) {
                Write-Log "Туннель $InetTunnelName добавлен в список WireGuard (не активирован) — OK"
            } else {
                Write-Log "ВНИМАНИЕ: не удалось добавить $InetTunnelName в список WireGuard"
            }
        }
    }

    # ==============================================================================
    # ШАГ 6: Скрыть рабочую папку и создать задачу планировщика (только при -Install)
    # ==============================================================================

    if ($Install) {
        $dirItem = Get-Item -Path $WorkDir -Force -ErrorAction SilentlyContinue
        if ($dirItem -and -not ($dirItem.Attributes -band [System.IO.FileAttributes]::Hidden)) {
            $dirItem.Attributes = $dirItem.Attributes -bor [System.IO.FileAttributes]::Hidden
            Write-Log "Папка $WorkDir скрыта"
        }

        Write-Log "Регистрация задачи планировщика..."
        $PS64   = "C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe"
        $PSArgs = "-NonInteractive -ExecutionPolicy Bypass -File `"$ScriptPath`""

        $TaskXml = @"
<?xml version="1.0" encoding="UTF-16"?>
<Task version="1.4" xmlns="http://schemas.microsoft.com/windows/2004/02/mit/task">
  <RegistrationInfo>
    <Description>Запуск WireGuard WARP-RU при подключении к сети (раз в сутки)</Description>
  </RegistrationInfo>
  <Triggers>
    <EventTrigger>
      <Enabled>true</Enabled>
      <Subscription>&lt;QueryList&gt;&lt;Query Id="0" Path="Microsoft-Windows-NetworkProfile/Operational"&gt;&lt;Select Path="Microsoft-Windows-NetworkProfile/Operational"&gt;*[System[EventID=10000]]&lt;/Select&gt;&lt;/Query&gt;&lt;/QueryList&gt;</Subscription>
      <Delay>PT5S</Delay>
    </EventTrigger>
  </Triggers>
  <Principals>
    <Principal id="Author">
      <UserId>S-1-5-18</UserId>
      <RunLevel>HighestAvailable</RunLevel>
    </Principal>
  </Principals>
  <Settings>
    <MultipleInstancesPolicy>IgnoreNew</MultipleInstancesPolicy>
    <ExecutionTimeLimit>PT1H</ExecutionTimeLimit>
    <DisallowStartIfOnBatteries>false</DisallowStartIfOnBatteries>
    <StopIfGoingOnBatteries>false</StopIfGoingOnBatteries>
    <RestartOnFailure>
      <Interval>PT5M</Interval>
      <Count>3</Count>
    </RestartOnFailure>
    <StartWhenAvailable>true</StartWhenAvailable>
  </Settings>
  <Actions>
    <Exec>
      <Command>$PS64</Command>
      <Arguments>$PSArgs</Arguments>
    </Exec>
  </Actions>
</Task>
"@

        $TmpXml = "$env:TEMP\warp-task.xml"
        $TaskXml | Set-Content -Path $TmpXml -Encoding Unicode
        Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false -ErrorAction SilentlyContinue
        $result = & schtasks.exe /Create /TN $TaskName /XML $TmpXml /F 2>&1
        Remove-Item -Path $TmpXml -Force -ErrorAction SilentlyContinue

        if ($LASTEXITCODE -ne 0) {
            Exit-Fail "Не удалось зарегистрировать задачу планировщика.`n$result"
        }
        Write-Log "Задача '$TaskName' зарегистрирована — OK"
    }

    Write-Log "Предусловия OK"

    # Если туннель упал, а обновление баз уже было сегодня — восстанавливаем без интернета
    if ($SkipUpdate) {
        Write-Log "Режим восстановления: пропускаем обновление баз, запускаем туннель"
        if (-not (Test-Path $DpapiFile)) {
            if (-not (Test-Path $FinalConf)) {
                if (Test-Path $LastRU) {
                    if (-not (Build-Config -SourceListPath $LastRU -OutputPath $FinalConf)) {
                        Exit-Fail "Не удалось собрать конфиг из ru-last.txt.`nЗапустите force.cmd для полного обновления."
                    }
                } else {
                    Exit-Fail "Туннель не установлен и конфиг отсутствует.`nЗапустите force.cmd для полного обновления."
                }
            }
            if (-not (Sync-DpapiForTunnel -TargetTunnelName $TunnelName -SourceConfPath $FinalConf -ForceReplace $true)) {
                Exit-Fail "WireGuard Manager не обработал конфиг.`nПроверьте что служба WireGuardManager запущена."
            }
        }
        if (-not (Start-TunnelService)) {
            Exit-Fail "Туннель не запустился.`nПроверьте warp.log для деталей."
        }
        Write-Log "Туннель восстановлен — OK"
        exit 0
    }

    # ==============================================================================
    # ШАГ 7: Ожидание интернета
    # ==============================================================================

    $internetWait = 0
    while (-not (Test-InternetAvailable)) {
        if ($internetWait -ge 300) {
            Write-Log "Интернет не появился за 5 минут — выходим"
            exit 1
        }
        Write-Log "Нет интернета, ждём... ($internetWait сек)"
        Start-Sleep -Seconds 5
        $internetWait += 5
    }
    Write-Log "Интернет доступен"

    # ==============================================================================
    # ШАГ 8: Синхронизация sources.txt с GitHub
    # ==============================================================================

    Write-Log "Синхронизация sources.txt с GitHub..."
    try {
        $content = Invoke-DownloadText -Url $SourcesGitHubURL -TimeoutMs 5000
        if ($content -and $content.Trim().Length -gt 10) {
            $TempSources = "$SourcesFile.tmp"
            [System.IO.File]::WriteAllText($TempSources, $content, [System.Text.Encoding]::UTF8)
            Move-Item -Path $TempSources -Destination $SourcesFile -Force
            Write-Log "sources.txt обновлён с GitHub"
        } else {
            Write-Log "sources.txt с GitHub пустой — используем локальный"
        }
    } catch {
        Write-Log "Не удалось скачать sources.txt с GitHub (таймаут 5 сек): $_ — используем локальный"
    }

    if (-not (Test-Path $SourcesFile)) {
        Write-Log "sources.txt не найден — скачиваем принудительно (таймаут 20 сек)..."
        try {
            $content = Invoke-DownloadText -Url $SourcesGitHubURL -TimeoutMs 20000
            if ($content -and $content.Trim().Length -gt 10) {
                [System.IO.File]::WriteAllText($SourcesFile, $content, [System.Text.Encoding]::UTF8)
                Write-Log "sources.txt скачан с GitHub"
            } else {
                throw "Получен пустой файл sources.txt"
            }
        } catch {
            Exit-Fail "Файл sources.txt не найден и не удалось скачать с GitHub.`nПроверьте интернет или создайте файл вручную:`n$SourcesFile"
        }
    }

    $RU_List_URLs = @(Get-Content -Path $SourcesFile -Encoding UTF8 |
        ForEach-Object { $_.Trim() } |
        Where-Object { $_ -ne "" -and -not $_.StartsWith("#") })

    if ($RU_List_URLs.Count -eq 0) {
        Exit-Fail "Файл sources.txt пуст или содержит только комментарии."
    }
    Write-Log "Источников в sources.txt: $($RU_List_URLs.Count)"

    # ==============================================================================
    # ШАГ 9: Скачивание RU списка
    # ==============================================================================

    $dlSuccess = Get-RuList -Urls $RU_List_URLs

    if (-not $dlSuccess) {
        Write-Log "Все источники недоступны — принудительно обновляем sources.txt с GitHub (таймаут 20 сек)..."
        try {
            $content = Invoke-DownloadText -Url $SourcesGitHubURL -TimeoutMs 20000
            if ($content -and $content.Trim().Length -gt 10) {
                $TempSources = "$SourcesFile.tmp"
                [System.IO.File]::WriteAllText($TempSources, $content, [System.Text.Encoding]::UTF8)
                Move-Item -Path $TempSources -Destination $SourcesFile -Force
                Write-Log "sources.txt принудительно обновлён — повторяем попытку скачивания"
                $RU_List_URLs = @(Get-Content -Path $SourcesFile -Encoding UTF8 |
                    ForEach-Object { $_.Trim() } |
                    Where-Object { $_ -ne "" -and -not $_.StartsWith("#") })
                $dlSuccess = Get-RuList -Urls $RU_List_URLs
            } else {
                Write-Log "sources.txt с GitHub пустой"
            }
        } catch {
            Write-Log "Не удалось обновить sources.txt с GitHub: $_"
        }
    }

    if (-not $dlSuccess) {
        Remove-Item -Path $TempRU -Force -ErrorAction SilentlyContinue
        Exit-Fail "Не удалось скачать RU список ни с одного источника.`nПроверьте sources.txt и интернет."
    }

    # ==============================================================================
    # ШАГ 10: Сравнение с предыдущим списком и базовым конфигом
    # ==============================================================================

    $ListChanged = $true
    if (Test-Path $LastRU) {
        if ((Get-FileHash -Path $TempRU).Hash -eq (Get-FileHash -Path $LastRU).Hash) {
            $ListChanged = $false
            Write-Log "RU список не изменился"
        } else {
            Write-Log "RU список изменился — требуется обновление конфига"
        }
    } else {
        Write-Log "ru-last.txt не найден — первый запуск, формируем конфиг"
    }

    $ConfigNeedsRebuild = $false
    if (-not (Test-Path $FinalConf)) {
        $ConfigNeedsRebuild = $true
        Write-Log "warp-ru.conf отсутствует — требуется генерация конфига"
    } elseif ((Get-Item $BaseConf).LastWriteTimeUtc -gt (Get-Item $FinalConf).LastWriteTimeUtc) {
        $ConfigNeedsRebuild = $true
        Write-Log "warp-base.conf обновлён позже warp-ru.conf — требуется пересборка конфига"
    }

    # ==============================================================================
    # ШАГ 11: Статус туннелей
    # ==============================================================================

    $TunnelInstalled  = (Test-Path $DpapiFile)
    $TunnelRunning    = Test-TunnelActive -Name $TunnelName
    $AltTunnelRunning = Test-TunnelActive -Name $InetTunnelName

    Write-Log "Туннель $TunnelName установлен: $TunnelInstalled | Запущен: $TunnelRunning | $InetTunnelName запущен: $AltTunnelRunning"

    # ==============================================================================
    # ШАГ 12: Основная логика
    # ==============================================================================

    if (-not $ListChanged -and -not $ConfigNeedsRebuild) {

        Remove-Item -Path $TempRU -Force -ErrorAction SilentlyContinue

        if ($AltTunnelRunning -and -not $TunnelRunning) {
            Exit-Success "Активен альтернативный туннель $InetTunnelName, список актуален — $TunnelName не запускаем" -ShowInstallSummary
        }

        if ($TunnelRunning -and $TunnelInstalled) {
            Exit-Success "Туннель установлен, запущен, список актуален — выходим" -ShowInstallSummary
        }

        Write-Log "Туннель не запущен или не установлен — запускаем"
        if (-not $TunnelInstalled) {
            if (-not (Sync-DpapiForTunnel -TargetTunnelName $TunnelName -SourceConfPath $FinalConf -ForceReplace $true)) {
                Exit-Fail "WireGuard Manager не обработал конфиг.`nПроверьте что служба WireGuardManager запущена."
            }
        }
        if (-not (Start-TunnelService)) {
            Exit-Fail "WireGuard туннель не запустился.`nПроверьте warp.log для деталей."
        }
        Exit-Success "Туннель запущен — OK" -ShowInstallSummary

    } else {

        # Сначала собираем новый конфиг из $TempRU, НЕ перезаписывая $LastRU до успешного применения
        if (-not (Build-Config -SourceListPath $TempRU -OutputPath $FinalConf)) {
            Remove-Item -Path $TempRU -Force -ErrorAction SilentlyContinue
            Exit-Fail "Не удалось сформировать конфиг $FinalConf.`nПроверьте warp.log для деталей."
        }

        if ($AltTunnelRunning -and -not $TunnelRunning) {
            Write-Log "Активен $InetTunnelName — обновляем dpapi для $TunnelName в фоне без запуска туннеля"
            if (-not (Sync-DpapiForTunnel -TargetTunnelName $TunnelName -SourceConfPath $FinalConf -ForceReplace $true)) {
                Remove-Item -Path $TempRU -Force -ErrorAction SilentlyContinue
                Exit-Fail "Не удалось обновить dpapi для $TunnelName."
            }
            Move-Item -Path $TempRU -Destination $LastRU -Force
            Write-Log "ru-last.txt обновлён"
            Exit-Success "Конфиг и dpapi для $TunnelName обновлены в фоне (активен $InetTunnelName) — OK" -ShowInstallSummary
        }

        # Корректное обновление на Windows: остановка службы → обновление .conf.dpapi → запуск из .conf.dpapi
        Write-Log "Применяем обновлённую конфигурацию WireGuard (перезапуск службы туннеля + обновление dpapi)..."

        if (-not (Stop-TunnelService)) {
            Remove-Item -Path $TempRU -Force -ErrorAction SilentlyContinue
            Exit-Fail "Не удалось остановить туннель $TunnelName для обновления конфигурации.`nПроверьте warp.log."
        }

        if (-not (Sync-DpapiForTunnel -TargetTunnelName $TunnelName -SourceConfPath $FinalConf -ForceReplace $true)) {
            Remove-Item -Path $TempRU -Force -ErrorAction SilentlyContinue
            Exit-Fail "WireGuard Manager не обработал новый конфиг.`nПроверьте что служба WireGuardManager запущена."
        }

        if (-not (Start-TunnelService)) {
            Remove-Item -Path $TempRU -Force -ErrorAction SilentlyContinue
            Exit-Fail "WireGuard туннель не запустился с новым конфигом.`nПроверьте warp.log для деталей."
        }

        Move-Item -Path $TempRU -Destination $LastRU -Force
        Write-Log "ru-last.txt обновлён"
        Exit-Success "Конфиг, dpapi и маршруты туннеля $TunnelName успешно обновлены — OK" -ShowInstallSummary
    }

} finally {
    if ($mutexAcquired) {
        try { $mutex.ReleaseMutex() } catch {}
    }
    if ($mutex) {
        $mutex.Dispose()
    }
}
