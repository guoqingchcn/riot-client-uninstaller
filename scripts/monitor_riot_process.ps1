<#
.SYNOPSIS
    只读过程监测与诊断报告生成工具（不修改、不结束进程、不删除任何文件）。
    用于实测 VALORANT / Riot Client 运行或卸载全过程，生成脱敏的纯文本诊断报告。
#>
param(
    [switch]$SelfTest
)

$ErrorActionPreference = 'Stop'

# 非自检模式下请求管理员权限，以便完整读取进程路径与 vgc/vgk 服务状态（工具本身完全只读）
$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole(
    [Security.Principal.WindowsBuiltInRole]::Administrator
)
if (-not $isAdmin -and -not $SelfTest) {
    Write-Host "正在请求管理员权限以完整监测进程与服务状态（本工具仅只读监测，不会修改系统）..." -ForegroundColor Yellow
    try {
        $quotedPath = '"' + ($PSCommandPath -replace '"', '\"') + '"'
        Start-Process -FilePath "powershell.exe" -ArgumentList "-NoProfile -ExecutionPolicy Bypass -File $quotedPath" -Verb RunAs
        exit 0
    } catch {
        Write-Host "未获取管理员权限，将以普通权限继续监测（部分系统进程路径可能无法读取）。" -ForegroundColor Yellow
    }
}

try {
    [Console]::OutputEncoding = [System.Text.Encoding]::UTF8
    $OutputEncoding = [System.Text.Encoding]::UTF8
} catch {}

$Host.UI.RawUI.WindowTitle = "VALORANT / Riot Client 过程监测工具（只读）"

$script:BaseDir = if ((Split-Path -Leaf $PSScriptRoot) -ieq "scripts") { Split-Path -Parent $PSScriptRoot } else { $PSScriptRoot }
$script:SessionId = Get-Date -Format "yyyyMMdd_HHmmss"
$script:ReportPath = Join-Path $script:BaseDir "riot_monitor_report_$($script:SessionId).txt"
$script:Lines = New-Object System.Collections.ArrayList
$script:MatchPattern = "Riot|VALORANT|Vanguard|vgtray|vgc|vgk|League"

function Sanitize-Text {
    param([string]$Text)
    if ([string]::IsNullOrWhiteSpace($Text)) { return "" }
    $out = $Text
    if ($env:USERNAME) {
        $escapedUser = [Regex]::Escape($env:USERNAME)
        $out = [Regex]::Replace($out, "(?i)(C:\\Users\\)$escapedUser\b", '${1}<USER>')
        $out = [Regex]::Replace($out, "(?i)\b$escapedUser\b", "<USER>")
    }
    if ($env:COMPUTERNAME) {
        $escapedHost = [Regex]::Escape($env:COMPUTERNAME)
        $out = [Regex]::Replace($out, "(?i)\b$escapedHost\b", "<PC>")
    }
    # 脱敏命令行中可能出现的 token/secret/auth/session 参数值
    $out = [Regex]::Replace($out, '(?i)(token|secret|auth|session|password|key)=([^\s"]+)', '$1=<REDACTED>')
    return $out
}

function Add-ReportLine {
    param(
        [string]$Text,
        [switch]$Echo,
        [ConsoleColor]$Color = [ConsoleColor]::Gray
    )
    $clean = Sanitize-Text $Text
    [void]$script:Lines.Add($clean)
    if ($Echo) {
        Write-Host $clean -ForegroundColor $Color
    }
}

