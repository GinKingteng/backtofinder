# 回到访达

点击 Dock 里的「回到访达」图标，回到上次打开的文件夹；没有记录时打开一个新的访达窗口。解决访达每次开新窗口后找不到旧文件夹的问题。

## 功能

- 常驻 Dock，无主窗口：点击图标即回到上次的访达文件夹
- 自动记住访达当前打开的文件夹（每 2 秒检查一次）
- 没有记录 / 原文件夹不存在时：打开一个新的访达窗口（主目录）
- 本地运行：不上传、不联网、不收集数据；只在 `~/Library/Application Support/BackToFinder/last-folder.txt` 保存一个文件夹路径
- 首次运行会请求一次「自动化」权限，允许后才能在后台读取访达当前文件夹

## 权限说明

首次打开时系统会询问「“回到访达”想要控制“访达”」，请点 **允许**。
如果错过了，到 **系统设置 → 隐私与安全性 → 自动化** 里勾选「回到访达 → 访达」。没有权限也可以使用：会打开上次保存的文件夹或新的访达窗口，但不会自动更新记住的文件夹。

## 构建

```bash
./scripts/build-mac.sh
```

产物：`dist/backtofinder-<version>-macos-arm64.zip`（macOS 12+，Apple 芯片）。应用使用 ad-hoc 签名。

## 版本

- 1.0.0：首个版本。

## English

**Back to Finder** — click its Dock icon to reopen the last Finder folder; if there is no record, a new Finder window opens. It remembers the current Finder window's folder every 2 seconds (macOS Automation permission required; the folder path stays on your Mac). Build with `./scripts/build-mac.sh`; output `dist/backtofinder-<version>-macos-arm64.zip` (macOS 12+, Apple silicon).
