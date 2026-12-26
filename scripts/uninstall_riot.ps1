<#
.SYNOPSIS
    一键结束 Riot Client / Vanguard 托盘进程并安全卸载 VALORANT 与 Riot Client（默认无需重启电脑）。
    防误删与可恢复机制：
    - 支持 -DryRun 模拟模式（只检查不执行任何修改/删除）。
    - 严禁永久删除非空目录：默认采用“同盘原子隔离移动 + 自动生成一键还原脚本”，或可选移入 Windows 回收站。
    - 清理失效注册表项前自动导出 .reg 备份，一键还原时同步恢复。
    - 多重防误删拦截：系统/通用目录黑名单、符号链接/联接点(ReparsePoint)拦截、目录内第三方程序深度扫描、逐目录确认。
#>
param(
    [switch]$DryRun
)

$ErrorActionPreference = 'Stop'

# 1. 自动请求管理员权限（非 DryRun 模式下必须提权；DryRun 模式下普通权限也可只读检查）
$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole(
    [Security.Principal.WindowsBuiltInRole]::Administrator
)
if (-not $isAdmin -and -not $DryRun) {
    Write-Host "正在请求管理员权限以继续..." -ForegroundColor Yellow
    try {
        $quotedPath = '"' + ($PSCommandPath -replace '"', '\"') + '"'
        Start-Process -FilePath "powershell.exe" -ArgumentList "-NoProfile -ExecutionPolicy Bypass -File $quotedPath" -Verb RunAs
        exit 0
    } catch {
        Write-Host "未能获取管理员权限（可能取消了 UAC 授权或被安全软件拦截），脚本已退出。" -ForegroundColor Red
        Read-Host "按回车键退出"
        exit 1
    }
}

try {
    [Console]::OutputEncoding = [System.Text.Encoding]::UTF8
    $OutputEncoding = [System.Text.Encoding]::UTF8
} catch {}

$modeSuffix = if ($DryRun) { "【模拟检查模式 - 不会修改或删除任何内容】" } else { "（安全防误删版）" }
$Host.UI.RawUI.WindowTitle = "一键卸载 Riot Client $modeSuffix"

# 会话时间戳、日志与可恢复备份目录（始终保存在项目根目录，方便查找）
$script:BaseDir = if ((Split-Path -Leaf $PSScriptRoot) -ieq "scripts") { Split-Path -Parent $PSScriptRoot } else { $PSScriptRoot }
$script:SessionId = Get-Date -Format "yyyyMMdd_HHmmss"
$script:LogPath = Join-Path -Path $script:BaseDir -ChildPath "uninstall_riot_log.txt"
$script:SessionBackupDir = Join-Path -Path (Join-Path -Path $script:BaseDir -ChildPath "backups") -ChildPath "session_$($script:SessionId)"
$script:MovedRecords = New-Object System.Collections.ArrayList
$script:RegistryBackups = New-Object System.Collections.ArrayList
$script:QuarantineCounter = 0
$script:RemovalMode = $null  # "Quarantine" 或 "RecycleBin"

try {
    $startBanner = "==== Run started: $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss') (DryRun=$DryRun) ===="
    Add-Content -LiteralPath $script:LogPath -Value $startBanner -Encoding UTF8 -ErrorAction SilentlyContinue
} catch {}

function Write-Log {
    param(
        [string]$Message,
        [ConsoleColor]$Color = [ConsoleColor]::White
    )
    Write-Host $Message -ForegroundColor $Color
    try {
        $line = "[$(Get-Date -Format 'HH:mm:ss')] $Message"
        Add-Content -LiteralPath $script:LogPath -Value $line -Encoding UTF8 -ErrorAction SilentlyContinue
    } catch {}
}

function Write-Step {
    param([string]$Message)
    Write-Host ""
    Write-Log "============================================================" Cyan
    Write-Log $Message Cyan
    Write-Log "============================================================" Cyan
}

# 尝试加载 Win32 窗口置顶辅助类（用于将可能被遮挡的卸载确认弹窗带到前台；受限时自动降级）
$script:HasWin32Helper = $false
try {
    if (-not ("Win32WindowHelper" -as [type])) {
        Add-Type -TypeDefinition @"
using System;
using System.Runtime.InteropServices;
public static class Win32WindowHelper {
    [DllImport("user32.dll")] public static extern bool ShowWindow(IntPtr hWnd, int nCmdShow);
    [DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr hWnd);
}
"@ -ErrorAction Stop
    }
    $script:HasWin32Helper = $true
} catch {
    $script:HasWin32Helper = $false
}

function Bring-ProcessWindowToFront {
    param([System.Diagnostics.Process]$Process)
    if (-not $script:HasWin32Helper -or -not $Process) { return }
    try {
        $Process.Refresh()
        if ($Process.MainWindowHandle -ne [IntPtr]::Zero) {
            [void][Win32WindowHelper]::ShowWindow($Process.MainWindowHandle, 9)
            [void][Win32WindowHelper]::SetForegroundWindow($Process.MainWindowHandle)
        }
    } catch {}
}

function Ensure-SessionBackupDir {
    if (-not (Test-Path -LiteralPath $script:SessionBackupDir)) {
        New-Item -ItemType Directory -Path $script:SessionBackupDir -Force | Out-Null
    }
}