function Get-RiotUninstallSnapshot {
    $regPaths = @(
        "HKCU:\Software\Microsoft\Windows\CurrentVersion\Uninstall\*",
        "HKLM:\Software\Microsoft\Windows\CurrentVersion\Uninstall\*",
        "HKLM:\Software\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*"
    )
    $items = @()
    foreach ($rp in $regPaths) {
        if (-not (Test-Path $rp)) { continue }
        foreach ($prop in @(Get-ItemProperty -Path $rp -ErrorAction SilentlyContinue)) {
            $dn = [string]$prop.DisplayName
            $cn = [string]$prop.PSChildName
            $pub = [string]$prop.Publisher
            if ($dn -match $script:MatchPattern -or $cn -match $script:MatchPattern -or $pub -match "Riot") {
                $uninst = [string]$prop.UninstallString
                $exeExists = "N/A"
                if ($uninst -match '^"([^"]+)"') {
                    $exeExists = (Test-Path -LiteralPath $matches[1]).ToString()
                } elseif ($uninst -match '^(.+?\.exe)') {
                    $exeExists = (Test-Path -LiteralPath $matches[1].Trim()).ToString()
                }
                $keyPath = ($prop.PSPath -replace '^Microsoft\.PowerShell\.Core\\Registry::', '')
                $items += [PSCustomObject]@{
                    KeyPath              = $keyPath
                    DisplayName          = $dn
                    DisplayVersion       = [string]$prop.DisplayVersion
                    Publisher            = $pub
                    InstallLocation      = [string]$prop.InstallLocation
                    UninstallString      = $uninst
                    QuietUninstallString = [string]$prop.QuietUninstallString
                    DisplayIcon          = [string]$prop.DisplayIcon
                    UninstallExeExists   = $exeExists
                }
            }
        }
    }
    return @($items)
}

function Get-RiotServicesSnapshot {
    $svcs = @()
    try {
        $all = @(Get-CimInstance Win32_Service -ErrorAction SilentlyContinue | Where-Object {
            $_.Name -match "^(vgc|vgk)$" -or $_.Name -match "Riot|Vanguard" -or $_.DisplayName -match "Riot|Vanguard" -or ([string]$_.PathName) -match "Riot|Vanguard"
        })
        foreach ($s in $all) {
            $svcs += [PSCustomObject]@{
                Name        = $s.Name
                DisplayName = $s.DisplayName
                State       = $s.State
                StartMode   = $s.StartMode
                PathName    = [string]$s.PathName
            }
        }
    } catch {
        foreach ($sn in @("vgc", "vgk")) {
            $s = Get-Service -Name $sn -ErrorAction SilentlyContinue
            if ($s) {
                $svcs += [PSCustomObject]@{
                    Name        = $s.Name
                    DisplayName = $s.DisplayName
                    State       = [string]$s.Status
                    StartMode   = [string]$s.StartType
                    PathName    = ""
                }
            }
        }
    }
    return @($svcs)
}

function Get-RiotProcessesSnapshot {
    $result = @{}

    # 先通过 Get-Process 获取窗口标题与描述信息
    $procMap = @{}
    foreach ($gp in @(Get-Process -ErrorAction SilentlyContinue)) {
        $procMap[$gp.Id] = $gp
    }

    # 通过 Win32_Process 获取完整 ExecutablePath、CommandLine 和 ParentProcessId；受限时自动降级为 Get-Process
    $cimList = @()
    try {
        $cimList = @(Get-CimInstance Win32_Process -ErrorAction Stop)
    } catch {
        $cimList = @()
    }

    if ($cimList.Count -gt 0) {
        foreach ($cp in $cimList) {
            $pidInt = [int]$cp.ProcessId
            $name = [string]$cp.Name
            $exePath = [string]$cp.ExecutablePath
            $cmdLine = [string]$cp.CommandLine
            $desc = ""
            $winTitle = ""

            if ($procMap.ContainsKey($pidInt)) {
                try { $desc = [string]$procMap[$pidInt].Description } catch {}
                try { $winTitle = [string]$procMap[$pidInt].MainWindowTitle } catch {}
            }

            $isMatch = (
                $name -match "^(Riot|VALORANT|vgtray|vgc|League)" -or
                $exePath -match "Riot Games|Riot Client|Riot Vanguard|VALORANT" -or
                $desc -match "Riot Client|Vanguard tray notification|VALORANT" -or
                $cmdLine -match "--uninstall-product=|RiotClientServices"
            )
            if ($pidInt -eq $PID) { $isMatch = $false }

            if ($isMatch) {
                $result[$pidInt] = [PSCustomObject]@{
                    PID             = $pidInt
                    ParentPID       = [int]$cp.ParentProcessId
                    Name            = $name
                    Description     = $desc
                    MainWindowTitle = $winTitle
                    ExecutablePath  = $exePath
                    CommandLine     = $cmdLine
                }
            }
        }
    } else {
        foreach ($gp in $procMap.Values) {
            $pidInt = [int]$gp.Id
            if ($pidInt -eq $PID) { continue }
            $name = [string]$gp.ProcessName
            $desc = ""; $winTitle = ""; $exePath = ""
            try { $desc = [string]$gp.Description } catch {}
            try { $winTitle = [string]$gp.MainWindowTitle } catch {}
            try { $exePath = [string]$gp.Path } catch {}

            $isMatch = (
                $name -match "^(Riot|VALORANT|vgtray|vgc|League)" -or
                $exePath -match "Riot Games|Riot Client|Riot Vanguard|VALORANT" -or
                $desc -match "Riot Client|Vanguard tray notification|VALORANT"
            )
            if ($isMatch) {
                $result[$pidInt] = [PSCustomObject]@{
                    PID             = $pidInt
                    ParentPID       = 0
                    Name            = $name
                    Description     = $desc
                    MainWindowTitle = $winTitle
                    ExecutablePath  = $exePath
                    CommandLine     = ""
                }
            }
        }
    }
    return $result
}

