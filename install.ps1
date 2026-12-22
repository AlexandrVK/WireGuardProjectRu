# ==============================
# install.ps1
# ==============================

$ErrorActionPreference = "Stop"

Add-Type -AssemblyName System.Windows.Forms

# Проверка прав администратора
$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole(
    [Security.Principal.WindowsBuiltInRole]::Administrator
)
if (-not $isAdmin) {
    [System.Windows.Forms.MessageBox]::Show(
        "Скрипт установки требует прав администратора.`nЗапустите install.cmd от имени администратора.",
        "Требуются права администратора",
        [System.Windows.Forms.MessageBoxButtons]::OK,
        [System.Windows.Forms.MessageBoxIcon]::Error
    ) | Out-Null
    exit 1
}

[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

$confirm = [System.Windows.Forms.MessageBox]::Show(
    "Установить WireGuard WARP-RU?`n`nБудет выполнено:`n• Установка WireGuard (если не установлен)`n• Регистрация аккаунта Cloudflare WARP`n• Создание конфига warp-Inet.conf (полный WARP) и добавление в WireGuard`n• Копирование файлов в C:\WireGuardProject\`n• Создание задачи планировщика задач и запуск warp-ru",
    "Установка WARP-RU",
    [System.Windows.Forms.MessageBoxButtons]::YesNo,
    [System.Windows.Forms.MessageBoxIcon]::Question,
    [System.Windows.Forms.MessageBoxDefaultButton]::Button2
)
if ($confirm -ne [System.Windows.Forms.DialogResult]::Yes) {
    Write-Host "Отменено пользователем"
    exit 0
}

# ==============================
# Определение папки скрипта
# ==============================

if ($PSScriptRoot -and (Test-Path $PSScriptRoot)) {
    $ScriptDir = $PSScriptRoot
} else {
    $ScriptDir = Split-Path -Parent ([System.IO.Path]::GetFullPath($MyInvocation.MyCommand.Path))
}

# ==============================
# Конфигурация
# ==============================

$TaskName           = "WireGuard-WARP-RU"
$BaseDir            = "C:\WireGuardProject"
$LogFile            = "$BaseDir\install.log"
$ProgramFiles64     = if ($env:ProgramW6432) { $env:ProgramW6432 } else { $env:ProgramFiles }
$WGDir              = "$ProgramFiles64\WireGuard"
$ConfigsDir         = "$WGDir\Data\Configurations"
$WireGuardExe       = "$WGDir\wireguard.exe"
$WgExe              = "$WGDir\wg.exe"
$WireGuardInstaller = "$BaseDir\wireguard-installer.msi"
$WgcfExe            = "$BaseDir\wgcf.exe"
$BaseConf           = "$BaseDir\warp-base.conf"
$InetTunnelName     = "warp-Inet"
$InetConf           = "$BaseDir\$InetTunnelName.conf"
$InetDpapiFile      = "$ConfigsDir\$InetTunnelName.conf.dpapi"
$ScriptDest         = "$BaseDir\Update-Warp-RU.ps1"

# Определяем архитектуру для выбора правильного MSI
$arch = (Get-CimInstance Win32_OperatingSystem -ErrorAction SilentlyContinue).OSArchitecture
if (-not $arch) { $arch = $env:PROCESSOR_ARCHITECTURE }
if ($arch -like "*ARM*") {
    $WGUrl = "https://download.wireguard.com/windows-client/wireguard-arm64-0.5.3.msi"
} elseif ([Environment]::Is64BitOperatingSystem) {
    $WGUrl = "https://download.wireguard.com/windows-client/wireguard-amd64-0.5.3.msi"
} else {
    $WGUrl = "https://download.wireguard.com/windows-client/wireguard-x86-0.5.3.msi"
}
$WgcfApiUrl         = "https://api.github.com/repos/ViRb3/wgcf/releases/latest"

# ==============================
# Вспомогательные функции
# ==============================

function Write-Log {
    param([string]$Text, [string]$Level = "INFO")
    $line = "$(Get-Date -Format 'yyyy-MM-dd HH:mm:ss') [$Level] $Text"
    Write-Host $line
    if (Test-Path $BaseDir) {
        Add-Content -Path $LogFile -Value $line -Encoding UTF8 -ErrorAction SilentlyContinue
    }
}

function Download-FileSafe {
    param([string]$Url, [string]$Destination)
    $wc = New-Object System.Net.WebClient
    try {
        $wc.Headers.Add("User-Agent", "WireGuardProjectRu")
        $wc.DownloadFile($Url, $Destination)
        return (Test-Path $Destination)
    } catch {
        Write-Log "Ошибка скачивания $Url : $_" "ERROR"
        return $false
    } finally {
        $wc.Dispose()
    }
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

function Register-TunnelInWireGuard {
    param(
        [string]$TunnelName,
        [string]$SourceConfPath,
        [string]$TargetDpapiPath
    )
    # Проверяем WireGuardManager — нужен для шифрования .conf в .dpapi и отображения туннеля в списке GUI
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
        Write-Log "Не удалось запустить службу WireGuardManager для добавления $TunnelName" "WARN"
        return $false
    }

    if (-not (Test-Path $ConfigsDir)) {
        New-Item -ItemType Directory -Path $ConfigsDir -Force | Out-Null
    }

    # Если туннель уже активен прямо сейчас — не перезаписываем его dpapi чтобы не оборвать соединение
    if (Test-Path $WgExe) {
        $wgOut = & $WgExe show $TunnelName 2>&1
        if ($LASTEXITCODE -eq 0 -and (($wgOut -join "`n") -match "interface:")) {
            Write-Log "Туннель $TunnelName уже активен — пропускаем перезапись dpapi"
            return $true
        }
    }

    $confDest = "$ConfigsDir\$TunnelName.conf"
    if (Test-Path $TargetDpapiPath) {
        Remove-Item -Path $TargetDpapiPath -Force -ErrorAction Stop
    }
    if (Test-Path $confDest) {
        Remove-Item -Path $confDest -Force -ErrorAction SilentlyContinue
    }

    Copy-Item -Path $SourceConfPath -Destination $confDest -Force
    Write-Log "Ожидаем шифрования $TunnelName.conf службой WireGuardManager..."
    for ($i = 1; $i -le 30; $i++) {
        Start-Sleep -Seconds 1
        $dpapiExists = Test-Path $TargetDpapiPath
        $confExists  = Test-Path $confDest
        if ($dpapiExists -and -not $confExists) {
            Write-Log "Туннель $TunnelName добавлен в список WireGuard (через $i сек) — OK"
            return $true
        }
        if ($i -eq 10 -and $confExists) {
            Write-Log "Перезапускаем WireGuardManager для подхвата $TunnelName.conf..." "WARN"
            Restart-Service -Name "WireGuardManager" -Force -ErrorAction SilentlyContinue
        }
    }

    Remove-Item -Path $confDest -Force -ErrorAction SilentlyContinue
    Write-Log "WireGuardManager не обработал $TunnelName.conf за 30 сек" "WARN"
    return $false
}

# ==============================
# Создание рабочей папки
# ==============================

New-Item -ItemType Directory -Force -Path $BaseDir | Out-Null
Write-Log "=== Начало установки ==="
Write-Log "Папка скриптов: $ScriptDir"
Write-Log "Рабочая папка: $BaseDir"

# ==============================
# Установка WireGuard
# ==============================

if (-not (Test-Path $WireGuardExe)) {
    Write-Log "WireGuard не найден. Загружаем установщик..."

    if (-not (Test-Path $WireGuardInstaller)) {
        Write-Log "Скачивание: $WGUrl"
        $dlOk = Download-FileSafe -Url $WGUrl -Destination $WireGuardInstaller
        if (-not $dlOk) {
            Write-Log "Ошибка загрузки WireGuard" "ERROR"
            [System.Windows.Forms.MessageBox]::Show(
                "Не удалось скачать WireGuard.`nСкачайте вручную: https://www.wireguard.com/install/`nи положите в $WireGuardInstaller",
                "Ошибка загрузки",
                [System.Windows.Forms.MessageBoxButtons]::OK,
                [System.Windows.Forms.MessageBoxIcon]::Error
            ) | Out-Null
            pause
            exit 1
        }
        Write-Log "Установщик загружен"
    } else {
        Write-Log "Установщик уже есть в папке"
    }

    # Тихая установка через msiexec — без диалогов, без перезагрузки
    Write-Log "Тихая установка WireGuard (msiexec /quiet)..."
    $msi = Start-Process "msiexec.exe" -ArgumentList "/i `"$WireGuardInstaller`" /quiet /norestart DO_NOT_LAUNCH=1" -Wait -PassThru
    Write-Log "msiexec завершён (код: $($msi.ExitCode))"

    if (-not (Test-Path $WireGuardExe)) {
        Write-Log "WireGuard не установлен после msiexec (код: $($msi.ExitCode))" "ERROR"
        [System.Windows.Forms.MessageBox]::Show(
            "WireGuard не установился (код: $($msi.ExitCode)).`nПопробуйте установить вручную: https://www.wireguard.com/install/",
            "Ошибка установки",
            [System.Windows.Forms.MessageBoxButtons]::OK,
            [System.Windows.Forms.MessageBoxIcon]::Error
        ) | Out-Null
        pause
        exit 1
    }
    Write-Log "WireGuard успешно установлен"
    Remove-Item $WireGuardInstaller -Force -ErrorAction SilentlyContinue
    Write-Log "wireguard-installer.msi удалён"
} else {
    Write-Log "WireGuard уже установлен"
}

