# Riot Client & VALORANT 一键卸载向导

针对 Windows 下卸载 **Riot Client（拳头客户端）** 时提示「程序正在运行中」无法卸载的问题，提供**面向电脑小白的图形化引导向导**与**命令行增强脚本**，依次协助卸载 **VALORANT**、**Riot Client** 与 **Riot Vanguard（反作弊）**，并附带残留目录核对与隔离恢复机制。

## 文件夹结构（请直接点击最外层文件）

```text
riot-client-uninstaller/
├── 第1步_先模拟检查(不删任何文件).bat              <-- 可先双击看一眼，纯只读不删任何东西
├── 第2步_一键卸载向导(小白图形界面版，推荐).bat     <-- 正式卸载双击这个！一步步图形界面引导
├── 第3步_命令行版一键卸载(备用).bat                <-- 仅在需要命令行交互时作为备用
├── 第4步_过程监测工具(可选，生成诊断报告).bat       <-- 可选：只读记录运行/卸载全过程生成报告
├── README.md
├── docs/screenshots/                             <-- 使用说明配图
└── scripts/                                      <-- 核心脚本与资源文件夹（无需手动打开）
    ├── uninstall_riot_gui.ps1
    ├── uninstall_riot.ps1
    ├── monitor_riot_process.ps1
    └── assets/
        └── sponsor_qr.jpg
```

## 小白快速使用指南

1. **（可选）先双击 `第1步_先模拟检查(不删任何文件).bat`**  
   只做扫描和体检，不会结束进程、不会卸载、不会删除任何文件，让你先确认会处理哪些项目。

2. **正式卸载：双击 `第2步_一键卸载向导(小白图形界面版，推荐).bat`**  
   在弹出的管理员权限窗口点击 **「是」**，跟着界面左侧的 7 个步骤一步步点击即可：

   - **第 1 步**：自动检测 VALORANT、Riot Client 与 Riot Vanguard 安装状态，支持手动「浏览选择 VALORANT 文件夹」并检查目录内容。

     ![第1步：选择游戏文件夹](docs/screenshots/step1.png)

   - **第 2 步**：一键关闭后台运行的 Riot Client 与 `Vanguard tray notification`（无需手动打开任务管理器）。

     ![第2步：关闭后台程序](docs/screenshots/step2.png)

   - **第 3 步**：唤起 VALORANT 官方卸载程序，自动将可能被遮挡的确认弹窗置顶并等待完成。

     ![第3步：卸载 VALORANT](docs/screenshots/step3.png)

   - **第 4 步**：二次清理残留后台并卸载 Riot Client。

     ![第4步：卸载 Riot Client](docs/screenshots/step4.png)

   - **第 5 步**：自动停止 `vgc` / `vgk` 反作弊服务，并唤起官方卸载程序一并卸载 Riot Vanguard。

     ![第5步：卸载 Riot Vanguard](docs/screenshots/step5.png)

   - **第 6 步**：检查残留文件夹（可跳过、可点「打开看一眼」、默认不勾选；请自行核对后再操作）。

     ![第6步：清理残留文件夹](docs/screenshots/step6.png)

   - **第 7 步**：查看完成汇总报告，如有隔离备份则提供「一键还原」文件夹入口。

     ![第7步：完成与恢复入口](docs/screenshots/step7.png)

3. **备用方案：`第3步_命令行版一键卸载(备用).bat`**  
   如果偏好命令行界面或极少数系统环境下无法打开图形窗口，可改用此入口完成同样流程（同样会一并卸载 VALORANT、Riot Client 与 Riot Vanguard）。

4. **（可选）诊断反馈：`第4步_过程监测工具(可选，生成诊断报告).bat`**  
   在卸载前先双击启动本工具并保持窗口打开，再执行卸载或运行/关闭游戏；完成后切回监测窗口按任意键，会自动在根目录生成已脱敏的 `riot_monitor_report_<时间>.txt` 报告。

## 风险提示与可恢复清理机制

> **警告**：清理残留目录前请务必自行点击「打开看一眼」核对文件夹内容，确认其中不包含其他软件或重要个人数据后再勾选操作；如不确定请直接跳过清理步骤。

- **隔离移动 / 回收站方式**：清理非空残留目录时默认使用同盘隔离移动并生成 `backups/session_<时间>/一键还原.bat`（注册表失效项清理前也会导出 `.reg` 备份），也可选择移入 Windows 桌面回收站。
- **自动路径过滤**：脚本会对磁盘根目录、系统目录、`Games`/`Software` 等通用目录、符号链接/联接点（ReparsePoint）以及检测出第三方 `.exe` 的目录自动拦截禁止勾选。
- **关于重启**：卸载 VALORANT 和 Riot Client 本身无需重启；卸载 Riot Vanguard 内核级反作弊驱动后，如需彻底释放驱动文件，建议稍后择机重启一次电脑。

## 运行环境

- Windows 10 / Windows 11（内置 Windows PowerShell 5.1 与 .NET / WPF，无需安装任何第三方依赖）

## 支持与赞赏

如果这个工具帮到了你，欢迎微信扫码赞赏支持 ☕

<p align="center">
  <img src="scripts/assets/sponsor_qr.jpg" alt="微信赞赏码" width="220" />
</p>
