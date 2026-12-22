# ==============================
# Update-Warp-RU.ps1
# Автозапуск и обновление WireGuard WARP-RU при подключении к сети
# ==============================

# ==============================
# Настройки
# ==============================

$ProjectDir       = "C:\WireGuardProject"
$BaseConf         = "$ProjectDir\warp-base.conf"
$FinalConf        = "$ProjectDir\warp-ru.conf"
$TempRU           = "$ProjectDir\ru-new.txt"
$LastRU           = "$ProjectDir\ru-last.txt"
$LogFile          = "$ProjectDir\warp.log"
$MaxLogLines      = 200
$LastRunFile      = "$ProjectDir\ru-last-run.txt"
$TestHosts        = @("1.1.1.1", "8.8.8.8")
$TunnelName       = "warp-ru"
$AltTunnelName    = "warp-Inet"
$ServiceName      = 'WireGuardTunnel$warp-ru'
$ProgramFiles64   = if ($env:ProgramW6432) { $env:ProgramW6432 } else { $env:ProgramFiles }
$WGDir            = "$ProgramFiles64\WireGuard"
$ConfigsDir       = "$WGDir\Data\Configurations"
$DpapiFile        = "$ConfigsDir\$TunnelName.conf.dpapi"
$WireGuardExe     = "$WGDir\wireguard.exe"
$WgExe            = "$WGDir\wg.exe"
$MinCidrCount     = 100

$SourcesFile      = "$ProjectDir\sources.txt"
$SourcesGitHubURL = "https://raw.githubusercontent.com/AlexandrVK/WireGuardProjectRu/main/sources.txt"