# ==============================
# Загрузка wgcf и генерация конфига WARP
# ==============================

if (Test-Path $BaseConf) {
    Write-Log "Конфиг уже существует: $BaseConf — пропускаем генерацию wgcf"
} else {
    # Скачиваем wgcf если нет
    if (-not (Test-Path $WgcfExe)) {
        Write-Log "Получение ссылки на wgcf через GitHub API..."
        $WgcfUrl = $null
        try {
            $release = Invoke-RestMethod -Uri $WgcfApiUrl -Headers @{"User-Agent"="WireGuardProjectRu"} -ErrorAction Stop
            $wgcfArch = if ([Environment]::Is64BitOperatingSystem) { "amd64" } else { "386" }
            $asset = $release.assets | Where-Object { $_.name -like "*windows_$wgcfArch*" } | Select-Object -First 1
            if ($asset) { $WgcfUrl = $asset.browser_download_url }
        } catch {
            Write-Log "Не удалось получить релиз wgcf через API: $_" "WARN"
        }

        if (-not $WgcfUrl) {
            Write-Log "API недоступен, резервная ссылка v2.2.30" "WARN"
            if ([Environment]::Is64BitOperatingSystem) {
                $WgcfUrl = "https://github.com/ViRb3/wgcf/releases/download/v2.2.30/wgcf_2.2.30_windows_amd64.exe"
            } else {
                $WgcfUrl = "https://github.com/ViRb3/wgcf/releases/download/v2.2.30/wgcf_2.2.30_windows_386.exe"
            }
        }
        Write-Log "Скачивание wgcf: $WgcfUrl"

        $dlOk2 = Download-FileSafe -Url $WgcfUrl -Destination $WgcfExe
        if (-not $dlOk2) {
            Write-Log "Ошибка загрузки wgcf" "ERROR"
            [System.Windows.Forms.MessageBox]::Show(
                "Не удалось скачать wgcf.`nСкачайте вручную: https://github.com/ViRb3/wgcf/releases`nФайл переименуйте в wgcf.exe и положите в $BaseDir",
                "Ошибка загрузки wgcf",
                [System.Windows.Forms.MessageBoxButtons]::OK,
                [System.Windows.Forms.MessageBoxIcon]::Error
            ) | Out-Null
            pause
            exit 1
        }
        Write-Log "wgcf загружен"
    } else {
        Write-Log "wgcf уже существует"
    }

    # Регистрация и генерация конфига
    Push-Location $BaseDir
    $savedPref = $ErrorActionPreference
    $ErrorActionPreference = "SilentlyContinue"
    try {
        if (-not (Test-Path "$BaseDir\wgcf-account.toml")) {
            Write-Log "Регистрация в Cloudflare WARP (wgcf register)..."
            cmd /c "`"$WgcfExe`" register --accept-tos > `"$BaseDir\wgcf-register.log`" 2>&1"
            Write-Log "wgcf register завершён (код: $LASTEXITCODE)"
        } else {
            Write-Log "wgcf-account.toml уже существует — пропускаем wgcf register"
        }

        Write-Log "Генерация конфига (wgcf generate)..."
        cmd /c "`"$WgcfExe`" generate > `"$BaseDir\wgcf-generate.log`" 2>&1"
        Write-Log "wgcf generate завершён (код: $LASTEXITCODE)"
    } finally {
        $ErrorActionPreference = $savedPref
        Pop-Location
    }

    $ProfileConf = "$BaseDir\wgcf-profile.conf"
    if (Test-Path $ProfileConf) {
        Move-Item $ProfileConf $BaseConf -Force
        Write-Log "Конфиг создан: $BaseConf"
    } else {
        $regLog = if (Test-Path "$BaseDir\wgcf-register.log") { Get-Content "$BaseDir\wgcf-register.log" -Raw } else { "(пусто)" }
        Write-Log "wgcf-profile.conf не найден. Лог регистрации: $regLog" "ERROR"
        [System.Windows.Forms.MessageBox]::Show(
            "Ошибка генерации конфига WARP.`nПроверьте интернет и повторите запуск.`n`nЛог: $BaseDir\wgcf-register.log",
            "Ошибка генерации конфига",
            [System.Windows.Forms.MessageBoxButtons]::OK,
            [System.Windows.Forms.MessageBoxIcon]::Error
        ) | Out-Null
        pause
        exit 1
    }
}

