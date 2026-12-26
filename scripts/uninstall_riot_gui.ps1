<#
.SYNOPSIS
    Riot Client & VALORANT 图形化一键卸载向导（面向电脑小白，逐步引导 + 文件夹选择 + 防误删可恢复）。
#>
param(
    [switch]$SelfTest,
    [string]$CaptureScreenshots = ""
)

$ErrorActionPreference = 'Stop'

Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
Add-Type -AssemblyName Microsoft.VisualBasic

# 非自检/非截图模式下自动请求管理员权限（弹窗提示，绝不静默闪退）
$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole(
    [Security.Principal.WindowsBuiltInRole]::Administrator
)
if (-not $isAdmin -and -not $SelfTest -and [string]::IsNullOrWhiteSpace($CaptureScreenshots)) {
    try {
        $quotedPath = '"' + ($PSCommandPath -replace '"', '\"') + '"'
        Start-Process -FilePath "powershell.exe" -ArgumentList "-STA -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File $quotedPath" -Verb RunAs
        exit 0
    } catch {
        [System.Windows.Forms.MessageBox]::Show(
            "需要点击「是」同意管理员权限，工具才能帮您关闭后台程序并卸载软件。`r`n`r`n请重新双击打开本工具，并在弹出的提示窗口中点击「是」。",
            "需要管理员权限",
            [System.Windows.Forms.MessageBoxButtons]::OK,
            [System.Windows.Forms.MessageBoxIcon]::Warning
        ) | Out-Null
        exit 1
    }
}

# 开启高 DPI 清晰显示 + Win32 窗口置顶辅助
$script:HasWin32Helper = $false
try {
    if (-not ("Win32GuiHelper" -as [type])) {
        Add-Type -TypeDefinition @"
using System;
using System.Runtime.InteropServices;
public static class Win32GuiHelper {
    [DllImport("user32.dll")] public static extern bool SetProcessDPIAware();
    [DllImport("user32.dll")] public static extern bool ShowWindow(IntPtr hWnd, int nCmdShow);
    [DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr hWnd);
}
"@ -ErrorAction Stop
    }
    [void][Win32GuiHelper]::SetProcessDPIAware()
    $script:HasWin32Helper = $true
} catch {
    $script:HasWin32Helper = $false
}

[System.Windows.Forms.Application]::EnableVisualStyles()
[System.Windows.Forms.Application]::SetCompatibleTextRenderingDefault($false)

# ==============================================================================
# 全局会话状态与日志
# ==============================================================================
$script:BaseDir = if ((Split-Path -Leaf $PSScriptRoot) -ieq "scripts") { Split-Path -Parent $PSScriptRoot } else { $PSScriptRoot }
$script:SessionId = Get-Date -Format "yyyyMMdd_HHmmss"
$script:LogPath = Join-Path $script:BaseDir "uninstall_riot_log.txt"
$script:SessionBackupDir = Join-Path (Join-Path $script:BaseDir "backups") "session_$($script:SessionId)"
$script:MovedRecords = New-Object System.Collections.ArrayList
$script:RegistryBackups = New-Object System.Collections.ArrayList
$script:QuarantineCounter = 0

$script:State = @{
    CurrentStep        = 1
    MaxSteps           = 6
    SelectedValorantDir = ""
    SelectedRiotDir     = ""
    Step2Done          = $false
    Step3Result        = "未执行"
    Step4Result        = "未执行"
    VanguardResult     = "未卸载（无需重启）"
    Step5CleanedCount  = 0
    ActiveTimer        = $null
}

function Write-AppLog {
    param([string]$Message)
    try {
        Add-Content -LiteralPath $script:LogPath -Value "[$(Get-Date -Format 'HH:mm:ss')] $Message" -Encoding UTF8 -ErrorAction SilentlyContinue
    } catch {}
}

Write-AppLog "==== GUI Wizard Started ($($script:SessionId)) ===="

function Bring-ProcessWindowToFront {
    param([System.Diagnostics.Process]$Process)
    if (-not $script:HasWin32Helper -or -not $Process) { return }
    try {
        $Process.Refresh()
        if ($Process.MainWindowHandle -ne [IntPtr]::Zero) {
            [void][Win32GuiHelper]::ShowWindow($Process.MainWindowHandle, 9)
            [void][Win32GuiHelper]::SetForegroundWindow($Process.MainWindowHandle)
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
    } catch {
        return 0.0
    }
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
                [void]$found.Add([PSCustomObject]@{
                    Id          = $p.Id
                    ProcessName = $p.ProcessName
                    Friendly    = $friendlyMap[$name]
                })
            }
        }
    }

    try {
        foreach ($p in @(Get-Process -ErrorAction SilentlyContinue | Where-Object { $_.Description -match "Riot Client|Vanguard tray notification" })) {
            if ($seenPids.Add($p.Id)) {
                [void]$found.Add([PSCustomObject]@{
                    Id          = $p.Id
                    ProcessName = $p.ProcessName
                    Friendly    = "$($p.Description) ($($p.ProcessName))"
                })
            }
        }
    } catch {}

    return @($found)
}