function Save-RestoreToolkit {
    if ($script:MovedRecords.Count -eq 0 -and $script:RegistryBackups.Count -eq 0) {
        return
    }
    Ensure-SessionBackupDir

    $manifestObj = [PSCustomObject]@{
        SessionId       = $script:SessionId
        CreatedAt       = (Get-Date -Format "yyyy-MM-dd HH:mm:ss")
        MovedItems      = @($script:MovedRecords)
        RegistryBackups = @($script:RegistryBackups)
    }

    $manifestPath = Join-Path $script:SessionBackupDir "manifest.json"
    $utf8Bom = New-Object System.Text.UTF8Encoding($true)
    [System.IO.File]::WriteAllText($manifestPath, ($manifestObj | ConvertTo-Json -Depth 6), $utf8Bom)

    # 生成一键还原 PowerShell 脚本
    $restorePs1Path = Join-Path $script:SessionBackupDir "restore.ps1"
    $restorePs1Content = @'
<#
.SYNOPSIS
    一键还原 Riot 卸载脚本隔离移动的文件/文件夹与备份的注册表项。
#>
$ErrorActionPreference = 'Stop'

$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole(
    [Security.Principal.WindowsBuiltInRole]::Administrator
)
if (-not $isAdmin) {
    Write-Host "正在请求管理员权限以执行还原..." -ForegroundColor Yellow
    $quotedPath = '"' + ($PSCommandPath -replace '"', '\"') + '"'
    Start-Process -FilePath "powershell.exe" -ArgumentList "-NoProfile -ExecutionPolicy Bypass -File $quotedPath" -Verb RunAs
    exit 0
}

try {
    [Console]::OutputEncoding = [System.Text.Encoding]::UTF8
    $OutputEncoding = [System.Text.Encoding]::UTF8
} catch {}

$Host.UI.RawUI.WindowTitle = "一键还原已隔离的文件与注册表"

try {
    $manifestPath = Join-Path $PSScriptRoot "manifest.json"
    if (-not (Test-Path -LiteralPath $manifestPath)) {
        Write-Host "未找到还原清单文件: $manifestPath" -ForegroundColor Red
        Read-Host "按回车键退出"
        exit 1
    }

    $manifest = Get-Content -LiteralPath $manifestPath -Raw -Encoding UTF8 | ConvertFrom-Json
    Write-Host "准备还原会话 [$($manifest.SessionId)] 的隔离项目（创建于 $($manifest.CreatedAt)）..." -ForegroundColor Cyan

    # 1. 还原注册表备份
    foreach ($reg in @($manifest.RegistryBackups)) {
        if ($reg.BackupFile -and (Test-Path -LiteralPath $reg.BackupFile)) {
            Write-Host "  正在导入注册表备份: $($reg.DisplayName) ($($reg.BackupFile))" -ForegroundColor Yellow
            $null = & reg.exe import "$($reg.BackupFile)" 2>&1
            if ($LASTEXITCODE -eq 0) {
                Write-Host "  已还原注册表项: $($reg.DisplayName)" -ForegroundColor Green
            } else {
                Write-Host "  导入注册表备份失败，请手动双击导入: $($reg.BackupFile)" -ForegroundColor Red
            }
        }
    }

    # 2. 按逆序还原已隔离的文件/文件夹
    $items = @($manifest.MovedItems)
    [Array]::Reverse($items)
    foreach ($item in $items) {
        if (-not (Test-Path -LiteralPath $item.BackupPath)) {
            Write-Host "  跳过（备份路径已不存在，可能已被还原或手动清理）: $($item.BackupPath)" -ForegroundColor Gray
            continue
        }
        if (Test-Path -LiteralPath $item.OriginalPath) {
            Write-Host "  警告：原路径已存在同名文件/目录，为防覆盖已跳过: $($item.OriginalPath)" -ForegroundColor Red
            Write-Host "        备份仍保留在: $($item.BackupPath)" -ForegroundColor Yellow
            continue
        }
        $parent = Split-Path -Parent $item.OriginalPath
        if ($parent -and -not (Test-Path -LiteralPath $parent)) {
            New-Item -ItemType Directory -Path $parent -Force | Out-Null
        }
        try {
            Move-Item -LiteralPath $item.BackupPath -Destination $item.OriginalPath -ErrorAction Stop
            Write-Host "  已还原至原路径: $($item.OriginalPath)" -ForegroundColor Green
        } catch {
            Write-Host "  还原失败 ($($item.OriginalPath)): $($_.Exception.Message)" -ForegroundColor Red
        }
    }

    Write-Host ""
    Write-Host "还原流程已执行完毕。" -ForegroundColor Cyan
} catch {
    Write-Host "还原过程出错: $($_.Exception.Message)" -ForegroundColor Red
} finally {
    Read-Host "按回车键退出"
}
'@
    [System.IO.File]::WriteAllText($restorePs1Path, $restorePs1Content, $utf8Bom)

    # 生成纯 ASCII 批处理一键还原入口
    $restoreBatPath = Join-Path $script:SessionBackupDir "一键还原.bat"
    $restoreBatContent = @"
@echo off
setlocal
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0restore.ps1"
if errorlevel 1 pause
endlocal
"@
    [System.IO.File]::WriteAllText($restoreBatPath, $restoreBatContent, [System.Text.Encoding]::ASCII)
}

function Stop-ProcessWithFallback {
    param(
        [int]$ProcessId,
        [string]$ProcessName,
        [switch]$Quiet
    )
    if ($DryRun) {
        if (-not $Quiet) {
            Write-Log "  [模拟] 将结束进程: $ProcessName (PID: $ProcessId)" Magenta
        }
        return $true
    }
    try {
        if (-not $Quiet) {
            Write-Log "  正在结束进程: $ProcessName (PID: $ProcessId)" Yellow
        }
        Stop-Process -Id $ProcessId -Force -ErrorAction Stop
        return $true
    } catch {
        try {
            $null = & taskkill.exe /F /T /PID $ProcessId 2>&1
            if ($LASTEXITCODE -eq 0) {
                if (-not $Quiet) {
                    Write-Log "  已通过 taskkill 强制结束进程树: $ProcessName (PID: $ProcessId)" Yellow
                }
                return $true
            }
        } catch {}
        if (-not $Quiet) {
            Write-Log "  结束进程 $ProcessName (PID: $ProcessId) 失败: $($_.Exception.Message)" Red
        }
        return $false
    }
}

