# 青藤右键

常驻 Dock 的 macOS 小工具，前身是「回到访达」。两部分功能：

- **访达右键菜单**：剪切/粘贴（移动文件）、彻底删除（不进废纸篓）、拷贝路径、在当前文件夹打开终端、移动到/拷贝到常用目录、显示/隐藏隐藏文件、新建 TXT / Markdown / 文件夹。
- **回到访达**：点击 Dock 里的「青藤右键」图标，回到上次打开的访达文件夹。

[官网下载与更新日志](https://www.jianqingteng.com/qingtengfang/app/backtofinder?c=gh) · [右键菜单功能说明](https://www.jianqingteng.com/qingtengfang/guides/qingteng-right-click-menu?c=gh)

## 功能

### 访达右键菜单

菜单里用「青藤右键」分组标题把功能圈在一起（标题前后有分隔线）：上面是系统项，标题下面都是青藤右键提供的功能。

选中文件或文件夹右键：

- **剪切**、**粘贴**：先在文件上点「剪切」，再到目标文件夹（双击进入后右键空白处「粘贴到此文件夹」，或右键目标文件夹选「粘贴到…」）粘贴。粘贴用移动完成，原位置不再保留文件。
- **彻底删除…**：二次确认后直接删除，不进入废纸篓，无法恢复。
- **拷贝路径**：把所选项目的完整路径复制到剪贴板。
- **在终端中打开**：在所选文件夹（或所选文件所在文件夹）打开终端。
- **移动到 / 拷贝到**：桌面、下载、文稿、主目录。
- **显示/隐藏隐藏文件**：切换访达是否显示隐藏文件。
- 新建：**文本文件（TXT）**、**Markdown（MD）**、**文件夹**（空白处右键，或右键文件夹）。

### 回到访达

- 常驻 Dock，无主窗口：点击图标即回到上次的访达文件夹
- 自动记住访达当前打开的文件夹（每 2 秒检查一次）
- 没有记录 / 原文件夹不存在时：打开一个新的访达窗口（主目录）
- 文件夹路径只保存在 `~/Library/Application Support/BackToFinder/last-folder.txt`，不上传
- 设置入口：右键 Dock 图标 → 「设置…」，或菜单「青藤右键 → 设置…」（⌘,）。设置窗口可开关匿名使用统计、查看访达扩展是否启用、跳到扩展设置、查看版本、检查更新、打开青藤坊官网与应用页面

### 前往路径

- 右键 Dock 图标 → 「前往路径…」（应用主菜单里是 ⌘L）；在访达里右键文件 / 文件夹 / 文件夹空白处，青藤右键分组里也有「前往路径…」。输入或粘贴文件夹 / 文件路径。
- 支持 `~`、`file://`、带引号的路径、shell 转义的空格；多个路径用换行分隔。
- 文件夹直接打开；文件在访达中定位并选中；多个文件会在同一访达窗口里一起选中。
- 剪贴板里是路径（或刚从访达拷贝了文件）时会自动预填；最近前往的 8 条路径记在 `~/Library/Application Support/BackToFinder/recent-paths.txt`，弹窗里「最近前往」可快速回访。
- 路径不存在会在弹窗内提示，不会跳转。

## 启用访达右键菜单

1. 首次打开「青藤右键」时，系统会询问「“青藤右键”想要控制“访达”」，请点 **允许**（用于记住文件夹、显示隐藏文件开关等）。
2. 打开 **系统设置 → 通用 → 登录项与扩展 → 访达扩展**，勾选 **青藤右键**。设置窗口的「打开扩展设置…」按钮可直达，窗口里会显示「访达扩展：已启用 / 未启用」。
3. 回到访达，右键文件或空白处即可看到菜单。访达扩展由 macOS 托管，必须先由系统启用；启用后一般无需再操作。

## 权限说明

- **自动化（访达）**：用于记住上次打开的访达文件夹、读取当前文件夹与显示/隐藏隐藏文件开关。若错过授权，到 **系统设置 → 隐私与安全性 → 自动化** 勾选「青藤右键 → 访达」。没有权限时「回到访达」仍可用（打开上次保存的文件夹），但不能自动更新记住的文件夹。
- **访达扩展**：FinderSync 扩展必须运行在沙盒中，只负责提供菜单与把要执行的动作交给主应用（通过 `qingtengrightclick://` 链接）。移动、拷贝、删除、新建等文件操作由主应用执行。

## 匿名使用统计

「青藤右键」默认启用匿名使用统计，只用于了解各功能的使用情况，遵循青藤坊使用统计 v2 协议（`schema=2`，`channel=backtofinder`）。

- 首次启用时在本机生成并保存一个随机的 `install_id`（32 位十六进制）；不上报设备序列号、广告标识、账号等身份信息（IP 由服务器在接收请求时自然获得，不写入事件）。
- 上报内容：应用版本（取自 Info.plist）、平台 `macos`、架构（`arm64`/`x64`）、系统版本、语言地区、时区偏移；事件有 `launch`、`active_start` / `active_end`（一次动作开启的短暂活跃区间，超过 30 秒会补 `heartbeat`）、`exit`（进程退出，含运行时长），以及白名单动作名 `action`（`return` 回到访达，`cut` / `paste` / `delete` / `newfile` / `terminal` / `move` / `copy` / `togglehidden` 等右键动作名）。
- **不会上报**：文件、文件夹名称、路径、访达窗口内容、剪贴板、输入或屏幕内容。
- 统计事件先写入本地队列（`~/Library/Application Support/BackToFinder/usage/queue.json`）再发送，收到服务端逐事件回执后删除；离线和失败时退避重试，单次请求超时 1.5 秒，不阻塞启动；退出前最多等待 1.5 秒尽力发送。
- 菜单「青藤右键 → 匿名使用统计」可随时关闭：关闭后立即停止采集与请求，并删除本地队列和 `install_id`；再次开启会重新生成 `install_id`。菜单里另有「关于匿名使用统计…」查看同样的说明。
- 排查问题可用环境变量 `BTF_DATA_DIR` 把数据目录隔离到临时位置，`BTF_USAGE_ENDPOINT` 覆盖上报地址（用于本地验证）。

## 构建

```bash
./scripts/build-mac.sh
```

产物：`青藤右键.app`（内嵌 `Contents/PlugIns/QingTengFinderSync.appex`）和 `dist/backtofinder-<version>-macos-arm64.zip`（macOS 12+，Apple 芯片）。应用与扩展使用 ad-hoc 签名。安装：把 `青藤右键.app` 拖进「应用程序」，打开一次并按上面「启用访达右键菜单」勾选扩展。

## 版本

- 1.0.0：首个版本（回到访达）。
- 1.0.1：新增匿名使用统计与可关闭的开关：仅统计启动、活跃时长等基础使用情况，不采集路径、文件名或窗口标题。
- 1.0.2：匿名使用统计升级：同一台 Mac 上使用多款青藤坊应用时使用共享的匿名设备 ID，仅用于统计整体使用情况，不采集硬件信息。
- 1.0.3：新增设置窗口；2026-12-24 更新设置窗口「关于」加入「检查更新」与「青藤坊官网」入口。2026-12-24 晚：改名「青藤右键」，新增访达右键菜单（剪切/粘贴、彻底删除、拷贝路径、在终端中打开、移动到/拷贝到常用目录、显示/隐藏隐藏文件、新建 TXT/Markdown/文件夹），并重新设计应用图标；「回到访达」功能保留；访达右键菜单加了「青藤右键」分组标题，与其他菜单项隔开。
- 1.0.4：新增「前往路径…」：右键 Dock 图标、应用主菜单（⌘L）、访达右键菜单（选中文件 / 文件夹 / 文件夹空白处）均可打开；支持 `~`、`file://`、带引号路径、shell 转义空格与多行输入；文件夹直接打开，文件在访达中定位并选中；自动预填剪贴板中的路径、保留最近 8 条记录；路径不存在时在窗口内提示。同时补充访达右键菜单：拷贝文件名（不含后缀）、AirDrop、解压、显示所有文件扩展名等，并统一使用彩色菜单图标。

## English

**Qingteng Right Click** (formerly *Back to Finder*) is a small always-in-the-Dock macOS utility:

- **Finder context menu**: Cut / Paste (move files), Delete Permanently (bypasses the Trash, with a confirmation), Copy Path, Open in Terminal, Move to / Copy to common folders (Desktop, Downloads, Documents, Home), Show/Hide Hidden Files, New Text File (TXT) / New Markdown (MD) / New Folder.
- **Back to Finder**: click the Dock icon to reopen the last Finder folder; it remembers the current Finder folder every 2 seconds.

To enable the context menu: open the app once (allow the Automation prompt for Finder), then go to **System Settings → General → Login Items & Extensions → Finder Extensions** and turn on **Qingteng Right Click**. The Settings window shows whether the extension is enabled and has a button to open the extension settings. Build with `./scripts/build-mac.sh`; output `青藤右键.app` (with the embedded `QingTengFinderSync.appex` extension) and `dist/backtofinder-<version>-macos-arm64.zip` (macOS 12+, Apple silicon).

### Anonymous usage statistics

Qingteng Right Click collects anonymous usage statistics by default (protocol v2, `schema=2`, `channel=backtofinder`) to understand feature usage only. A random `install_id` (32 hex chars) is generated and stored locally on first use. Reported fields: app version (from Info.plist), platform `macos`, architecture (`arm64`/`x64`), OS version, locale, time-zone offset; events `launch`, `active_start` / `active_end` (a short active interval opened by one action; `heartbeat` every 30 s if it lasts longer), `exit` (with uptime) and the whitelisted action **names** (`return`, `cut`, `paste`, `delete`, `newfile`, `terminal`, `move`, `copy`, `togglehidden`). **No** file or folder names, paths, Finder window contents, clipboard, input or screen content are ever uploaded. Events are persisted to a local queue before sending and removed on per-event server receipts; failures back off, each request times out after 1.5 s, and quitting waits at most 1.5 s to flush. Open Settings from the Dock icon context menu (Settings…) or the app menu (⌘,); turn statistics off there or in **Qingteng Right Click → Anonymous Usage Statistics**: turning it off immediately stops collection and requests and removes the local queue and `install_id`; turning it on again creates a new `install_id`. The Settings window's About section has **Check for Updates** (queries the official release manifest only when clicked) and an official Vineyard site link. `BTF_DATA_DIR` isolates the data directory and `BTF_USAGE_ENDPOINT` overrides the reporting URL for local verification.

## License

The source code in this repository is licensed under the **PolyForm Noncommercial License 1.0.0** (full text in [LICENSE](LICENSE)): free for personal, research and other noncommercial use; **commercial use requires a separate license from the author**. The author reserves the right to grant commercial licenses (paid license, enterprise edition, etc.). Commercial licensing: <verify@jianqingteng.com>.

Third-party components and assets remain under their respective licenses.

Note: releases published previously were distributed under the MIT License; the rights already granted for those releases are not affected.