# ==============================
# Создание warp-Inet.conf и добавление в список WireGuard
# ==============================

Write-Log "Создание конфига $InetConf (полный WARP: 0.0.0.0/1, 128.0.0.0/1, ::/1, 8000::/1)..."
try {
    Build-WarpInetConfig -SourceBaseConf $BaseConf -DestinationConf $InetConf
    Write-Log "Конфиг создан: $InetConf"
    $inetRegistered = Register-TunnelInWireGuard -TunnelName $InetTunnelName -SourceConfPath $InetConf -TargetDpapiPath $InetDpapiFile
    if (-not $inetRegistered) {
        Write-Log "ВНИМАНИЕ: $InetConf создан, но не удалось автоматически добавить его в список WireGuard" "WARN"
    }
} catch {
    Write-Log "ОШИБКА создания $InetConf : $_" "ERROR"
    [System.Windows.Forms.MessageBox]::Show(
        "Не удалось создать $InetConf.`n$_",
        "Ошибка генерации warp-Inet.conf",
        [System.Windows.Forms.MessageBoxButtons]::OK,
        [System.Windows.Forms.MessageBoxIcon]::Error
    ) | Out-Null
    pause
    exit 1
}

# ==============================
# Копирование файлов в рабочую папку
# ==============================

# Все файлы проекта — копируем из папки запуска в C:\WireGuardProject\
# Если запуск уже из C:\WireGuardProject\ — пропускаем (нельзя копировать файл сам в себя)
$FilesToCopy = @(
    "install.ps1",
    "install.cmd",
    "uninstall.ps1",
    "uninstall.cmd",
    "Update-Warp-RU.ps1",
    "run-update.cmd",
    "test-tunnel-status.ps1",
    "test-syncconf.ps1",
    "test-compare-routes.cmd",
    "test-compare-routes.ps1",
    "sources.txt"
)

