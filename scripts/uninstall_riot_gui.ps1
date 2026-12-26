<#
.SYNOPSIS
    Riot Client & VALORANT 图形化一键卸载向导（现代 Figma 柔和卡片风格 · Windows 原生 WPF 实现）。
    特性：无需额外依赖、高分屏矢量清晰渲染、6 步小白引导、文件夹选择与安全体检、可恢复隔离 + 一键还原、
    底部居中 GitHub 开源胶囊链接 + 悬停弹出带尖角赞赏码气泡卡片。
#>
param(
    [switch]$SelfTest,
    [string]$CaptureScreenshots = ""
)

$ErrorActionPreference = 'Stop'

Add-Type -AssemblyName PresentationFramework
Add-Type -AssemblyName PresentationCore
Add-Type -AssemblyName WindowsBase
Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
Add-Type -AssemblyName Microsoft.VisualBasic

# 非自检/非截图模式下自动请求管理员权限
$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole(
    [Security.Principal.WindowsBuiltInRole]::Administrator
)
if (-not $isAdmin -and -not $SelfTest -and [string]::IsNullOrWhiteSpace($CaptureScreenshots)) {
    try {
        $quotedPath = '"' + ($PSCommandPath -replace '"', '\"') + '"'
        Start-Process -FilePath "powershell.exe" -ArgumentList "-STA -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File $quotedPath" -Verb RunAs
        exit 0
    } catch {
        [System.Windows.MessageBox]::Show(
            "需要点击「是」同意管理员权限，工具才能帮您关闭后台程序并卸载软件。`r`n`r`n请重新双击打开本工具，并在弹出的提示窗口中点击「是」。",
            "需要管理员权限",
            [System.Windows.MessageBoxButton]::OK,
            [System.Windows.MessageBoxImage]::Warning
        ) | Out-Null
        exit 1
    }
}

# Win32 窗口置顶辅助（将可能被遮挡的官方卸载确认弹窗提到前台）
$script:HasWin32Helper = $false
try {
    if (-not ("Win32WpfHelper" -as [type])) {
        Add-Type -TypeDefinition @"
using System;
using System.Runtime.InteropServices;
public static class Win32WpfHelper {
    [DllImport("user32.dll")] public static extern bool ShowWindow(IntPtr hWnd, int nCmdShow);
    [DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr hWnd);
}
"@ -ErrorAction Stop
    }
    $script:HasWin32Helper = $true
} catch {
    $script:HasWin32Helper = $false
}

# ==============================================================================
# 全局会话状态与日志
# ==============================================================================
$script:BaseDir = if ((Split-Path -Leaf $PSScriptRoot) -ieq "scripts") { Split-Path -Parent $PSScriptRoot } else { $PSScriptRoot }
$script:SessionId = Get-Date -Format "yyyyMMdd_HHmmss"
$script:LogPath = Join-Path $script:BaseDir "uninstall_riot_log.txt"
$script:SessionBackupDir = Join-Path (Join-Path $script:BaseDir "backups") "session_$($script:SessionId)"
$script:GithubRepoUrl = "https://github.com/guoqingchcn/riot-client-uninstaller"
$script:MovedRecords = New-Object System.Collections.ArrayList
$script:RegistryBackups = New-Object System.Collections.ArrayList
$script:QuarantineCounter = 0

$script:State = @{
    CurrentStep         = 1
    SelectedValorantDir = ""
    SelectedRiotDir     = ""
    Step2Done           = $false
    Step3Result         = "未执行"
    Step4Result         = "未执行"
    VanguardResult      = "未执行"
    Step6CleanedCount   = 0
    ActiveTimer         = $null
}

function Write-AppLog {
    param([string]$Message)
    try {
        Add-Content -LiteralPath $script:LogPath -Value "[$(Get-Date -Format 'HH:mm:ss')] $Message" -Encoding UTF8 -ErrorAction SilentlyContinue
    } catch {}
}

Write-AppLog "==== WPF GUI Wizard Started ($($script:SessionId)) ===="

function Bring-ProcessWindowToFront {
    param([System.Diagnostics.Process]$Process)
    if (-not $script:HasWin32Helper -or -not $Process) { return }
    try {
        $Process.Refresh()
        if ($Process.MainWindowHandle -ne [IntPtr]::Zero) {
            [void][Win32WpfHelper]::ShowWindow($Process.MainWindowHandle, 9)
            [void][Win32WpfHelper]::SetForegroundWindow($Process.MainWindowHandle)
        }
    } catch {}
}

# ==============================================================================
# 核心检测、进程清理、安全引擎与可恢复备份函数
# ==============================================================================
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
                if ($item.DisplayName) { $results += $item }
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