[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

# ==============================
# Вспомогательные функции
# ==============================

function Write-Log {
    param([string]$Text)
    $line = "$(Get-Date -Format 'yyyy-MM-dd HH:mm:ss') - $Text"
    if (Test-Path $ProjectDir) {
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

function Exit-Success {
    param([string]$Reason)
    Write-Log $Reason
    $today | Set-Content -Path $LastRunFile -Encoding ASCII
    Write-Log "Дата запуска сохранена: $today"
    exit 0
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
        Show-Error "Не удалось запустить службу WireGuard Manager.`nПопробуйте переустановить WireGuard."
        return $false
    }
    Write-Log "WireGuardManager запущен — OK"

    if (-not (Test-Path $ConfigsDir)) {
        Write-Log "Папка $ConfigsDir не найдена — создаём..."
        New-Item -ItemType Directory -Path $ConfigsDir -Force | Out-Null
        Write-Log "Папка создана — OK"
    }
    return $true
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

    # Объединяем DNS + RU CIDR без дубликатов
    $allowedSet = New-Object 'System.Collections.Generic.HashSet[string]'
    $allAllowed = New-Object 'System.Collections.Generic.List[string]'
    foreach ($entry in ($dnsIPs + $ruCidrs)) {
        if ($allowedSet.Add($entry)) {
            $allAllowed.Add($entry)
        }
    }
    $allowedLine = "AllowedIPs = " + ($allAllowed.ToArray() -join ", ")

    # Формируем итоговый конфиг: вставляем AllowedIPs и PersistentKeepalive внутрь [Peer]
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

    Write-Log "Останавливаем и удаляем службу туннеля $TunnelName..."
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

function Sync-DpapiConfig {
    param(
        [string]$SourceConfPath,
        [bool]$ForceReplace = $false
    )
    $confDest = "$ConfigsDir\$TunnelName.conf"

    if (-not $ForceReplace -and (Test-Path $DpapiFile)) {
        Write-Log "  [1/2] Файл dpapi уже существует — обновление dpapi не требуется"
        return $true
    }

    # Удаляем старый dpapi, иначе WireGuardManager (MigrateUnencryptedConfigs) может не перезаписать его
    if (Test-Path $DpapiFile) {
        Write-Log "  [1/2] Удаляем устаревший $DpapiFile..."
        Remove-Item -Path $DpapiFile -Force -ErrorAction Stop
    }
    if (Test-Path $confDest) {
        Remove-Item -Path $confDest -Force -ErrorAction SilentlyContinue
    }

    Write-Log "  [1/2] Копируем $SourceConfPath в $ConfigsDir для шифрования..."
    Copy-Item -Path $SourceConfPath -Destination $confDest -Force

    Write-Log "  [1/2] Ждём шифрования конфига службой WireGuardManager..."
    for ($i = 1; $i -le 30; $i++) {
        Start-Sleep -Seconds 1
        $dpapiExists = Test-Path $DpapiFile
        $confExists  = Test-Path $confDest
        if ($dpapiExists -and -not $confExists) {
            Write-Log "  [1/2] Конфиг зашифрован в dpapi (через $i сек) — OK"
            return $true
        }
        if ($i -eq 10 -and $confExists) {
            Write-Log "  [1/2] Manager ещё не подхватил конфиг — перезапускаем WireGuardManager..."
            Restart-Service -Name "WireGuardManager" -Force -ErrorAction SilentlyContinue
        }
        Write-Log "  [1/2] Ожидание dpapi... $i/30 (dpapi=$dpapiExists, conf=$confExists)"
    }

    # Не оставляем незашифрованный конфиг с приватным ключом в папке WireGuard
    Remove-Item -Path $confDest -Force -ErrorAction SilentlyContinue
    Write-Log "ОШИБКА: WireGuardManager не зашифровал конфиг за 30 сек"
    Show-Error "WireGuard Manager не обработал конфиг.`nПроверьте что служба WireGuardManager запущена."
    return $false
}

function Start-TunnelService {
    # Если служба осталась в SCM в остановленном состоянии — удаляем перед повторной установкой
    if (Get-Service -Name $ServiceName -ErrorAction SilentlyContinue) {
        Write-Log "  [2/2] Обнаружена существующая служба $ServiceName — очищаем перед запуском..."
        if (-not (Stop-TunnelService)) {
            Show-Error "Не удалось очистить существующую службу туннеля $TunnelName."
            return $false
        }
    }

    if (-not (Test-Path $DpapiFile)) {
        Write-Log "ОШИБКА: $DpapiFile не найден перед запуском службы"
        return $false
    }

    # Запускаем туннель из .conf.dpapi — так же, как WireGuard GUI:
    # WireGuard создаёт адаптер, применяет конфиг и полностью синхронизирует таблицу маршрутов Windows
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
        Show-Error "WireGuard туннель $TunnelName не запустился.`nПроверьте warp.log для деталей."
        return $false
    }

    # Проверяем количество применённых маршрутов в драйвере и в Windows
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
        # WireGuard добавляет маршруты в таблицу Windows асинхронно за 1-2 сек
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

# ==============================
# ОСНОВНОЙ БЛОК (с защитой мьютекса)
# ==============================

Write-Log "=== Запуск Update-Warp-RU ==="

$mutexName = "Global\WireGuardWarpRU"
$mutex = New-Object System.Threading.Mutex($false, $mutexName)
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

    # ==============================
    # ШАГ 1: Проверка предусловий
    # ==============================

    if (-not (Test-Path $WireGuardExe) -or -not (Test-Path $WgExe)) {
        Write-Log "ОШИБКА: WireGuard не установлен: $WireGuardExe"
        Show-Error "WireGuard не установлен.`nЗапустите install.cmd для первоначальной настройки."
        exit 1
    }

    if (-not (Test-Path $BaseConf)) {
        Write-Log "ОШИБКА: Базовый конфиг не найден: $BaseConf"
        Show-Error "Базовый конфиг не найден:`n$BaseConf`n`nЗапустите install.cmd для первоначальной настройки."
        exit 1
    }

    # Проверка туннеля при каждом запуске — независимо от даты.
    # Обновление баз из интернета — только раз в сутки.
    $today = (Get-Date).ToString("yyyy-MM-dd")
    $SkipUpdate = $false

    $tunnelUpNow = Test-TunnelActive -Name $TunnelName
    $altTunnelUpNow = Test-TunnelActive -Name $AltTunnelName

    if (Test-Path $LastRunFile) {
        $lastRunRaw = Get-Content -Path $LastRunFile -Raw -ErrorAction SilentlyContinue
        $lastRun = if ($lastRunRaw) { $lastRunRaw.Trim() } else { "" }
        if ($lastRun -eq $today) {
            if ($tunnelUpNow) {
                Write-Log "Скрипт уже выполнялся сегодня, туннель $TunnelName запущен — выходим"
                exit 0
            } elseif ($altTunnelUpNow) {
                Write-Log "Скрипт уже выполнялся сегодня, активен туннель $AltTunnelName — не запускаем $TunnelName"
                exit 0
            } else {
                Write-Log "Скрипт уже выполнялся сегодня, но туннель не запущен — восстанавливаем"
                $SkipUpdate = $true
            }
        }
    }

    if (-not (Ensure-WireGuardManager)) {
        exit 1
    }

    Write-Log "Предусловия OK"

    # Если туннель упал, а обновление баз уже было сегодня — сразу запускаем туннель
    if ($SkipUpdate) {
        Write-Log "Режим восстановления: пропускаем обновление баз, запускаем туннель"
        $needDpapi = -not (Test-Path $DpapiFile)
        if ($needDpapi) {
            if (-not (Test-Path $FinalConf)) {
                if (Test-Path $LastRU) {
                    if (-not (Build-Config -SourceListPath $LastRU -OutputPath $FinalConf)) {
                        Show-Error "Не удалось собрать конфиг из ru-last.txt.`nЗапустите run-update.cmd для полного обновления."
                        exit 1
                    }
                } else {
                    Write-Log "ОШИБКА: нет ни dpapi, ни warp-ru.conf, ни ru-last.txt — невозможно восстановить туннель без обновления"
                    Show-Error "Туннель не установлен и конфиг отсутствует.`nЗапустите run-update.cmd для полного обновления."
                    exit 1
                }
            }
            if (-not (Sync-DpapiConfig -SourceConfPath $FinalConf -ForceReplace $true)) {
                exit 1
            }
        }
        if (-not (Start-TunnelService)) {
            exit 1
        }
        Write-Log "Туннель восстановлен — OK"
        exit 0
    }

    # ==============================
    # ШАГ 2: Ожидание интернета
    # ==============================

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

    # ==============================
    # ШАГ 3: Синхронизация sources.txt с GitHub
    # ==============================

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
            Write-Log "ОШИБКА: не удалось скачать sources.txt: $_"
            Show-Error "Файл sources.txt не найден и не удалось скачать с GitHub.`nПроверьте интернет или создайте файл вручную:`n$SourcesFile"
            exit 1
        }
    }

    $RU_List_URLs = @(Get-Content -Path $SourcesFile -Encoding UTF8 |
        ForEach-Object { $_.Trim() } |
        Where-Object { $_ -ne "" -and -not $_.StartsWith("#") })

    if ($RU_List_URLs.Count -eq 0) {
        Write-Log "ОШИБКА: sources.txt не содержит ни одного URL"
        Show-Error "Файл sources.txt пуст или содержит только комментарии:`n$SourcesFile"
        exit 1
    }

    Write-Log "Источников в sources.txt: $($RU_List_URLs.Count)"

    # ==============================
    # ШАГ 4: Скачивание RU списка
    # ==============================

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
        Write-Log "Все источники RU списка недоступны даже после обновления sources.txt"
        Remove-Item -Path $TempRU -Force -ErrorAction SilentlyContinue
        Show-Error "Не удалось скачать RU список ни с одного источника.`nПроверьте интернет."
        exit 1
    }

    # ==============================
    # ШАГ 5: Сравнение с предыдущим списком и базовым конфигом
    # ==============================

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

    # ==============================
    # ШАГ 6: Статус туннелей
    # ==============================

    $TunnelInstalled  = (Test-Path $DpapiFile)
    $TunnelRunning    = Test-TunnelActive -Name $TunnelName
    $AltTunnelRunning = Test-TunnelActive -Name $AltTunnelName

    Write-Log "Туннель $TunnelName установлен: $TunnelInstalled | Запущен: $TunnelRunning | $AltTunnelName запущен: $AltTunnelRunning"

    # ==============================
    # ШАГ 7: Основная логика
    # ==============================

    if (-not $ListChanged -and -not $ConfigNeedsRebuild) {

        # --- Список и базовый конфиг не изменились ---
        Remove-Item -Path $TempRU -Force -ErrorAction SilentlyContinue

        if ($AltTunnelRunning -and -not $TunnelRunning) {
            Exit-Success "Активен альтернативный туннель $AltTunnelName, список актуален — $TunnelName не запускаем"
        }

        if ($TunnelRunning -and $TunnelInstalled) {
            Exit-Success "Туннель установлен, запущен, список актуален — выходим"
        }

        Write-Log "Туннель не запущен или не установлен — запускаем"
        if (-not $TunnelInstalled) {
            if (-not (Sync-DpapiConfig -SourceConfPath $FinalConf -ForceReplace $true)) {
                exit 1
            }
        }
        if (-not (Start-TunnelService)) {
            exit 1
        }
        Exit-Success "Туннель запущен — OK"

    } else {

        # --- Список изменился (или первый запуск / изменился warp-base.conf) ---
        # Сначала собираем и проверяем новый конфиг из $TempRU, НЕ перезаписывая $LastRU до успешного применения
        if (-not (Build-Config -SourceListPath $TempRU -OutputPath $FinalConf)) {
            Remove-Item -Path $TempRU -Force -ErrorAction SilentlyContinue
            Show-Error "Не удалось сформировать конфиг $FinalConf.`nПроверьте warp.log для деталей."
            exit 1
        }

        if ($AltTunnelRunning -and -not $TunnelRunning) {
            # Пользователь вручную переключился на warp-Inet — обновляем warp-ru.conf.dpapi в фоне, не запуская warp-ru
            Write-Log "Активен $AltTunnelName — обновляем dpapi для $TunnelName в фоне без запуска туннеля"
            if (-not (Sync-DpapiConfig -SourceConfPath $FinalConf -ForceReplace $true)) {
                Remove-Item -Path $TempRU -Force -ErrorAction SilentlyContinue
                exit 1
            }
            Move-Item -Path $TempRU -Destination $LastRU -Force
            Write-Log "ru-last.txt обновлён"
            Exit-Success "Конфиг и dpapi для $TunnelName обновлены в фоне (активен $AltTunnelName) — OK"
        }

        # На Windows wg syncconf НЕ обновляет таблицу маршрутов Windows и .conf.dpapi.
        # Единственно корректный способ применить новый список AllowedIPs:
        # 1) остановить службу туннеля (очищает старые маршруты Windows),
        # 2) заменить .conf.dpapi через WireGuardManager (синхронизирует GUI),
        # 3) запустить службу из нового .conf.dpapi (применяет драйвер и все новые маршруты Windows).
        Write-Log "Применяем обновлённую конфигурацию WireGuard (переустановка службы + обновление dpapi)..."

        if (-not (Stop-TunnelService)) {
            Remove-Item -Path $TempRU -Force -ErrorAction SilentlyContinue
            Show-Error "Не удалось остановить туннель $TunnelName для обновления конфигурации.`nПроверьте warp.log."
            exit 1
        }

        if (-not (Sync-DpapiConfig -SourceConfPath $FinalConf -ForceReplace $true)) {
            Remove-Item -Path $TempRU -Force -ErrorAction SilentlyContinue
            exit 1
        }

        if (-not (Start-TunnelService)) {
            Remove-Item -Path $TempRU -Force -ErrorAction SilentlyContinue
            exit 1
        }

        # Сохраняем ru-last.txt только ПОСЛЕ успешного применения конфига
        Move-Item -Path $TempRU -Destination $LastRU -Force
        Write-Log "ru-last.txt обновлён"
        Exit-Success "Конфиг, dpapi и маршруты туннеля $TunnelName успешно обновлены — OK"
    }

} finally {
    if ($mutexAcquired) {
        try { $mutex.ReleaseMutex() } catch {}
    }
    if ($mutex) {
        $mutex.Dispose()
    }
}
