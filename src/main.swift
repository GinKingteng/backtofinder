import AppKit
import Foundation

// 回到访达 Back to Finder
// 作用：记住最近一次打开的访达文件夹；点击 Dock 图标（或重新打开应用）时回到该文件夹；
// 没有记录时打开一个新的访达窗口。首次读取访达窗口位置会请求一次「自动化」授权。

let APP_VERSION = "1.0.0"

func dataDirectory() -> URL {
    if let v = ProcessInfo.processInfo.environment["BTF_DATA_DIR"], !v.isEmpty {
        return URL(fileURLWithPath: v, isDirectory: true)
    }
    let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
        ?? URL(fileURLWithPath: NSHomeDirectory() + "/Library/Application Support", isDirectory: true)
    return base.appendingPathComponent("BackToFinder", isDirectory: true)
}

final class LastFolderStore {
    private let dir: URL = dataDirectory()
    private var fileURL: URL { dir.appendingPathComponent("last-folder.txt") }

    func load() -> String? {
        guard let text = try? String(contentsOf: fileURL, encoding: .utf8) else { return nil }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    @discardableResult
    func save(_ path: String) -> Bool {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let tmp = dir.appendingPathComponent("last-folder.tmp")
            try (trimmed + "\n").write(to: tmp, atomically: true, encoding: .utf8)
            if FileManager.default.fileExists(atPath: fileURL.path) {
                _ = try FileManager.default.replaceItemAt(fileURL, withItemAt: tmp)
            } else {
                try FileManager.default.moveItem(at: tmp, to: fileURL)
            }
            return true
        } catch {
            return false
        }
    }
}

enum TargetDecision: Equatable {
    case open(String)
    case newWindow(String)
}

/// 纯决策函数：优先上次保存的目录；没有或失效时，用访达当前目录；都没有则开新窗口。
func decideTarget(saved: String?, currentFinder: String?, home: String, isDirectory: (String) -> Bool) -> TargetDecision {
    if let s = saved, !s.isEmpty, isDirectory(s) { return .open(s) }
    if let c = currentFinder, !c.isEmpty, isDirectory(c) { return .open(c) }
    return .newWindow(home)
}

func localize(_ zh: String, _ en: String) -> String {
    let lang = Locale.preferredLanguages.first ?? "zh-CN"
    return lang.hasPrefix("zh") ? zh : en
}