function Stop-RiotAndVanguardProcesses {
    param(
        [string[]]$TargetPaths = @(),
        [switch]$StopVgcService
    )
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
        [void]$reasons.Add("不能选择整个磁盘（如 C 盘或 D 盘根目录），否则会误删电脑重要文件。")
        return [PSCustomObject]@{ IsSafe = $false; Exists = $true; Reasons = @($reasons) }
    }

    try {
        $itemInfo = Get-Item -LiteralPath $fullPath -Force -ErrorAction Stop
        if ($itemInfo.Attributes -band [System.IO.FileAttributes]::ReparsePoint) {
            [void]$reasons.Add("该文件夹是一个快捷映射/符号链接，为防止误删真实目录已自动保护。")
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
            [void]$reasons.Add("文件夹名字「$leaf」通常是存放多个软件的公共目录，不能整体删除。")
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
        if ($leaf -notmatch "^(Riot Client|VALORANT|Riot Games)$" -and $leaf -notmatch "Riot.*Client|VALORANT") {
            [void]$reasons.Add("文件夹名字「$leaf」看起来不像专门的 VALORANT 或 Riot Client 文件夹，为防止误删已自动保护。")
            return [PSCustomObject]@{ IsSafe = $false; Exists = $true; Reasons = @($reasons) }
        }
    } elseif ($Category -eq "CacheDir") {
        if ($leaf -ne "Riot Games") {
            [void]$reasons.Add("缓存文件夹名字不是 Riot Games，已自动保护。")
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
Add-Type -AssemblyName System.Windows.Forms
$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
if (-not $isAdmin) {
    $q = '"' + ($PSCommandPath -replace '"', '\"') + '"'
    Start-Process powershell.exe -ArgumentList "-STA -NoProfile -ExecutionPolicy Bypass -File $q" -Verb RunAs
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
    [System.Windows.Forms.MessageBox]::Show("还原完成！`r`n`r`n已成功恢复：$ok 项`r`n跳过/无需恢复：$skip 项", "一键还原完成", [System.Windows.Forms.MessageBoxButtons]::OK, [System.Windows.Forms.MessageBoxIcon]::Information) | Out-Null
} catch {
    [System.Windows.Forms.MessageBox]::Show("还原过程中遇到问题：`r`n$($_.Exception.Message)", "还原提示", [System.Windows.Forms.MessageBoxButtons]::OK, [System.Windows.Forms.MessageBoxIcon]::Error) | Out-Null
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
# UI 构建辅助函数（统一字体、配色与卡片样式）
# ==============================================================================
$fontFamily   = "Microsoft YaHei UI"
$fontTitle    = New-Object System.Drawing.Font($fontFamily, 14, [System.Drawing.FontStyle]::Bold)
$fontSubTitle = New-Object System.Drawing.Font($fontFamily, 10, [System.Drawing.FontStyle]::Bold)
$fontNormal   = New-Object System.Drawing.Font($fontFamily, 9.5, [System.Drawing.FontStyle]::Regular)
$fontSmall    = New-Object System.Drawing.Font($fontFamily, 8.5, [System.Drawing.FontStyle]::Regular)
$fontSideAct  = New-Object System.Drawing.Font($fontFamily, 9.5, [System.Drawing.FontStyle]::Bold)

$colorBgMain   = [System.Drawing.Color]::White
$colorBgSide   = [System.Drawing.Color]::FromArgb(243, 246, 250)
$colorBgFooter = [System.Drawing.Color]::FromArgb(248, 249, 250)
$colorPrimary  = [System.Drawing.Color]::FromArgb(26, 115, 232)
$colorSuccess  = [System.Drawing.Color]::FromArgb(24, 128, 56)
$colorWarnBg   = [System.Drawing.Color]::FromArgb(254, 247, 224)
$colorWarnFg   = [System.Drawing.Color]::FromArgb(146, 84, 0)
$colorInfoBg   = [System.Drawing.Color]::FromArgb(232, 240, 254)
$colorInfoFg   = [System.Drawing.Color]::FromArgb(23, 78, 166)
$colorDangerBg = [System.Drawing.Color]::FromArgb(252, 232, 230)
$colorDangerFg = [System.Drawing.Color]::FromArgb(197, 34, 31)
$colorBorder   = [System.Drawing.Color]::FromArgb(218, 220, 224)
$colorMuted    = [System.Drawing.Color]::FromArgb(95, 99, 104)

function New-StyledButton {
    param(
        [string]$Text,
        [int]$X, [int]$Y, [int]$W, [int]$H,
        [ValidateSet("Primary", "Secondary", "Success", "Danger")]
        [string]$Style = "Secondary"
    )
    $btn = New-Object System.Windows.Forms.Button
    $btn.Text = $Text
    $btn.Location = New-Object System.Drawing.Point($X, $Y)
    $btn.Size = New-Object System.Drawing.Size($W, $H)
    $btn.Font = $fontNormal
    $btn.FlatStyle = [System.Windows.Forms.FlatStyle]::Flat
    $btn.Cursor = [System.Windows.Forms.Cursors]::Hand

    switch ($Style) {
        "Primary" {
            $btn.BackColor = $colorPrimary
            $btn.ForeColor = [System.Drawing.Color]::White
            $btn.FlatAppearance.BorderSize = 0
            $btn.Font = $fontSubTitle
        }
        "Success" {
            $btn.BackColor = $colorSuccess
            $btn.ForeColor = [System.Drawing.Color]::White
            $btn.FlatAppearance.BorderSize = 0
            $btn.Font = $fontSubTitle
        }
        "Danger" {
            $btn.BackColor = $colorDangerFg
            $btn.ForeColor = [System.Drawing.Color]::White
            $btn.FlatAppearance.BorderSize = 0
        }
        default {
            $btn.BackColor = [System.Drawing.Color]::White
            $btn.ForeColor = [System.Drawing.Color]::FromArgb(60, 64, 67)
            $btn.FlatAppearance.BorderColor = $colorBorder
            $btn.FlatAppearance.BorderSize = 1
        }
    }
    return $btn
}

function New-CalloutBox {
    param(
        [string]$Text,
        [int]$X, [int]$Y, [int]$W, [int]$H,
        [System.Drawing.Color]$BgColor,
        [System.Drawing.Color]$FgColor
    )
    $panel = New-Object System.Windows.Forms.Panel
    $panel.Location = New-Object System.Drawing.Point($X, $Y)
    $panel.Size = New-Object System.Drawing.Size($W, $H)
    $panel.BackColor = $BgColor
    $panel.Padding = New-Object System.Windows.Forms.Padding(12, 8, 12, 8)

    $lbl = New-Object System.Windows.Forms.Label
    $lbl.Dock = [System.Windows.Forms.DockStyle]::Fill
    $lbl.Text = $Text
    $lbl.Font = $fontNormal
    $lbl.ForeColor = $FgColor
    $panel.Controls.Add($lbl)
    return [PSCustomObject]@{ Panel = $panel; Label = $lbl }
}

# ==============================================================================
# 构建主向导窗体
# ==============================================================================
$form = New-Object System.Windows.Forms.Form
$form.Text = "Riot Client & VALORANT 一键卸载向导（小白友好版）"
$form.ClientSize = New-Object System.Drawing.Size(900, 620)
$form.StartPosition = [System.Windows.Forms.FormStartPosition]::CenterScreen
$form.FormBorderStyle = [System.Windows.Forms.FormBorderStyle]::FixedSingle
$form.MaximizeBox = $false
$form.BackColor = $colorBgMain
$form.Font = $fontNormal

# 左侧步骤导航栏
$sidePanel = New-Object System.Windows.Forms.Panel
$sidePanel.Location = New-Object System.Drawing.Point(0, 0)
$sidePanel.Size = New-Object System.Drawing.Size(220, 555)
$sidePanel.BackColor = $colorBgSide
$form.Controls.Add($sidePanel)

$sideHeader = New-Object System.Windows.Forms.Label
$sideHeader.Text = "卸载引导步骤"
$sideHeader.Font = $fontTitle
$sideHeader.ForeColor = [System.Drawing.Color]::FromArgb(32, 33, 36)
$sideHeader.Location = New-Object System.Drawing.Point(20, 22)
$sideHeader.Size = New-Object System.Drawing.Size(185, 34)
$sidePanel.Controls.Add($sideHeader)

$sideSub = New-Object System.Windows.Forms.Label
$sideSub.Text = "无需重启 · 安全防误删"
$sideSub.Font = $fontSmall
$sideSub.ForeColor = $colorMuted
$sideSub.Location = New-Object System.Drawing.Point(22, 56)
$sideSub.Size = New-Object System.Drawing.Size(192, 22)
$sidePanel.Controls.Add($sideSub)

$stepTitles = @(
    "1. 选择游戏文件夹",
    "2. 关闭后台程序",
    "3. 卸载 VALORANT",
    "4. 卸载 Riot Client",
    "5. 清理残留文件夹",
    "6. 完成与恢复保障"
)
$sideLabels = @()
for ($i = 0; $i -lt $stepTitles.Count; $i++) {
    $sl = New-Object System.Windows.Forms.Label
    $sl.Text = "○  $($stepTitles[$i])"
    $sl.Location = New-Object System.Drawing.Point(16, (94 + ($i * 46)))
    $sl.Size = New-Object System.Drawing.Size(192, 36)
    $sl.TextAlign = [System.Drawing.ContentAlignment]::MiddleLeft
    $sl.Font = $fontNormal
    $sl.ForeColor = $colorMuted
    $sl.Padding = New-Object System.Windows.Forms.Padding(8, 0, 0, 0)
    $sidePanel.Controls.Add($sl)
    $sideLabels += $sl
}

$sideTip = New-Object System.Windows.Forms.Label
$sideTip.Text = "💡 安心提示：`r`n支持「一键还原」，绝不永久误删其他软件。"
$sideTip.Font = $fontSmall
$sideTip.ForeColor = $colorMuted
$sideTip.Location = New-Object System.Drawing.Point(18, 376)
$sideTip.Size = New-Object System.Drawing.Size(188, 68)
$sidePanel.Controls.Add($sideTip)

# GitHub 开源项目地址卡片（悬停弹出赞赏码，移开自动消失）
$script:GithubRepoUrl = "https://github.com/guoqingchcn/riot-client-uninstaller"
$repoCard = New-Object System.Windows.Forms.Panel
$repoCard.Location = New-Object System.Drawing.Point(16, 452)
$repoCard.Size = New-Object System.Drawing.Size(188, 92)
$repoCard.BackColor = [System.Drawing.Color]::White
$repoCard.BorderStyle = [System.Windows.Forms.BorderStyle]::FixedSingle
$repoCard.Cursor = [System.Windows.Forms.Cursors]::Hand
$sidePanel.Controls.Add($repoCard)

$lblRepoTitle = New-Object System.Windows.Forms.Label
$lblRepoTitle.Text = "⭐ GitHub 开源项目"
$lblRepoTitle.Font = $fontSideAct
$lblRepoTitle.ForeColor = [System.Drawing.Color]::FromArgb(32, 33, 36)
$lblRepoTitle.Location = New-Object System.Drawing.Point(8, 7)
$lblRepoTitle.Size = New-Object System.Drawing.Size(172, 20)
$repoCard.Controls.Add($lblRepoTitle)

$lnkGithub = New-Object System.Windows.Forms.LinkLabel
$lnkGithub.Text = "github.com/guoqingchcn`r`n/riot-client-uninstaller"
$lnkGithub.Font = New-Object System.Drawing.Font($fontFamily, 7.2, [System.Drawing.FontStyle]::Regular)
$lnkGithub.LinkColor = $colorPrimary
$lnkGithub.ActiveLinkColor = $colorInfoFg
$lnkGithub.LinkBehavior = [System.Windows.Forms.LinkBehavior]::HoverUnderline
$lnkGithub.Location = New-Object System.Drawing.Point(8, 29)
$lnkGithub.Size = New-Object System.Drawing.Size(172, 36)
$lnkGithub.Add_LinkClicked({
    try { Start-Process $script:GithubRepoUrl } catch {}
})
$repoCard.Controls.Add($lnkGithub)

$lblSponsorHint = New-Object System.Windows.Forms.Label
$lblSponsorHint.Text = "悬停此处查看作者赞赏码"
$lblSponsorHint.Font = New-Object System.Drawing.Font($fontFamily, 7.5, [System.Drawing.FontStyle]::Regular)
$lblSponsorHint.ForeColor = $colorWarnFg
$lblSponsorHint.Location = New-Object System.Drawing.Point(8, 69)
$lblSponsorHint.Size = New-Object System.Drawing.Size(172, 16)
$repoCard.Controls.Add($lblSponsorHint)

# 赞赏码悬浮弹出层（默认隐藏，鼠标移到开源项目地址上时弹出，移走自动消失）
$script:SponsorQrImage = $null
$qrPopup = New-Object System.Windows.Forms.Panel
$qrPopup.Location = New-Object System.Drawing.Point(226, 250)
$qrPopup.Size = New-Object System.Drawing.Size(244, 294)
$qrPopup.BackColor = [System.Drawing.Color]::White
$qrPopup.BorderStyle = [System.Windows.Forms.BorderStyle]::FixedSingle
$qrPopup.Visible = $false

$lblQrHeader = New-Object System.Windows.Forms.Label
$lblQrHeader.Text = "感谢支持开源项目 ❤️"
$lblQrHeader.Font = $fontSubTitle
$lblQrHeader.ForeColor = [System.Drawing.Color]::FromArgb(32, 33, 36)
$lblQrHeader.TextAlign = [System.Drawing.ContentAlignment]::MiddleCenter
$lblQrHeader.Location = New-Object System.Drawing.Point(10, 10)
$lblQrHeader.Size = New-Object System.Drawing.Size(222, 26)
$qrPopup.Controls.Add($lblQrHeader)

$pbQr = New-Object System.Windows.Forms.PictureBox
$pbQr.Location = New-Object System.Drawing.Point(18, 42)
$pbQr.Size = New-Object System.Drawing.Size(206, 206)
$pbQr.SizeMode = [System.Windows.Forms.PictureBoxSizeMode]::Zoom
$pbQr.BackColor = [System.Drawing.Color]::White
$qrImagePath = Join-Path (Join-Path $PSScriptRoot "assets") "sponsor_qr.jpg"
if (Test-Path -LiteralPath $qrImagePath) {
    try {
        $qrBytes = [System.IO.File]::ReadAllBytes($qrImagePath)
        $qrStream = New-Object System.IO.MemoryStream(, $qrBytes)
        $script:SponsorQrImage = [System.Drawing.Image]::FromStream($qrStream)
        $pbQr.Image = $script:SponsorQrImage
    } catch {}
}
$qrPopup.Controls.Add($pbQr)

$lblQrFooter = New-Object System.Windows.Forms.Label
$lblQrFooter.Text = "微信扫码赞赏 · 移开鼠标隐藏"
$lblQrFooter.Font = $fontSmall
$lblQrFooter.ForeColor = $colorMuted
$lblQrFooter.TextAlign = [System.Drawing.ContentAlignment]::MiddleCenter
$lblQrFooter.Location = New-Object System.Drawing.Point(8, 256)
$lblQrFooter.Size = New-Object System.Drawing.Size(226, 24)
$qrPopup.Controls.Add($lblQrFooter)

$form.Controls.Add($qrPopup)

$script:QrHideTimer = New-Object System.Windows.Forms.Timer
$script:QrHideTimer.Interval = 90
$script:QrHideTimer.Add_Tick({
    $script:QrHideTimer.Stop()
    try {
        $cursorPos = [System.Windows.Forms.Cursor]::Position
        $cardRect = $repoCard.RectangleToScreen($repoCard.ClientRectangle)
        if (-not $cardRect.Contains($cursorPos)) {
            $qrPopup.Visible = $false
        }
    } catch {
        $qrPopup.Visible = $false
    }
})

$showSponsorQr = {
    if ($null -ne $script:SponsorQrImage) {
        $script:QrHideTimer.Stop()
        $qrPopup.Visible = $true
        $qrPopup.BringToFront()
    }
}
$scheduleHideSponsorQr = {
    $script:QrHideTimer.Stop()
    $script:QrHideTimer.Start()
}

foreach ($hoverCtrl in @($repoCard, $lblRepoTitle, $lnkGithub, $lblSponsorHint)) {
    $hoverCtrl.Add_MouseEnter($showSponsorQr)
    $hoverCtrl.Add_MouseLeave($scheduleHideSponsorQr)
}
$form.Add_Deactivate({ $qrPopup.Visible = $false })

# 右侧主内容区容器（包含 6 个页面 Panel）
$contentHost = New-Object System.Windows.Forms.Panel
$contentHost.Location = New-Object System.Drawing.Point(220, 0)
$contentHost.Size = New-Object System.Drawing.Size(680, 555)
$contentHost.BackColor = $colorBgMain
$form.Controls.Add($contentHost)

# 底部导航栏
$footerPanel = New-Object System.Windows.Forms.Panel
$footerPanel.Location = New-Object System.Drawing.Point(0, 555)
$footerPanel.Size = New-Object System.Drawing.Size(900, 65)
$footerPanel.BackColor = $colorBgFooter
$form.Controls.Add($footerPanel)

$footerLine = New-Object System.Windows.Forms.Panel
$footerLine.Location = New-Object System.Drawing.Point(0, 0)
$footerLine.Size = New-Object System.Drawing.Size(900, 1)
$footerLine.BackColor = $colorBorder
$footerPanel.Controls.Add($footerLine)

$btnBack = New-StyledButton -Text "← 上一步" -X 240 -Y 15 -W 115 -H 36 -Style Secondary
$btnSkip = New-StyledButton -Text "跳过此步" -X 492 -Y 15 -W 136 -H 36 -Style Secondary
$btnNext = New-StyledButton -Text "下一步 →" -X 640 -Y 15 -W 238 -H 36 -Style Primary
$footerPanel.Controls.AddRange(@($btnBack, $btnSkip, $btnNext))

$lblFooterNote = New-Object System.Windows.Forms.Label
$lblFooterNote.Text = "按照页面提示点击按钮即可"
$lblFooterNote.Font = $fontSmall
$lblFooterNote.ForeColor = $colorMuted
$lblFooterNote.Location = New-Object System.Drawing.Point(20, 22)
$lblFooterNote.Size = New-Object System.Drawing.Size(210, 24)
$footerPanel.Controls.Add($lblFooterNote)

$pages = @{}
for ($s = 1; $s -le 6; $s++) {
    $p = New-Object System.Windows.Forms.Panel
    $p.Dock = [System.Windows.Forms.DockStyle]::Fill
    $p.BackColor = $colorBgMain
    $p.Visible = $false
    $contentHost.Controls.Add($p)
    $pages[$s] = $p
}

# ==============================================================================
# 第 1 页：欢迎 + 自动检测 + 让小白选择 VALORANT / Riot Client 文件夹
# ==============================================================================
$p1 = $pages[1]
$p1Title = New-Object System.Windows.Forms.Label
$p1Title.Text = "第 1 步：欢迎使用，请确认或选择 VALORANT 文件夹"
$p1Title.Font = $fontTitle
$p1Title.Location = New-Object System.Drawing.Point(28, 22)
$p1Title.Size = New-Object System.Drawing.Size(624, 34)
$p1.Controls.Add($p1Title)

$p1Intro = New-CalloutBox -Text "欢迎！跟着下面步骤，无需重启电脑即可卸载 VALORANT 和 Riot Client。`r`n工具已自动检测游戏位置，你也可以点下方按钮手动选择文件夹。" -X 28 -Y 64 -W 624 -H 72 -BgColor $colorInfoBg -FgColor $colorInfoFg
$p1.Controls.Add($p1Intro.Panel)

# 自动检测状态卡
$p1DetectLbl = New-Object System.Windows.Forms.Label
$p1DetectLbl.Text = "当前电脑检测结果："
$p1DetectLbl.Font = $fontSubTitle
$p1DetectLbl.Location = New-Object System.Drawing.Point(28, 148)
$p1DetectLbl.Size = New-Object System.Drawing.Size(250, 24)
$p1.Controls.Add($p1DetectLbl)

$txtDetectSummary = New-Object System.Windows.Forms.TextBox
$txtDetectSummary.Multiline = $true
$txtDetectSummary.ReadOnly = $true
$txtDetectSummary.BackColor = [System.Drawing.Color]::FromArgb(248, 249, 250)
$txtDetectSummary.BorderStyle = [System.Windows.Forms.BorderStyle]::FixedSingle
$txtDetectSummary.Font = $fontNormal
$txtDetectSummary.Location = New-Object System.Drawing.Point(28, 176)
$txtDetectSummary.Size = New-Object System.Drawing.Size(624, 92)
$p1.Controls.Add($txtDetectSummary)

# VALORANT 文件夹选择器
$lblValDir = New-Object System.Windows.Forms.Label
$lblValDir.Text = "VALORANT 游戏文件夹位置（选填，用于最后一步安全检查残留）："
$lblValDir.Font = $fontSubTitle
$lblValDir.Location = New-Object System.Drawing.Point(28, 284)
$lblValDir.Size = New-Object System.Drawing.Size(624, 24)
$p1.Controls.Add($lblValDir)

$txtValDir = New-Object System.Windows.Forms.TextBox
$txtValDir.Location = New-Object System.Drawing.Point(28, 314)
$txtValDir.Size = New-Object System.Drawing.Size(446, 30)
$txtValDir.Font = $fontNormal
$p1.Controls.Add($txtValDir)

$btnBrowseVal = New-StyledButton -Text "浏览选择文件夹..." -X 484 -Y 312 -W 168 -H 32 -Style Primary
$p1.Controls.Add($btnBrowseVal)

$lblValSafety = New-Object System.Windows.Forms.Label
$lblValSafety.Location = New-Object System.Drawing.Point(28, 350)
$lblValSafety.Size = New-Object System.Drawing.Size(624, 42)
$lblValSafety.Font = $fontSmall
$lblValSafety.ForeColor = $colorMuted
$p1.Controls.Add($lblValSafety)

# Riot Client 文件夹选择器
$lblRiotDir = New-Object System.Windows.Forms.Label
$lblRiotDir.Text = "Riot Client 客户端文件夹位置（自动检测，通常无需修改）："
$lblRiotDir.Font = $fontSubTitle
$lblRiotDir.Location = New-Object System.Drawing.Point(28, 404)
$lblRiotDir.Size = New-Object System.Drawing.Size(624, 24)
$p1.Controls.Add($lblRiotDir)

$txtRiotDir = New-Object System.Windows.Forms.TextBox
$txtRiotDir.Location = New-Object System.Drawing.Point(28, 434)
$txtRiotDir.Size = New-Object System.Drawing.Size(446, 30)
$txtRiotDir.Font = $fontNormal
$p1.Controls.Add($txtRiotDir)

$btnBrowseRiot = New-StyledButton -Text "浏览修改..." -X 484 -Y 432 -W 168 -H 32 -Style Secondary
$p1.Controls.Add($btnBrowseRiot)

$lblRiotSafety = New-Object System.Windows.Forms.Label
$lblRiotSafety.Location = New-Object System.Drawing.Point(28, 470)
$lblRiotSafety.Size = New-Object System.Drawing.Size(624, 42)
$lblRiotSafety.Font = $fontSmall
$lblRiotSafety.ForeColor = $colorMuted
$p1.Controls.Add($lblRiotSafety)

function Update-FolderSafetyBadge {
    param([string]$Path, [System.Windows.Forms.Label]$BadgeLabel)
    if ([string]::IsNullOrWhiteSpace($Path)) {
        $BadgeLabel.Text = "未填写（没关系！卸载软件本身不需要这一项，最后一步也可以直接跳过。）"
        $BadgeLabel.ForeColor = $colorMuted
        return
    }
    $check = Test-PathSafety -Path $Path -Category "InstallDir"
    if (-not $check.Exists) {
        $BadgeLabel.Text = "提示：目前找不到这个文件夹（可能已经卸载或路径填错了），不会影响前面卸载步骤。"
        $BadgeLabel.ForeColor = $colorWarnFg
    } elseif ($check.IsSafe) {
        $sz = Get-FolderSizeMB -Path $Path
        $BadgeLabel.Text = "✅ 安全体检通过：文件夹约 $sz MB，未发现其他第三方软件，后续清理时安全可控。"
        $BadgeLabel.ForeColor = $colorSuccess
    } else {
        $BadgeLabel.Text = "🛡️ 安全保护提醒：$($check.Reasons -join ' ')"
        $BadgeLabel.ForeColor = $colorDangerFg
    }
}

$btnBrowseVal.Add_Click({
    $dlg = New-Object System.Windows.Forms.FolderBrowserDialog
    $dlg.Description = "请选择您电脑上的 VALORANT 文件夹（例如 C:\Riot Games\VALORANT）"
    $dlg.ShowNewFolderButton = $false
    if (-not [string]::IsNullOrWhiteSpace($txtValDir.Text) -and (Test-Path -LiteralPath $txtValDir.Text)) {
        $dlg.SelectedPath = $txtValDir.Text
    }
    if ($dlg.ShowDialog($form) -eq [System.Windows.Forms.DialogResult]::OK) {
        $txtValDir.Text = $dlg.SelectedPath
        $script:State.SelectedValorantDir = $dlg.SelectedPath
        Update-FolderSafetyBadge -Path $dlg.SelectedPath -BadgeLabel $lblValSafety
    }
})

$btnBrowseRiot.Add_Click({
    $dlg = New-Object System.Windows.Forms.FolderBrowserDialog
    $dlg.Description = "请选择您电脑上的 Riot Client 文件夹（例如 C:\Riot Games\Riot Client）"
    $dlg.ShowNewFolderButton = $false
    if (-not [string]::IsNullOrWhiteSpace($txtRiotDir.Text) -and (Test-Path -LiteralPath $txtRiotDir.Text)) {
        $dlg.SelectedPath = $txtRiotDir.Text
    }
    if ($dlg.ShowDialog($form) -eq [System.Windows.Forms.DialogResult]::OK) {
        $txtRiotDir.Text = $dlg.SelectedPath
        $script:State.SelectedRiotDir = $dlg.SelectedPath
        Update-FolderSafetyBadge -Path $dlg.SelectedPath -BadgeLabel $lblRiotSafety
    }
})

$txtValDir.Add_TextChanged({
    $script:State.SelectedValorantDir = $txtValDir.Text.Trim()
    Update-FolderSafetyBadge -Path $script:State.SelectedValorantDir -BadgeLabel $lblValSafety
})
$txtRiotDir.Add_TextChanged({
    $script:State.SelectedRiotDir = $txtRiotDir.Text.Trim()
    Update-FolderSafetyBadge -Path $script:State.SelectedRiotDir -BadgeLabel $lblRiotSafety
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
    $lines += if ($vgEntry)   { "• Riot Vanguard（反作弊）：已安装（默认保留，卸载客户端无需重启）" } else { "• Riot Vanguard（反作弊）：未检测到" }
    if ($others.Count -gt 0) {
        $oNames = ($others | ForEach-Object { $_.DisplayName }) -join "、"
        $lines += "• ⚠️ 注意：还检测到其他拳头游戏（$oNames），若不卸载它们，第 4 步拳头客户端可能会拒绝卸载。"
    }
    $txtDetectSummary.Text = ($lines -join "`r`n")

    if ([string]::IsNullOrWhiteSpace($txtValDir.Text)) {
        $autoVal = Get-EntryInstallDir -AppEntry $valEntry
        if (-not $autoVal -and (Test-Path -LiteralPath "C:\Riot Games\VALORANT")) { $autoVal = "C:\Riot Games\VALORANT" }
        $txtValDir.Text = $autoVal
    }
    if ([string]::IsNullOrWhiteSpace($txtRiotDir.Text)) {
        $autoRiot = Get-EntryInstallDir -AppEntry $riotEntry
        if (-not $autoRiot -and (Test-Path -LiteralPath "C:\Riot Games\Riot Client")) { $autoRiot = "C:\Riot Games\Riot Client" }
        $txtRiotDir.Text = $autoRiot
    }
    Update-FolderSafetyBadge -Path $txtValDir.Text -BadgeLabel $lblValSafety
    Update-FolderSafetyBadge -Path $txtRiotDir.Text -BadgeLabel $lblRiotSafety
}

# ==============================================================================
# 第 2 页：一键关闭正在运行的后台程序（替代任务管理器操作）
# ==============================================================================
$p2 = $pages[2]
$p2Title = New-Object System.Windows.Forms.Label
$p2Title.Text = "第 2 步：自动关闭后台运行的客户端与反作弊托盘"
$p2Title.Font = $fontTitle
$p2Title.Location = New-Object System.Drawing.Point(28, 22)
$p2Title.Size = New-Object System.Drawing.Size(624, 34)
$p2.Controls.Add($p2Title)

$p2Info = New-CalloutBox -Text "平时卸载提示「程序正在运行中」，是因为客户端和 Vanguard 托盘仍在后台运行。`r`n无需手动打开任务管理器——点下面蓝色按钮即可自动帮你全部关掉！" -X 28 -Y 64 -W 624 -H 74 -BgColor $colorInfoBg -FgColor $colorInfoFg
$p2.Controls.Add($p2Info.Panel)

$lblP2List = New-Object System.Windows.Forms.Label
$lblP2List.Text = "当前检测到正在运行的后台程序："
$lblP2List.Font = $fontSubTitle
$lblP2List.Location = New-Object System.Drawing.Point(28, 152)
$lblP2List.Size = New-Object System.Drawing.Size(380, 24)
$p2.Controls.Add($lblP2List)

$btnRefreshProc = New-StyledButton -Text "重新检查" -X 542 -Y 148 -W 110 -H 28 -Style Secondary
$p2.Controls.Add($btnRefreshProc)

$listProcs = New-Object System.Windows.Forms.ListBox
$listProcs.Location = New-Object System.Drawing.Point(28, 184)
$listProcs.Size = New-Object System.Drawing.Size(624, 185)
$listProcs.Font = $fontNormal
$p2.Controls.Add($listProcs)

$btnKillProcs = New-StyledButton -Text "一键关闭这些后台程序" -X 28 -Y 386 -W 260 -H 44 -Style Primary
$p2.Controls.Add($btnKillProcs)

$lblP2Status = New-Object System.Windows.Forms.Label
$lblP2Status.Location = New-Object System.Drawing.Point(28, 444)
$lblP2Status.Size = New-Object System.Drawing.Size(624, 70)
$lblP2Status.Font = $fontSubTitle
$p2.Controls.Add($lblP2Status)

function Refresh-Page2Processes {
    $listProcs.Items.Clear()
    $running = Get-RunningRiotSummary
    if ($running.Count -eq 0) {
        [void]$listProcs.Items.Add("✅ 太棒了！目前没有正在运行的 Riot Client / VALORANT / Vanguard 托盘程序。")
        $lblP2Status.Text = "✅ 后台已经很干净，可以直接点击右下角「下一步」卸载 VALORANT！"
        $lblP2Status.ForeColor = $colorSuccess
        $script:State.Step2Done = $true
    } else {
        foreach ($r in $running) {
            [void]$listProcs.Items.Add("● 正在运行：$($r.Friendly)")
        }
        $lblP2Status.Text = "检测到 $($running.Count) 个后台程序正在运行，请点击上方蓝色按钮一键关闭。"
        $lblP2Status.ForeColor = $colorWarnFg
    }
}

$btnRefreshProc.Add_Click({ Refresh-Page2Processes })
$btnKillProcs.Add_Click({
    $btnKillProcs.Enabled = $false
    $lblP2Status.Text = "正在帮你关闭后台程序，请稍候 2 秒..."
    $lblP2Status.ForeColor = $colorInfoFg
    $form.Refresh()

    $null = Stop-RiotAndVanguardProcesses -StopVgcService
    Refresh-Page2Processes
    $btnKillProcs.Enabled = $true
})

# ==============================================================================
# 通用非阻塞官方卸载引导引擎（供第 3 步 VALORANT 与第 4 步 Riot Client 共用）
# ==============================================================================
function Start-GuidedUninstall {
    param(
        $AppEntry,
        [string]$FriendlyLabel,
        [System.Windows.Forms.Label]$StatusLabel,
        [System.Windows.Forms.ProgressBar]$ProgressBar,
        [System.Windows.Forms.Button]$ActionButton,
        [System.Windows.Forms.Button]$CancelWaitButton,
        [scriptblock]$OnFinished
    )

    $parsed = Split-UninstallCommand -CommandLine $AppEntry.UninstallString
    if (-not $parsed -or -not (Test-Path -LiteralPath $parsed.FilePath)) {
        $res = [System.Windows.Forms.MessageBox]::Show(
            "找不到 $FriendlyLabel 的官方卸载程序（通常是因为之前手动删过游戏文件夹，但系统的软件列表记录还留着）。`r`n`r`n是否先自动备份，再帮您把系统软件列表里这条失效记录清理掉？",
            "发现失效的卸载记录",
            [System.Windows.Forms.MessageBoxButtons]::YesNo,
            [System.Windows.Forms.MessageBoxIcon]::Question
        )
        if ($res -eq [System.Windows.Forms.DialogResult]::Yes) {
            if (Backup-AndRemoveOrphanedEntry -AppEntry $AppEntry) {
                $StatusLabel.Text = "✅ 已备份并清理掉这条失效的 $FriendlyLabel 记录，请点击「下一步」继续！"
                $StatusLabel.ForeColor = $colorSuccess
                & $OnFinished $true "已清理失效记录"
            } else {
                $StatusLabel.Text = "未能清理该记录，您也可以直接点「跳过此步」继续。"
                $StatusLabel.ForeColor = $colorDangerFg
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
        $StatusLabel.Text = "启动 $FriendlyLabel 卸载程序失败：$($_.Exception.Message)"
        $StatusLabel.ForeColor = $colorDangerFg
        return
    }

    Write-AppLog "Started guided uninstall for $FriendlyLabel : $($parsed.FilePath) $($parsed.Arguments)"

    $ActionButton.Enabled = $false
    $btnBack.Enabled = $false
    $btnNext.Enabled = $false
    $btnSkip.Enabled = $false
    $CancelWaitButton.Visible = $true
    $ProgressBar.Visible = $true
    $ProgressBar.Style = [System.Windows.Forms.ProgressBarStyle]::Marquee

    $ctx = @{
        StartTime      = Get-Date
        Proc           = $proc
        EntryPath      = $AppEntry.PSPath
        IdleTicks      = 0
        BroughtHandles = New-Object 'System.Collections.Generic.HashSet[Int64]'
        Label          = $FriendlyLabel
    }

    $timer = New-Object System.Windows.Forms.Timer
    $timer.Interval = 1500
    $script:State.ActiveTimer = $timer

    $stopWaiting = {
        param([bool]$Success, [string]$SummaryText)
        $timer.Stop()
        $timer.Dispose()
        $script:State.ActiveTimer = $null
        $ProgressBar.Visible = $false
        $CancelWaitButton.Visible = $false
        $ActionButton.Enabled = $true
        $btnBack.Enabled = $true
        $btnNext.Enabled = $true
        $btnSkip.Enabled = $true
        & $OnFinished $Success $SummaryText
    }

    $CancelWaitButton.Tag = $stopWaiting

    $timer.Add_Tick({
        $elapsed = [int]((Get-Date) - $ctx.StartTime).TotalSeconds

        # 若注册表项已消失 -> 卸载成功
        if (-not (Test-Path -LiteralPath $ctx.EntryPath)) {
            $StatusLabel.Text = "✅ 太棒了！$($ctx.Label) 已经卸载完成！请点击右下角「下一步」继续。"
            $StatusLabel.ForeColor = $colorSuccess
            & $stopWaiting $true "卸载成功"
            return
        }

        # 尝试把卸载确认窗口提到最前面，避免被本向导窗口遮挡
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
                $StatusLabel.Text = "⚠️ 官方卸载窗口已关闭，但系统里仍能看到 $($ctx.Label)（可能刚才点了取消，或者还有其他拳头游戏未卸载）。您可以再试一次，或点击「跳过此步」。"
                $StatusLabel.ForeColor = $colorWarnFg
                & $stopWaiting $false "未完成（已退出）"
                return
            }
        } else {
            $ctx.IdleTicks = 0
        }

        if ($elapsed -ge 240) {
            $StatusLabel.Text = "⚠️ 等待已超过 4 分钟。如果您在电脑底部任务栏看到了卸载窗口，请在里面完成确认后再点「下一步」。"
            $StatusLabel.ForeColor = $colorWarnFg
            & $stopWaiting $false "等待超时"
            return
        }

        $StatusLabel.Text = "⏳ 正在等待 $($ctx.Label) 官方卸载完成（已等待 ${elapsed} 秒）...`r`n👉 温馨提示：如果桌面上弹出确认框，请点击「是」或「卸载」；如果没看见弹窗，请瞄一眼电脑最下面的任务栏有没有闪烁图标。"
        $StatusLabel.ForeColor = $colorInfoFg
    })

    $StatusLabel.Text = "正在启动 $($ctx.Label) 官方卸载程序，请稍候..."
    $StatusLabel.ForeColor = $colorInfoFg
    $timer.Start()
}

# ==============================================================================
# 第 3 页：卸载 VALORANT（无畏契约）
# ==============================================================================
$p3 = $pages[3]
$p3Title = New-Object System.Windows.Forms.Label
$p3Title.Text = "第 3 步：卸载 VALORANT（无畏契约）"
$p3Title.Font = $fontTitle
$p3Title.Location = New-Object System.Drawing.Point(28, 22)
$p3Title.Size = New-Object System.Drawing.Size(624, 34)
$p3.Controls.Add($p3Title)

$p3Info = New-CalloutBox -Text "无需去「设置 → 应用」里翻找，点击下面按钮就会直接唤起 VALORANT 官方卸载程序。`r`n如弹出确认窗口，点「是 / 卸载」后稍等几秒，界面会自动提示完成。" -X 28 -Y 64 -W 624 -H 74 -BgColor $colorInfoBg -FgColor $colorInfoFg
$p3.Controls.Add($p3Info.Panel)

$btnUninstVal = New-StyledButton -Text "开始卸载 VALORANT" -X 28 -Y 164 -W 260 -H 46 -Style Primary
$p3.Controls.Add($btnUninstVal)

$btnCancelValWait = New-StyledButton -Text "停止等待" -X 304 -Y 170 -W 110 -H 34 -Style Secondary
$btnCancelValWait.Visible = $false
$p3.Controls.Add($btnCancelValWait)

$pbVal = New-Object System.Windows.Forms.ProgressBar
$pbVal.Location = New-Object System.Drawing.Point(28, 226)
$pbVal.Size = New-Object System.Drawing.Size(624, 18)
$pbVal.Visible = $false
$p3.Controls.Add($pbVal)

$lblP3Status = New-Object System.Windows.Forms.Label
$lblP3Status.Location = New-Object System.Drawing.Point(28, 260)
$lblP3Status.Size = New-Object System.Drawing.Size(624, 120)
$lblP3Status.Font = $fontSubTitle
$p3.Controls.Add($lblP3Status)

$script:CurrentValEntry = $null
function Refresh-Page3Valorant {
    $apps = Get-InstalledApps
    $script:CurrentValEntry = @($apps | Where-Object { $_.DisplayName -eq "VALORANT" -or $_.PSChildName -match "^Riot Game valorant" }) | Select-Object -First 1
    if (-not $script:CurrentValEntry) {
        $btnUninstVal.Enabled = $false
        $lblP3Status.Text = "✅ 未在电脑上检测到 VALORANT（可能已卸载干净或原本未安装）。`r`n请直接点击右下角「下一步」继续卸载 Riot Client！"
        $lblP3Status.ForeColor = $colorSuccess
        if ($script:State.Step3Result -eq "未执行") { $script:State.Step3Result = "未安装 / 已卸载" }
    } else {
        $btnUninstVal.Enabled = $true
        $lblP3Status.Text = "已找到 VALORANT，请点击上方蓝色按钮开始卸载。"
        $lblP3Status.ForeColor = [System.Drawing.Color]::FromArgb(60, 64, 67)
    }
}

$btnCancelValWait.Add_Click({
    if ($btnCancelValWait.Tag) {
        & $btnCancelValWait.Tag $false "用户手动停止等待"
        $lblP3Status.Text = "已停止等待。您可以重新点击卸载，或者点击右下角「下一步」。"
        $lblP3Status.ForeColor = $colorWarnFg
    }
})

$btnUninstVal.Add_Click({
    if (-not $script:CurrentValEntry) { Refresh-Page3Valorant; return }
    Start-GuidedUninstall -AppEntry $script:CurrentValEntry -FriendlyLabel "VALORANT" `
        -StatusLabel $lblP3Status -ProgressBar $pbVal -ActionButton $btnUninstVal -CancelWaitButton $btnCancelValWait `
        -OnFinished {
            param($ok, $summary)
            $script:State.Step3Result = $summary
            if ($ok) { Refresh-Page3Valorant }
        }
})

# ==============================================================================
# 第 4 页：卸载 Riot Client（含前置二次清进程 + 可选卸载 Vanguard）
# ==============================================================================
$p4 = $pages[4]
$p4Title = New-Object System.Windows.Forms.Label
$p4Title.Text = "第 4 步：卸载 Riot Client（拳头客户端）"
$p4Title.Font = $fontTitle
$p4Title.Location = New-Object System.Drawing.Point(28, 22)
$p4Title.Size = New-Object System.Drawing.Size(624, 34)
$p4.Controls.Add($p4Title)

$p4Info = New-CalloutBox -Text "点击按钮后会先帮你【再关闭一次残留后台】，再自动启动 Riot Client 官方卸载。`r`n如果弹出确认窗口，同样点「是 / 卸载」耐心等待完成即可。" -X 28 -Y 64 -W 624 -H 74 -BgColor $colorInfoBg -FgColor $colorInfoFg
$p4.Controls.Add($p4Info.Panel)

$btnUninstRiot = New-StyledButton -Text "清理后台并卸载 Riot Client" -X 28 -Y 160 -W 290 -H 46 -Style Primary
$p4.Controls.Add($btnUninstRiot)

$btnCancelRiotWait = New-StyledButton -Text "停止等待" -X 334 -Y 166 -W 110 -H 34 -Style Secondary
$btnCancelRiotWait.Visible = $false
$p4.Controls.Add($btnCancelRiotWait)

$pbRiot = New-Object System.Windows.Forms.ProgressBar
$pbRiot.Location = New-Object System.Drawing.Point(28, 220)
$pbRiot.Size = New-Object System.Drawing.Size(624, 18)
$pbRiot.Visible = $false
$p4.Controls.Add($pbRiot)

$lblP4Status = New-Object System.Windows.Forms.Label
$lblP4Status.Location = New-Object System.Drawing.Point(28, 250)
$lblP4Status.Size = New-Object System.Drawing.Size(624, 110)
$lblP4Status.Font = $fontSubTitle
$p4.Controls.Add($lblP4Status)

# Vanguard 可选卡片
$vgCard = New-Object System.Windows.Forms.Panel
$vgCard.Location = New-Object System.Drawing.Point(28, 385)
$vgCard.Size = New-Object System.Drawing.Size(624, 128)
$vgCard.BackColor = $colorWarnBg
$vgCard.Visible = $false
$p4.Controls.Add($vgCard)

$lblVgTitle = New-Object System.Windows.Forms.Label
$lblVgTitle.Text = "附加可选项：检测到 Riot Vanguard 反作弊程序"
$lblVgTitle.Font = $fontSubTitle
$lblVgTitle.ForeColor = $colorWarnFg
$lblVgTitle.Location = New-Object System.Drawing.Point(14, 12)
$lblVgTitle.Size = New-Object System.Drawing.Size(596, 24)
$vgCard.Controls.Add($lblVgTitle)

$lblVgDesc = New-Object System.Windows.Forms.Label
$lblVgDesc.Text = "不卸载它可以直接免重启完成本次卸载；如果您以后彻底不玩拳头游戏，也可以点下方按钮一并卸载（卸载反作弊驱动后建议稍后重启一次电脑）。"
$lblVgDesc.Font = $fontSmall
$lblVgDesc.ForeColor = $colorWarnFg
$lblVgDesc.Location = New-Object System.Drawing.Point(14, 40)
$lblVgDesc.Size = New-Object System.Drawing.Size(596, 38)
$vgCard.Controls.Add($lblVgDesc)

$btnUninstVg = New-StyledButton -Text "一并卸载 Riot Vanguard（可选）" -X 14 -Y 84 -W 250 -H 32 -Style Secondary
$vgCard.Controls.Add($btnUninstVg)

$script:CurrentRiotEntry = $null
$script:CurrentVgEntry = $null

function Refresh-Page4Riot {
    $apps = Get-InstalledApps
    $script:CurrentRiotEntry = @($apps | Where-Object { $_.DisplayName -eq "Riot Client" -or $_.PSChildName -match "^Riot Game Riot_Client" }) | Select-Object -First 1
    $script:CurrentVgEntry   = @($apps | Where-Object { $_.DisplayName -eq "Riot Vanguard" }) | Select-Object -First 1
    $others = @($apps | Where-Object {
        $_.PSChildName -match "^Riot Game " -and $_.DisplayName -ne "VALORANT" -and $_.DisplayName -ne "Riot Client" -and $_.PSChildName -notmatch "^Riot Game (valorant|Riot_Client)"
    })

    if (-not $script:CurrentRiotEntry) {
        $btnUninstRiot.Enabled = $false
        $lblP4Status.Text = "✅ Riot Client 已卸载干净（或原本未安装）！`r`n您可以点击右下角「下一步」查看是否有残留文件夹。"
        $lblP4Status.ForeColor = $colorSuccess
        if ($script:State.Step4Result -eq "未执行") { $script:State.Step4Result = "未安装 / 已卸载" }
    } else {
        $btnUninstRiot.Enabled = $true
        if ($others.Count -gt 0) {
            $oNames = ($others | ForEach-Object { $_.DisplayName }) -join "、"
            $lblP4Status.Text = "⚠️ 提醒：电脑上还有其他拳头游戏（$oNames），官方程序可能会阻止卸载 Riot Client。如需彻底卸载，建议先在系统「设置 → 应用」中卸掉它们。"
            $lblP4Status.ForeColor = $colorWarnFg
        } else {
            $lblP4Status.Text = "已找到 Riot Client，请点击上方蓝色按钮一键卸载。"
            $lblP4Status.ForeColor = [System.Drawing.Color]::FromArgb(60, 64, 67)
        }
    }

    $vgCard.Visible = ($null -ne $script:CurrentVgEntry) -or (Test-Path -LiteralPath "C:\Program Files\Riot Vanguard\installer.exe")
}

$btnCancelRiotWait.Add_Click({
    if ($btnCancelRiotWait.Tag) {
        & $btnCancelRiotWait.Tag $false "用户手动停止等待"
        $lblP4Status.Text = "已停止等待。您可以重新点击卸载，或者点击右下角「下一步」。"
        $lblP4Status.ForeColor = $colorWarnFg
    }
})

$btnUninstRiot.Add_Click({
    $lblP4Status.Text = "正在再次关闭残留后台进程，请稍候..."
    $lblP4Status.ForeColor = $colorInfoFg
    $form.Refresh()
    $null = Stop-RiotAndVanguardProcesses -StopVgcService
    Refresh-Page4Riot
    if (-not $script:CurrentRiotEntry) { return }

    Start-GuidedUninstall -AppEntry $script:CurrentRiotEntry -FriendlyLabel "Riot Client" `
        -StatusLabel $lblP4Status -ProgressBar $pbRiot -ActionButton $btnUninstRiot -CancelWaitButton $btnCancelRiotWait `
        -OnFinished {
            param($ok, $summary)
            $script:State.Step4Result = $summary
            if ($ok) { Refresh-Page4Riot }
        }
})

$btnUninstVg.Add_Click({
    $confirm = [System.Windows.Forms.MessageBox]::Show(
        "确定要一并卸载 Riot Vanguard 反作弊吗？`r`n`r`n卸载反作弊驱动后，可能需要重启一次电脑才能完全释放文件。",
        "确认卸载 Riot Vanguard",
        [System.Windows.Forms.MessageBoxButtons]::YesNo,
        [System.Windows.Forms.MessageBoxIcon]::Question
    )
    if ($confirm -ne [System.Windows.Forms.DialogResult]::Yes) { return }

    $null = Stop-RiotAndVanguardProcesses -StopVgcService
    try { $null = & sc.exe stop vgc 2>&1; $null = & sc.exe stop vgk 2>&1 } catch {}

    if ($script:CurrentVgEntry) {
        Start-GuidedUninstall -AppEntry $script:CurrentVgEntry -FriendlyLabel "Riot Vanguard" `
            -StatusLabel $lblP4Status -ProgressBar $pbRiot -ActionButton $btnUninstVg -CancelWaitButton $btnCancelRiotWait `
            -OnFinished {
                param($ok, $summary)
                $script:State.VanguardResult = if ($ok) { "已卸载（建议稍后重启）" } else { $summary }
                Refresh-Page4Riot
            }
    } elseif (Test-Path -LiteralPath "C:\Program Files\Riot Vanguard\installer.exe") {
        Start-Process -FilePath "C:\Program Files\Riot Vanguard\installer.exe" -ArgumentList "--uninstall"
        $script:State.VanguardResult = "已启动卸载程序"
        $lblP4Status.Text = "已启动 Riot Vanguard 卸载程序，请在弹出的窗口中完成确认。"
        $lblP4Status.ForeColor = $colorInfoFg
    }
})

# ==============================================================================
# 第 5 页：安全清理残留文件夹（小白最怕误删，逐项展示 + 可打开看一眼 + 可一键还原）
# ==============================================================================
$p5 = $pages[5]
$p5Title = New-Object System.Windows.Forms.Label
$p5Title.Text = "第 5 步：安全检查与清理残留文件夹（此步可跳过）"
$p5Title.Font = $fontTitle
$p5Title.Location = New-Object System.Drawing.Point(28, 22)
$p5Title.Size = New-Object System.Drawing.Size(624, 34)
$p5.Controls.Add($p5Title)

$p5Warn = New-CalloutBox -Text "🛡️ 安心保障：这一步可跳过！即使清理也绝不永久删除——默认移入安全隔离区并生成「一键还原」，发现问题可随时原路恢复！" -X 28 -Y 64 -W 624 -H 74 -BgColor $colorWarnBg -FgColor $colorWarnFg
$p5.Controls.Add($p5Warn.Panel)

$p5ListHost = New-Object System.Windows.Forms.FlowLayoutPanel
$p5ListHost.Location = New-Object System.Drawing.Point(28, 148)
$p5ListHost.Size = New-Object System.Drawing.Size(624, 232)
$p5ListHost.AutoScroll = $true
$p5ListHost.FlowDirection = [System.Windows.Forms.FlowDirection]::TopDown
$p5ListHost.WrapContents = $false
$p5ListHost.BorderStyle = [System.Windows.Forms.BorderStyle]::FixedSingle
$p5ListHost.BackColor = [System.Drawing.Color]::FromArgb(250, 251, 252)
$p5.Controls.Add($p5ListHost)

$rbQuarantine = New-Object System.Windows.Forms.RadioButton
$rbQuarantine.Text = "方式 1：安全隔离移动 + 自动生成「一键还原」工具（推荐，随时原路复原）"
$rbQuarantine.Location = New-Object System.Drawing.Point(28, 392)
$rbQuarantine.Size = New-Object System.Drawing.Size(624, 24)
$rbQuarantine.Checked = $true
$rbQuarantine.Font = $fontNormal
$p5.Controls.Add($rbQuarantine)

$rbRecycle = New-Object System.Windows.Forms.RadioButton
$rbRecycle.Text = "方式 2：移入 Windows 桌面回收站（可在桌面回收站手动还原）"
$rbRecycle.Location = New-Object System.Drawing.Point(28, 420)
$rbRecycle.Size = New-Object System.Drawing.Size(624, 24)
$rbRecycle.Font = $fontNormal
$p5.Controls.Add($rbRecycle)

$btnCleanChecked = New-StyledButton -Text "安全清理已勾选的项目" -X 28 -Y 456 -W 230 -H 42 -Style Success
$p5.Controls.Add($btnCleanChecked)

$lblP5Status = New-Object System.Windows.Forms.Label
$lblP5Status.Location = New-Object System.Drawing.Point(272, 456)
$lblP5Status.Size = New-Object System.Drawing.Size(380, 56)
$lblP5Status.Font = $fontSmall
$lblP5Status.ForeColor = $colorMuted
$p5.Controls.Add($lblP5Status)

$script:Page5CheckItems = New-Object System.Collections.ArrayList

function Refresh-Page5Folders {
    $p5ListHost.Controls.Clear()
    $script:Page5CheckItems.Clear()

    $candidates = @()
    if (-not [string]::IsNullOrWhiteSpace($script:State.SelectedValorantDir)) {
        $candidates += [PSCustomObject]@{ Label = "VALORANT 安装文件夹"; Path = $script:State.SelectedValorantDir; Category = "InstallDir" }
    }
    if (-not [string]::IsNullOrWhiteSpace($script:State.SelectedRiotDir)) {
        $candidates += [PSCustomObject]@{ Label = "Riot Client 安装文件夹"; Path = $script:State.SelectedRiotDir; Category = "InstallDir" }
    }
    foreach ($def in @("C:\Riot Games\VALORANT", "C:\Riot Games\Riot Client")) {
        $candidates += [PSCustomObject]@{ Label = "默认残留目录"; Path = $def; Category = "InstallDir" }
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
        $emptyLbl = New-Object System.Windows.Forms.Label
        $emptyLbl.Text = "✅ 非常干净！电脑上已经没有任何 VALORANT 或 Riot Client 残留文件夹，请直接点击右下角「下一步」完成！"
        $emptyLbl.Font = $fontSubTitle
        $emptyLbl.ForeColor = $colorSuccess
        $emptyLbl.Size = New-Object System.Drawing.Size(590, 96)
        $emptyLbl.Padding = New-Object System.Windows.Forms.Padding(12, 18, 12, 12)
        $p5ListHost.Controls.Add($emptyLbl)
        $btnCleanChecked.Enabled = $false
        $lblP5Status.Text = "无需清理残留文件夹。"
        return
    }

    $btnCleanChecked.Enabled = $true
    $lblP5Status.Text = "请先点击「打开看一眼」核对文件夹内容，确认无误后再打勾清理（默认均未勾选）。"

    foreach ($item in $existingItems) {
        $safety = Test-PathSafety -Path $item.Path -Category $item.Category
        $sz = Get-FolderSizeMB -Path $item.Path

        $row = New-Object System.Windows.Forms.Panel
        $row.Size = New-Object System.Drawing.Size(596, 78)
        $row.BackColor = [System.Drawing.Color]::White
        $row.Margin = New-Object System.Windows.Forms.Padding(6, 6, 6, 2)
        $row.BorderStyle = [System.Windows.Forms.BorderStyle]::FixedSingle

        $chk = New-Object System.Windows.Forms.CheckBox
        $chk.Location = New-Object System.Drawing.Point(10, 10)
        $chk.Size = New-Object System.Drawing.Size(448, 24)
        $chk.Font = $fontSubTitle
        $chk.Text = "$($item.Label)（约 $sz MB）"
        $chk.Checked = $false
        $chk.Enabled = $safety.IsSafe
        $row.Controls.Add($chk)

        $btnOpen = New-StyledButton -Text "打开看一眼" -X 476 -Y 8 -W 106 -H 28 -Style Secondary
        $btnOpen.Tag = $item.Path
        $btnOpen.Add_Click({
            param($sender, $e)
            if (Test-Path -LiteralPath $sender.Tag) {
                Start-Process "explorer.exe" -ArgumentList "`"$($sender.Tag)`""
            }
        })
        $row.Controls.Add($btnOpen)

        $pathLbl = New-Object System.Windows.Forms.Label
        $pathLbl.Location = New-Object System.Drawing.Point(28, 36)
        $pathLbl.Size = New-Object System.Drawing.Size(556, 18)
        $pathLbl.Font = $fontSmall
        $pathLbl.ForeColor = $colorMuted
        $pathLbl.Text = "位置：$($item.Path)"
        $row.Controls.Add($pathLbl)

        $safeLbl = New-Object System.Windows.Forms.Label
        $safeLbl.Location = New-Object System.Drawing.Point(28, 54)
        $safeLbl.Size = New-Object System.Drawing.Size(556, 18)
        $safeLbl.Font = $fontSmall
        if ($safety.IsSafe) {
            $safeLbl.Text = "✅ 安全体检通过：未发现其他软件，可勾选后安全移除"
            $safeLbl.ForeColor = $colorSuccess
        } else {
            $safeLbl.Text = "🛡️ 已自动保护（禁止勾选）：$($safety.Reasons -join ' ')"
            $safeLbl.ForeColor = $colorDangerFg
        }
        $row.Controls.Add($safeLbl)

        $p5ListHost.Controls.Add($row)
        [void]$script:Page5CheckItems.Add([PSCustomObject]@{
            CheckBox = $chk
            Path     = $item.Path
            Category = $item.Category
        })
    }
}

$btnCleanChecked.Add_Click({
    $selected = @($script:Page5CheckItems | Where-Object { $_.CheckBox.Enabled -and $_.CheckBox.Checked })
    if ($selected.Count -eq 0) {
        [System.Windows.Forms.MessageBox]::Show(
            "您还没有勾选任何文件夹。`r`n`r`n如果想清理，请先在上方文件夹前面的小方框里打勾；如果不想清理，直接点右下角「跳过此步」即可！",
            "尚未勾选项目",
            [System.Windows.Forms.MessageBoxButtons]::OK,
            [System.Windows.Forms.MessageBoxIcon]::Information
        ) | Out-Null
        return
    }

    $mode = if ($rbRecycle.Checked) { "RecycleBin" } else { "Quarantine" }
    $modeName = if ($mode -eq "RecycleBin") { "移入 Windows 回收站" } else { "安全隔离移动（可一键还原）" }
    $confirm = [System.Windows.Forms.MessageBox]::Show(
        "即将把已勾选的 $($selected.Count) 个文件夹以「$modeName」方式移除（不会永久删除）。`r`n`r`n是否立即执行？",
        "确认安全清理",
        [System.Windows.Forms.MessageBoxButtons]::YesNo,
        [System.Windows.Forms.MessageBoxIcon]::Question
    )
    if ($confirm -ne [System.Windows.Forms.DialogResult]::Yes) { return }

    $btnCleanChecked.Enabled = $false
    $okCnt = 0
    $failMsgs = @()

    foreach ($s in $selected) {
        $res = Remove-ItemRecoverably -TargetPath $s.Path -Category $s.Category -Mode $mode
        if ($res.Success) {
            $okCnt++
            $script:State.Step5CleanedCount++
        } else {
            $failMsgs += "$($s.Path)：$($res.Message)"
        }
    }

    # 若 C:\Riot Games 已完全为空，安全清理空壳
    if (Test-Path -LiteralPath "C:\Riot Games") {
        $rem = @(Get-ChildItem -LiteralPath "C:\Riot Games" -Force -ErrorAction SilentlyContinue)
        if ($rem.Count -eq 0) {
            try { Remove-Item -LiteralPath "C:\Riot Games" -Force -ErrorAction SilentlyContinue } catch {}
        }
    }

    Refresh-Page5Folders
    if ($failMsgs.Count -eq 0) {
        $lblP5Status.Text = "✅ 已成功安全移除 $okCnt 个项目！请点击右下角「下一步」查看完成报告。"
        $lblP5Status.ForeColor = $colorSuccess
    } else {
        $lblP5Status.Text = "已移除 $okCnt 项，有 $($failMsgs.Count) 项被占用未能移动（原文件完整无损）。"
        $lblP5Status.ForeColor = $colorWarnFg
        [System.Windows.Forms.MessageBox]::Show(
            "以下项目因为正被打开或占用，暂时未能移动（请关闭对应的文件夹窗口后重试，或直接跳过）：`r`n`r`n" + ($failMsgs -join "`r`n"),
            "部分文件夹被占用",
            [System.Windows.Forms.MessageBoxButtons]::OK,
            [System.Windows.Forms.MessageBoxIcon]::Warning
        ) | Out-Null
    }
})

# ==============================================================================
# 第 6 页：全部完成 + 后悔药（一键还原入口）
# ==============================================================================
$p6 = $pages[6]
$p6Title = New-Object System.Windows.Forms.Label
$p6Title.Text = "🎉 全部完成！卸载与安全清理报告"
$p6Title.Font = $fontTitle
$p6Title.ForeColor = $colorSuccess
$p6Title.Location = New-Object System.Drawing.Point(28, 22)
$p6Title.Size = New-Object System.Drawing.Size(624, 34)
$p6.Controls.Add($p6Title)

$txtFinalReport = New-Object System.Windows.Forms.TextBox
$txtFinalReport.Multiline = $true
$txtFinalReport.ReadOnly = $true
$txtFinalReport.BackColor = [System.Drawing.Color]::FromArgb(248, 249, 250)
$txtFinalReport.BorderStyle = [System.Windows.Forms.BorderStyle]::FixedSingle
$txtFinalReport.Font = $fontNormal
$txtFinalReport.Location = New-Object System.Drawing.Point(28, 72)
$txtFinalReport.Size = New-Object System.Drawing.Size(624, 170)
$p6.Controls.Add($txtFinalReport)

$restoreCard = New-Object System.Windows.Forms.Panel
$restoreCard.Location = New-Object System.Drawing.Point(28, 260)
$restoreCard.Size = New-Object System.Drawing.Size(624, 170)
$restoreCard.BackColor = [System.Drawing.Color]::FromArgb(230, 244, 234)
$restoreCard.Visible = $false
$p6.Controls.Add($restoreCard)

$lblResTitle = New-Object System.Windows.Forms.Label
$lblResTitle.Text = "🛡️ 您的「后悔药」已自动准备好（未永久删除任何文件）"
$lblResTitle.Font = $fontSubTitle
$lblResTitle.ForeColor = $colorSuccess
$lblResTitle.Location = New-Object System.Drawing.Point(16, 14)
$lblResTitle.Size = New-Object System.Drawing.Size(590, 26)
$restoreCard.Controls.Add($lblResTitle)

$lblResDesc = New-Object System.Windows.Forms.Label
$lblResDesc.Location = New-Object System.Drawing.Point(16, 46)
$lblResDesc.Size = New-Object System.Drawing.Size(590, 62)
$lblResDesc.Font = $fontNormal
$lblResDesc.ForeColor = [System.Drawing.Color]::FromArgb(19, 115, 51)
$restoreCard.Controls.Add($lblResDesc)

$btnOpenBackupDir = New-StyledButton -Text "打开「一键还原」所在文件夹" -X 16 -Y 118 -W 250 -H 36 -Style Success
$btnOpenBackupDir.Add_Click({
    if (Test-Path -LiteralPath $script:SessionBackupDir) {
        Start-Process "explorer.exe" -ArgumentList "`"$($script:SessionBackupDir)`""
    }
})
$restoreCard.Controls.Add($btnOpenBackupDir)

$btnOpenLog = New-StyledButton -Text "查看本次详细日志" -X 28 -Y 454 -W 180 -H 34 -Style Secondary
$btnOpenLog.Add_Click({
    if (Test-Path -LiteralPath $script:LogPath) {
        Start-Process "notepad.exe" -ArgumentList "`"$($script:LogPath)`""
    }
})
$p6.Controls.Add($btnOpenLog)

function Refresh-Page6Summary {
    $lines = @(
        "本次卸载向导执行汇总：",
        "--------------------------------------------------",
        "1. 关闭后台程序（Riot Client / Vanguard 托盘）：$(if ($script:State.Step2Done) { '已确认干净' } else { '已跳过' })",
        "2. 卸载 VALORANT（无畏契约）：$($script:State.Step3Result)",
        "3. 卸载 Riot Client（拳头客户端）：$($script:State.Step4Result)",
        "4. Riot Vanguard 反作弊：$($script:State.VanguardResult)",
        "5. 安全清理残留文件夹：共移除 $($script:State.Step5CleanedCount) 个项目"
    )
    $txtFinalReport.Text = ($lines -join "`r`n")

    if ($script:MovedRecords.Count -gt 0 -or $script:RegistryBackups.Count -gt 0) {
        $restoreCard.Visible = $true
        $lblResDesc.Text = "如果过几天发现电脑上其他软件有任何异常，随时双击备份文件夹里的「一键还原.bat」，所有文件都会原路恢复！确认一切正常后再手动删掉隔离目录即可。`r`n备份位置：$($script:SessionBackupDir)"
    } else {
        $restoreCard.Visible = $false
    }
}

# ==============================================================================
# 步骤切换与导航逻辑
# ==============================================================================
function Show-Step {
    param([int]$Step)
    $script:State.CurrentStep = $Step

    for ($s = 1; $s -le 6; $s++) {
        $pages[$s].Visible = ($s -eq $Step)
        $sl = $sideLabels[$s - 1]
        if ($s -lt $Step) {
            $sl.Text = "✅  $($stepTitles[$s - 1])"
            $sl.ForeColor = $colorSuccess
            $sl.BackColor = $colorBgSide
            $sl.Font = $fontNormal
        } elseif ($s -eq $Step) {
            $sl.Text = "▶  $($stepTitles[$s - 1])"
            $sl.ForeColor = $colorPrimary
            $sl.BackColor = $colorInfoBg
            $sl.Font = $fontSideAct
        } else {
            $sl.Text = "○  $($stepTitles[$s - 1])"
            $sl.ForeColor = $colorMuted
            $sl.BackColor = $colorBgSide
            $sl.Font = $fontNormal
        }
    }

    $btnBack.Visible = ($Step -gt 1 -and $Step -lt 6)
    $btnSkip.Visible = ($Step -ge 2 -and $Step -le 5)

    switch ($Step) {
        1 {
            Refresh-Page1Detection
            $btnNext.Text = "开始第 2 步：关闭后台 →"
            $lblFooterNote.Text = "第 1 / 6 步：确认游戏文件夹"
        }
        2 {
            Refresh-Page2Processes
            $btnNext.Text = "下一步：卸载 VALORANT →"
            $lblFooterNote.Text = "第 2 / 6 步：关闭后台程序"
        }
        3 {
            Refresh-Page3Valorant
            $btnNext.Text = "下一步：卸载 Riot Client →"
            $lblFooterNote.Text = "第 3 / 6 步：卸载无畏契约"
        }
        4 {
            Refresh-Page4Riot
            $btnNext.Text = "下一步：检查残留文件夹 →"
            $lblFooterNote.Text = "第 4 / 6 步：卸载拳头客户端"
        }
        5 {
            Refresh-Page5Folders
            $btnSkip.Text = "跳过，直接完成"
            $btnNext.Text = "下一步：查看完成报告 →"
            $lblFooterNote.Text = "第 5 / 6 步：可选安全清理"
        }
        6 {
            Refresh-Page6Summary
            $btnNext.Text = "完成并关闭"
            $lblFooterNote.Text = "全部步骤已完成"
        }
    }
    if ($Step -ne 5) { $btnSkip.Text = "跳过此步" }
}

$btnBack.Add_Click({
    if ($script:State.CurrentStep -gt 1) {
        Show-Step ($script:State.CurrentStep - 1)
    }
})

$btnSkip.Add_Click({
    if ($script:State.CurrentStep -lt 6) {
        Show-Step ($script:State.CurrentStep + 1)
    }
})

$btnNext.Add_Click({
    if ($script:State.CurrentStep -lt 6) {
        Show-Step ($script:State.CurrentStep + 1)
    } else {
        $form.Close()
    }
})

$form.Add_FormClosing({
    if ($script:State.ActiveTimer) {
        try {
            $script:State.ActiveTimer.Stop()
            $script:State.ActiveTimer.Dispose()
        } catch {}
    }
    if ($script:QrHideTimer) {
        try {
            $script:QrHideTimer.Stop()
            $script:QrHideTimer.Dispose()
        } catch {}
    }
    if ($script:SponsorQrImage) {
        try { $script:SponsorQrImage.Dispose() } catch {}
    }
})

# 初始化到第 1 步
Show-Step 1

if (-not [string]::IsNullOrWhiteSpace($CaptureScreenshots)) {
    if (-not (Test-Path -LiteralPath $CaptureScreenshots)) {
        New-Item -ItemType Directory -Path $CaptureScreenshots -Force | Out-Null
    }
    $form.StartPosition = [System.Windows.Forms.FormStartPosition]::Manual
    $form.Location = New-Object System.Drawing.Point(-32000, -32000)
    $form.ShowInTaskbar = $false
    $form.Show()
    [System.Windows.Forms.Application]::DoEvents()

    for ($stepIdx = 1; $stepIdx -le 6; $stepIdx++) {
        Show-Step $stepIdx
        $qrPopup.Visible = $false
        $form.Refresh()
        [System.Windows.Forms.Application]::DoEvents()
        $bmp = New-Object System.Drawing.Bitmap($form.Width, $form.Height)
        $form.DrawToBitmap($bmp, (New-Object System.Drawing.Rectangle(0, 0, $form.Width, $form.Height)))
        $outPng = Join-Path $CaptureScreenshots "step$stepIdx.png"
        $bmp.Save($outPng, [System.Drawing.Imaging.ImageFormat]::Png)
        $bmp.Dispose()
    }

    # 额外截取一张第 1 步悬停 GitHub 链接弹出赞赏码的实际效果图（将悬浮面板合成到顶层）
    Show-Step 1
    $qrPopup.Visible = $true
    $qrPopup.BringToFront()
    $form.Refresh()
    [System.Windows.Forms.Application]::DoEvents()
    $bmpQr = New-Object System.Drawing.Bitmap($form.Width, $form.Height)
    $form.DrawToBitmap($bmpQr, (New-Object System.Drawing.Rectangle(0, 0, $form.Width, $form.Height)))
    $popupBmp = New-Object System.Drawing.Bitmap($qrPopup.Width, $qrPopup.Height)
    $qrPopup.DrawToBitmap($popupBmp, (New-Object System.Drawing.Rectangle(0, 0, $qrPopup.Width, $qrPopup.Height)))
    $clientScreen = $form.PointToScreen([System.Drawing.Point]::Empty)
    $offsetX = ($clientScreen.X - $form.Left) + $qrPopup.Left
    $offsetY = ($clientScreen.Y - $form.Top) + $qrPopup.Top
    $gfx = [System.Drawing.Graphics]::FromImage($bmpQr)
    $gfx.DrawImage($popupBmp, $offsetX, $offsetY)
    $gfx.Dispose()
    $popupBmp.Dispose()
    $bmpQr.Save((Join-Path $CaptureScreenshots "sponsor_hover.png"), [System.Drawing.Imaging.ImageFormat]::Png)
    $bmpQr.Dispose()

    $form.Close()
    $form.Dispose()
    Write-Output "SCREENSHOTS CAPTURED to $CaptureScreenshots"
    exit 0
}

if ($SelfTest) {
    # 自动化无阻塞界面初始化自检（验证窗体、所有 6 个页面与赞赏码悬浮弹窗零异常构建）
    if ($null -eq $script:SponsorQrImage) {
        Write-Error "Sponsor QR image failed to load from: $qrImagePath"
        exit 1
    }
    $qrPopup.Visible = $true
    $qrPopup.BringToFront()
    $qrPopup.Visible = $false
    for ($stepIdx = 1; $stepIdx -le 6; $stepIdx++) {
        Show-Step $stepIdx
    }
    $form.Dispose()
    Write-Output "GUI SELF-TEST PASSED (All 6 wizard steps + GitHub link & sponsor QR popup verified)"
    exit 0
}

[void]$form.ShowDialog()