function Get-EntryInstallDir {
    param($AppEntry)
    if (-not $AppEntry) { return "" }
    if ($AppEntry.InstallLocation -and (Test-Path -LiteralPath $AppEntry.InstallLocation)) {
        return $AppEntry.InstallLocation.TrimEnd('\')
    }
    $cmd = Split-UninstallCommand -CommandLine $AppEntry.UninstallString
    if ($cmd -and $cmd.FilePath) {
        $d = Split-Path -Parent $cmd.FilePath
        if ($d -and (Test-Path -LiteralPath $d)) { return $d.TrimEnd('\') }
    }
    if ($AppEntry.DisplayIcon) {
        $ip = ($AppEntry.DisplayIcon -replace '^"|"$', '') -split ',', 2 | Select-Object -First 1
        if ($ip) {
            $d = Split-Path -Parent $ip
            if ($d -and (Test-Path -LiteralPath $d)) { return $d.TrimEnd('\') }
        }
    }
    return ""
}

function Get-FolderSizeMB {
    param([string]$Path)
    if ([string]::IsNullOrWhiteSpace($Path) -or -not (Test-Path -LiteralPath $Path)) { return 0.0 }
    try {
        $sum = (Get-ChildItem -LiteralPath $Path -Recurse -File -Force -ErrorAction SilentlyContinue | Measure-Object -Property Length -Sum).Sum
        if (-not $sum) { return 0.0 }
        return [Math]::Round($sum / 1MB, 2)
    } catch { return 0.0 }
}

function Get-RunningRiotSummary {
    $friendlyMap = @{
        "RiotClientServices"      = "Riot Client 后台服务"
        "RiotClientUx"            = "Riot Client 主界面"
        "RiotClientUxRender"      = "Riot Client 界面渲染进程"
        "RiotClientCrashHandler"  = "Riot Client 崩溃监控"
        "RiotClientElectron"      = "Riot Client 界面组件"
        "RiotClient"              = "Riot Client 客户端"
        "VALORANT"                = "VALORANT 游戏主程序"
        "VALORANT-Win64-Shipping" = "VALORANT 游戏运行进程"
        "RiotCrashHandler"        = "Riot 崩溃监控"
        "vgtray"                  = "Vanguard 托盘图标 (Vanguard tray notification)"
    }

    $found = New-Object System.Collections.ArrayList
    $seenPids = New-Object 'System.Collections.Generic.HashSet[int]'

    foreach ($name in $friendlyMap.Keys) {
        foreach ($p in @(Get-Process -Name $name -ErrorAction SilentlyContinue)) {
            if ($seenPids.Add($p.Id)) {
                [void]$found.Add([PSCustomObject]@{ Id = $p.Id; ProcessName = $p.ProcessName; Friendly = $friendlyMap[$name] })
            }
        }
    }

    try {
        foreach ($p in @(Get-Process -ErrorAction SilentlyContinue | Where-Object { $_.Description -match "Riot Client|Vanguard tray notification" })) {
            if ($seenPids.Add($p.Id)) {
                [void]$found.Add([PSCustomObject]@{ Id = $p.Id; ProcessName = $p.ProcessName; Friendly = "$($p.Description) ($($p.ProcessName))" })
            }
        }
    } catch {}

    return @($found)
}

function Stop-RiotAndVanguardProcesses {
    param([string[]]$TargetPaths = @(), [switch]$StopVgcService)
    $stoppedCount = 0
    for ($attempt = 1; $attempt -le 3; $attempt++) {
        $running = Get-RunningRiotSummary
        $extraPids = @()
        if ($TargetPaths -and $TargetPaths.Count -gt 0) {
            try {
                foreach ($cp in @(Get-CimInstance Win32_Process -ErrorAction SilentlyContinue | Where-Object { $_.ExecutablePath })) {
                    foreach ($tp in $TargetPaths) {
                        if (-not [string]::IsNullOrWhiteSpace($tp)) {
                            $norm = $tp.TrimEnd('\') + '\'
                            if ($cp.ExecutablePath.StartsWith($norm, [System.StringComparison]::OrdinalIgnoreCase)) {
                                $extraPids += [PSCustomObject]@{ Id = [int]$cp.ProcessId; ProcessName = $cp.Name; Friendly = "占用文件夹的进程 ($($cp.Name))" }
                                break
                            }
                        }
                    }
                }
            } catch {}
        }

        $allToKill = @($running + $extraPids)
        if ($allToKill.Count -eq 0) { break }

        $handled = New-Object 'System.Collections.Generic.HashSet[int]'
        foreach ($item in $allToKill) {
            if (-not $handled.Add($item.Id)) { continue }
            try {
                Stop-Process -Id $item.Id -Force -ErrorAction Stop
                $stoppedCount++
                Write-AppLog "Stopped process: $($item.ProcessName) (PID $($item.Id))"
            } catch {
                try {
                    $null = & taskkill.exe /F /T /PID $item.Id 2>&1
                    if ($LASTEXITCODE -eq 0) {
                        $stoppedCount++
                        Write-AppLog "Taskkilled process tree: $($item.ProcessName) (PID $($item.Id))"
                    }
                } catch {}
            }
        }
        Start-Sleep -Milliseconds 1200
    }

    if ($StopVgcService) {
        try {
            $vgc = Get-Service -Name "vgc" -ErrorAction SilentlyContinue
            if ($vgc -and $vgc.Status -ne "Stopped") {
                Stop-Service -Name "vgc" -Force -ErrorAction SilentlyContinue
                Write-AppLog "Stopped vgc service"
            }
        } catch {}
    }

    return $stoppedCount
}

function Test-PathSafety {
    param(
        [string]$Path,
        [ValidateSet("InstallDir", "CacheDir", "Shortcut")]
        [string]$Category = "InstallDir"
    )

    $reasons = New-Object System.Collections.ArrayList
    if ([string]::IsNullOrWhiteSpace($Path) -or -not (Test-Path -LiteralPath $Path)) {
        [void]$reasons.Add("该文件夹目前不存在（可能已经卸载干净）。")
        return [PSCustomObject]@{ IsSafe = $false; Exists = $false; Reasons = @($reasons) }
    }

    $fullPath = [System.IO.Path]::GetFullPath($Path).TrimEnd('\')
    $leaf = Split-Path -Leaf $fullPath

    if ($fullPath -match '^[A-Za-z]:$' -or $fullPath -match '^[A-Za-z]:\\$') {
        [void]$reasons.Add("不能选择整个磁盘根目录，否则会误删电脑重要文件。")
        return [PSCustomObject]@{ IsSafe = $false; Exists = $true; Reasons = @($reasons) }
    }

    try {
        $itemInfo = Get-Item -LiteralPath $fullPath -Force -ErrorAction Stop
        if ($itemInfo.Attributes -band [System.IO.FileAttributes]::ReparsePoint) {
            [void]$reasons.Add("该文件夹是符号链接/联接点，为防止误删真实目录已自动保护。")
            return [PSCustomObject]@{ IsSafe = $false; Exists = $true; Reasons = @($reasons) }
        }
    } catch {
        [void]$reasons.Add("无法读取该文件夹属性。")
        return [PSCustomObject]@{ IsSafe = $false; Exists = $true; Reasons = @($reasons) }
    }

    $forbiddenFullPaths = @(
        $env:SystemRoot, $env:ProgramFiles, ${env:ProgramFiles(x86)}, $env:ProgramData,
        $env:USERPROFILE, $env:APPDATA, $env:LOCALAPPDATA, "C:\Users",
        [Environment]::GetFolderPath("Desktop"),
        [Environment]::GetFolderPath("CommonDesktopDirectory"),
        [Environment]::GetFolderPath("MyDocuments")
    ) | Where-Object { $_ } | ForEach-Object { [System.IO.Path]::GetFullPath($_).TrimEnd('\') }

    foreach ($fp in $forbiddenFullPaths) {
        if ($fullPath.Equals($fp, [System.StringComparison]::OrdinalIgnoreCase)) {
            [void]$reasons.Add("这是 Windows 系统或个人重要目录，绝对禁止清理。")
            return [PSCustomObject]@{ IsSafe = $false; Exists = $true; Reasons = @($reasons) }
        }
    }

    $forbiddenLeafNames = @(
        "Windows", "Program Files", "Program Files (x86)", "ProgramData", "Users",
        "Games", "Game", "Software", "Apps", "Desktop", "Documents", "Downloads", "AppData"
    )
    foreach ($fl in $forbiddenLeafNames) {
        if ($leaf.Equals($fl, [System.StringComparison]::OrdinalIgnoreCase)) {
            [void]$reasons.Add("文件夹名「$leaf」通常是存放多个软件的公共目录，已自动保护。")
            return [PSCustomObject]@{ IsSafe = $false; Exists = $true; Reasons = @($reasons) }
        }
    }

    if ($Category -eq "Shortcut") {
        if ($leaf -match "^(VALORANT|Riot Client)(\.lnk)?$" -or $leaf -eq "Riot Games") {
            return [PSCustomObject]@{ IsSafe = $true; Exists = $true; Reasons = @() }
        }
        [void]$reasons.Add("不是 Riot Client 或 VALORANT 的快捷方式。")
        return [PSCustomObject]@{ IsSafe = $false; Exists = $true; Reasons = @($reasons) }
    }

    if ($Category -eq "InstallDir") {
        if ($leaf -notmatch "^(Riot Client|VALORANT|Riot Games|Riot Vanguard)$" -and $leaf -notmatch "Riot.*(Client|Vanguard)|VALORANT") {
            [void]$reasons.Add("目录名「$leaf」不是标准的 VALORANT / Riot Client / Riot Vanguard 目录，为防误删已自动保护。")
            return [PSCustomObject]@{ IsSafe = $false; Exists = $true; Reasons = @($reasons) }
        }
    } elseif ($Category -eq "CacheDir") {
        if ($leaf -ne "Riot Games") {
            [void]$reasons.Add("缓存目录名不是 Riot Games，已自动保护。")
            return [PSCustomObject]@{ IsSafe = $false; Exists = $true; Reasons = @($reasons) }
        }
    }

    $topItems = @(Get-ChildItem -LiteralPath $fullPath -Force -ErrorAction SilentlyContinue)
    if ($leaf -eq "Riot Games" -and $Category -eq "InstallDir") {
        foreach ($ti in $topItems) {
            if ($ti.PSIsContainer -and $ti.Name -notmatch "^(Riot Client|VALORANT|Metadata)$") {
                [void]$reasons.Add("里面发现了其他子文件夹「$($ti.Name)」（可能是其他游戏或软件），已自动保护。")
            }
        }
    }

    $expectedVendorPattern = "Riot|VALORANT|Epic Games|Unreal|Chromium|Electron|Vanguard|CrashReport|CEF"
    $expectedExeNamePattern = "^(Riot|VALORANT|Unreal|CrashReport|UE4|UE5|vc_redist|DXSETUP|vgc|vgtray|installer|setup|uninstall)"
    try {
        $exeFiles = @(Get-ChildItem -LiteralPath $fullPath -Recurse -Filter "*.exe" -File -Force -ErrorAction SilentlyContinue | Select-Object -First 200)
        $suspiciousExes = @()
        foreach ($exe in $exeFiles) {
            $company = ""; $product = ""
            try {
                if ($exe.VersionInfo.CompanyName) { $company = $exe.VersionInfo.CompanyName.Trim() }
                if ($exe.VersionInfo.ProductName) { $product = $exe.VersionInfo.ProductName.Trim() }
            } catch {}
            $matchesName = ($exe.BaseName -match $expectedExeNamePattern)
            $matchesMeta = (($company -match $expectedVendorPattern) -or ($product -match $expectedVendorPattern))
            if (-not $matchesName -and -not $matchesMeta -and (-not [string]::IsNullOrWhiteSpace($company) -or -not [string]::IsNullOrWhiteSpace($product))) {
                $suspiciousExes += "$($exe.Name) ($company)"
            }
        }
        if ($suspiciousExes.Count -gt 0) {
            [void]$reasons.Add("里面检测到其他软件的程序文件：$((($suspiciousExes | Select-Object -First 3) -join '、'))，已自动保护。")
        }
    } catch {}

    if ($reasons.Count -gt 0) {
        return [PSCustomObject]@{ IsSafe = $false; Exists = $true; Reasons = @($reasons) }
    }
    return [PSCustomObject]@{ IsSafe = $true; Exists = $true; Reasons = @() }
}

function Ensure-SessionBackupDir {
    if (-not (Test-Path -LiteralPath $script:SessionBackupDir)) {
        New-Item -ItemType Directory -Path $script:SessionBackupDir -Force | Out-Null
    }
}

function Save-RestoreToolkit {
    if ($script:MovedRecords.Count -eq 0 -and $script:RegistryBackups.Count -eq 0) { return }
    Ensure-SessionBackupDir

    $manifestObj = [PSCustomObject]@{
        SessionId       = $script:SessionId
        CreatedAt       = (Get-Date -Format "yyyy-MM-dd HH:mm:ss")
        MovedItems      = @($script:MovedRecords)
        RegistryBackups = @($script:RegistryBackups)
    }
    $utf8Bom = New-Object System.Text.UTF8Encoding($true)
    [System.IO.File]::WriteAllText((Join-Path $script:SessionBackupDir "manifest.json"), ($manifestObj | ConvertTo-Json -Depth 6), $utf8Bom)

    $restorePs1 = @'
$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName PresentationFramework
$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
if (-not $isAdmin) {
    $q = '"' + ($PSCommandPath -replace '"', '\"') + '"'
    Start-Process powershell.exe -ArgumentList "-STA -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File $q" -Verb RunAs
    exit 0
}
try {
    $manifest = Get-Content -LiteralPath (Join-Path $PSScriptRoot "manifest.json") -Raw -Encoding UTF8 | ConvertFrom-Json
    $ok = 0; $skip = 0
    foreach ($reg in @($manifest.RegistryBackups)) {
        if ($reg.BackupFile -and (Test-Path -LiteralPath $reg.BackupFile)) {
            $null = & reg.exe import "$($reg.BackupFile)" 2>&1
            if ($LASTEXITCODE -eq 0) { $ok++ } else { $skip++ }
        }
    }
    $items = @($manifest.MovedItems)
    [Array]::Reverse($items)
    foreach ($item in $items) {
        if (-not (Test-Path -LiteralPath $item.BackupPath)) { $skip++; continue }
        if (Test-Path -LiteralPath $item.OriginalPath) { $skip++; continue }
        $parent = Split-Path -Parent $item.OriginalPath
        if ($parent -and -not (Test-Path -LiteralPath $parent)) { New-Item -ItemType Directory -Path $parent -Force | Out-Null }
        Move-Item -LiteralPath $item.BackupPath -Destination $item.OriginalPath -ErrorAction Stop
        $ok++
    }
    [System.Windows.MessageBox]::Show("还原完成！`r`n`r`n已成功恢复：$ok 项`r`n跳过/无需恢复：$skip 项", "一键还原完成", [System.Windows.MessageBoxButton]::OK, [System.Windows.MessageBoxImage]::Information) | Out-Null
} catch {
    [System.Windows.MessageBox]::Show("还原过程中遇到问题：`r`n$($_.Exception.Message)", "还原提示", [System.Windows.MessageBoxButton]::OK, [System.Windows.MessageBoxImage]::Error) | Out-Null
}
'@
    [System.IO.File]::WriteAllText((Join-Path $script:SessionBackupDir "restore.ps1"), $restorePs1, $utf8Bom)

    $restoreBat = @"
@echo off
setlocal
powershell.exe -STA -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "%~dp0restore.ps1"
endlocal
"@
    [System.IO.File]::WriteAllText((Join-Path $script:SessionBackupDir "一键还原.bat"), $restoreBat, [System.Text.Encoding]::ASCII)
}

function Remove-ItemRecoverably {
    param(
        [string]$TargetPath,
        [ValidateSet("InstallDir", "CacheDir", "Shortcut")]
        [string]$Category,
        [ValidateSet("Quarantine", "RecycleBin")]
        [string]$Mode = "Quarantine"
    )
    $safety = Test-PathSafety -Path $TargetPath -Category $Category
    if (-not $safety.IsSafe) {
        return [PSCustomObject]@{ Success = $false; Message = ($safety.Reasons -join " ") }
    }

    $isDir = Test-Path -LiteralPath $TargetPath -PathType Container
    if ($isDir) {
        $null = Stop-RiotAndVanguardProcesses -TargetPaths @($TargetPath) -StopVgcService
    }

    try {
        if ($Mode -eq "RecycleBin") {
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
            Write-AppLog "Sent to Recycle Bin: $TargetPath"
            return [PSCustomObject]@{ Success = $true; Message = "已移入回收站" }
        } else {
            $script:QuarantineCounter++
            $driveRoot = [System.IO.Path]::GetPathRoot([System.IO.Path]::GetFullPath($TargetPath))
            $quarantineRoot = Join-Path $driveRoot "RiotUninstall_Quarantine_$($script:SessionId)"
            if (-not (Test-Path -LiteralPath $quarantineRoot)) {
                New-Item -ItemType Directory -Path $quarantineRoot -Force | Out-Null
            }
            $destPath = Join-Path $quarantineRoot ("{0:D3}_{1}" -f $script:QuarantineCounter, (Split-Path -Leaf $TargetPath))
            Move-Item -LiteralPath $TargetPath -Destination $destPath -ErrorAction Stop

            [void]$script:MovedRecords.Add([PSCustomObject]@{
                OriginalPath = [System.IO.Path]::GetFullPath($TargetPath)
                BackupPath   = $destPath
                Type         = if ($isDir) { "Directory" } else { "File" }
                MovedAt      = (Get-Date -Format "yyyy-MM-dd HH:mm:ss")
            })
            Save-RestoreToolkit
            Write-AppLog "Quarantined: $TargetPath -> $destPath"
            return [PSCustomObject]@{ Success = $true; Message = "已安全隔离至 $destPath" }
        }
    } catch {
        Write-AppLog "Failed to remove ${TargetPath}: $($_.Exception.Message)"
        return [PSCustomObject]@{ Success = $false; Message = "可能正被文件夹窗口或杀毒软件占用：$($_.Exception.Message)" }
    }
}

function Backup-AndRemoveOrphanedEntry {
    param($AppEntry)
    $isSafeKey = ($AppEntry.PSChildName -match "^Riot Game" -or $AppEntry.DisplayName -match "^(VALORANT|Riot Client|Riot Vanguard)$")
    if (-not $isSafeKey) { return $false }

    Ensure-SessionBackupDir
    $regBackupDir = Join-Path $script:SessionBackupDir "registry"
    if (-not (Test-Path -LiteralPath $regBackupDir)) { New-Item -ItemType Directory -Path $regBackupDir -Force | Out-Null }
    $safeName = ($AppEntry.PSChildName -replace '[^A-Za-z0-9._-]', '_') + ".reg"
    $backupFile = Join-Path $regBackupDir $safeName

    $regPath = ($AppEntry.PSPath -replace '^Microsoft\.PowerShell\.Core\\Registry::', '') `
        -replace '^HKEY_CURRENT_USER\\', 'HKCU\' `
        -replace '^HKEY_LOCAL_MACHINE\\', 'HKLM\'

    $null = & reg.exe export "$regPath" "$backupFile" /y 2>&1
    if ($LASTEXITCODE -ne 0 -or -not (Test-Path -LiteralPath $backupFile)) { return $false }

    [void]$script:RegistryBackups.Add([PSCustomObject]@{
        DisplayName = $AppEntry.DisplayName
        RegPath     = $regPath
        BackupFile  = $backupFile
    })
    Save-RestoreToolkit
    Remove-Item -LiteralPath $AppEntry.PSPath -Recurse -Force -ErrorAction Stop
    Write-AppLog "Backed up and removed orphaned registry key: $($AppEntry.DisplayName)"
    return $true
}

# ==============================================================================
# 现代 Figma 柔和卡片风 WPF XAML 界面定义
# ==============================================================================
[xml]$xaml = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="Riot Client &amp; VALORANT 一键卸载向导（小白友好版）"
        Width="980" Height="700"
        WindowStartupLocation="CenterScreen"
        ResizeMode="CanMinimize"
        Background="#F4F7FC"
        FontFamily="Microsoft YaHei UI"
        UseLayoutRounding="True"
        TextOptions.TextFormattingMode="Display">
    <Window.Resources>
        <DropShadowEffect x:Key="CardShadow" BlurRadius="22" ShadowDepth="5" Direction="270" Color="#0F172A" Opacity="0.06"/>
        <DropShadowEffect x:Key="PillShadow" BlurRadius="16" ShadowDepth="4" Direction="270" Color="#0F172A" Opacity="0.09"/>
        <DropShadowEffect x:Key="PopoverShadow" BlurRadius="28" ShadowDepth="8" Direction="270" Color="#0F172A" Opacity="0.14"/>

        <Style x:Key="PrimaryButton" TargetType="Button">
            <Setter Property="Background" Value="#2563EB"/>
            <Setter Property="Foreground" Value="White"/>
            <Setter Property="FontSize" Value="13.5"/>
            <Setter Property="FontWeight" Value="SemiBold"/>
            <Setter Property="Padding" Value="18,9"/>
            <Setter Property="Cursor" Value="Hand"/>
            <Setter Property="BorderThickness" Value="0"/>
            <Setter Property="Template">
                <Setter.Value>
                    <ControlTemplate TargetType="Button">
                        <Border x:Name="bd" Background="{TemplateBinding Background}" CornerRadius="10" Padding="{TemplateBinding Padding}">
                            <ContentPresenter HorizontalAlignment="Center" VerticalAlignment="Center"/>
                        </Border>
                        <ControlTemplate.Triggers>
                            <Trigger Property="IsMouseOver" Value="True">
                                <Setter TargetName="bd" Property="Background" Value="#1D4ED8"/>
                            </Trigger>
                            <Trigger Property="IsEnabled" Value="False">
                                <Setter TargetName="bd" Property="Background" Value="#93C5FD"/>
                                <Setter Property="Cursor" Value="Arrow"/>
                            </Trigger>
                        </ControlTemplate.Triggers>
                    </ControlTemplate>
                </Setter.Value>
            </Setter>
        </Style>

        <Style x:Key="SuccessButton" TargetType="Button" BasedOn="{StaticResource PrimaryButton}">
            <Setter Property="Background" Value="#16A34A"/>
            <Setter Property="Template">
                <Setter.Value>
                    <ControlTemplate TargetType="Button">
                        <Border x:Name="bd" Background="{TemplateBinding Background}" CornerRadius="10" Padding="{TemplateBinding Padding}">
                            <ContentPresenter HorizontalAlignment="Center" VerticalAlignment="Center"/>
                        </Border>
                        <ControlTemplate.Triggers>
                            <Trigger Property="IsMouseOver" Value="True">
                                <Setter TargetName="bd" Property="Background" Value="#15803D"/>
                            </Trigger>
                            <Trigger Property="IsEnabled" Value="False">
                                <Setter TargetName="bd" Property="Background" Value="#86EFAC"/>
                                <Setter Property="Cursor" Value="Arrow"/>
                            </Trigger>
                        </ControlTemplate.Triggers>
                    </ControlTemplate>
                </Setter.Value>
            </Setter>
        </Style>

        <Style x:Key="SecondaryButton" TargetType="Button">
            <Setter Property="Background" Value="White"/>
            <Setter Property="Foreground" Value="#374151"/>
            <Setter Property="FontSize" Value="13"/>
            <Setter Property="FontWeight" Value="Medium"/>
            <Setter Property="Padding" Value="15,8"/>
            <Setter Property="Cursor" Value="Hand"/>
            <Setter Property="BorderBrush" Value="#D8E1EE"/>
            <Setter Property="BorderThickness" Value="1"/>
            <Setter Property="Template">
                <Setter.Value>
                    <ControlTemplate TargetType="Button">
                        <Border x:Name="bd" Background="{TemplateBinding Background}" BorderBrush="{TemplateBinding BorderBrush}" BorderThickness="{TemplateBinding BorderThickness}" CornerRadius="10" Padding="{TemplateBinding Padding}">
                            <ContentPresenter HorizontalAlignment="Center" VerticalAlignment="Center"/>
                        </Border>
                        <ControlTemplate.Triggers>
                            <Trigger Property="IsMouseOver" Value="True">
                                <Setter TargetName="bd" Property="Background" Value="#F8FAFC"/>
                                <Setter TargetName="bd" Property="BorderBrush" Value="#93C5FD"/>
                            </Trigger>
                            <Trigger Property="IsEnabled" Value="False">
                                <Setter Property="Opacity" Value="0.5"/>
                                <Setter Property="Cursor" Value="Arrow"/>
                            </Trigger>
                        </ControlTemplate.Triggers>
                    </ControlTemplate>
                </Setter.Value>
            </Setter>
        </Style>

        <Style x:Key="RoundedTextBox" TargetType="TextBox">
            <Setter Property="Background" Value="#F8FAFC"/>
            <Setter Property="Foreground" Value="#111827"/>
            <Setter Property="BorderBrush" Value="#DCE4F0"/>
            <Setter Property="BorderThickness" Value="1"/>
            <Setter Property="Padding" Value="12,8"/>
            <Setter Property="FontSize" Value="13"/>
            <Setter Property="VerticalContentAlignment" Value="Center"/>
            <Setter Property="Template">
                <Setter.Value>
                    <ControlTemplate TargetType="TextBox">
                        <Border x:Name="bd" Background="{TemplateBinding Background}" BorderBrush="{TemplateBinding BorderBrush}" BorderThickness="{TemplateBinding BorderThickness}" CornerRadius="10">
                            <ScrollViewer x:Name="PART_ContentHost" Margin="2"/>
                        </Border>
                        <ControlTemplate.Triggers>
                            <Trigger Property="IsFocused" Value="True">
                                <Setter TargetName="bd" Property="BorderBrush" Value="#2563EB"/>
                                <Setter TargetName="bd" Property="Background" Value="White"/>
                            </Trigger>
                        </ControlTemplate.Triggers>
                    </ControlTemplate>
                </Setter.Value>
            </Setter>
        </Style>
    </Window.Resources>

    <Grid x:Name="RootGrid" Background="#F4F7FC">
        <Grid Margin="20,18,20,16">
            <Grid.RowDefinitions>
                <RowDefinition Height="*"/>
                <RowDefinition Height="Auto"/>
            </Grid.RowDefinitions>

            <!-- 主体区：左侧悬浮导航卡片 + 右侧主内容卡片 -->
            <Grid Grid.Row="0" Margin="0,0,0,14">
                <Grid.ColumnDefinitions>
                    <ColumnDefinition Width="236"/>
                    <ColumnDefinition Width="16"/>
                    <ColumnDefinition Width="*"/>
                </Grid.ColumnDefinitions>

                <!-- 左侧导航卡片 -->
                <Border Grid.Column="0" Background="White" CornerRadius="16" BorderBrush="#E5ECF6" BorderThickness="1" Effect="{StaticResource CardShadow}" Padding="16,20,16,16">
                    <DockPanel LastChildFill="True">
                        <StackPanel DockPanel.Dock="Top">
                            <TextBlock Text="Riot 一键卸载向导" FontSize="17" FontWeight="Bold" Foreground="#111827"/>
                            <TextBlock Text="无需重启电脑 · 小白安全版" FontSize="11.5" Foreground="#6B7280" Margin="0,4,0,0"/>
                            <Border Height="1" Background="#EDF1F7" Margin="0,14,0,12"/>
                        </StackPanel>

                        <!-- 底部红色风险警告角标 -->
                        <Border DockPanel.Dock="Bottom" Background="#FEF2F2" BorderBrush="#FECACA" BorderThickness="1" CornerRadius="12" Padding="11,10" Margin="0,10,0,0">
                            <Grid>
                                <Grid.ColumnDefinitions>
                                    <ColumnDefinition Width="Auto"/>
                                    <ColumnDefinition Width="*"/>
                                </Grid.ColumnDefinitions>
                                <Canvas Grid.Column="0" Width="16" Height="16" VerticalAlignment="Top" Margin="0,2,8,0">
                                    <Path Stroke="#DC2626" StrokeThickness="1.7" StrokeLineJoin="Round"
                                          Data="M8,1.5 L14.8,13.8 L1.2,13.8 Z"/>
                                    <Path Stroke="#DC2626" StrokeThickness="1.7" StrokeStartLineCap="Round" StrokeEndLineCap="Round"
                                          Data="M8,6 L8,9.8"/>
                                    <Ellipse Canvas.Left="7.1" Canvas.Top="11.3" Width="1.8" Height="1.8" Fill="#DC2626"/>
                                </Canvas>
                                <TextBlock Grid.Column="1" Text="警告：清理文件前请自行核对目录内容，确认无其他软件或重要资料后再操作；不确定请直接跳过。" TextWrapping="Wrap" FontSize="11.5" FontWeight="Medium" Foreground="#B91C1C" LineHeight="17"/>
                            </Grid>
                        </Border>

                        <!-- 6 步导航列表 -->
                        <StackPanel x:Name="StepsNavPanel" VerticalAlignment="Top"/>
                    </DockPanel>
                </Border>

                <!-- 右侧主内容卡片 -->
                <Border Grid.Column="2" Background="White" CornerRadius="16" BorderBrush="#E5ECF6" BorderThickness="1" Effect="{StaticResource CardShadow}" Padding="28,24,28,20">
                    <DockPanel LastChildFill="True">
                        <!-- 卡片底部操作栏 -->
                        <Border DockPanel.Dock="Bottom" BorderBrush="#EDF1F7" BorderThickness="0,1,0,0" Padding="0,14,0,0" Margin="0,14,0,0">
                            <Grid>
                                <Grid.ColumnDefinitions>
                                    <ColumnDefinition Width="Auto"/>
                                    <ColumnDefinition Width="*"/>
                                    <ColumnDefinition Width="Auto"/>
                                    <ColumnDefinition Width="Auto"/>
                                </Grid.ColumnDefinitions>
                                <Button x:Name="BtnBack" Grid.Column="0" Content="← 上一步" Style="{StaticResource SecondaryButton}" Margin="0,0,10,0"/>
                                <TextBlock x:Name="TxtFooterNote" Grid.Column="1" Text="第 1 / 7 步" VerticalAlignment="Center" FontSize="12" Foreground="#6B7280"/>
                                <Button x:Name="BtnSkip" Grid.Column="2" Content="跳过此步" Style="{StaticResource SecondaryButton}" Margin="0,0,10,0"/>
                                <Button x:Name="BtnNext" Grid.Column="3" Content="下一步 →" Style="{StaticResource PrimaryButton}" MinWidth="180"/>
                            </Grid>
                        </Border>

                        <!-- 7 个步骤页面容器 -->
                        <Grid>
                            <!-- ==================== 第 1 页 ==================== -->
                            <StackPanel x:Name="Page1" Visibility="Collapsed">
                                <TextBlock Text="第 1 步：确认或选择 VALORANT 文件夹" FontSize="19" FontWeight="Bold" Foreground="#111827"/>
                                <Border Background="#EEF4FF" BorderBrush="#C7DBFF" BorderThickness="1" CornerRadius="12" Padding="14,11" Margin="0,12,0,14">
                                    <TextBlock Text="跟着左侧 7 步点按钮，即可依次卸载 VALORANT、Riot Client 与 Riot Vanguard 反作弊。工具已自动检测当前安装状态，也可手动选择文件夹。" TextWrapping="Wrap" FontSize="12.5" Foreground="#1E40AF" LineHeight="19"/>
                                </Border>

                                <Border Background="#F8FAFC" BorderBrush="#E5ECF6" BorderThickness="1" CornerRadius="12" Padding="14,11" Margin="0,0,0,14">
                                    <StackPanel>
                                        <TextBlock Text="当前电脑检测结果" FontSize="13" FontWeight="Bold" Foreground="#111827" Margin="0,0,0,6"/>
                                        <TextBlock x:Name="TxtDetectSummary" Text="正在检测..." TextWrapping="Wrap" FontSize="12.5" Foreground="#374151" LineHeight="20"/>
                                    </StackPanel>
                                </Border>

                                <TextBlock Text="VALORANT 游戏文件夹位置（选填，用于最后一步安全检查残留）" FontSize="13" FontWeight="Bold" Foreground="#111827" Margin="0,0,0,6"/>
                                <Grid>
                                    <Grid.ColumnDefinitions>
                                        <ColumnDefinition Width="*"/>
                                        <ColumnDefinition Width="10"/>
                                        <ColumnDefinition Width="Auto"/>
                                    </Grid.ColumnDefinitions>
                                    <TextBox x:Name="TxtValDir" Grid.Column="0" Style="{StaticResource RoundedTextBox}"/>
                                    <Button x:Name="BtnBrowseVal" Grid.Column="2" Content="浏览选择文件夹..." Style="{StaticResource PrimaryButton}"/>
                                </Grid>
                                <TextBlock x:Name="TxtValSafety" Text="" TextWrapping="Wrap" FontSize="11.5" Foreground="#6B7280" Margin="2,5,0,12"/>

                                <TextBlock Text="Riot Client 客户端文件夹位置（自动检测，通常无需修改）" FontSize="13" FontWeight="Bold" Foreground="#111827" Margin="0,0,0,6"/>
                                <Grid>
                                    <Grid.ColumnDefinitions>
                                        <ColumnDefinition Width="*"/>
                                        <ColumnDefinition Width="10"/>
                                        <ColumnDefinition Width="Auto"/>
                                    </Grid.ColumnDefinitions>
                                    <TextBox x:Name="TxtRiotDir" Grid.Column="0" Style="{StaticResource RoundedTextBox}"/>
                                    <Button x:Name="BtnBrowseRiot" Grid.Column="2" Content="浏览修改..." Style="{StaticResource SecondaryButton}" MinWidth="126"/>
                                </Grid>
                                <TextBlock x:Name="TxtRiotSafety" Text="" TextWrapping="Wrap" FontSize="11.5" Foreground="#6B7280" Margin="2,5,0,0"/>
                            </StackPanel>

                            <!-- ==================== 第 2 页 ==================== -->
                            <StackPanel x:Name="Page2" Visibility="Collapsed">
                                <TextBlock Text="第 2 步：一键关闭后台运行的客户端与反作弊托盘" FontSize="19" FontWeight="Bold" Foreground="#111827"/>
                                <Border Background="#EEF4FF" BorderBrush="#C7DBFF" BorderThickness="1" CornerRadius="12" Padding="14,11" Margin="0,12,0,14">
                                    <TextBlock Text="平时卸载提示「程序正在运行中」，是因为 Riot Client 和 Vanguard 托盘图标仍在后台运行。无需手动打开任务管理器，点下面按钮即可自动关掉！" TextWrapping="Wrap" FontSize="12.5" Foreground="#1E40AF" LineHeight="19"/>
                                </Border>

                                <Grid Margin="0,0,0,8">
                                    <TextBlock Text="当前检测到正在运行的后台程序" FontSize="13.5" FontWeight="Bold" Foreground="#111827" VerticalAlignment="Center"/>
                                    <Button x:Name="BtnRefreshProc" Content="重新检查" Style="{StaticResource SecondaryButton}" HorizontalAlignment="Right" Padding="12,5" FontSize="12"/>
                                </Grid>

                                <Border Background="#F8FAFC" BorderBrush="#E5ECF6" BorderThickness="1" CornerRadius="12" Padding="10" Height="190">
                                    <ListBox x:Name="ListProcs" Background="Transparent" BorderThickness="0" FontSize="13" Foreground="#374151"/>
                                </Border>

                                <StackPanel Orientation="Horizontal" Margin="0,16,0,10">
                                    <Button x:Name="BtnKillProcs" Content="一键关闭这些后台程序" Style="{StaticResource PrimaryButton}" MinWidth="220"/>
                                </StackPanel>
                                <TextBlock x:Name="TxtP2Status" Text="" TextWrapping="Wrap" FontSize="13" FontWeight="SemiBold" Foreground="#374151" LineHeight="20"/>
                            </StackPanel>

                            <!-- ==================== 第 3 页 ==================== -->
                            <StackPanel x:Name="Page3" Visibility="Collapsed">
                                <TextBlock Text="第 3 步：卸载 VALORANT（无畏契约）" FontSize="19" FontWeight="Bold" Foreground="#111827"/>
                                <Border Background="#EEF4FF" BorderBrush="#C7DBFF" BorderThickness="1" CornerRadius="12" Padding="14,11" Margin="0,12,0,18">
                                    <TextBlock Text="无需去「设置 → 应用」里翻找，点击下面按钮即可唤起 VALORANT 官方卸载程序。如弹出确认窗口，点「是 / 卸载」后稍等几秒，界面会自动提示完成。" TextWrapping="Wrap" FontSize="12.5" Foreground="#1E40AF" LineHeight="19"/>
                                </Border>

                                <StackPanel Orientation="Horizontal" Margin="0,0,0,14">
                                    <Button x:Name="BtnUninstVal" Content="开始卸载 VALORANT" Style="{StaticResource PrimaryButton}" MinWidth="220"/>
                                    <Button x:Name="BtnCancelValWait" Content="停止等待" Style="{StaticResource SecondaryButton}" Margin="12,0,0,0" Visibility="Collapsed"/>
                                </StackPanel>

                                <ProgressBar x:Name="PbVal" Height="10" IsIndeterminate="True" Foreground="#2563EB" Background="#E5ECF6" BorderThickness="0" Visibility="Collapsed" Margin="0,0,0,14"/>

                                <Border Background="#F8FAFC" BorderBrush="#E5ECF6" BorderThickness="1" CornerRadius="12" Padding="16,14">
                                    <TextBlock x:Name="TxtP3Status" Text="正在检查..." TextWrapping="Wrap" FontSize="13.5" FontWeight="SemiBold" Foreground="#374151" LineHeight="22"/>
                                </Border>
                            </StackPanel>

                            <!-- ==================== 第 4 页 ==================== -->
                            <StackPanel x:Name="Page4" Visibility="Collapsed">
                                <TextBlock Text="第 4 步：卸载 Riot Client（拳头客户端）" FontSize="19" FontWeight="Bold" Foreground="#111827"/>
                                <Border Background="#EEF4FF" BorderBrush="#C7DBFF" BorderThickness="1" CornerRadius="12" Padding="14,11" Margin="0,12,0,16">
                                    <TextBlock Text="点击按钮后会先帮你【再关闭一次残留后台】，避免再次提示「程序正在运行中」，随后自动启动 Riot Client 官方卸载。弹出确认框时点击确认即可。" TextWrapping="Wrap" FontSize="12.5" Foreground="#1E40AF" LineHeight="19"/>
                                </Border>

                                <StackPanel Orientation="Horizontal" Margin="0,0,0,14">
                                    <Button x:Name="BtnUninstRiot" Content="清理后台并卸载 Riot Client" Style="{StaticResource PrimaryButton}" MinWidth="250"/>
                                    <Button x:Name="BtnCancelRiotWait" Content="停止等待" Style="{StaticResource SecondaryButton}" Margin="12,0,0,0" Visibility="Collapsed"/>
                                </StackPanel>

                                <ProgressBar x:Name="PbRiot" Height="10" IsIndeterminate="True" Foreground="#2563EB" Background="#E5ECF6" BorderThickness="0" Visibility="Collapsed" Margin="0,0,0,14"/>

                                <Border Background="#F8FAFC" BorderBrush="#E5ECF6" BorderThickness="1" CornerRadius="12" Padding="16,14">
                                    <TextBlock x:Name="TxtP4Status" Text="正在检查..." TextWrapping="Wrap" FontSize="13.5" FontWeight="SemiBold" Foreground="#374151" LineHeight="22"/>
                                </Border>
                            </StackPanel>

                            <!-- ==================== 第 5 页：卸载 Riot Vanguard ==================== -->
                            <StackPanel x:Name="Page5" Visibility="Collapsed">
                                <TextBlock Text="第 5 步：卸载 Riot Vanguard（反作弊）" FontSize="19" FontWeight="Bold" Foreground="#111827"/>
                                <Border Background="#EEF4FF" BorderBrush="#C7DBFF" BorderThickness="1" CornerRadius="12" Padding="14,11" Margin="0,12,0,16">
                                    <TextBlock Text="点击下面按钮后，工具会自动停止 Vanguard 的后台服务（vgc / vgk），并唤起官方卸载程序将其一并移除。弹出确认框时点击「是 / 卸载」即可。" TextWrapping="Wrap" FontSize="12.5" Foreground="#1E40AF" LineHeight="19"/>
                                </Border>

                                <StackPanel Orientation="Horizontal" Margin="0,0,0,14">
                                    <Button x:Name="BtnUninstVg" Content="停止服务并卸载 Riot Vanguard" Style="{StaticResource PrimaryButton}" MinWidth="260"/>
                                    <Button x:Name="BtnCancelVgWait" Content="停止等待" Style="{StaticResource SecondaryButton}" Margin="12,0,0,0" Visibility="Collapsed"/>
                                </StackPanel>

                                <ProgressBar x:Name="PbVg" Height="10" IsIndeterminate="True" Foreground="#2563EB" Background="#E5ECF6" BorderThickness="0" Visibility="Collapsed" Margin="0,0,0,14"/>

                                <Border Background="#F8FAFC" BorderBrush="#E5ECF6" BorderThickness="1" CornerRadius="12" Padding="16,14" Margin="0,0,0,14">
                                    <TextBlock x:Name="TxtP5VgStatus" Text="正在检查..." TextWrapping="Wrap" FontSize="13.5" FontWeight="SemiBold" Foreground="#374151" LineHeight="22"/>
                                </Border>

                                <Border Background="#FFFBEB" BorderBrush="#FDE68A" BorderThickness="1" CornerRadius="12" Padding="14,10">
                                    <TextBlock Text="提示：Riot Vanguard 包含系统内核级反作弊驱动。卸载完成后可继续下一步，如需彻底释放驱动文件，建议稍后择机重启一次电脑。" TextWrapping="Wrap" FontSize="12" Foreground="#92400E" LineHeight="18"/>
                                </Border>
                            </StackPanel>

                            <!-- ==================== 第 6 页：残留文件夹清理 ==================== -->
                            <DockPanel x:Name="Page6" Visibility="Collapsed" LastChildFill="True">
                                <StackPanel DockPanel.Dock="Top">
                                    <TextBlock Text="第 6 步：检查与清理残留文件夹（此步可跳过）" FontSize="19" FontWeight="Bold" Foreground="#111827"/>
                                    <Border Background="#FEF2F2" BorderBrush="#FECACA" BorderThickness="1" CornerRadius="12" Padding="14,10" Margin="0,10,0,12">
                                        <TextBlock Text="操作警告：此步骤可跳过！勾选前请务必点「打开看一眼」自行核对文件夹内无其他软件或重要数据；默认使用隔离移动或回收站方式，请谨慎确认后再操作。" TextWrapping="Wrap" FontSize="12.5" FontWeight="Medium" Foreground="#B91C1C" LineHeight="19"/>
                                    </Border>
                                </StackPanel>

                                <StackPanel DockPanel.Dock="Bottom" Margin="0,12,0,0">
                                    <RadioButton x:Name="RbQuarantine" Content="方式 1：隔离移动到同盘备份目录 + 生成「一键还原」脚本（推荐）" IsChecked="True" FontSize="12.5" Foreground="#374151" Margin="0,0,0,6"/>
                                    <RadioButton x:Name="RbRecycle" Content="方式 2：移入 Windows 桌面回收站（可在回收站手动还原）" FontSize="12.5" Foreground="#374151" Margin="0,0,0,12"/>
                                    <Grid>
                                        <Grid.ColumnDefinitions>
                                            <ColumnDefinition Width="Auto"/>
                                            <ColumnDefinition Width="*"/>
                                        </Grid.ColumnDefinitions>
                                        <Button x:Name="BtnCleanChecked" Grid.Column="0" Content="清理已勾选的项目" Style="{StaticResource SuccessButton}" MinWidth="200"/>
                                        <TextBlock x:Name="TxtP6Status" Grid.Column="1" Text="" TextWrapping="Wrap" VerticalAlignment="Center" Margin="14,0,0,0" FontSize="12" Foreground="#6B7280"/>
                                    </Grid>
                                </StackPanel>

                                <Border Background="#F8FAFC" BorderBrush="#E5ECF6" BorderThickness="1" CornerRadius="12" Padding="8">
                                    <ScrollViewer VerticalScrollBarVisibility="Auto">
                                        <StackPanel x:Name="P6ListHost"/>
                                    </ScrollViewer>
                                </Border>
                            </DockPanel>

                            <!-- ==================== 第 7 页：完成报告 ==================== -->
                            <StackPanel x:Name="Page7" Visibility="Collapsed">
                                <TextBlock Text="全部完成！卸载与清理汇总报告" FontSize="20" FontWeight="Bold" Foreground="#15803D"/>
                                <Border Background="#F8FAFC" BorderBrush="#E5ECF6" BorderThickness="1" CornerRadius="12" Padding="18,14" Margin="0,14,0,16">
                                    <TextBlock x:Name="TxtFinalReport" Text="" TextWrapping="Wrap" FontSize="13" Foreground="#374151" LineHeight="24"/>
                                </Border>

                                <Border x:Name="RestoreCard" Background="#ECFDF3" BorderBrush="#BBF7D0" BorderThickness="1" CornerRadius="12" Padding="18,14" Margin="0,0,0,16" Visibility="Collapsed">
                                    <StackPanel>
                                        <TextBlock Text="已生成本次隔离备份与「一键还原」入口" FontSize="14" FontWeight="Bold" Foreground="#15803D"/>
                                        <TextBlock x:Name="TxtResDesc" Text="" TextWrapping="Wrap" FontSize="12.5" Foreground="#166534" Margin="0,6,0,12" LineHeight="19"/>
                                        <Button x:Name="BtnOpenBackupDir" Content="打开「一键还原」所在文件夹" Style="{StaticResource SuccessButton}" HorizontalAlignment="Left"/>
                                    </StackPanel>
                                </Border>

                                <Button x:Name="BtnOpenLog" Content="查看本次运行日志" Style="{StaticResource SecondaryButton}" HorizontalAlignment="Left"/>
                            </StackPanel>
                        </Grid>
                    </DockPanel>
                </Border>
            </Grid>

            <!-- 底部居中悬浮 GitHub 胶囊（精准还原参考图风格） -->
            <Border x:Name="GithubPill" Grid.Row="1" HorizontalAlignment="Center"
                    Background="White" CornerRadius="20" BorderBrush="#E5ECF6" BorderThickness="1"
                    Padding="18,8,20,8" Cursor="Hand" Effect="{StaticResource PillShadow}">
                <StackPanel Orientation="Horizontal" VerticalAlignment="Center">
                    <!-- 矢量 GitHub Octocat 图标 -->
                    <Path Width="17" Height="17" Stretch="Uniform" Fill="#2563EB" Margin="0,0,8,0" VerticalAlignment="Center"
                          Data="M12,2 C6.477,2 2,6.484 2,12.017 C2,16.442 4.865,20.197 8.839,21.521 C9.339,21.613 9.521,21.304 9.521,21.038 C9.521,20.801 9.513,20.17 9.508,19.335 C6.726,19.94 6.139,17.992 6.139,17.992 C5.685,16.834 5.029,16.526 5.029,16.526 C4.121,15.906 5.098,15.918 5.098,15.918 C6.101,15.988 6.628,16.95 6.628,16.95 C7.52,18.48 8.969,18.038 9.538,17.782 C9.63,17.135 9.888,16.694 10.174,16.444 C7.954,16.191 5.619,15.331 5.619,11.493 C5.619,10.4 6.009,9.505 6.648,8.805 C6.545,8.552 6.202,7.533 6.746,6.155 C6.746,6.155 7.586,5.885 9.496,7.181 C10.294,6.959 11.15,6.848 12,6.844 C12.85,6.848 13.705,6.959 14.504,7.181 C16.413,5.885 17.251,6.155 17.251,6.155 C17.797,7.534 17.453,8.553 17.351,8.806 C17.991,9.506 18.379,10.401 18.379,11.494 C18.379,15.342 16.04,16.189 13.813,16.437 C14.172,16.746 14.491,17.357 14.491,18.292 C14.491,19.63 14.479,20.711 14.479,21.039 C14.479,21.307 14.659,21.619 15.167,21.521 C19.137,20.194 22,16.441 22,12.017 C22,6.484 17.522,2 12,2 Z"/>
                    <TextBlock Text="开源项目地址：https://github.com/guoqingchcn/riot-client-uninstaller" FontSize="13" FontWeight="SemiBold" Foreground="#2563EB" VerticalAlignment="Center"/>
                </StackPanel>
            </Border>
        </Grid>

        <!-- 悬浮赞赏码气泡弹窗（位于底部胶囊正上方居中，带向下尖角，悬停出现、移开消失） -->
        <StackPanel x:Name="SponsorPopover" Visibility="Collapsed" HorizontalAlignment="Center" VerticalAlignment="Bottom" Margin="0,0,0,58" IsHitTestVisible="False">
            <Border Background="White" CornerRadius="16" BorderBrush="#E5ECF6" BorderThickness="1" Padding="24,22,24,18" Effect="{StaticResource PopoverShadow}">
                <StackPanel HorizontalAlignment="Center">
                    <Image x:Name="ImgSponsorQr" Width="184" Height="184" Stretch="Uniform" RenderOptions.BitmapScalingMode="HighQuality" Margin="0,0,0,12"/>
                    <TextBlock Text="觉得有帮助？欢迎微信赞赏支持 ☕" FontSize="12.5" Foreground="#4B5563" HorizontalAlignment="Center"/>
                </StackPanel>
            </Border>
            <!-- 底部向下指向的对话气泡三角尖角 -->
            <Grid Width="18" Height="10" HorizontalAlignment="Center" Margin="0,-1,0,0">
                <Path Data="M 0,0 L 18,0 L 9,9.5 Z" Fill="White"/>
                <Polyline Points="0.5,0 9,9 17.5,0" Stroke="#E5ECF6" StrokeThickness="1"/>
            </Grid>
        </StackPanel>
    </Grid>
</Window>
'@

$reader = New-Object System.Xml.XmlNodeReader $xaml
$window = [Windows.Markup.XamlReader]::Load($reader)

# 全局 WPF 界面未捕获异常兜底保护：任何按钮/定时器出错都记录日志并友好提示，绝不静默闪退关闭窗口
$window.Dispatcher.Add_UnhandledException({
    param($sender, $e)
    Write-AppLog "UNHANDLED UI EXCEPTION: $($e.Exception.ToString())"
    $e.Handled = $true
    [System.Windows.MessageBox]::Show(
        "操作过程中遇到一个小错误（窗口不会关闭，您可以继续操作）：`r`n`r`n$($e.Exception.Message)`r`n`r`n详细错误已记录至 uninstall_riot_log.txt。",
        "操作提示",
        [System.Windows.MessageBoxButton]::OK,
        [System.Windows.MessageBoxImage]::Warning
    ) | Out-Null
})

# 绑定命名控件
$controls = @{}
foreach ($name in @(
    "RootGrid", "StepsNavPanel", "BtnBack", "TxtFooterNote", "BtnSkip", "BtnNext",
    "Page1", "TxtDetectSummary", "TxtValDir", "BtnBrowseVal", "TxtValSafety", "TxtRiotDir", "BtnBrowseRiot", "TxtRiotSafety",
    "Page2", "BtnRefreshProc", "ListProcs", "BtnKillProcs", "TxtP2Status",
    "Page3", "BtnUninstVal", "BtnCancelValWait", "PbVal", "TxtP3Status",
    "Page4", "BtnUninstRiot", "BtnCancelRiotWait", "PbRiot", "TxtP4Status",
    "Page5", "BtnUninstVg", "BtnCancelVgWait", "PbVg", "TxtP5VgStatus",
    "Page6", "P6ListHost", "RbQuarantine", "RbRecycle", "BtnCleanChecked", "TxtP6Status",
    "Page7", "TxtFinalReport", "RestoreCard", "TxtResDesc", "BtnOpenBackupDir", "BtnOpenLog",
    "GithubPill", "SponsorPopover", "ImgSponsorQr"
)) {
    $controls[$name] = $window.FindName($name)
}

# Brush 辅助
$bc = New-Object System.Windows.Media.BrushConverter
$brBrand      = $bc.ConvertFromString("#2563EB")
$brSoftBlue   = $bc.ConvertFromString("#EEF4FF")
$brCanvas     = $bc.ConvertFromString("#F1F5F9")
$brWhite      = [System.Windows.Media.Brushes]::White
$brTransparent = [System.Windows.Media.Brushes]::Transparent
$brTextDark   = $bc.ConvertFromString("#111827")
$brTextSec    = $bc.ConvertFromString("#4B5563")
$brTextMuted  = $bc.ConvertFromString("#6B7280")
$brSuccess    = $bc.ConvertFromString("#15803D")
$brSoftGreen  = $bc.ConvertFromString("#DCFCE7")
$brWarn       = $bc.ConvertFromString("#B45309")
$brDanger     = $bc.ConvertFromString("#DC2626")

# 加载赞赏码图片（通过 MemoryStream，不占用磁盘文件锁）
$script:HasSponsorQr = $false
$qrPath = Join-Path (Join-Path $PSScriptRoot "assets") "sponsor_qr.jpg"
if (Test-Path -LiteralPath $qrPath) {
    try {
        $qrBytes = [System.IO.File]::ReadAllBytes($qrPath)
        $ms = New-Object System.IO.MemoryStream(, $qrBytes)
        $bmpImg = New-Object System.Windows.Media.Imaging.BitmapImage
        $bmpImg.BeginInit()
        $bmpImg.CacheOption = [System.Windows.Media.Imaging.BitmapCacheOption]::OnLoad
        $bmpImg.StreamSource = $ms
        $bmpImg.EndInit()
        $bmpImg.Freeze()
        $ms.Dispose()
        $controls["ImgSponsorQr"].Source = $bmpImg
        $script:HasSponsorQr = $true
    } catch {}
}

# 底部 GitHub 胶囊交互：点击打开仓库，悬停弹出赞赏码气泡，移走立即消失
$controls["GithubPill"].Add_MouseLeftButtonUp({
    try { Start-Process $script:GithubRepoUrl } catch {}
})
$controls["GithubPill"].Add_MouseEnter({
    if ($script:HasSponsorQr) {
        $controls["SponsorPopover"].Visibility = [System.Windows.Visibility]::Visible
    }
    $controls["GithubPill"].BorderBrush = $bc.ConvertFromString("#BFDBFE")
})
$controls["GithubPill"].Add_MouseLeave({
    $controls["SponsorPopover"].Visibility = [System.Windows.Visibility]::Collapsed
    $controls["GithubPill"].BorderBrush = $bc.ConvertFromString("#E5ECF6")
})
$window.Add_Deactivated({
    $controls["SponsorPopover"].Visibility = [System.Windows.Visibility]::Collapsed
})

# 构建左侧 7 步导航行
$stepTitles = @(
    "选择游戏文件夹",
    "关闭后台程序",
    "卸载 VALORANT",
    "卸载 Riot Client",
    "卸载 Riot Vanguard",
    "清理残留文件夹",
    "完成与恢复入口"
)
$script:NavRows = @()
for ($i = 0; $i -lt $stepTitles.Count; $i++) {
    $rowBorder = New-Object System.Windows.Controls.Border
    $rowBorder.CornerRadius = New-Object System.Windows.CornerRadius(10)
    $rowBorder.Padding = New-Object System.Windows.Thickness(10, 7, 10, 7)
    $rowBorder.Margin = New-Object System.Windows.Thickness(0, 0, 0, 3)

    $sp = New-Object System.Windows.Controls.StackPanel
    $sp.Orientation = [System.Windows.Controls.Orientation]::Horizontal

    $badge = New-Object System.Windows.Controls.Border
    $badge.Width = 22; $badge.Height = 22
    $badge.CornerRadius = New-Object System.Windows.CornerRadius(11)
    $badge.Margin = New-Object System.Windows.Thickness(0, 0, 10, 0)

    $badgeTxt = New-Object System.Windows.Controls.TextBlock
    $badgeTxt.Text = ($i + 1).ToString()
    $badgeTxt.FontSize = 11.5
    $badgeTxt.FontWeight = [System.Windows.FontWeights]::Bold
    $badgeTxt.HorizontalAlignment = [System.Windows.HorizontalAlignment]::Center
    $badgeTxt.VerticalAlignment = [System.Windows.VerticalAlignment]::Center
    $badge.Child = $badgeTxt

    $titleTxt = New-Object System.Windows.Controls.TextBlock
    $titleTxt.Text = $stepTitles[$i]
    $titleTxt.FontSize = 13
    $titleTxt.VerticalAlignment = [System.Windows.VerticalAlignment]::Center

    [void]$sp.Children.Add($badge)
    [void]$sp.Children.Add($titleTxt)
    $rowBorder.Child = $sp
    [void]$controls["StepsNavPanel"].Children.Add($rowBorder)

    $script:NavRows += [PSCustomObject]@{
        Border   = $rowBorder
        Badge    = $badge
        BadgeTxt = $badgeTxt
        TitleTxt = $titleTxt
        Number   = ($i + 1)
    }
}

# ==============================================================================
# 第 1 页逻辑：自动检测 + 文件夹浏览选择 + 实时安全体检
# ==============================================================================
function Update-FolderSafetyBadge {
    param([string]$Path, $BadgeControl)
    if ([string]::IsNullOrWhiteSpace($Path)) {
        $BadgeControl.Text = "未填写（没关系！卸载软件本身不需要这一项，最后一步也可以直接跳过。）"
        $BadgeControl.Foreground = $brTextMuted
        return
    }
    $check = Test-PathSafety -Path $Path -Category "InstallDir"
    if (-not $check.Exists) {
        $BadgeControl.Text = "提示：目前找不到这个文件夹（可能已经卸载或路径填错了），不影响卸载步骤。"
        $BadgeControl.Foreground = $brWarn
    } elseif ($check.IsSafe) {
        $sz = Get-FolderSizeMB -Path $Path
        $BadgeControl.Text = "✓ 安全体检通过：文件夹约 $sz MB，未发现其他第三方软件，后续清理安全可控。"
        $BadgeControl.Foreground = $brSuccess
    } else {
        $BadgeControl.Text = "⚠ 安全保护提醒：$($check.Reasons -join ' ')"
        $BadgeControl.Foreground = $brDanger
    }
}

$controls["BtnBrowseVal"].Add_Click({
    $dlg = New-Object System.Windows.Forms.FolderBrowserDialog
    $dlg.Description = "请选择您电脑上的 VALORANT 文件夹（例如 C:\Riot Games\VALORANT）"
    $dlg.ShowNewFolderButton = $false
    if (-not [string]::IsNullOrWhiteSpace($controls["TxtValDir"].Text) -and (Test-Path -LiteralPath $controls["TxtValDir"].Text)) {
        $dlg.SelectedPath = $controls["TxtValDir"].Text
    }
    if ($dlg.ShowDialog() -eq [System.Windows.Forms.DialogResult]::OK) {
        $controls["TxtValDir"].Text = $dlg.SelectedPath
    }
})

$controls["BtnBrowseRiot"].Add_Click({
    $dlg = New-Object System.Windows.Forms.FolderBrowserDialog
    $dlg.Description = "请选择您电脑上的 Riot Client 文件夹（例如 C:\Riot Games\Riot Client）"
    $dlg.ShowNewFolderButton = $false
    if (-not [string]::IsNullOrWhiteSpace($controls["TxtRiotDir"].Text) -and (Test-Path -LiteralPath $controls["TxtRiotDir"].Text)) {
        $dlg.SelectedPath = $controls["TxtRiotDir"].Text
    }
    if ($dlg.ShowDialog() -eq [System.Windows.Forms.DialogResult]::OK) {
        $controls["TxtRiotDir"].Text = $dlg.SelectedPath
    }
})

$controls["TxtValDir"].Add_TextChanged({
    $script:State.SelectedValorantDir = $controls["TxtValDir"].Text.Trim()
    Update-FolderSafetyBadge -Path $script:State.SelectedValorantDir -BadgeControl $controls["TxtValSafety"]
})
$controls["TxtRiotDir"].Add_TextChanged({
    $script:State.SelectedRiotDir = $controls["TxtRiotDir"].Text.Trim()
    Update-FolderSafetyBadge -Path $script:State.SelectedRiotDir -BadgeControl $controls["TxtRiotSafety"]
})

function Refresh-Page1Detection {
    $apps = Get-InstalledApps
    $valEntry  = @($apps | Where-Object { $_.DisplayName -eq "VALORANT" -or $_.PSChildName -match "^Riot Game valorant" }) | Select-Object -First 1
    $riotEntry = @($apps | Where-Object { $_.DisplayName -eq "Riot Client" -or $_.PSChildName -match "^Riot Game Riot_Client" }) | Select-Object -First 1
    $vgEntry   = @($apps | Where-Object { $_.DisplayName -eq "Riot Vanguard" }) | Select-Object -First 1
    $others    = @($apps | Where-Object {
        $_.PSChildName -match "^Riot Game " -and $_.DisplayName -ne "VALORANT" -and $_.DisplayName -ne "Riot Client" -and $_.PSChildName -notmatch "^Riot Game (valorant|Riot_Client)"
    })

    $lines = @()
    $lines += if ($valEntry)  { "• VALORANT（无畏契约）：已安装" } else { "• VALORANT（无畏契约）：未检测到已安装" }
    $lines += if ($riotEntry) { "• Riot Client（拳头客户端）：已安装" } else { "• Riot Client（拳头客户端）：未检测到已安装" }
    $lines += if ($vgEntry -or (Test-Path -LiteralPath "C:\Program Files\Riot Vanguard\installer.exe")) { "• Riot Vanguard（反作弊）：已安装（将在第 5 步一并卸载）" } else { "• Riot Vanguard（反作弊）：未检测到" }
    if ($others.Count -gt 0) {
        $oNames = ($others | ForEach-Object { $_.DisplayName }) -join "、"
        $lines += "• 注意：还检测到其他拳头游戏（$oNames），若不卸载它们，第 4 步拳头客户端可能会拒绝卸载。"
    }
    $controls["TxtDetectSummary"].Text = ($lines -join "`r`n")

    if ([string]::IsNullOrWhiteSpace($controls["TxtValDir"].Text)) {
        $autoVal = Get-EntryInstallDir -AppEntry $valEntry
        if (-not $autoVal -and (Test-Path -LiteralPath "C:\Riot Games\VALORANT")) { $autoVal = "C:\Riot Games\VALORANT" }
        $controls["TxtValDir"].Text = $autoVal
    }
    if ([string]::IsNullOrWhiteSpace($controls["TxtRiotDir"].Text)) {
        $autoRiot = Get-EntryInstallDir -AppEntry $riotEntry
        if (-not $autoRiot -and (Test-Path -LiteralPath "C:\Riot Games\Riot Client")) { $autoRiot = "C:\Riot Games\Riot Client" }
        $controls["TxtRiotDir"].Text = $autoRiot
    }
    Update-FolderSafetyBadge -Path $controls["TxtValDir"].Text -BadgeControl $controls["TxtValSafety"]
    Update-FolderSafetyBadge -Path $controls["TxtRiotDir"].Text -BadgeControl $controls["TxtRiotSafety"]
}

# ==============================================================================
# 第 2 页逻辑：一键关闭后台程序
# ==============================================================================
function Refresh-Page2Processes {
    $controls["ListProcs"].Items.Clear()
    $running = Get-RunningRiotSummary
    if ($running.Count -eq 0) {
        [void]$controls["ListProcs"].Items.Add("✓ 目前没有正在运行的 Riot Client / VALORANT / Vanguard 托盘程序。")
        $controls["TxtP2Status"].Text = "✓ 后台已经很干净，可以直接点击右下角「下一步」卸载 VALORANT！"
        $controls["TxtP2Status"].Foreground = $brSuccess
        $script:State.Step2Done = $true
    } else {
        foreach ($r in $running) {
            [void]$controls["ListProcs"].Items.Add("● 正在运行：$($r.Friendly)")
        }
        $controls["TxtP2Status"].Text = "检测到 $($running.Count) 个后台程序正在运行，请点击上方蓝色按钮一键关闭。"
        $controls["TxtP2Status"].Foreground = $brWarn
    }
}

$controls["BtnRefreshProc"].Add_Click({ Refresh-Page2Processes })
$controls["BtnKillProcs"].Add_Click({
    $controls["BtnKillProcs"].IsEnabled = $false
    $controls["TxtP2Status"].Text = "正在帮你关闭后台程序，请稍候 2 秒..."
    $controls["TxtP2Status"].Foreground = $brBrand
    $window.Dispatcher.Invoke([Action]{}, [System.Windows.Threading.DispatcherPriority]::Background)

    $null = Stop-RiotAndVanguardProcesses -StopVgcService
    Refresh-Page2Processes
    $controls["BtnKillProcs"].IsEnabled = $true
})

# ==============================================================================
# 通用非阻塞官方卸载引导引擎（全部状态保存在 $script:UninstallCtx，彻底避免局部作用域失效导致闪退）
# ==============================================================================
$script:UninstallCtx = $null

function Stop-GuidedUninstallWait {
    param(
        [bool]$Success,
        [string]$SummaryText
    )
    $ctx = $script:UninstallCtx
    if (-not $ctx) { return }
    $script:UninstallCtx = $null

    try {
        if ($ctx.Timer) { $ctx.Timer.Stop() }
    } catch {}
    $script:State.ActiveTimer = $null

    try {
        if ($ctx.ProgressBar)      { $ctx.ProgressBar.Visibility = [System.Windows.Visibility]::Collapsed }
        if ($ctx.CancelWaitButton) { $ctx.CancelWaitButton.Visibility = [System.Windows.Visibility]::Collapsed }
        if ($ctx.ActionButton)     { $ctx.ActionButton.IsEnabled = $true }
        $controls["BtnBack"].IsEnabled = $true
        $controls["BtnNext"].IsEnabled = $true
        $controls["BtnSkip"].IsEnabled = $true
    } catch {}

    if ($ctx.OnFinished) {
        try {
            & $ctx.OnFinished $Success $SummaryText
        } catch {
            Write-AppLog "OnFinished callback error: $($_.Exception.Message)"
        }
    }
}

function Start-GuidedUninstall {
    param(
        $AppEntry,
        [string]$FriendlyLabel,
        $StatusControl,
        $ProgressBar,
        $ActionButton,
        $CancelWaitButton,
        [scriptblock]$OnFinished
    )

    # 若之前有未结束的等待，先安全停止
    if ($script:UninstallCtx) {
        Stop-GuidedUninstallWait -Success $false -SummaryText "已切换新操作"
    }

    $parsed = Split-UninstallCommand -CommandLine $AppEntry.UninstallString
    if (-not $parsed -or -not (Test-Path -LiteralPath $parsed.FilePath)) {
        $res = [System.Windows.MessageBox]::Show(
            "找不到 $FriendlyLabel 的官方卸载程序（通常因为之前手动删过游戏文件夹，但系统软件列表记录还留着）。`r`n`r`n是否先自动备份，再帮您把系统软件列表里这条失效记录清理掉？",
            "发现失效的卸载记录",
            [System.Windows.MessageBoxButton]::YesNo,
            [System.Windows.MessageBoxImage]::Question
        )
        if ($res -eq [System.Windows.MessageBoxResult]::Yes) {
            if (Backup-AndRemoveOrphanedEntry -AppEntry $AppEntry) {
                $StatusControl.Text = "✓ 已备份并清理掉这条失效的 $FriendlyLabel 记录，请点击「下一步」继续！"
                $StatusControl.Foreground = $brSuccess
                if ($OnFinished) { & $OnFinished $true "已清理失效记录" }
            } else {
                $StatusControl.Text = "未能清理该记录，您也可以直接点「跳过此步」继续。"
                $StatusControl.Foreground = $brDanger
            }
        }
        return
    }

    try {
        if ([string]::IsNullOrWhiteSpace($parsed.Arguments)) {
            $proc = Start-Process -FilePath $parsed.FilePath -PassThru -ErrorAction Stop
        } else {
            $proc = Start-Process -FilePath $parsed.FilePath -ArgumentList $parsed.Arguments -PassThru -ErrorAction Stop
        }
    } catch {
        $StatusControl.Text = "启动 $FriendlyLabel 卸载程序失败：$($_.Exception.Message)"
        $StatusControl.Foreground = $brDanger
        return
    }

    Write-AppLog "Started guided uninstall for $FriendlyLabel : $($parsed.FilePath) $($parsed.Arguments)"

    $ActionButton.IsEnabled = $false
    $controls["BtnBack"].IsEnabled = $false
    $controls["BtnNext"].IsEnabled = $false
    $controls["BtnSkip"].IsEnabled = $false
    $CancelWaitButton.Visibility = [System.Windows.Visibility]::Visible
    $ProgressBar.Visibility = [System.Windows.Visibility]::Visible

    $timer = New-Object System.Windows.Threading.DispatcherTimer
    $timer.Interval = [TimeSpan]::FromMilliseconds(1500)
    $script:State.ActiveTimer = $timer

    $script:UninstallCtx = @{
        Timer            = $timer
        StartTime        = Get-Date
        Proc             = $proc
        EntryPath        = $AppEntry.PSPath
        IdleTicks        = 0
        BroughtHandles   = New-Object 'System.Collections.Generic.HashSet[Int64]'
        Label            = $FriendlyLabel
        StatusControl    = $StatusControl
        ProgressBar      = $ProgressBar
        ActionButton     = $ActionButton
        CancelWaitButton = $CancelWaitButton
        OnFinished       = $OnFinished
    }

    $timer.Add_Tick({
        try {
            $ctx = $script:UninstallCtx
            if (-not $ctx) { return }

            $elapsed = [int]((Get-Date) - $ctx.StartTime).TotalSeconds

            if (-not (Test-Path -LiteralPath $ctx.EntryPath)) {
                $ctx.StatusControl.Text = "✓ 太棒了！$($ctx.Label) 已经卸载完成！请点击右下角「下一步」继续。"
                $ctx.StatusControl.Foreground = $brSuccess
                Stop-GuidedUninstallWait -Success $true -SummaryText "卸载成功"
                return
            }

            $uiProcs = @()
            if ($ctx.Proc -and -not $ctx.Proc.HasExited) { $uiProcs += $ctx.Proc }
            $uiProcs += @(Get-Process -Name "RiotClientUx", "RiotClientServices", "installer" -ErrorAction SilentlyContinue)
            foreach ($up in $uiProcs) {
                try {
                    $up.Refresh()
                    $hVal = $up.MainWindowHandle.ToInt64()
                    if ($hVal -ne 0 -and $ctx.BroughtHandles.Add($hVal)) {
                        Bring-ProcessWindowToFront -Process $up
                    }
                } catch {}
            }

            $mainExited = (-not $ctx.Proc) -or $ctx.Proc.HasExited
            $helpers = @(Get-Process -Name "RiotClientServices", "RiotClientUx", "RiotClientUxRender" -ErrorAction SilentlyContinue)
            if ($ctx.Label -eq "Riot Vanguard") {
                $helpers += @(Get-Process -Name "installer" -ErrorAction SilentlyContinue)
            }

            if ($mainExited -and $helpers.Count -eq 0) {
                $ctx.IdleTicks++
                if ($ctx.IdleTicks -ge 3) {
                    $ctx.StatusControl.Text = "⚠ 官方卸载窗口已关闭，但系统里仍能看到 $($ctx.Label)（可能刚才点了取消，或仍有其他拳头游戏未卸载）。您可以重试或点击「跳过此步」。"
                    $ctx.StatusControl.Foreground = $brWarn
                    Stop-GuidedUninstallWait -Success $false -SummaryText "未完成（已退出）"
                    return
                }
            } else {
                $ctx.IdleTicks = 0
            }

            if ($elapsed -ge 240) {
                $ctx.StatusControl.Text = "⚠ 等待已超过 4 分钟。如果您在任务栏看到了卸载窗口，请在里面完成确认后再点「下一步」。"
                $ctx.StatusControl.Foreground = $brWarn
                Stop-GuidedUninstallWait -Success $false -SummaryText "等待超时"
                return
            }

            $ctx.StatusControl.Text = "正在等待 $($ctx.Label) 官方卸载完成（已等待 ${elapsed} 秒）...`r`n温馨提示：如桌面上弹出确认框请点击「是 / 卸载」；如果没看见弹窗，请瞄一眼电脑最下面的任务栏。"
            $ctx.StatusControl.Foreground = $brBrand
        } catch {
            Write-AppLog "Uninstall timer tick error: $($_.Exception.Message)"
        }
    })

    $StatusControl.Text = "正在启动 $($FriendlyLabel) 官方卸载程序，请稍候..."
    $StatusControl.Foreground = $brBrand
    $timer.Start()
}

# ==============================================================================
# 第 3 页逻辑：卸载 VALORANT
# ==============================================================================
$script:CurrentValEntry = $null
function Refresh-Page3Valorant {
    $apps = Get-InstalledApps
    $script:CurrentValEntry = @($apps | Where-Object { $_.DisplayName -eq "VALORANT" -or $_.PSChildName -match "^Riot Game valorant" }) | Select-Object -First 1
    if (-not $script:CurrentValEntry) {
        $controls["BtnUninstVal"].IsEnabled = $false
        $controls["TxtP3Status"].Text = "✓ 未在电脑上检测到 VALORANT（可能已卸载干净或原本未安装）。`r`n请直接点击右下角「下一步」继续卸载 Riot Client！"
        $controls["TxtP3Status"].Foreground = $brSuccess
        if ($script:State.Step3Result -eq "未执行") { $script:State.Step3Result = "未安装 / 已卸载" }
    } else {
        $controls["BtnUninstVal"].IsEnabled = $true
        $controls["TxtP3Status"].Text = "已找到 VALORANT，请点击上方蓝色按钮开始卸载。"
        $controls["TxtP3Status"].Foreground = $brTextDark
    }
}

$controls["BtnCancelValWait"].Add_Click({
    Stop-GuidedUninstallWait -Success $false -SummaryText "用户手动停止等待"
    $controls["TxtP3Status"].Text = "已停止等待。您可以重新点击卸载，或者点击右下角「下一步」。"
    $controls["TxtP3Status"].Foreground = $brWarn
})

$controls["BtnUninstVal"].Add_Click({
    if (-not $script:CurrentValEntry) { Refresh-Page3Valorant; return }
    Start-GuidedUninstall -AppEntry $script:CurrentValEntry -FriendlyLabel "VALORANT" `
        -StatusControl $controls["TxtP3Status"] -ProgressBar $controls["PbVal"] `
        -ActionButton $controls["BtnUninstVal"] -CancelWaitButton $controls["BtnCancelValWait"] `
        -OnFinished { param($ok, $summary); $script:State.Step3Result = $summary; if ($ok) { Refresh-Page3Valorant } }
})

# ==============================================================================
# 第 4 页逻辑：卸载 Riot Client
# ==============================================================================
$script:CurrentRiotEntry = $null
function Refresh-Page4Riot {
    $apps = Get-InstalledApps
    $script:CurrentRiotEntry = @($apps | Where-Object { $_.DisplayName -eq "Riot Client" -or $_.PSChildName -match "^Riot Game Riot_Client" }) | Select-Object -First 1
    $others = @($apps | Where-Object {
        $_.PSChildName -match "^Riot Game " -and $_.DisplayName -ne "VALORANT" -and $_.DisplayName -ne "Riot Client" -and $_.PSChildName -notmatch "^Riot Game (valorant|Riot_Client)"
    })

    if (-not $script:CurrentRiotEntry) {
        $controls["BtnUninstRiot"].IsEnabled = $false
        $controls["TxtP4Status"].Text = "✓ Riot Client 已卸载干净（或原本未安装）！`r`n请点击右下角「下一步」继续卸载 Riot Vanguard 反作弊。"
        $controls["TxtP4Status"].Foreground = $brSuccess
        if ($script:State.Step4Result -eq "未执行") { $script:State.Step4Result = "未安装 / 已卸载" }
    } else {
        $controls["BtnUninstRiot"].IsEnabled = $true
        if ($others.Count -gt 0) {
            $oNames = ($others | ForEach-Object { $_.DisplayName }) -join "、"
            $controls["TxtP4Status"].Text = "⚠ 提醒：电脑上还有其他拳头游戏（$oNames），官方卸载器可能会阻止卸载 Riot Client。建议先卸载它们再继续。"
            $controls["TxtP4Status"].Foreground = $brWarn
        } else {
            $controls["TxtP4Status"].Text = "已找到 Riot Client，请点击上方蓝色按钮一键卸载。"
            $controls["TxtP4Status"].Foreground = $brTextDark
        }
    }
}

$controls["BtnCancelRiotWait"].Add_Click({
    Stop-GuidedUninstallWait -Success $false -SummaryText "用户手动停止等待"
    $controls["TxtP4Status"].Text = "已停止等待。您可以重新点击卸载，或者点击右下角「下一步」。"
    $controls["TxtP4Status"].Foreground = $brWarn
})

$controls["BtnUninstRiot"].Add_Click({
    $controls["TxtP4Status"].Text = "正在再次关闭残留后台进程，请稍候..."
    $controls["TxtP4Status"].Foreground = $brBrand
    $window.Dispatcher.Invoke([Action]{}, [System.Windows.Threading.DispatcherPriority]::Background)
    $null = Stop-RiotAndVanguardProcesses -StopVgcService
    Refresh-Page4Riot
    if (-not $script:CurrentRiotEntry) { return }

    Start-GuidedUninstall -AppEntry $script:CurrentRiotEntry -FriendlyLabel "Riot Client" `
        -StatusControl $controls["TxtP4Status"] -ProgressBar $controls["PbRiot"] `
        -ActionButton $controls["BtnUninstRiot"] -CancelWaitButton $controls["BtnCancelRiotWait"] `
        -OnFinished { param($ok, $summary); $script:State.Step4Result = $summary; if ($ok) { Refresh-Page4Riot } }
})

# ==============================================================================
# 第 5 页逻辑：卸载 Riot Vanguard（反作弊）
# ==============================================================================
$script:CurrentVgEntry = $null
$script:VanguardInstallerPath = "C:\Program Files\Riot Vanguard\installer.exe"

function Refresh-Page5Vanguard {
    $apps = Get-InstalledApps
    $script:CurrentVgEntry = @($apps | Where-Object { $_.DisplayName -eq "Riot Vanguard" }) | Select-Object -First 1
    $hasExe = Test-Path -LiteralPath $script:VanguardInstallerPath

    if (-not $script:CurrentVgEntry -and -not $hasExe) {
        $controls["BtnUninstVg"].IsEnabled = $false
        $controls["TxtP5VgStatus"].Text = "✓ 未在电脑上检测到 Riot Vanguard（可能已卸载干净或原本未安装）。`r`n请直接点击右下角「下一步」检查残留文件夹！"
        $controls["TxtP5VgStatus"].Foreground = $brSuccess
        if ($script:State.VanguardResult -eq "未执行") { $script:State.VanguardResult = "未安装 / 已卸载" }
    } else {
        $controls["BtnUninstVg"].IsEnabled = $true
        $controls["TxtP5VgStatus"].Text = "已检测到 Riot Vanguard 反作弊程序，请点击上方蓝色按钮停止服务并一并卸载。"
        $controls["TxtP5VgStatus"].Foreground = $brTextDark
    }
}

$controls["BtnCancelVgWait"].Add_Click({
    Stop-GuidedUninstallWait -Success $false -SummaryText "用户手动停止等待"
    $controls["TxtP5VgStatus"].Text = "已停止等待。您可以重新点击卸载，或者点击右下角「下一步」。"
    $controls["TxtP5VgStatus"].Foreground = $brWarn
})

$controls["BtnUninstVg"].Add_Click({
    $controls["TxtP5VgStatus"].Text = "正在停止 Vanguard 托盘与服务 (vgc / vgk)，请稍候..."
    $controls["TxtP5VgStatus"].Foreground = $brBrand
    $window.Dispatcher.Invoke([Action]{}, [System.Windows.Threading.DispatcherPriority]::Background)

    $null = Stop-RiotAndVanguardProcesses -StopVgcService
    try {
        $null = & sc.exe stop vgc 2>&1
        $null = & sc.exe stop vgk 2>&1
        Start-Sleep -Seconds 1
    } catch {}

    Refresh-Page5Vanguard
    if ($script:CurrentVgEntry) {
        Start-GuidedUninstall -AppEntry $script:CurrentVgEntry -FriendlyLabel "Riot Vanguard" `
            -StatusControl $controls["TxtP5VgStatus"] -ProgressBar $controls["PbVg"] `
            -ActionButton $controls["BtnUninstVg"] -CancelWaitButton $controls["BtnCancelVgWait"] `
            -OnFinished {
                param($ok, $summary)
                $script:State.VanguardResult = if ($ok) { "卸载成功（建议稍后重启释放驱动）" } else { $summary }
                Refresh-Page5Vanguard
            }
    } elseif (Test-Path -LiteralPath $script:VanguardInstallerPath) {
        try {
            $pVg = Start-Process -FilePath $script:VanguardInstallerPath -ArgumentList "--uninstall" -PassThru -ErrorAction Stop
            $controls["TxtP5VgStatus"].Text = "已启动 Riot Vanguard 官方卸载程序，请在弹出的窗口中点击确认并等待完成..."
            $controls["TxtP5VgStatus"].Foreground = $brBrand
            $script:State.VanguardResult = "已执行卸载程序"
            Write-AppLog "Started fallback Vanguard installer.exe --uninstall (PID $($pVg.Id))"
        } catch {
            $controls["TxtP5VgStatus"].Text = "启动 Vanguard 卸载程序失败：$($_.Exception.Message)"
            $controls["TxtP5VgStatus"].Foreground = $brDanger
        }
    }
})

# ==============================================================================
# 第 6 页逻辑：检查与清理残留文件夹
# ==============================================================================
$script:Page6CheckItems = New-Object System.Collections.ArrayList

function Refresh-Page6Folders {
    $controls["P6ListHost"].Children.Clear()
    $script:Page6CheckItems.Clear()

    $candidates = @()
    if (-not [string]::IsNullOrWhiteSpace($script:State.SelectedValorantDir)) {
        $candidates += [PSCustomObject]@{ Label = "VALORANT 安装文件夹"; Path = $script:State.SelectedValorantDir; Category = "InstallDir" }
    }
    if (-not [string]::IsNullOrWhiteSpace($script:State.SelectedRiotDir)) {
        $candidates += [PSCustomObject]@{ Label = "Riot Client 安装文件夹"; Path = $script:State.SelectedRiotDir; Category = "InstallDir" }
    }
    foreach ($def in @("C:\Riot Games\VALORANT", "C:\Riot Games\Riot Client", "C:\Program Files\Riot Vanguard")) {
        $lbl = if ($def -match "Vanguard") { "Riot Vanguard 残留目录" } else { "默认残留目录" }
        $candidates += [PSCustomObject]@{ Label = $lbl; Path = $def; Category = "InstallDir" }
    }
    $candidates += [PSCustomObject]@{ Label = "本地配置缓存 (LocalAppData)"; Path = (Join-Path $env:LOCALAPPDATA "Riot Games"); Category = "CacheDir" }
    $candidates += [PSCustomObject]@{ Label = "公共日志缓存 (ProgramData)"; Path = (Join-Path $env:PROGRAMDATA "Riot Games"); Category = "CacheDir" }

    $seen = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
    $existingItems = @()
    foreach ($c in $candidates) {
        if (-not [string]::IsNullOrWhiteSpace($c.Path) -and (Test-Path -LiteralPath $c.Path)) {
            $norm = [System.IO.Path]::GetFullPath($c.Path).TrimEnd('\')
            if ($seen.Add($norm)) {
                $existingItems += [PSCustomObject]@{ Label = $c.Label; Path = $norm; Category = $c.Category }
            }
        }
    }

    if ($existingItems.Count -eq 0) {
        $emptyTxt = New-Object System.Windows.Controls.TextBlock
        $emptyTxt.Text = "✓ 未检测到 VALORANT、Riot Client 或 Riot Vanguard 的残留文件夹，请直接点击右下角「下一步」查看汇总报告！"
        $emptyTxt.FontSize = 13.5
        $emptyTxt.FontWeight = [System.Windows.FontWeights]::SemiBold
        $emptyTxt.Foreground = $brSuccess
        $emptyTxt.TextWrapping = [System.Windows.TextWrapping]::Wrap
        $emptyTxt.Margin = New-Object System.Windows.Thickness(10, 14, 10, 14)
        [void]$controls["P6ListHost"].Children.Add($emptyTxt)
        $controls["BtnCleanChecked"].IsEnabled = $false
        $controls["TxtP6Status"].Text = "无需清理残留文件夹。"
        return
    }

    $controls["BtnCleanChecked"].IsEnabled = $true
    $controls["TxtP6Status"].Text = "请先点「打开看一眼」核对文件夹内容，确认无重要文件再打勾清理（默认均不勾选）。"

    foreach ($item in $existingItems) {
        $safety = Test-PathSafety -Path $item.Path -Category $item.Category
        $sz = Get-FolderSizeMB -Path $item.Path

        $card = New-Object System.Windows.Controls.Border
        $card.Background = $brWhite
        $card.BorderBrush = $bc.ConvertFromString("#E5ECF6")
        $card.BorderThickness = New-Object System.Windows.Thickness(1)
        $card.CornerRadius = New-Object System.Windows.CornerRadius(10)
        $card.Padding = New-Object System.Windows.Thickness(12, 10, 12, 10)
        $card.Margin = New-Object System.Windows.Thickness(2, 3, 2, 5)

        $grid = New-Object System.Windows.Controls.Grid
        $c1 = New-Object System.Windows.Controls.ColumnDefinition; $c1.Width = New-Object System.Windows.GridLength(1, [System.Windows.GridUnitType]::Star)
        $c2 = New-Object System.Windows.Controls.ColumnDefinition; $c2.Width = [System.Windows.GridLength]::Auto
        $grid.ColumnDefinitions.Add($c1); $grid.ColumnDefinitions.Add($c2)

        $leftSp = New-Object System.Windows.Controls.StackPanel
        $chk = New-Object System.Windows.Controls.CheckBox
        $chk.Content = "$($item.Label)（约 $sz MB）"
        $chk.FontSize = 13
        $chk.FontWeight = [System.Windows.FontWeights]::SemiBold
        $chk.Foreground = $brTextDark
        $chk.IsChecked = $false
        $chk.IsEnabled = $safety.IsSafe
        [void]$leftSp.Children.Add($chk)

        $pathTb = New-Object System.Windows.Controls.TextBlock
        $pathTb.Text = "位置：$($item.Path)"
        $pathTb.FontSize = 11.5
        $pathTb.Foreground = $brTextMuted
        $pathTb.Margin = New-Object System.Windows.Thickness(20, 3, 0, 2)
        [void]$leftSp.Children.Add($pathTb)

        $safeTb = New-Object System.Windows.Controls.TextBlock
        $safeTb.FontSize = 11.5
        $safeTb.TextWrapping = [System.Windows.TextWrapping]::Wrap
        $safeTb.Margin = New-Object System.Windows.Thickness(20, 0, 0, 0)
        if ($safety.IsSafe) {
            $safeTb.Text = "✓ 自动扫描未发现其他第三方程序，请自行核对后再决定是否勾选"
            $safeTb.Foreground = $brSuccess
        } else {
            $safeTb.Text = "⚠ 已自动拦截（禁止勾选）：$($safety.Reasons -join ' ')"
            $safeTb.Foreground = $brDanger
        }
        [void]$leftSp.Children.Add($safeTb)
        [System.Windows.Controls.Grid]::SetColumn($leftSp, 0)
        [void]$grid.Children.Add($leftSp)

        $btnOpen = New-Object System.Windows.Controls.Button
        $btnOpen.Content = "打开看一眼"
        $btnOpen.Style = $window.FindResource("SecondaryButton")
        $btnOpen.Padding = New-Object System.Windows.Thickness(12, 5, 12, 5)
        $btnOpen.FontSize = 12
        $btnOpen.VerticalAlignment = [System.Windows.VerticalAlignment]::Center
        $btnOpen.Margin = New-Object System.Windows.Thickness(10, 0, 0, 0)
        $btnOpen.Tag = $item.Path
        $btnOpen.Add_Click({
            param($s, $e)
            if (Test-Path -LiteralPath $s.Tag) { Start-Process "explorer.exe" -ArgumentList "`"$($s.Tag)`"" }
        })
        [System.Windows.Controls.Grid]::SetColumn($btnOpen, 1)
        [void]$grid.Children.Add($btnOpen)

        $card.Child = $grid
        [void]$controls["P6ListHost"].Children.Add($card)
        [void]$script:Page6CheckItems.Add([PSCustomObject]@{ CheckBox = $chk; Path = $item.Path; Category = $item.Category })
    }
}

$controls["BtnCleanChecked"].Add_Click({
    $selected = @($script:Page6CheckItems | Where-Object { $_.CheckBox.IsEnabled -and $_.CheckBox.IsChecked })
    if ($selected.Count -eq 0) {
        [System.Windows.MessageBox]::Show(
            "您还没有勾选任何文件夹。`r`n`r`n如果想清理，请先在上方文件夹前面的小方框里打勾；如果不想清理，直接点右下角「跳过，直接完成」即可！",
            "尚未勾选项目",
            [System.Windows.MessageBoxButton]::OK,
            [System.Windows.MessageBoxImage]::Information
        ) | Out-Null
        return
    }

    $mode = if ($controls["RbRecycle"].IsChecked) { "RecycleBin" } else { "Quarantine" }
    $modeName = if ($mode -eq "RecycleBin") { "移入 Windows 回收站" } else { "隔离移动到同盘备份目录" }
    $confirm = [System.Windows.MessageBox]::Show(
        "即将把已勾选的 $($selected.Count) 个文件夹以「$modeName」方式移除。请确认其中不含其他软件或重要资料。`r`n`r`n是否立即执行？",
        "确认清理",
        [System.Windows.MessageBoxButton]::YesNo,
        [System.Windows.MessageBoxImage]::Question
    )
    if ($confirm -ne [System.Windows.MessageBoxResult]::Yes) { return }

    $controls["BtnCleanChecked"].IsEnabled = $false
    $okCnt = 0; $failMsgs = @()
    foreach ($s in $selected) {
        $res = Remove-ItemRecoverably -TargetPath $s.Path -Category $s.Category -Mode $mode
        if ($res.Success) { $okCnt++; $script:State.Step6CleanedCount++ }
        else { $failMsgs += "$($s.Path)：$($res.Message)" }
    }

    if (Test-Path -LiteralPath "C:\Riot Games") {
        $rem = @(Get-ChildItem -LiteralPath "C:\Riot Games" -Force -ErrorAction SilentlyContinue)
        if ($rem.Count -eq 0) {
            try { Remove-Item -LiteralPath "C:\Riot Games" -Force -ErrorAction SilentlyContinue } catch {}
        }
    }

    Refresh-Page6Folders
    if ($failMsgs.Count -eq 0) {
        $controls["TxtP6Status"].Text = "✓ 已移除 $okCnt 个项目！请点击右下角「下一步」查看汇总报告。"
        $controls["TxtP6Status"].Foreground = $brSuccess
    } else {
        $controls["TxtP6Status"].Text = "已移除 $okCnt 项，有 $($failMsgs.Count) 项被占用未能移动（建议重启后手动处理）。"
        $controls["TxtP6Status"].Foreground = $brWarn
        [System.Windows.MessageBox]::Show(
            "以下项目因被系统或窗口占用暂时未能移动（若为 Vanguard 驱动目录，重启电脑后即可删除）：`r`n`r`n" + ($failMsgs -join "`r`n"),
            "部分文件夹被占用",
            [System.Windows.MessageBoxButton]::OK,
            [System.Windows.MessageBoxImage]::Warning
        ) | Out-Null
    }
})

# ==============================================================================
# 第 7 页逻辑：完成报告 + 一键还原入口
# ==============================================================================
$controls["BtnOpenBackupDir"].Add_Click({
    if (Test-Path -LiteralPath $script:SessionBackupDir) {
        Start-Process "explorer.exe" -ArgumentList "`"$($script:SessionBackupDir)`""
    }
})
$controls["BtnOpenLog"].Add_Click({
    if (Test-Path -LiteralPath $script:LogPath) {
        Start-Process "notepad.exe" -ArgumentList "`"$($script:LogPath)`""
    }
})

function Refresh-Page7Summary {
    $lines = @(
        "本次卸载向导执行汇总：",
        "1. 关闭后台程序（Riot Client / Vanguard 托盘）：$(if ($script:State.Step2Done) { '已确认干净' } else { '已跳过' })",
        "2. 卸载 VALORANT（无畏契约）：$($script:State.Step3Result)",
        "3. 卸载 Riot Client（拳头客户端）：$($script:State.Step4Result)",
        "4. 卸载 Riot Vanguard（反作弊）：$($script:State.VanguardResult)",
        "5. 残留文件夹清理：共处理 $($script:State.Step6CleanedCount) 个项目"
    )
    $controls["TxtFinalReport"].Text = ($lines -join "`r`n")

    if ($script:MovedRecords.Count -gt 0 -or $script:RegistryBackups.Count -gt 0) {
        $controls["RestoreCard"].Visibility = [System.Windows.Visibility]::Visible
        $controls["TxtResDesc"].Text = "如需恢复本次隔离移动的文件夹或注册表备份，可双击备份目录内的「一键还原.bat」；确认系统和其他软件正常后再手动删除隔离目录。`r`n备份位置：$($script:SessionBackupDir)"
    } else {
        $controls["RestoreCard"].Visibility = [System.Windows.Visibility]::Collapsed
    }
}

# ==============================================================================
# 步骤切换与导航控制（共 7 步）
# ==============================================================================
function Show-Step {
    param([int]$Step)
    $script:State.CurrentStep = $Step

    for ($s = 1; $s -le 7; $s++) {
        $controls["Page$s"].Visibility = if ($s -eq $Step) { [System.Windows.Visibility]::Visible } else { [System.Windows.Visibility]::Collapsed }
        $nr = $script:NavRows[$s - 1]
        if ($s -lt $Step) {
            $nr.Border.Background = $brTransparent
            $nr.Badge.Background = $brSoftGreen
            $nr.BadgeTxt.Text = "✓"
            $nr.BadgeTxt.Foreground = $brSuccess
            $nr.TitleTxt.Foreground = $brSuccess
            $nr.TitleTxt.FontWeight = [System.Windows.FontWeights]::Medium
        } elseif ($s -eq $Step) {
            $nr.Border.Background = $brSoftBlue
            $nr.Badge.Background = $brBrand
            $nr.BadgeTxt.Text = $nr.Number.ToString()
            $nr.BadgeTxt.Foreground = $brWhite
            $nr.TitleTxt.Foreground = $brBrand
            $nr.TitleTxt.FontWeight = [System.Windows.FontWeights]::Bold
        } else {
            $nr.Border.Background = $brTransparent
            $nr.Badge.Background = $brCanvas
            $nr.BadgeTxt.Text = $nr.Number.ToString()
            $nr.BadgeTxt.Foreground = $brTextMuted
            $nr.TitleTxt.Foreground = $brTextSec
            $nr.TitleTxt.FontWeight = [System.Windows.FontWeights]::Normal
        }
    }

    $controls["BtnBack"].Visibility = if ($Step -gt 1 -and $Step -lt 7) { [System.Windows.Visibility]::Visible } else { [System.Windows.Visibility]::Collapsed }
    $controls["BtnSkip"].Visibility = if ($Step -ge 2 -and $Step -le 6) { [System.Windows.Visibility]::Visible } else { [System.Windows.Visibility]::Collapsed }
    $controls["BtnSkip"].Content = if ($Step -eq 6) { "跳过，直接完成" } else { "跳过此步" }

    switch ($Step) {
        1 { Refresh-Page1Detection;  $controls["BtnNext"].Content = "开始第 2 步：关闭后台 →"; $controls["TxtFooterNote"].Text = "第 1 / 7 步 · 确认游戏文件夹" }
        2 { Refresh-Page2Processes;  $controls["BtnNext"].Content = "下一步：卸载 VALORANT →"; $controls["TxtFooterNote"].Text = "第 2 / 7 步 · 关闭后台程序" }
        3 { Refresh-Page3Valorant;   $controls["BtnNext"].Content = "下一步：卸载 Riot Client →"; $controls["TxtFooterNote"].Text = "第 3 / 7 步 · 卸载无畏契约" }
        4 { Refresh-Page4Riot;       $controls["BtnNext"].Content = "下一步：卸载 Vanguard →"; $controls["TxtFooterNote"].Text = "第 4 / 7 步 · 卸载拳头客户端" }
        5 { Refresh-Page5Vanguard;   $controls["BtnNext"].Content = "下一步：检查残留文件夹 →"; $controls["TxtFooterNote"].Text = "第 5 / 7 步 · 卸载反作弊驱动" }
        6 { Refresh-Page6Folders;    $controls["BtnNext"].Content = "下一步：查看汇总报告 →"; $controls["TxtFooterNote"].Text = "第 6 / 7 步 · 可选残留清理" }
        7 { Refresh-Page7Summary;    $controls["BtnNext"].Content = "完成并关闭"; $controls["TxtFooterNote"].Text = "全部步骤已完成" }
    }
}

$controls["BtnBack"].Add_Click({ if ($script:State.CurrentStep -gt 1) { Show-Step ($script:State.CurrentStep - 1) } })
$controls["BtnSkip"].Add_Click({ if ($script:State.CurrentStep -lt 7) { Show-Step ($script:State.CurrentStep + 1) } })
$controls["BtnNext"].Add_Click({
    if ($script:State.CurrentStep -lt 7) { Show-Step ($script:State.CurrentStep + 1) }
    else { $window.Close() }
})

$window.Add_Closing({
    if ($script:State.ActiveTimer) {
        try { $script:State.ActiveTimer.Stop() } catch {}
    }
})

Show-Step 1

# 截图导出模式（高分矢量渲染 7 个核心功能页面）
if (-not [string]::IsNullOrWhiteSpace($CaptureScreenshots)) {
    if (-not (Test-Path -LiteralPath $CaptureScreenshots)) {
        New-Item -ItemType Directory -Path $CaptureScreenshots -Force | Out-Null
    }
    $window.WindowStartupLocation = [System.Windows.WindowStartupLocation]::Manual
    $window.Left = -32000
    $window.Top = -32000
    $window.ShowInTaskbar = $false
    $window.Show()

    $flushUi = {
        $window.UpdateLayout()
        $window.Dispatcher.Invoke([Action]{}, [System.Windows.Threading.DispatcherPriority]::Render)
    }

    $rootEl = $controls["RootGrid"]
    for ($stepIdx = 1; $stepIdx -le 7; $stepIdx++) {
        Show-Step $stepIdx
        $controls["SponsorPopover"].Visibility = [System.Windows.Visibility]::Collapsed
        & $flushUi

        $w = [int][Math]::Ceiling($rootEl.ActualWidth)
        $h = [int][Math]::Ceiling($rootEl.ActualHeight)
        if ($w -le 0) { $w = 964 }; if ($h -le 0) { $h = 661 }
        $rtb = New-Object System.Windows.Media.Imaging.RenderTargetBitmap($w, $h, 96, 96, [System.Windows.Media.PixelFormats]::Pbgra32)
        $rtb.Render($rootEl)
        $enc = New-Object System.Windows.Media.Imaging.PngBitmapEncoder
        $enc.Frames.Add([System.Windows.Media.Imaging.BitmapFrame]::Create($rtb))
        $outPng = Join-Path $CaptureScreenshots "step$stepIdx.png"
        $fs = [System.IO.File]::Open($outPng, [System.IO.FileMode]::Create)
        $enc.Save($fs)
        $fs.Close()
    }

    $window.Close()
    Write-Output "WPF SCREENSHOTS CAPTURED to $CaptureScreenshots"
    exit 0
}

# 自动化无阻塞自检模式（含真实 DispatcherTimer 卸载轮询回归测试）
if ($SelfTest) {
    if (-not $script:HasSponsorQr) {
        Write-Error "Sponsor QR image failed to load from: $qrPath"
        exit 1
    }
    $controls["SponsorPopover"].Visibility = [System.Windows.Visibility]::Visible
    $controls["SponsorPopover"].Visibility = [System.Windows.Visibility]::Collapsed
    for ($stepIdx = 1; $stepIdx -le 7; $stepIdx++) {
        Show-Step $stepIdx
    }

    # 回归测试：真实运行一次 Start-GuidedUninstall + DispatcherTimer 轮询，验证窗口绝不崩溃或关闭
    $script:TimerTestDone = $false
    $script:TimerTestSummary = ""
    $fakeEntry = [PSCustomObject]@{
        DisplayName     = "MockApp"
        UninstallString = '"C:\Windows\System32\cmd.exe" /c exit 0'
        PSPath          = "HKCU:\Software\NonExistent_MockUninstall_Key_For_SelfTest"
    }
    $window.WindowStartupLocation = [System.Windows.WindowStartupLocation]::Manual
    $window.Left = -32000; $window.Top = -32000; $window.ShowInTaskbar = $false
    $window.Show()

    Start-GuidedUninstall -AppEntry $fakeEntry -FriendlyLabel "MockApp" `
        -StatusControl $controls["TxtP3Status"] -ProgressBar $controls["PbVal"] `
        -ActionButton $controls["BtnUninstVal"] -CancelWaitButton $controls["BtnCancelValWait"] `
        -OnFinished { param($ok, $sum); $script:TimerTestDone = $ok; $script:TimerTestSummary = $sum }

    $frame = New-Object System.Windows.Threading.DispatcherFrame
    $guardTimer = New-Object System.Windows.Threading.DispatcherTimer
    $guardTimer.Interval = [TimeSpan]::FromMilliseconds(2200)
    $guardTimer.Add_Tick({ $guardTimer.Stop(); $frame.Continue = $false })
    $guardTimer.Start()
    [System.Windows.Threading.Dispatcher]::PushFrame($frame)
    $window.Close()

    if (-not $script:TimerTestDone) {
        Write-Error "DispatcherTimer uninstall regression test FAILED (TimerTestDone=$($script:TimerTestDone), Summary=$($script:TimerTestSummary))"
        exit 1
    }
    Write-Output "WPF GUI SELF-TEST PASSED (All 7 wizard steps + live DispatcherTimer uninstall callback verified: $($script:TimerTestSummary))"
    exit 0
}

[void]$window.ShowDialog()
