# 回到访达

点击 Dock 里的「回到访达」图标，回到上次打开的文件夹；没有记录时打开一个新的访达窗口。解决访达每次开新窗口后找不到旧文件夹的问题。

## 功能

- 常驻 Dock，无主窗口：点击图标即回到上次的访达文件夹
- 自动记住访达当前打开的文件夹（每 2 秒检查一次）
- 没有记录 / 原文件夹不存在时：打开一个新的访达窗口（主目录）
- 记住文件夹：只在 `~/Library/Application Support/BackToFinder/last-folder.txt` 保存一个文件夹路径，不会上传路径、文件夹名或文件名
- 设置入口：右键 Dock 图标 → 「设置…」，或菜单「回到访达 → 设置…」（⌘,）；设置窗口内可开关匿名使用统计、查看版本、检查更新、打开青藤坊官网与应用页面、以及跳到系统自动化权限设置
- 匿名使用统计（默认开启，可在设置窗口或菜单「回到访达 → 匿名使用统计」关闭，关闭即停止上报并清空本地待发送队列）
- 首次运行会请求一次「自动化」权限，允许后才能在后台读取访达当前文件夹

## 权限说明

首次打开时系统会询问「“回到访达”想要控制“访达”」，请点 **允许**。
如果错过了，到 **系统设置 → 隐私与安全性 → 自动化** 里勾选「回到访达 → 访达」。没有权限也可以使用：会打开上次保存的文件夹或新的访达窗口，但不会自动更新记住的文件夹。

## 匿名使用统计

「回到访达」默认启用匿名使用统计，只用于了解各功能的使用情况，遵循青藤坊使用统计 v2 协议（`schema=2`，`channel=backtofinder`）。

- 首次启用时在本机生成并保存一个随机的 `install_id`（32 位十六进制）；不上报设备序列号、广告标识、账号或 IP 以外的任何身份信息（IP 由服务器在接收请求时自然获得，不写入事件）。
- 上报内容：应用版本（取自 Info.plist）、平台 `macos`、架构（`arm64`/`x64`）、系统版本、语言地区、时区偏移；事件只有 `launch`（一次启动一条）、`active_start` / `active_end`（一次“回到访达”动作开启的短暂活跃区间，超过 30 秒会补 `heartbeat`）、`exit`（进程退出，含运行时长）以及白名单动作 `action="return"`。
- **不会上报**：文件、文件夹名称、路径、访达窗口内容、剪贴板、输入或屏幕内容。
- 统计事件先写入本地队列（`~/Library/Application Support/BackToFinder/usage/queue.json`）再发送，收到服务端逐事件回执后删除；离线和失败时退避重试，单次请求超时 1.5 秒，不阻塞启动；退出前最多等待 1.5 秒尽力发送。
- 菜单「回到访达 → 匿名使用统计」可随时关闭：关闭后立即停止采集与请求，并删除本地队列和 `install_id`；再次开启会重新生成 `install_id`。菜单里另有「关于匿名使用统计…」查看同样的说明。
- 排查问题可用环境变量 `BTF_DATA_DIR` 把数据目录隔离到临时位置，`BTF_USAGE_ENDPOINT` 覆盖上报地址（用于本地验证）。

## 构建

```bash
./scripts/build-mac.sh
```

产物：`dist/backtofinder-<version>-macos-arm64.zip`（macOS 12+，Apple 芯片）。应用使用 ad-hoc 签名。

## 版本

- 1.0.0：首个版本。
- 1.0.1：新增匿名使用统计与可关闭的开关：仅统计启动、活跃时长等基础使用情况，不采集路径、文件名或窗口标题。
- 1.0.2：匿名使用统计升级：同一台 Mac 上使用多款青藤坊应用时使用共享的匿名设备 ID，仅用于统计整体使用情况，不采集硬件信息。
- 1.0.3：新增设置窗口：右键 Dock 图标选择「设置…」，或菜单「回到访达 → 设置…」（⌘,）均可打开；可开关匿名使用统计、查看版本、打开应用页面与系统自动化权限设置。2026-12-24 更新：设置窗口「关于」新增「检查更新」与「青藤坊官网」入口，与青藤坊其他应用保持一致；检查更新在点击时才请求官网发布清单。

## English

**Back to Finder** — click its Dock icon to reopen the last Finder folder; if there is no record, a new Finder window opens. It remembers the current Finder window's folder every 2 seconds (macOS Automation permission required; the folder path stays on your Mac). Build with `./scripts/build-mac.sh`; output `dist/backtofinder-<version>-macos-arm64.zip` (macOS 12+, Apple silicon).

## Anonymous usage statistics

Back to Finder collects anonymous usage statistics by default (protocol v2, `schema=2`, `channel=backtofinder`) to understand feature usage only. A random `install_id` (32 hex chars) is generated and stored locally on first use. Reported fields: app version (from Info.plist), platform `macos`, architecture (`arm64`/`x64`), OS version, locale, time-zone offset, and the events `launch` (once per process start), `active_start` / `active_end` (a short active interval opened by one "back to Finder" action; `heartbeat` every 30 s if it lasts longer), `exit` (with uptime) and the whitelisted `action="return"`. **No** file or folder names, paths, Finder window contents, clipboard, input or screen content are ever uploaded. Events are persisted to a local queue before sending and removed on per-event server receipts; failures back off, each request times out after 1.5 s, and quitting waits at most 1.5 s to flush. Open Settings from the Dock icon context menu (Settings…) or the app menu (⌘,); turn statistics off there or in **Back to Finder → Anonymous Usage Statistics**: turning it off immediately stops collection and requests and removes the local queue and `install_id`; turning it on again creates a new `install_id`. The Settings window's About section also has **Check for Updates** (queries the official release manifest only when clicked) and an official Vineyard site link. `BTF_DATA_DIR` isolates the data directory and `BTF_USAGE_ENDPOINT` overrides the reporting URL for local verification.