$SameDirMsg = $false
foreach ($file in $FilesToCopy) {
    $src = Join-Path $ScriptDir $file
    $dst = Join-Path $BaseDir $file
    if (-not (Test-Path $src)) {
        Write-Log "$file — не найден рядом, пропускаем" "WARN"
        continue
    }
    $srcRes = (Resolve-Path $src).Path
    $dstRes = if (Test-Path $dst) { (Resolve-Path $dst).Path } else { $null }
    if ($srcRes -eq $dstRes) {
        if (-not $SameDirMsg) {
            Write-Log "Запуск из рабочей папки — копирование файлов не требуется"
            $SameDirMsg = $true
        }
        continue
    }
    Copy-Item $src $dst -Force
    Write-Log "Скопирован: $file"
}

# Скрываем папку проекта — файлы конфиденциальные (ключи WARP)
$dirItem = Get-Item -Path $BaseDir -Force
$dirItem.Attributes = $dirItem.Attributes -bor [System.IO.FileAttributes]::Hidden
Write-Log "Папка $BaseDir скрыта"

# ==============================
# Регистрация задачи планировщика
# ==============================

# Планировщик задач всегда 64-битный, поэтому используем System32 напрямую.
# Sysnative здесь нельзя — он виртуальный алиас только для 32-битных процессов,
# планировщик его не видит и выдаёт ошибку 0x80070002.
$PS64 = "C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe"