func appVersionString() -> String {
    if let v = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String,
       !v.isEmpty, !v.contains("__VERSION__") {
        return v
    }
    return APP_VERSION
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    let store = LastFolderStore()
    var lastHandledAt = Date.distantPast
    var working = false
    var polling = false
    var lastPermissionAlertAt = Date.distantPast
    var timer: Timer?
    var usage: UsageTracker?
    var activeEndWorkItem: DispatchWorkItem?

    func applicationDidFinishLaunching(_ notification: Notification) {
        let args = CommandLine.arguments
        if args.contains("--self-test") {
            runSelfTest()
            exit(0)
        }
        if args.contains("--probe-finder") {
            if let p = queryFinderFrontPath() {
                print("FINDER_PATH=\(p)")
            } else {
                print("FINDER_PATH=")
            }
            exit(0)
        }
        startUsage()
        setupMenu()
        scheduleReturn()
        timer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] _ in
            self?.trackFinderFolder()
        }
    }

    func startUsage() {
        if ProcessInfo.processInfo.environment["BTF_USAGE_DISABLED"] == "1" { return }
        let tracker = UsageTracker(dataDir: dataDirectory(), version: appVersionString())
        usage = tracker
        tracker.start()
    }

    /// 一次“回到访达”动作完成：记录白名单动作，并开启一段短暂活跃区间；
    /// 应用自身打开访达窗口后不会保持在前台，2 秒后结束该区间。
    func recordReturnActivity() {
        guard let usage = usage else { return }
        activeEndWorkItem?.cancel()
        usage.recordAction("return")
        usage.endActive(reason: "other")
        usage.beginActive(reason: "open")
        let item = DispatchWorkItem { [weak usage] in
            usage?.endActive(reason: "other")
        }
        activeEndWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0, execute: item)
    }

    func applicationWillTerminate(_ notification: Notification) {
        activeEndWorkItem?.cancel()
        activeEndWorkItem = nil
        usage?.shutdown(flushTimeout: 1.5)
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        scheduleReturn()
        return true
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        scheduleReturn()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func setupMenu() {
        let main = NSMenu()
        let appItem = NSMenuItem()
        main.addItem(appItem)
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: localize("打开上次的文件夹", "Open Last Folder"),
                        action: #selector(menuOpenLast), keyEquivalent: "o").target = self
        appMenu.addItem(withTitle: localize("打开新访达窗口", "New Finder Window"),
                        action: #selector(menuOpenNew), keyEquivalent: "n").target = self
        appMenu.addItem(.separator())
        let usageItem = NSMenuItem(title: localize("匿名使用统计", "Anonymous Usage Statistics"),
                                   action: #selector(menuToggleUsage), keyEquivalent: "")
        usageItem.target = self
        usageItem.state = (usage?.isEnabled() ?? UsageSettings.isEnabled(.standard)) ? .on : .off
        appMenu.addItem(usageItem)
        let usageAboutItem = NSMenuItem(title: localize("关于匿名使用统计…", "About Anonymous Usage Statistics…"),
                                        action: #selector(menuUsageAbout), keyEquivalent: "")
        usageAboutItem.target = self
        appMenu.addItem(usageAboutItem)
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: localize("退出回到访达", "Quit Back to Finder"),
                        action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appItem.submenu = appMenu
        NSApp.mainMenu = main
    }

    @objc func menuToggleUsage(_ sender: NSMenuItem) {
        let on = !(usage?.isEnabled() ?? UsageSettings.isEnabled(.standard))
        if let usage = usage {
            usage.setEnabled(on)
        } else {
            UsageSettings.setEnabled(on, .standard)
        }
        sender.state = on ? .on : .off
    }

    @objc func menuUsageAbout() {
        let alert = NSAlert()
        alert.messageText = localize("匿名使用统计", "Anonymous Usage Statistics")
        alert.informativeText = localize(
            "「回到访达」为改进产品，默认启用匿名使用统计。\n\n开启时会上报：随机生成的安装 ID、应用版本、系统平台与架构、系统版本、语言地区、时区偏移；以及启动、回到访达动作、活跃区间结束、退出的匿名事件与耗时。\n\n不会上报：文件、文件夹名称、路径、访达窗口内容或任何其他个人信息，也不会上传剪贴板、输入或屏幕内容。\n\n可在菜单「回到访达 → 匿名使用统计」随时关闭；关闭后立即停止上报并清空本地待发送队列。数据仅用于功能使用情况统计。",
            "Back to Finder collects anonymous usage statistics by default to improve the product.\n\nWhen enabled it reports: a randomly generated install ID, app version, platform and architecture, OS version, locale and time-zone offset; and anonymous events (launch, return-to-Finder action, end of an active interval, exit) with durations.\n\nIt never reports file or folder names, paths, Finder window contents or any other personal information, nor clipboard, input or screen contents.\n\nYou can turn it off at any time in the menu Back to Finder → Anonymous Usage Statistics; turning it off immediately stops reporting and clears the local pending queue. Data is used only for usage statistics."
        )
        alert.addButton(withTitle: localize("好", "OK"))
        NSApp.activate(ignoringOtherApps: true)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
            alert.runModal()
        }
    }

    @objc func menuOpenLast() {
        lastHandledAt = Date.distantPast
        forceOpenSaved()
    }

    @objc func menuOpenNew() {
        openNewWindow()
    }

    func scheduleReturn() {
        let now = Date()
        if now.timeIntervalSince(lastHandledAt) < 0.9 || working { return }
        lastHandledAt = now
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) { [weak self] in
            self?.performReturn()
        }
    }

    func forceOpenSaved() {
        if let saved = store.load(), isDir(saved) {
            openFolder(saved)
        } else if let cur = queryFinderFrontPath(), isDir(cur) {
            store.save(cur)
            openFolder(cur)
        } else {
            openNewWindow()
        }
    }

    func performReturn() {
        if working { return }
        working = true
        let saved = store.load()
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self = self else { return }
            var current: String?
            var permissionDenied = false
            if let s = saved, self.isDir(s) {
                // 已有有效记录：不打扰访达，直接使用保存的目录。
            } else {
                let result = self.queryFinderFrontPathDetailed()
                current = result.path
                permissionDenied = result.permissionDenied
            }
            let decision = decideTarget(saved: saved, currentFinder: current,
                                        home: NSHomeDirectory()) { self.isDir($0) }
            DispatchQueue.main.async {
                self.working = false
                switch decision {
                case .open(let p):
                    self.store.save(p)
                    self.openFolder(p)
                case .newWindow:
                    if permissionDenied { self.showPermissionAlertOnce() }
                    self.openNewWindow()
                }
            }
        }
    }

    func openFolder(_ path: String) {
        let url = URL(fileURLWithPath: path, isDirectory: true)
        NSWorkspace.shared.open(url)
        recordReturnActivity()
    }

    func openNewWindow() {
        // 打开一个新的访达窗口（主目录）；不需要额外权限。
        let home = URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
        NSWorkspace.shared.open(home)
        recordReturnActivity()
    }

    func isDir(_ path: String) -> Bool {
        var d: ObjCBool = false
        return FileManager.default.fileExists(atPath: path, isDirectory: &d) && d.boolValue
    }

    func trackFinderFolder() {
        if polling || working { return }
        polling = true
        DispatchQueue.global(qos: .utility).async { [weak self] in
            guard let self = self else { return }
            let result = self.queryFinderFrontPathDetailed()
            DispatchQueue.main.async {
                self.polling = false
                if let p = result.path, self.isDir(p) {
                    if self.store.load() != p { self.store.save(p) }
                }
            }
        }
    }

    func queryFinderFrontPath() -> String? {
        return queryFinderFrontPathDetailed().path
    }

    func queryFinderFrontPathDetailed() -> (path: String?, permissionDenied: Bool) {
        let source = """
        tell application "Finder"
          if (count of windows) is 0 then return ""
          try
            return POSIX path of (target of window 1 as alias)
          on error
            return ""
          end try
        end tell
        """
        var err: NSDictionary?
        guard let script = NSAppleScript(source: source) else { return (nil, false) }
        let desc = script.executeAndReturnError(&err)
        if let err = err {
            let num = (err[NSAppleScript.errorNumber] as? Int) ?? 0
            return (nil, num == -1743)
        }
        let s = desc.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return (s.isEmpty ? nil : s, false)
    }

    func showPermissionAlertOnce() {
        if Date().timeIntervalSince(lastPermissionAlertAt) < 30 { return }
        lastPermissionAlertAt = Date()
        let alert = NSAlert()
        alert.messageText = localize("需要允许「回到访达」访问访达", "Allow Back to Finder to control Finder")
        alert.informativeText = localize(
            "请在「系统设置 → 隐私与安全性 → 自动化」里允许「回到访达」控制「访达」，之后就能记住上次打开的文件夹。当前先为你打开一个新的访达窗口。",
            "Turn on Back to Finder under System Settings → Privacy & Security → Automation so it can remember your last Finder folder. For now a new Finder window will open."
        )
        alert.addButton(withTitle: localize("好", "OK"))
        NSApp.activate(ignoringOtherApps: true)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
            alert.runModal()
        }
    }

    func runSelfTest() {
        let tmp = URL(fileURLWithPath: "/tmp/btf-selftest-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }
        let testStore = LastFolderStore()
        // 使用固定 env 覆盖时需要提前设置；这里只验证有效目录的保存/读取
        let dirA = tmp.appendingPathComponent("A", isDirectory: true)
        try? FileManager.default.createDirectory(at: dirA, withIntermediateDirectories: true)
        let exists: (String) -> Bool = { p in
            var d: ObjCBool = false
            return FileManager.default.fileExists(atPath: p, isDirectory: &d) && d.boolValue
        }
        let home = tmp.path
        let d1 = decideTarget(saved: dirA.path, currentFinder: "/nope", home: home, isDirectory: exists)
        let d2 = decideTarget(saved: "/missing", currentFinder: dirA.path, home: home, isDirectory: exists)
        let d3 = decideTarget(saved: nil, currentFinder: nil, home: home, isDirectory: exists)
        let d4 = decideTarget(saved: "/missing", currentFinder: "/missing", home: home, isDirectory: exists)
        var ok = d1 == .open(dirA.path) && d2 == .open(dirA.path) && d3 == .newWindow(home) && d4 == .newWindow(home)
        // 存储读写测试（务必在 BTF_DATA_DIR 指向临时目录时运行 --self-test，避免写入正式目录）
        if ProcessInfo.processInfo.environment["BTF_DATA_DIR"] != nil {
            ok = ok && store.save(dirA.path) && store.load() == dirA.path
            ok = ok && store.save("/missing-path-btf") && decideTarget(saved: store.load(), currentFinder: dirA.path, home: home, isDirectory: exists) == .open(dirA.path)
        }
        if !ok {
            print("BTF SELF TEST FAILED")
            exit(1)
        }
        print("BTF SELF TEST OK")
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.regular)
app.run()
