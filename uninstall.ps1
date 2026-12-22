# ==============================
# uninstall.ps1
# Удаление WireGuard WARP-RU AutoStart
# ==============================

Add-Type -AssemblyName System.Windows.Forms

# Проверка прав администратора
$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole(
    [Security.Principal.WindowsBuiltInRole]::Administrator
)
if (-not $isAdmin) {
    [System.Windows.Forms.MessageBox]::Show(
        "Скрипт удаления требует прав администратора.`nЗапустите uninstall.cmd от имени администратора.",
        "Требуются права администратора",
        [System.Windows.Forms.MessageBoxButtons]::OK,
        [System.Windows.Forms.MessageBoxIcon]::Error
    ) | Out-Null
    exit 1
}

$mutex = New-Object System.Threading.Mutex($false, "Global\WireGuardWarpRU_Uninstall")
$mutexAcquired = $false

try {
    try {
        $mutexAcquired = $mutex.WaitOne(0)
    } catch [System.Threading.AbandonedMutexException] {
        $mutexAcquired = $true
    }
    if (-not $mutexAcquired) {
        [System.Windows.Forms.MessageBox]::Show(
            "Другая копия скрипта уже выполняется.",
            "Ошибка",
            [System.Windows.Forms.MessageBoxButtons]::OK,
            [System.Windows.Forms.MessageBoxIcon]::Warning
        ) | Out-Null
        exit 0
    }

    $confirm = [System.Windows.Forms.MessageBox]::Show(
        "Удалить WireGuard WARP-RU AutoStart?`n`nБудут удалены:`n- Туннели warp-ru и warp-Inet (если активны)`n- Задача планировщика WireGuard-WARP-RU`n- WireGuard (программа)`n- Папка C:\WireGuardProject со всеми файлами",
        "Подтверждение удаления",
        [System.Windows.Forms.MessageBoxButtons]::YesNo,
        [System.Windows.Forms.MessageBoxIcon]::Warning,
        [System.Windows.Forms.MessageBoxDefaultButton]::Button2
    )
    if ($confirm -ne [System.Windows.Forms.DialogResult]::Yes) {
        Write-Host "Удаление отменено."
        pause
        exit 0
    }

    $TaskName       = "WireGuard-WARP-RU"
    $TunnelNames    = @("warp-ru", "warp-Inet")
    $ProjectDir     = "C:\WireGuardProject"
    $ProgramFiles64 = if ($env:ProgramW6432) { $env:ProgramW6432 } else { $env:ProgramFiles }
    $WireGuardExe   = "$ProgramFiles64\WireGuard\wireguard.exe"
    $WgExe          = "$ProgramFiles64\WireGuard\wg.exe"

    # Освобождаем рабочий каталог на случай запуска из C:\WireGuardProject
    Set-Location $env:TEMP

    # ШАГ 1: Остановка туннелей через WireGuard если активны или зарегистрированы как служба
    if (Test-Path $WireGuardExe) {
        foreach ($tunnelName in $TunnelNames) {
            Write-Host "Проверяем туннель $tunnelName..."
            $svcName = "WireGuardTunnel`$$tunnelName"
            $svc = Get-Service -Name $svcName -ErrorAction SilentlyContinue
            $active = $false
            if (Test-Path $WgExe) {
                $null = & $WgExe show $tunnelName 2>&1
                if ($LASTEXITCODE -eq 0) { $active = $true }
            }

            if ($svc -or $active) {
                Write-Host "Туннель $tunnelName активен/установлен — останавливаем..."
                Start-Process $WireGuardExe -ArgumentList "/uninstalltunnelservice $tunnelName" -WindowStyle Hidden -Wait
                for ($i = 1; $i -le 15; $i++) {
                    Start-Sleep -Seconds 1
                    $svcStill = Get-Service -Name $svcName -ErrorAction SilentlyContinue
                    $stillUp = $false
                    if (Test-Path $WgExe) {
                        $null = & $WgExe show $tunnelName 2>&1
                        if ($LASTEXITCODE -eq 0) { $stillUp = $true }
                    }
                    if (-not $svcStill -and -not $stillUp) {
                        Write-Host "Туннель $tunnelName остановлен (через $i сек)"
                        break
                    }
                }
            } else {
                Write-Host "Туннель $tunnelName не активен"
            }
        }
    } else {
        Write-Host "WireGuard не установлен — пропускаем остановку туннелей"
    }

    # ШАГ 2: Удаление задачи планировщика
    Write-Host "Удаляем задачу планировщика $TaskName..."
    if (Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue) {
        Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false
        Write-Host "Задача удалена"
    } else {
        Write-Host "Задача не найдена"
    }

    # ШАГ 3: Удаление WireGuard через MSI
    Write-Host "Удаляем WireGuard..."
    $regPaths = @(
        "HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*",
        "HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*"
    )
    $wgReg = Get-ItemProperty $regPaths -ErrorAction SilentlyContinue |
        Where-Object { $_.DisplayName -like "*WireGuard*" } |
        Select-Object -First 1
    if ($wgReg -and $wgReg.UninstallString) {
        $msiArgs = $wgReg.UninstallString -replace "(?i)^MsiExec\.exe\s*", ""
        # Некоторые MSI регистрируют /I{GUID} вместо /X{GUID} — принудительно меняем на /X для удаления
        $msiArgs = $msiArgs -replace "(?i)/I", "/X"
        $msiArgs = "$msiArgs /quiet /norestart"
        Write-Host "Запускаем: MsiExec.exe $msiArgs"
        $msi = Start-Process "MsiExec.exe" -ArgumentList $msiArgs -Wait -PassThru
        Write-Host "WireGuard удалён (код: $($msi.ExitCode))"
    } else {
        Write-Host "WireGuard не найден в реестре — пропускаем"
    }

    Write-Host ""
    Write-Host "Основные шаги удаления завершены." -ForegroundColor Green
    if (Test-Path $ProjectDir) {
        Write-Host "После нажатия любой клавиши папка $ProjectDir будет удалена."
    }
    pause

    # ШАГ 4: Удаление папки проекта после закрытия текущего процесса
    if (Test-Path $ProjectDir) {
        $tempScript = "$env:TEMP\warp-cleanup.ps1"
        $cleanupScript = @"
for (`$i = 1; `$i -le 10; `$i++) {
    Start-Sleep -Seconds 1
    if (-not (Test-Path "$ProjectDir")) { break }
    Remove-Item -Path "$ProjectDir" -Recurse -Force -ErrorAction SilentlyContinue
}
Remove-Item -Path "`$PSCommandPath" -Force -ErrorAction SilentlyContinue
"@
        $cleanupScript | Set-Content -Path $tempScript -Encoding UTF8
        Start-Process "C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe" `
            -ArgumentList "-NonInteractive -ExecutionPolicy Bypass -File `"$tempScript`"" `
            -WindowStyle Hidden
    }

} finally {
    if ($mutexAcquired) {
        try { $mutex.ReleaseMutex() } catch {}
    }
    if ($mutex) {
        $mutex.Dispose()
    }
}