function Stop-RiotAndVanguardProcesses {
    param(
        [string[]]$TargetPaths = @(),
        [switch]$StopVgcService,
        [switch]$Quiet
    )

    $targetNames = @(
        "RiotClientServices",
        "RiotClientUx",
        "RiotClientUxRender",
        "RiotClientCrashHandler",
        "RiotClientElectron",
        "RiotClient",
        "VALORANT",
        "VALORANT-Win64-Shipping",
        "LeagueClient",
        "LeagueClientUx",
        "LeagueClientUxRender",
        "RiotCrashHandler",
        "vgtray"
    )

    $stoppedAnyOverall = $false
    $maxRounds = if ($DryRun) { 1 } else { 3 }

    for ($attempt = 1; $attempt -le $maxRounds; $attempt++) {
        $foundThisRound = $false
        $handledPids = New-Object 'System.Collections.Generic.HashSet[int]'

        foreach ($name in $targetNames) {
            $procs = @(Get-Process -Name $name -ErrorAction SilentlyContinue)
            foreach ($p in $procs) {
                if ($handledPids.Add($p.Id)) {
                    $foundThisRound = $true
                    if (Stop-ProcessWithFallback -ProcessId $p.Id -ProcessName $p.ProcessName -Quiet:$Quiet) {
                        $stoppedAnyOverall = $true
                    }
                }
            }
        }

        try {
            $descProcs = @(Get-Process -ErrorAction SilentlyContinue | Where-Object {
                $_.Description -match "Riot Client|Vanguard tray notification"
            })
            foreach ($p in $descProcs) {
                if ($handledPids.Add($p.Id)) {
                    $foundThisRound = $true
                    if (Stop-ProcessWithFallback -ProcessId $p.Id -ProcessName "$($p.ProcessName) [$($p.Description)]" -Quiet:$Quiet) {
                        $stoppedAnyOverall = $true
                    }
                }
            }
        } catch {}

        if ($TargetPaths -and $TargetPaths.Count -gt 0) {
            try {
                $cimProcs = @(Get-CimInstance Win32_Process -ErrorAction SilentlyContinue | Where-Object { $_.ExecutablePath })
                foreach ($cp in $cimProcs) {
                    foreach ($tp in $TargetPaths) {
                        $normDir = $tp.TrimEnd('\') + '\'
                        if ($cp.ExecutablePath.StartsWith($normDir, [System.StringComparison]::OrdinalIgnoreCase)) {
                            $pidInt = [int]$cp.ProcessId
                            if ($handledPids.Add($pidInt)) {
                                $foundThisRound = $true
                                if (Stop-ProcessWithFallback -ProcessId $pidInt -ProcessName "$($cp.Name) (占用目录)" -Quiet:$Quiet) {
                                    $stoppedAnyOverall = $true
                                }
                            }
                            break
                        }
                    }
                }
            } catch {}
        }

        if (-not $foundThisRound -or $DryRun) {
            break
        }
        Start-Sleep -Milliseconds 1500
    }

    if ($StopVgcService) {
        try {
            $vgc = Get-Service -Name "vgc" -ErrorAction SilentlyContinue
            if ($vgc -and $vgc.Status -ne "Stopped") {
                if ($DryRun) {
                    if (-not $Quiet) { Write-Log "  [模拟] 将停止 Vanguard 用户态服务 (vgc)" Magenta }
                } else {
                    if (-not $Quiet) { Write-Log "  正在停止 Vanguard 用户态服务 (vgc)..." Yellow }
                    Stop-Service -Name "vgc" -Force -ErrorAction SilentlyContinue
                    Start-Sleep -Seconds 1
                }
            }
        } catch {}
    }

    if (-not $stoppedAnyOverall -and -not $Quiet) {
        Write-Log "  未检测到正在运行的 Riot Client / VALORANT / Vanguard tray notification 进程。" Green
    }
}

function Get-InstalledApps {
    $regPaths = @(
        "HKCU:\Software\Microsoft\Windows\CurrentVersion\Uninstall\*",
        "HKLM:\Software\Microsoft\Windows\CurrentVersion\Uninstall\*",
        "HKLM:\Software\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*"
    )

    $results = @()
    foreach ($path in $regPaths) {
        if (Test-Path $path) {
            $items = Get-ItemProperty -Path $path -ErrorAction SilentlyContinue
            foreach ($item in $items) {
                if ($item.DisplayName) {
                    $results += $item
                }
            }
        }
    }
    return $results
}

function Split-UninstallCommand {
    param([string]$CommandLine)

    if ([string]::IsNullOrWhiteSpace($CommandLine)) { return $null }
    $trimmed = $CommandLine.Trim()
    if ($trimmed -match '^"([^"]+)"\s*(.*)$') {
        return [PSCustomObject]@{ FilePath = $matches[1]; Arguments = $matches[2].Trim() }
    }
    if ($trimmed -match '^(.+?\.exe)\s*(.*)$') {
        return [PSCustomObject]@{ FilePath = $matches[1].Trim(); Arguments = $matches[2].Trim() }
    }
    $parts = $trimmed -split '\s+', 2
    return [PSCustomObject]@{ FilePath = $parts[0]; Arguments = if ($parts.Count -gt 1) { $parts[1] } else { "" } }
}

function Get-CandidateInstallDir {
    param($AppEntry)

    $dirs = @()
    if ($AppEntry.InstallLocation -and (Test-Path -LiteralPath $AppEntry.InstallLocation)) {
        $dirs += $AppEntry.InstallLocation.TrimEnd('\')
    }
    $cmd = Split-UninstallCommand -CommandLine $AppEntry.UninstallString
    if ($cmd -and $cmd.FilePath) {
        $exeDir = Split-Path -Parent $cmd.FilePath
        if ($exeDir -and (Test-Path -LiteralPath $exeDir)) {
            $dirs += $exeDir.TrimEnd('\')
        }
    }
    if ($AppEntry.DisplayIcon) {
        $iconPath = ($AppEntry.DisplayIcon -replace '^"|"$', '') -split ',', 2 | Select-Object -First 1
        if ($iconPath) {
            $iconDir = Split-Path -Parent $iconPath
            if ($iconDir -and (Test-Path -LiteralPath $iconDir)) {
                $dirs += $iconDir.TrimEnd('\')
            }
        }
    }
    return ($dirs | Select-Object -Unique)
}

function Get-FolderSizeMB {
    param([string]$Path)
    try {
        $sum = (Get-ChildItem -LiteralPath $Path -Recurse -File -Force -ErrorAction SilentlyContinue | Measure-Object -Property Length -Sum).Sum
        if (-not $sum) { return 0.0 }
        return [Math]::Round($sum / 1MB, 2)
    } catch {
        return 0.0
    }
}

# ==============================================================================
# 防误删核心安全检查引擎：黑名单 + 符号链接拦截 + 第三方程序深度扫描
# ==============================================================================
function Test-PathSafety {
    param(
        [string]$Path,
        [ValidateSet("InstallDir", "CacheDir", "Shortcut")]
        [string]$Category = "InstallDir"
    )

    $reasons = New-Object System.Collections.ArrayList
    if ([string]::IsNullOrWhiteSpace($Path) -or -not (Test-Path -LiteralPath $Path)) {
        [void]$reasons.Add("路径不存在。")
        return [PSCustomObject]@{ IsSafe = $false; HardBlocked = $true; Reasons = @($reasons) }
    }

    $fullPath = [System.IO.Path]::GetFullPath($Path).TrimEnd('\')
    $leaf = Split-Path -Leaf $fullPath

    # 1. 禁止磁盘根目录
    if ($fullPath -match '^[A-Za-z]:$' -or $fullPath -match '^[A-Za-z]:\\$') {
        [void]$reasons.Add("禁止操作磁盘根目录。")
        return [PSCustomObject]@{ IsSafe = $false; HardBlocked = $true; Reasons = @($reasons) }
    }

    # 2. 禁止符号链接 / 联接点（ReparsePoint），防止穿透删除真实目标目录
    try {
        $itemInfo = Get-Item -LiteralPath $fullPath -Force -ErrorAction Stop
        if ($itemInfo.Attributes -band [System.IO.FileAttributes]::ReparsePoint) {
            [void]$reasons.Add("该路径是符号链接或目录联接点 (ReparsePoint)，为防止误删真实目标已自动拦截。")
            return [PSCustomObject]@{ IsSafe = $false; HardBlocked = $true; Reasons = @($reasons) }
        }
    } catch {
        [void]$reasons.Add("无法读取路径属性: $($_.Exception.Message)")
        return [PSCustomObject]@{ IsSafe = $false; HardBlocked = $true; Reasons = @($reasons) }
    }

    # 3. 禁止系统目录与常见通用汇总目录
    $forbiddenFullPaths = @(
        $env:SystemRoot,
        $env:ProgramFiles,
        ${env:ProgramFiles(x86)},
        $env:ProgramData,
        $env:USERPROFILE,
        $env:APPDATA,
        $env:LOCALAPPDATA,
        "C:\Users",
        [Environment]::GetFolderPath("Desktop"),
        [Environment]::GetFolderPath("CommonDesktopDirectory"),
        [Environment]::GetFolderPath("MyDocuments")
    ) | Where-Object { $_ } | ForEach-Object { [System.IO.Path]::GetFullPath($_).TrimEnd('\') }

    foreach ($fp in $forbiddenFullPaths) {
        if ($fullPath.Equals($fp, [System.StringComparison]::OrdinalIgnoreCase)) {
            [void]$reasons.Add("该路径是系统/用户关键目录，严禁移除。")
            return [PSCustomObject]@{ IsSafe = $false; HardBlocked = $true; Reasons = @($reasons) }
        }
    }

    $forbiddenLeafNames = @(
        "Windows", "Program Files", "Program Files (x86)", "ProgramData", "Users",
        "Games", "Game", "Software", "Apps", "Desktop", "Documents", "Downloads", "AppData"
    )
    foreach ($fl in $forbiddenLeafNames) {
        if ($leaf.Equals($fl, [System.StringComparison]::OrdinalIgnoreCase)) {
            [void]$reasons.Add("目录名 '$leaf' 属于通用汇总目录（极易包含其他软件），已硬拦截。")
            return [PSCustomObject]@{ IsSafe = $false; HardBlocked = $true; Reasons = @($reasons) }
        }
    }

    # 快捷方式仅校验文件名是否明确为 Riot / VALORANT
    if ($Category -eq "Shortcut") {
        if ($leaf -match "^(VALORANT|Riot Client)(\.lnk)?$" -or $leaf -eq "Riot Games") {
            return [PSCustomObject]@{ IsSafe = $true; HardBlocked = $false; Reasons = @() }
        }
        [void]$reasons.Add("快捷方式名称不属于 Riot Client / VALORANT。")
        return [PSCustomObject]@{ IsSafe = $false; HardBlocked = $true; Reasons = @($reasons) }
    }

    # 4. 目录名白名单校验
    if ($Category -eq "InstallDir") {
        if ($leaf -notmatch "^(Riot Client|VALORANT|Riot Games)$" -and $leaf -notmatch "Riot.*Client|VALORANT") {
            [void]$reasons.Add("目录名 '$leaf' 不是标准的 Riot Client / VALORANT 目录，已自动拦截以防误删其他软件。")
            return [PSCustomObject]@{ IsSafe = $false; HardBlocked = $true; Reasons = @($reasons) }
        }
    } elseif ($Category -eq "CacheDir") {
        if ($leaf -ne "Riot Games") {
            [void]$reasons.Add("缓存目录名不是 'Riot Games'，已拦截。")
            return [PSCustomObject]@{ IsSafe = $false; HardBlocked = $true; Reasons = @($reasons) }
        }
    }

    # 5. 目录内容深度扫描：检测非 Riot 子目录与第三方可执行程序 (.exe)
    $topItems = @(Get-ChildItem -LiteralPath $fullPath -Force -ErrorAction SilentlyContinue)
    if ($leaf -eq "Riot Games" -and $Category -eq "InstallDir") {
        foreach ($ti in $topItems) {
            if ($ti.PSIsContainer -and $ti.Name -notmatch "^(Riot Client|VALORANT|Metadata)$") {
                [void]$reasons.Add("在 Riot Games 内发现其他子文件夹: '$($ti.Name)'（可能是其他游戏或程序）。")
            }
        }
    }

    # 扫描最多 200 个 .exe 文件检查数字签名/厂商信息，若发现明确第三方软件则硬拦截
    $expectedVendorPattern = "Riot|VALORANT|Epic Games|Unreal|Chromium|Electron|Vanguard|CrashReport|CEF"
    $expectedExeNamePattern = "^(Riot|VALORANT|Unreal|CrashReport|UE4|UE5|vc_redist|DXSETUP|vgc|vgtray|installer|setup|uninstall)"
    try {
        $exeFiles = @(Get-ChildItem -LiteralPath $fullPath -Recurse -Filter "*.exe" -File -Force -ErrorAction SilentlyContinue | Select-Object -First 200)
        $suspiciousExes = @()
        foreach ($exe in $exeFiles) {
            $company = ""
            $product = ""
            try {
                $vi = $exe.VersionInfo
                if ($vi.CompanyName) { $company = $vi.CompanyName.Trim() }
                if ($vi.ProductName) { $product = $vi.ProductName.Trim() }
            } catch {}

            $matchesName = ($exe.BaseName -match $expectedExeNamePattern)
            $matchesMeta = (($company -match $expectedVendorPattern) -or ($product -match $expectedVendorPattern))

            if (-not $matchesName -and -not $matchesMeta -and (-not [string]::IsNullOrWhiteSpace($company) -or -not [string]::IsNullOrWhiteSpace($product))) {
                $suspiciousExes += "$($exe.Name) [厂商: $company / 产品: $product]"
            }
        }
        if ($suspiciousExes.Count -gt 0) {
            $sample = ($suspiciousExes | Select-Object -First 5) -join "; "
            [void]$reasons.Add("目录内检测到疑似非 Riot 第三方可执行程序: $sample")
        }
    } catch {}

    if ($reasons.Count -gt 0) {
        return [PSCustomObject]@{ IsSafe = $false; HardBlocked = $true; Reasons = @($reasons) }
    }

    return [PSCustomObject]@{ IsSafe = $true; HardBlocked = $false; Reasons = @() }
}

function Choose-RemovalModeIfNeeded {
    if ($script:RemovalMode) { return $script:RemovalMode }
    Write-Host ""
    Write-Log "  [防误删安全保障] 本脚本绝不直接永久删除任何非空目录，请选择可恢复移除方式：" Cyan
    Write-Log "    1. 安全隔离移动 + 自动生成一键还原脚本（推荐，同盘瞬间移动，发现异常随时一键原路复原）" White
    Write-Log "    2. 移入 Windows 回收站（可在桌面回收站手动还原；超大文件夹可能受回收站容量限制）" White
    $choice = Read-Host "  请选择移除方式 [输入 1 或 2，默认 1]"
    if ($choice -eq "2") {
        $script:RemovalMode = "RecycleBin"
        Write-Log "  已选择：移入 Windows 回收站。" Green
    } else {
        $script:RemovalMode = "Quarantine"
        Write-Log "  已选择：安全隔离移动 + 自动生成一键还原脚本。" Green
    }
    return $script:RemovalMode
}

function Move-ToQuarantineOrRecycleBin {
    param(
        [string]$TargetPath,
        [ValidateSet("InstallDir", "CacheDir", "Shortcut")]
        [string]$Category = "InstallDir"
    )

    $safety = Test-PathSafety -Path $TargetPath -Category $Category
    if (-not $safety.IsSafe) {
        Write-Log "  [已自动拦截 - 拒绝移除] $TargetPath" Red
        foreach ($r in $safety.Reasons) {
            Write-Log "    拦截原因: $r" Red
        }
        return $false
    }

    if ($DryRun) {
        Write-Log "  [模拟] 通过安全检查，实际运行时将询问是否可恢复移除: $TargetPath" Magenta
        return $true
    }

    $mode = Choose-RemovalModeIfNeeded
    $isDir = (Test-Path -LiteralPath $TargetPath -PathType Container)

    while ($true) {
        if ($isDir) {
            Stop-RiotAndVanguardProcesses -TargetPaths @($TargetPath) -StopVgcService -Quiet
        }

        try {
            if ($mode -eq "RecycleBin") {
                Add-Type -AssemblyName Microsoft.VisualBasic -ErrorAction Stop
                if ($isDir) {
                    [Microsoft.VisualBasic.FileIO.FileSystem]::DeleteDirectory(
                        $TargetPath,
                        [Microsoft.VisualBasic.FileIO.UIOption]::OnlyErrorDialogs,
                        [Microsoft.VisualBasic.FileIO.RecycleOption]::SendToRecycleBin
                    )
                } else {
                    [Microsoft.VisualBasic.FileIO.FileSystem]::DeleteFile(
                        $TargetPath,
                        [Microsoft.VisualBasic.FileIO.UIOption]::OnlyErrorDialogs,
                        [Microsoft.VisualBasic.FileIO.RecycleOption]::SendToRecycleBin
                    )
                }
                Write-Log "  已移入 Windows 回收站（可随时在回收站还原）: $TargetPath" Green
                return $true
            } else {
                # 同盘原子隔离移动：先放在目标所在盘符根目录的隔离文件夹，瞬间完成且原子安全
                $script:QuarantineCounter++
                $driveRoot = [System.IO.Path]::GetPathRoot([System.IO.Path]::GetFullPath($TargetPath))
                $quarantineRoot = Join-Path -Path $driveRoot -ChildPath "RiotUninstall_Quarantine_$($script:SessionId)"
                if (-not (Test-Path -LiteralPath $quarantineRoot)) {
                    New-Item -ItemType Directory -Path $quarantineRoot -Force | Out-Null
                }
                $leafName = Split-Path -Leaf $TargetPath
                $destName = "{0:D3}_{1}" -f $script:QuarantineCounter, $leafName
                $destPath = Join-Path -Path $quarantineRoot -ChildPath $destName

                Move-Item -LiteralPath $TargetPath -Destination $destPath -ErrorAction Stop

                [void]$script:MovedRecords.Add([PSCustomObject]@{
                    OriginalPath = [System.IO.Path]::GetFullPath($TargetPath)
                    BackupPath   = $destPath
                    Type         = if ($isDir) { "Directory" } else { "File" }
                    MovedAt      = (Get-Date -Format "yyyy-MM-dd HH:mm:ss")
                })
                Save-RestoreToolkit

                Write-Log "  已安全隔离移动: $TargetPath" Green
                Write-Log "    隔离位置: $destPath" Gray
                return $true
            }
        } catch {
            Write-Log "  移除 $TargetPath 失败（原文件完整无损）: $($_.Exception.Message)" Red
            Write-Log "  可能原因：文件资源管理器正打开该目录、杀毒软件正在扫描，或仍有进程占用。" Yellow
            $retry = Read-Host "  请关闭相关窗口后输入 R 重试，或直接回车跳过 [默认跳过]"
            if ($retry -notmatch '^[Rr]$') {
                Write-Log "  已跳过 $TargetPath。" Gray
                return $false
            }
        }
    }
}

function Convert-PSPathToRegExePath {
    param([string]$PSPath)
    $clean = $PSPath -replace '^Microsoft\.PowerShell\.Core\\Registry::', ''
    $clean = $clean -replace '^HKEY_CURRENT_USER\\', 'HKCU\'
    $clean = $clean -replace '^HKEY_LOCAL_MACHINE\\', 'HKLM\'
    return $clean
}

function Remove-OrphanedRegistryEntryIfConfirmed {
    param(
        $AppEntry,
        [string]$Label
    )
    $isSafeKey = ($AppEntry.PSChildName -match "^Riot Game" -or $AppEntry.DisplayName -match "^(VALORANT|Riot Client|Riot Vanguard)$")
    if (-not $isSafeKey) { return }

    Write-Log "  说明：该项属于“残留/损坏的卸载记录”（通常因为之前手动删过安装文件夹，但注册表记录未清除）。" Yellow
    if ($DryRun) {
        Write-Log "  [模拟] 将询问是否备份并清理失效注册表项: $($AppEntry.DisplayName)" Magenta
        return
    }

    $ans = Read-Host "  是否备份为 .reg 后清理这条失效的 $Label 记录？输入 Y 备份并清理，回车跳过 [默认 N]"
    if ($ans -match '^[Yy]$') {
        try {
            Ensure-SessionBackupDir
            $regBackupDir = Join-Path $script:SessionBackupDir "registry"
            if (-not (Test-Path -LiteralPath $regBackupDir)) {
                New-Item -ItemType Directory -Path $regBackupDir -Force | Out-Null
            }
            $safeFileName = ($AppEntry.PSChildName -replace '[^A-Za-z0-9._-]', '_') + ".reg"
            $backupFile = Join-Path $regBackupDir $safeFileName
            $regExePath = Convert-PSPathToRegExePath -PSPath $AppEntry.PSPath

            $null = & reg.exe export "$regExePath" "$backupFile" /y 2>&1
            if ($LASTEXITCODE -ne 0 -or -not (Test-Path -LiteralPath $backupFile)) {
                Write-Log "  导出注册表备份失败，为安全起见已取消删除该注册表项。" Red
                return
            }

            [void]$script:RegistryBackups.Add([PSCustomObject]@{
                DisplayName = $AppEntry.DisplayName
                RegPath     = $regExePath
                BackupFile  = $backupFile
            })
            Save-RestoreToolkit

            Remove-Item -LiteralPath $AppEntry.PSPath -Recurse -Force -ErrorAction Stop
            Write-Log "  已备份至 $backupFile 并清理失效注册表项: $($AppEntry.DisplayName)" Green
        } catch {
            Write-Log "  清理注册表项失败: $($_.Exception.Message)" Red
        }
    } else {
        Write-Log "  已保留该注册表项（如需修复也可重新下载官方安装包覆盖安装后再卸载）。" Gray
    }
}

function Invoke-RegistryUninstall {
    param(
        $AppEntry,
        [string]$Label,
        [switch]$AllowRetryAfterKill
    )

    $rawCmd = $AppEntry.UninstallString
    if ([string]::IsNullOrWhiteSpace($rawCmd)) {
        Write-Log "  未找到 $Label 的卸载命令（UninstallString 为空）。" Red
        Remove-OrphanedRegistryEntryIfConfirmed -AppEntry $AppEntry -Label $Label
        return $false
    }

    $parsed = Split-UninstallCommand -CommandLine $rawCmd
    if (-not $parsed -or -not (Test-Path -LiteralPath $parsed.FilePath)) {
        Write-Log "  找不到 $Label 的卸载程序文件: $($parsed.FilePath)" Red
        Remove-OrphanedRegistryEntryIfConfirmed -AppEntry $AppEntry -Label $Label
        return $false
    }

    Write-Log "  找到程序: $($AppEntry.DisplayName)" Green
    Write-Log "  官方卸载命令: $($parsed.FilePath) $($parsed.Arguments)" Gray

    if ($DryRun) {
        Write-Log "  [模拟] 将执行上述官方卸载命令并等待结束。" Magenta
        return $true
    }

    $maxRuns = if ($AllowRetryAfterKill) { 2 } else { 1 }
    for ($run = 1; $run -le $maxRuns; $run++) {
        if ($run -gt 1) {
            Write-Log "  检测到 $Label 尚未卸载完成，正在再次清理后台进程并重试第 $run 次..." Yellow
            Stop-RiotAndVanguardProcesses -StopVgcService
            if (-not (Test-Path -LiteralPath $AppEntry.PSPath)) {
                Write-Log "  $Label 注册表项已消失，卸载完成！" Green
                return $true
            }
        }

        Write-Log "  提示：如弹出卸载确认窗口，请在窗口中点击确认（脚本会尝试自动置顶弹窗并等待完成）..." Yellow

        try {
            if ([string]::IsNullOrWhiteSpace($parsed.Arguments)) {
                $proc = Start-Process -FilePath $parsed.FilePath -PassThru -ErrorAction Stop
            } else {
                $proc = Start-Process -FilePath $parsed.FilePath -ArgumentList $parsed.Arguments -PassThru -ErrorAction Stop
            }
        } catch {
            Write-Log "  启动 $Label 卸载程序失败: $($_.Exception.Message)" Red
            return $false
        }

        $startTime = Get-Date
        $deadline = $startTime.AddSeconds(180)
        $lastHeartbeat = $startTime
        $idleCount = 0
        $broughtHandles = New-Object 'System.Collections.Generic.HashSet[Int64]'

        while ((Get-Date) -lt $deadline) {
            if (-not (Test-Path -LiteralPath $AppEntry.PSPath)) { break }

            $uiProcs = @()
            if ($proc -and -not $proc.HasExited) { $uiProcs += $proc }
            $uiProcs += @(Get-Process -Name "RiotClientUx", "RiotClientServices", "installer" -ErrorAction SilentlyContinue)
            foreach ($up in $uiProcs) {
                try {
                    $up.Refresh()
                    $hVal = $up.MainWindowHandle.ToInt64()
                    if ($hVal -ne 0 -and $broughtHandles.Add($hVal)) {
                        Bring-ProcessWindowToFront -Process $up
                    }
                } catch {}
            }

            $mainExited = (-not $proc) -or $proc.HasExited
            $runningHelpers = @(Get-Process -Name "RiotClientServices", "RiotClientUx", "RiotClientUxRender" -ErrorAction SilentlyContinue)
            if ($Label -eq "Riot Vanguard") {
                $runningHelpers += @(Get-Process -Name "installer" -ErrorAction SilentlyContinue)
            }

            if ($mainExited -and $runningHelpers.Count -eq 0) {
                $idleCount++
                if ($idleCount -ge 3) { break }
            } else {
                $idleCount = 0
            }

            if (((Get-Date) - $lastHeartbeat).TotalSeconds -ge 10) {
                $elapsed = [int]((Get-Date) - $startTime).TotalSeconds
                Write-Log "  仍在等待 $Label 卸载结束（已等待 ${elapsed} 秒）... 如未见窗口请检查任务栏是否有确认弹窗。" Gray
                $lastHeartbeat = Get-Date
            }

            Start-Sleep -Seconds 2
        }

        if (-not (Test-Path -LiteralPath $AppEntry.PSPath)) {
            Write-Log "  $Label 卸载已完成！" Green
            return $true
        }
    }

    Write-Log "  警告：$Label 卸载进程已退出或等待超时，但注册表卸载项仍存在（可能手动取消了卸载，或仍有其他 Riot 游戏阻挡）。" Yellow
    return $false
}

function Prompt-PerDirectoryCleanup {
    param(
        [string[]]$Dirs,
        [ValidateSet("InstallDir", "CacheDir")]
        [string]$Category
    )

    foreach ($dir in $Dirs) {
        if (-not (Test-Path -LiteralPath $dir)) { continue }

        $sizeMB = Get-FolderSizeMB -Path $dir
        $safety = Test-PathSafety -Path $dir -Category $Category

        Write-Host ""
        Write-Log "  ----------------------------------------------------------" DarkGray
        Write-Log "  [待检查目录] $dir (约 $sizeMB MB)" White

        $children = @(Get-ChildItem -LiteralPath $dir -Force -ErrorAction SilentlyContinue)
        if ($children.Count -eq 0) {
            Write-Log "    (空文件夹)" Gray
        } else {
            $preview = $children | Select-Object -First 15
            foreach ($c in $preview) {
                $tag = if ($c.PSIsContainer) { "[文件夹]" } else { "[文件]  " }
                Write-Log "    $tag $($c.Name)" Gray
            }
            if ($children.Count -gt 15) {
                Write-Log "    ... 还有 $($children.Count - 15) 个项目未显示" Gray
            }
        }

        if (-not $safety.IsSafe) {
            Write-Log "  [安全检查未通过 - 已强制跳过，防止误删其他软件！]" Red
            foreach ($r in $safety.Reasons) {
                Write-Log "    原因: $r" Red
            }
            Write-Log "  建议：如确认不再需要，请手动打开资源管理器核对后再处理。" Yellow
            continue
        }

        Write-Log "  [安全检查通过] 未发现非 Riot 第三方程序或符号链接。" Green

        if ($DryRun) {
            Write-Log "  [模拟] 实际运行时会逐个询问是否对该目录执行可恢复移除。" Magenta
            continue
        }

        $ans = Read-Host "  是否可恢复移除此目录？输入 Y 确认，直接回车跳过 [默认 N]"
        if ($ans -match '^[Yy]$') {
            $null = Move-ToQuarantineOrRecycleBin -TargetPath $dir -Category $Category
        } else {
            Write-Log "  已跳过: $dir" Gray
        }
    }
}

# ==============================================================================
# 主流程（全局异常保护）
# ==============================================================================
try {
    if ($DryRun) {
        Write-Log "【模拟检查模式已开启】脚本仅扫描与展示检测结果，不会结束进程、不会卸载、不会移动或删除任何文件。" Magenta
    } else {
        Write-Log "开始执行 Riot Client 安全卸载流程（默认无需重启电脑；所有清理均可恢复）" White
    }
    Write-Log "运行日志将同步保存至: $script:LogPath" Gray

    # 步骤 1-3：结束 Riot Client 与 Vanguard tray notification 进程
    Write-Step "步骤 1-3：结束 Riot Client 与 Vanguard tray notification 进程"
    Stop-RiotAndVanguardProcesses -StopVgcService

    # 扫描已安装的程序，提前记录安装路径并检查其他 Riot 游戏
    $allApps = Get-InstalledApps
    $valorantEntries = @($allApps | Where-Object { $_.DisplayName -eq "VALORANT" -or $_.PSChildName -match "^Riot Game valorant" })
    $riotClientEntries = @($allApps | Where-Object { $_.DisplayName -eq "Riot Client" -or $_.PSChildName -match "^Riot Game Riot_Client" })
    $otherRiotGames = @($allApps | Where-Object {
        $_.PSChildName -match "^Riot Game " -and
        $_.DisplayName -ne "VALORANT" -and
        $_.DisplayName -ne "Riot Client" -and
        $_.PSChildName -notmatch "^Riot Game (valorant|Riot_Client)"
    })

    $candidateDirs = @()
    foreach ($entry in ($valorantEntries + $riotClientEntries)) {
        $candidateDirs += Get-CandidateInstallDir -AppEntry $entry
    }

    if ($otherRiotGames.Count -gt 0) {
        $otherNames = ($otherRiotGames | ForEach-Object { $_.DisplayName }) -join "、"
        Write-Host ""
        Write-Log "注意：检测到电脑上还安装了其他 Riot 游戏：$otherNames" Yellow
        Write-Log "只要仍有其他 Riot 游戏存在，官方卸载器会阻止卸载 Riot Client。" Yellow
        if ($DryRun) {
            Write-Log "  [模拟] 实际运行时会询问是否先一并卸载这些游戏。" Magenta
        } else {
            $uninstOther = Read-Host "是否先一并卸载上述其他 Riot 游戏？输入 Y 一并卸载，直接回车跳过 [默认 N]"
            if ($uninstOther -match '^[Yy]$') {
                foreach ($og in $otherRiotGames) {
                    $candidateDirs += Get-CandidateInstallDir -AppEntry $og
                    $null = Invoke-RegistryUninstall -AppEntry $og -Label $og.DisplayName
                    Stop-RiotAndVanguardProcesses -Quiet
                }
            } else {
                Write-Log "已选择保留其他 Riot 游戏；后续卸载 Riot Client 时可能会被官方卸载器拦截。" Gray
            }
        }
    }

    # 步骤 4-5：卸载 VALORANT 并等待结束
    Write-Step "步骤 4-5：卸载 VALORANT 并等待卸载进程结束"
    if ($valorantEntries.Count -eq 0) {
        Write-Log "  未在“应用与功能”中检测到 VALORANT，跳过此步骤。" Gray
    } else {
        foreach ($vEntry in $valorantEntries) {
            $null = Invoke-RegistryUninstall -AppEntry $vEntry -Label "VALORANT" -AllowRetryAfterKill
        }
    }

    # 步骤 6 前置清理
    Write-Step "步骤 6（前置清理）：再次确保 Riot Client 与 Vanguard 托盘进程已结束"
    Stop-RiotAndVanguardProcesses -StopVgcService

    # 步骤 6：卸载 Riot Client 并等待结束
    Write-Step "步骤 6：卸载 Riot Client 并等待程序进程结束"
    $allAppsAfterValorant = Get-InstalledApps
    $riotClientEntriesNow = @($allAppsAfterValorant | Where-Object { $_.DisplayName -eq "Riot Client" -or $_.PSChildName -match "^Riot Game Riot_Client" })

    if ($riotClientEntriesNow.Count -eq 0) {
        Write-Log "  未在“应用与功能”中检测到 Riot Client（可能已随游戏卸载或原本未安装）。" Green
    } else {
        foreach ($rcEntry in $riotClientEntriesNow) {
            $candidateDirs += Get-CandidateInstallDir -AppEntry $rcEntry
            $null = Invoke-RegistryUninstall -AppEntry $rcEntry -Label "Riot Client" -AllowRetryAfterKill
        }
    }

    # 附加步骤（可选）：检查 Riot Vanguard 反作弊
    $appsNow = Get-InstalledApps
    $vanguardEntries = @($appsNow | Where-Object { $_.DisplayName -eq "Riot Vanguard" })
    $vanguardInstaller = "C:\Program Files\Riot Vanguard\installer.exe"
    if ($vanguardEntries.Count -gt 0 -or (Test-Path -LiteralPath $vanguardInstaller)) {
        Write-Step "附加步骤（可选）：检测到 Riot Vanguard 反作弊"
        Write-Log "  说明：保留 Vanguard 无需重启电脑；若不再玩 Riot 游戏，也可选择在此一并卸载 Vanguard。" Gray
        if ($DryRun) {
            Write-Log "  [模拟] 实际运行时会询问是否一并卸载 Riot Vanguard（默认跳过）。" Magenta
        } else {
            $uninstVg = Read-Host "  是否一并卸载 Riot Vanguard？(卸载驱动后可能需要重启电脑) 输入 Y 卸载，回车跳过 [默认 N]"
            if ($uninstVg -match '^[Yy]$') {
                Stop-RiotAndVanguardProcesses -StopVgcService -Quiet
                try {
                    $null = & sc.exe stop vgc 2>&1
                    $null = & sc.exe stop vgk 2>&1
                    Start-Sleep -Seconds 2
                } catch {}

                if ($vanguardEntries.Count -gt 0) {
                    foreach ($vgEntry in $vanguardEntries) {
                        $null = Invoke-RegistryUninstall -AppEntry $vgEntry -Label "Riot Vanguard"
                    }
                } elseif (Test-Path -LiteralPath $vanguardInstaller) {
                    Write-Log "  执行 Vanguard 卸载程序: $vanguardInstaller --uninstall" Gray
                    $pVg = Start-Process -FilePath $vanguardInstaller -ArgumentList "--uninstall" -PassThru
                    if ($pVg) { $pVg.WaitForExit() }
                    Write-Log "  Riot Vanguard 卸载命令已执行完毕，建议稍后择机重启一次电脑以彻底释放驱动。" Green
                }
            } else {
                Write-Log "  已跳过卸载 Riot Vanguard（无需重启电脑）。" Gray
            }
        }
    }

    # 步骤 7（可选）：逐目录深度安全检测 + 可恢复移除（严禁永久删除）
    Write-Step "步骤 7（可选）：检查残留安装文件夹（深度防误删 + 逐个确认 + 可恢复）"

    $defaultDirs = @(
        "C:\Riot Games\VALORANT",
        "C:\Riot Games\Riot Client"
    )
    foreach ($d in $defaultDirs) {
        if (Test-Path -LiteralPath $d) { $candidateDirs += $d }
    }

    $existingDirs = @(
        $candidateDirs |
        Where-Object { $_ -and (Test-Path -LiteralPath $_) } |
        ForEach-Object { [System.IO.Path]::GetFullPath($_).TrimEnd('\') } |
        Select-Object -Unique
    )

    if ($existingDirs.Count -eq 0) {
        Write-Log "  未检测到残留的 Riot Client / VALORANT 安装文件夹，无需清理。" Green
    } else {
        Write-Log "  提示：此步骤可完全跳过；即使确认清理，也仅执行“隔离移动”或“移入回收站”，绝不永久删除。" Yellow
        Prompt-PerDirectoryCleanup -Dirs $existingDirs -Category "InstallDir"

        # 仅当 C:\Riot Games 此时 100% 为空目录时才安全清理该空壳
        $parentRiot = "C:\Riot Games"
        if (-not $DryRun -and (Test-Path -LiteralPath $parentRiot)) {
            $remain = @(Get-ChildItem -LiteralPath $parentRiot -Force -ErrorAction SilentlyContinue)
            if ($remain.Count -eq 0) {
                try {
                    Remove-Item -LiteralPath $parentRiot -Force -ErrorAction Stop
                    Write-Log "  父目录 $parentRiot 已完全为空，已清理空壳目录。" Green
                } catch {}
            }
        }
    }

    # 步骤 8（可选）：清理配置缓存与残留快捷方式（同样采用可恢复方式）
    Write-Step "步骤 8（可选）：检查配置缓存与快捷方式残留（可恢复）"

    $cacheDirs = @(
        (Join-Path $env:LOCALAPPDATA "Riot Games"),
        (Join-Path $env:PROGRAMDATA "Riot Games")
    ) | Where-Object { $_ -and (Test-Path -LiteralPath $_) }

    $shortcutPaths = @()
    $shortcutSearchRoots = @(
        [Environment]::GetFolderPath("Desktop"),
        [Environment]::GetFolderPath("CommonDesktopDirectory"),
        (Join-Path $env:APPDATA "Microsoft\Windows\Start Menu\Programs\Riot Games"),
        (Join-Path $env:PROGRAMDATA "Microsoft\Windows\Start Menu\Programs\Riot Games")
    )
    foreach ($root in $shortcutSearchRoots) {
        if ($root -and (Test-Path -LiteralPath $root)) {
            if ($root -match "Riot Games$") {
                $shortcutPaths += $root
            } else {
                $lnks = @(Get-ChildItem -LiteralPath $root -Filter "*.lnk" -ErrorAction SilentlyContinue | Where-Object {
                    $_.BaseName -match "^(VALORANT|Riot Client)$"
                })
                foreach ($l in $lnks) { $shortcutPaths += $l.FullName }
            }
        }
    }
    $shortcutPaths = @($shortcutPaths | Select-Object -Unique)

    if ($cacheDirs.Count -eq 0 -and $shortcutPaths.Count -eq 0) {
        Write-Log "  未检测到残留的缓存目录或快捷方式。" Green
    } else {
        if ($cacheDirs.Count -gt 0) {
            Write-Log "  检测到配置/日志缓存目录（如仍保留其他 Riot 游戏请直接跳过）：" Yellow
            Prompt-PerDirectoryCleanup -Dirs $cacheDirs -Category "CacheDir"
        }

        if ($shortcutPaths.Count -gt 0) {
            Write-Host ""
            Write-Log "  检测到以下 Riot / VALORANT 快捷方式：" Yellow
            foreach ($sp in $shortcutPaths) {
                Write-Log "    [快捷方式] $sp" Gray
            }
            if ($DryRun) {
                Write-Log "  [模拟] 实际运行时会询问是否可恢复移除这些快捷方式。" Magenta
            } else {
                $cleanLnk = Read-Host "  是否可恢复移除上述快捷方式？输入 Y 确认，回车跳过 [默认 N]"
                if ($cleanLnk -match '^[Yy]$') {
                    foreach ($sp in $shortcutPaths) {
                        $null = Move-ToQuarantineOrRecycleBin -TargetPath $sp -Category "Shortcut"
                    }
                } else {
                    Write-Log "  已跳过快捷方式清理。" Gray
                }
            }
        }
    }

    # 若本次执行了任何隔离移动或注册表备份，重点提示一键还原入口
    if ($script:MovedRecords.Count -gt 0 -or $script:RegistryBackups.Count -gt 0) {
        Write-Step "安全恢复提示（后悔药）"
        Write-Log "  本次未永久删除任何文件，所有被移除的项目均已隔离/备份！" Green
        Write-Log "  如果后续发现其他软件出现任何异常，请双击以下一键还原脚本即可原路复原：" Yellow
        Write-Log "    $(Join-Path $script:SessionBackupDir '一键还原.bat')" White
        Write-Log "  确认电脑和其他软件运行几天均正常后，再手动删除隔离目录即可释放磁盘空间。" Gray
    }

    Write-Host ""
    Write-Log "全部流程已执行完毕。" Cyan
} catch {
    Write-Host ""
    Write-Log "脚本执行过程中发生未预期错误: $($_.Exception.Message)" Red
    Write-Log "详细日志已保存至: $script:LogPath" Yellow
} finally {
    Read-Host "按回车键退出"
}