# Регистрируем через XML и schtasks.exe — единственный способ добавить EventTrigger надёжно.
# Единственный триггер: EventID 10000 (NetworkProfile) — сеть стала доступна, задержка 5 сек.
# Логика "раз в сутки" реализована внутри скрипта через файл ru-last-run.txt.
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
      <Arguments>-NonInteractive -ExecutionPolicy Bypass -File "$ScriptDest"</Arguments>
    </Exec>
  </Actions>
</Task>
"@

$TmpXml = "$env:TEMP\warp-task.xml"
$TaskXml | Set-Content $TmpXml -Encoding Unicode
Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false -ErrorAction SilentlyContinue
$schtResult = & schtasks.exe /Create /TN $TaskName /XML $TmpXml /F 2>&1
Remove-Item $TmpXml -Force -ErrorAction SilentlyContinue
if ($LASTEXITCODE -ne 0) {
    Write-Log "ОШИБКА регистрации задачи: $schtResult" "ERROR"
    [System.Windows.Forms.MessageBox]::Show(
        "Не удалось зарегистрировать задачу планировщика.`n$schtResult",
        "Ошибка", [System.Windows.Forms.MessageBoxButtons]::OK, [System.Windows.Forms.MessageBoxIcon]::Error
    ) | Out-Null
    pause
    exit 1
}
Write-Log "Задача '$TaskName' зарегистрирована (триггер: сеть EventID=10000, логика раз в сутки — внутри скрипта)"

# Удаляем wgcf.exe если вдруг остался (например при повторном запуске когда конфиг уже был)
if (Test-Path $WgcfExe) {
    Remove-Item $WgcfExe -Force -ErrorAction SilentlyContinue
    Write-Log "wgcf.exe удалён"
}

Write-Log "=== Установка завершена ==="

# Запускаем основной скрипт сразу после установки:
# обновит sources.txt, скачает RU список, установит и запустит туннель
Write-Log "Запускаем Update-Warp-RU.ps1 для первоначальной настройки..."
$updateScript = "$BaseDir\Update-Warp-RU.ps1"
Remove-Item "$BaseDir\ru-last-run.txt" -Force -ErrorAction SilentlyContinue
$updateProc = Start-Process "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe" `
    -ArgumentList "-NoProfile -ExecutionPolicy Bypass -File `"$updateScript`"" `
    -Wait -PassThru -WindowStyle Normal

Write-Log "Update-Warp-RU.ps1 завершён (код: $($updateProc.ExitCode))"

if ($updateProc.ExitCode -eq 0) {
    [System.Windows.Forms.MessageBox]::Show(
        "Установка завершена успешно!`n`n• Туннель warp-ru установлен и запущен`n• Туннель warp-Inet (весь трафик через WARP) добавлен в список WireGuard`n`nПри каждом подключении к сети скрипт автоматически обновляет список RU IP и поддерживает warp-ru активным.`n`nДля принудительного обновления запустите:`nC:\WireGuardProject\run-update.cmd",
        "Установка завершена",
        [System.Windows.Forms.MessageBoxButtons]::OK,
        [System.Windows.Forms.MessageBoxIcon]::Information
    ) | Out-Null
} else {
    [System.Windows.Forms.MessageBox]::Show(
        "Установка выполнена, но первоначальный запуск warp-ru завершился с ошибкой (код: $($updateProc.ExitCode)).`n`nПроверьте лог:`nC:\WireGuardProject\warp.log`n`nЗатем запустите вручную:`nC:\WireGuardProject\run-update.cmd",
        "Установка завершена с предупреждением",
        [System.Windows.Forms.MessageBoxButtons]::OK,
        [System.Windows.Forms.MessageBoxIcon]::Warning
    ) | Out-Null
    exit 1
}