function Get-RiotFoldersSnapshot {
    param($UninstallEntries)

    $paths = New-Object System.Collections.ArrayList
    foreach ($d in @(
        "C:\Riot Games",
        "C:\Riot Games\Riot Client",
        "C:\Riot Games\VALORANT",
        "C:\Program Files\Riot Vanguard",
        (Join-Path $env:LOCALAPPDATA "Riot Games"),
        (Join-Path $env:PROGRAMDATA "Riot Games")
    )) {
        if ($d) { [void]$paths.Add($d) }
    }

    foreach ($u in @($UninstallEntries)) {
        if ($u.InstallLocation) { [void]$paths.Add($u.InstallLocation.TrimEnd('\')) }
        if ($u.UninstallString -match '^"([^"]+)"') {
            $p = Split-Path -Parent $matches[1]
            if ($p) { [void]$paths.Add($p.TrimEnd('\')) }
        }
    }

    $uniquePaths = @($paths | Where-Object { $_ } | Select-Object -Unique)
    $out = @()
    foreach ($up in $uniquePaths) {
        if (Test-Path -LiteralPath $up) {
            $children = @(Get-ChildItem -LiteralPath $up -Force -ErrorAction SilentlyContinue)
            $topNames = ($children | Select-Object -First 15 | ForEach-Object {
                if ($_.PSIsContainer) { "[DIR] $($_.Name)" } else { $_.Name }
            }) -join ", "
            $sizeMB = 0.0
            try {
                $sum = (Get-ChildItem -LiteralPath $up -Recurse -File -Force -ErrorAction SilentlyContinue | Measure-Object -Property Length -Sum).Sum
                if ($sum) { $sizeMB = [Math]::Round($sum / 1MB, 2) }
            } catch {}
            $out += [PSCustomObject]@{
                Path      = $up
                Exists    = $true
                ItemCount = $children.Count
                SizeMB    = $sizeMB
                TopItems  = $topNames
            }
        } else {
            $out += [PSCustomObject]@{
                Path      = $up
                Exists    = $false
                ItemCount = 0
                SizeMB    = 0
                TopItems  = ""
            }
        }
    }
    return @($out)
}

function Write-SnapshotToReport {
    param(
        [string]$Title,
        $UninstallEntries,
        $Services,
        $ProcessMap,
        $Folders
    )
    Add-ReportLine ""
    Add-ReportLine "======================================================================"
    Add-ReportLine "  $Title ($(Get-Date -Format 'yyyy-MM-dd HH:mm:ss'))"
    Add-ReportLine "======================================================================"

    Add-ReportLine "[1] 注册表卸载项 (共 $($UninstallEntries.Count) 项):"
    if ($UninstallEntries.Count -eq 0) {
        Add-ReportLine "  (无)"
    } else {
        foreach ($u in $UninstallEntries) {
            Add-ReportLine "  - DisplayName: $($u.DisplayName) | Version: $($u.DisplayVersion) | Publisher: $($u.Publisher)"
            Add-ReportLine "    KeyPath: $($u.KeyPath)"
            Add-ReportLine "    InstallLocation: $($u.InstallLocation)"
            Add-ReportLine "    UninstallString: $($u.UninstallString) (ExeExists=$($u.UninstallExeExists))"
            if ($u.QuietUninstallString) {
                Add-ReportLine "    QuietUninstallString: $($u.QuietUninstallString)"
            }
        }
    }

    Add-ReportLine ""
    Add-ReportLine "[2] 相关 Windows 服务 (共 $($Services.Count) 项):"
    if ($Services.Count -eq 0) {
        Add-ReportLine "  (无)"
    } else {
        foreach ($s in $Services) {
            Add-ReportLine "  - $($s.Name) ($($s.DisplayName)): State=$($s.State), StartMode=$($s.StartMode), Path=$($s.PathName)"
        }
    }

    Add-ReportLine ""
    Add-ReportLine "[3] 正在运行的相关进程 (共 $($ProcessMap.Count) 个):"
    if ($ProcessMap.Count -eq 0) {
        Add-ReportLine "  (无)"
    } else {
        foreach ($k in ($ProcessMap.Keys | Sort-Object)) {
            $p = $ProcessMap[$k]
            Add-ReportLine "  - PID=$($p.PID) PPID=$($p.ParentPID) Name=$($p.Name) Desc='$($p.Description)' WinTitle='$($p.MainWindowTitle)'"
            Add-ReportLine "    Path=$($p.ExecutablePath)"
            if ($p.CommandLine) { Add-ReportLine "    Cmd=$($p.CommandLine)" }
        }
    }

    Add-ReportLine ""
    Add-ReportLine "[4] 相关目录状态:"
    foreach ($f in $Folders) {
        if ($f.Exists) {
            Add-ReportLine "  - [存在] $($f.Path) | 约 $($f.SizeMB) MB | 顶层项数: $($f.ItemCount)"
            if ($f.TopItems) { Add-ReportLine "    顶层内容: $($f.TopItems)" }
        } else {
            Add-ReportLine "  - [不存在] $($f.Path)"
        }
    }
}

# ==============================================================================
# 主流程
# ==============================================================================
try {
    $osText = [System.Environment]::OSVersion.VersionString
    try {
        $osInfo = Get-CimInstance Win32_OperatingSystem -ErrorAction Stop
        if ($osInfo) { $osText = "$($osInfo.Caption) ($($osInfo.Version))" }
    } catch {}
    Add-ReportLine "Riot / VALORANT 过程监测诊断报告"
    Add-ReportLine "会话 ID: $($script:SessionId)"
    Add-ReportLine "操作系统: $osText"
    Add-ReportLine "PowerShell: $($PSVersionTable.PSVersion) | 管理员权限: $isAdmin"

    Write-Host "============================================================" -ForegroundColor Cyan
    Write-Host "  VALORANT / Riot Client 只读过程监测工具" -ForegroundColor Cyan
    Write-Host "============================================================" -ForegroundColor Cyan
    Write-Host "正在采集【监测前快照】（注册表、服务、进程、目录）..." -ForegroundColor Yellow

    $beforeUninstall = Get-RiotUninstallSnapshot
    $beforeServices  = Get-RiotServicesSnapshot
    $beforeProcs     = Get-RiotProcessesSnapshot
    $beforeFolders   = Get-RiotFoldersSnapshot -UninstallEntries $beforeUninstall

    Write-SnapshotToReport -Title "监测前快照 (BEFORE)" `
        -UninstallEntries $beforeUninstall -Services $beforeServices -ProcessMap $beforeProcs -Folders $beforeFolders

    Write-Host "  - 检测到相关卸载项: $($beforeUninstall.Count) 项" -ForegroundColor Green
    Write-Host "  - 检测到相关服务:   $($beforeServices.Count) 项" -ForegroundColor Green
    Write-Host "  - 检测到运行中进程: $($beforeProcs.Count) 个" -ForegroundColor Green

    Add-ReportLine ""
    Add-ReportLine "======================================================================"
    Add-ReportLine "  实时过程变化时间线 (TIMELINE)"
    Add-ReportLine "======================================================================"

    Write-Host ""
    Write-Host ">>> 实时监测已启动！请保持本窗口打开，现在可以去执行卸载向导或运行/关闭 VALORANT。" -ForegroundColor Green
    Write-Host ">>> 操作完成后，切回本窗口按【任意键（如回车或 Q）】即可结束监测并生成完整报告！" -ForegroundColor Yellow
    Write-Host ""

    $prevProcs = $beforeProcs
    $prevSvcMap = @{}
    foreach ($s in $beforeServices) { $prevSvcMap[$s.Name] = $s.State }
    $prevRegSet = New-Object 'System.Collections.Generic.HashSet[string]'
    foreach ($u in $beforeUninstall) { [void]$prevRegSet.Add("$($u.DisplayName)|$($u.KeyPath)") }

    $tick = 0
    while ($true) {
        if ($SelfTest) {
            if ($tick -ge 2) { break }
        } else {
            try {
                if ([Console]::KeyAvailable) {
                    $null = [Console]::ReadKey($true)
                    break
                }
            } catch {}
        }

        Start-Sleep -Seconds 1
        $tick++
        $ts = Get-Date -Format "HH:mm:ss"

        # 1) 检查进程新增、退出、窗口标题变化
        $currProcs = Get-RiotProcessesSnapshot
        foreach ($pidKey in $currProcs.Keys) {
            $cp = $currProcs[$pidKey]
            if (-not $prevProcs.ContainsKey($pidKey)) {
                Add-ReportLine "[$ts] [+进程启动] PID=$($cp.PID) PPID=$($cp.ParentPID) Name=$($cp.Name) Win='$($cp.MainWindowTitle)' Path=$($cp.ExecutablePath)" -Echo -Color Cyan
                if ($cp.CommandLine) {
                    Add-ReportLine "[$ts]    Cmd=$($cp.CommandLine)"
                }
            } else {
                $oldWin = [string]$prevProcs[$pidKey].MainWindowTitle
                $newWin = [string]$cp.MainWindowTitle
                if ($newWin -ne $oldWin -and -not [string]::IsNullOrWhiteSpace($newWin)) {
                    Add-ReportLine "[$ts] [窗口变化] PID=$($cp.PID) Name=$($cp.Name) 标题: '$oldWin' -> '$newWin'" -Echo -Color Yellow
                }
            }
        }
        foreach ($oldPid in $prevProcs.Keys) {
            if (-not $currProcs.ContainsKey($oldPid)) {
                $op = $prevProcs[$oldPid]
                Add-ReportLine "[$ts] [-进程退出] PID=$($op.PID) Name=$($op.Name)" -Echo -Color DarkGray
            }
        }
        $prevProcs = $currProcs

        # 2) 每 3 秒检查一次服务状态和注册表卸载项变化
        if (($tick % 3) -eq 0) {
            $currServices = Get-RiotServicesSnapshot
            $currSvcMap = @{}
            foreach ($s in $currServices) {
                $currSvcMap[$s.Name] = $s.State
                if (-not $prevSvcMap.ContainsKey($s.Name)) {
                    Add-ReportLine "[$ts] [+服务新增] $($s.Name) State=$($s.State)" -Echo -Color Yellow
                } elseif ($prevSvcMap[$s.Name] -ne $s.State) {
                    Add-ReportLine "[$ts] [服务变化] $($s.Name): $($prevSvcMap[$s.Name]) -> $($s.State)" -Echo -Color Yellow
                }
            }
            foreach ($oldS in $prevSvcMap.Keys) {
                if (-not $currSvcMap.ContainsKey($oldS)) {
                    Add-ReportLine "[$ts] [-服务移除] $oldS" -Echo -Color Green
                }
            }
            $prevSvcMap = $currSvcMap

            $currUninstall = Get-RiotUninstallSnapshot
            $currRegSet = New-Object 'System.Collections.Generic.HashSet[string]'
            foreach ($u in $currUninstall) {
                $sig = "$($u.DisplayName)|$($u.KeyPath)"
                [void]$currRegSet.Add($sig)
                if (-not $prevRegSet.Contains($sig)) {
                    Add-ReportLine "[$ts] [+卸载项新增] $($u.DisplayName)" -Echo -Color Yellow
                }
            }
            foreach ($oldSig in $prevRegSet) {
                if (-not $currRegSet.Contains($oldSig)) {
                    $nameOnly = ($oldSig -split '\|', 2)[0]
                    Add-ReportLine "[$ts] [-卸载项已移除] $nameOnly" -Echo -Color Green
                }
            }
            $prevRegSet = $currRegSet
        }
    }

    Write-Host ""
    Write-Host "正在采集【监测后快照】并生成前后对比报告..." -ForegroundColor Yellow

    $afterUninstall = Get-RiotUninstallSnapshot
    $afterServices  = Get-RiotServicesSnapshot
    $afterProcs     = Get-RiotProcessesSnapshot
    $afterFolders   = Get-RiotFoldersSnapshot -UninstallEntries ($beforeUninstall + $afterUninstall)

    Write-SnapshotToReport -Title "监测后快照 (AFTER)" `
        -UninstallEntries $afterUninstall -Services $afterServices -ProcessMap $afterProcs -Folders $afterFolders

    # 前后对比摘要
    Add-ReportLine ""
    Add-ReportLine "======================================================================"
    Add-ReportLine "  前后变化汇总 (SUMMARY DIFF)"
    Add-ReportLine "======================================================================"
    $beforeNames = @($beforeUninstall | ForEach-Object { $_.DisplayName })
    $afterNames  = @($afterUninstall  | ForEach-Object { $_.DisplayName })
    $removedApps = @($beforeNames | Where-Object { $afterNames -notcontains $_ })
    Add-ReportLine "  已移除的卸载项: $(if ($removedApps.Count -gt 0) { $removedApps -join ', ' } else { '(无)' })"
    Add-ReportLine "  仍存在的卸载项: $(if ($afterNames.Count -gt 0) { $afterNames -join ', ' } else { '(无)' })"

    # 若项目根目录存在卸载向导日志 uninstall_riot_log.txt，一并附带最近 150 行
    $uninstLog = Join-Path $script:BaseDir "uninstall_riot_log.txt"
    if (Test-Path -LiteralPath $uninstLog) {
        Add-ReportLine ""
        Add-ReportLine "======================================================================"
        Add-ReportLine "  附：卸载向导运行日志 (uninstall_riot_log.txt 最近 150 行)"
        Add-ReportLine "======================================================================"
        foreach ($l in @(Get-Content -LiteralPath $uninstLog -Tail 150 -Encoding UTF8 -ErrorAction SilentlyContinue)) {
            Add-ReportLine "  $l"
        }
    }

    if ($SelfTest) {
        Write-Output "MONITOR SELF-TEST PASSED (Lines captured: $($script:Lines.Count))"
        exit 0
    }

    $utf8Bom = New-Object System.Text.UTF8Encoding($true)
    [System.IO.File]::WriteAllLines($script:ReportPath, $script:Lines.ToArray(), $utf8Bom)

    Write-Host ""
    Write-Host "✅ 监测已完成！诊断报告已保存到：" -ForegroundColor Green
    Write-Host "   $($script:ReportPath)" -ForegroundColor White
    Write-Host "请将这个 .txt 报告文件传回或直接把内容发给助手即可分析优化。" -ForegroundColor Cyan

    try {
        Start-Process "explorer.exe" -ArgumentList "/select,`"$($script:ReportPath)`""
    } catch {}
} catch {
    Write-Host "监测过程中发生错误: $($_.Exception.Message)" -ForegroundColor Red
} finally {
    if (-not $SelfTest) {
        Read-Host "按回车键退出"
    }
}
