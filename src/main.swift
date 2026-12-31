import AppKit
import FinderSync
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
    var settingsWindow: NSWindow?
    weak var settingsUsageCheckbox: NSButton?
    weak var settingsVersionLabel: NSTextField?
    weak var settingsUpdateTip: NSTextField?
    weak var settingsCheckButton: NSButton?
    var updateChecking = false
    weak var usageMenuItem: NSMenuItem?
    weak var usageAboutItem: NSMenuItem?
    var suppressReturnUntil = Date.distantPast
    var settingsExtensionStatusLabel: NSTextField?
    var pathWindow: NSWindow?
    weak var pathField: NSTextField?
    weak var pathErrorLabel: NSTextField?
    weak var pathRecentRow: NSStackView?
    weak var pathRecentPopup: NSPopUpButton?
    let recentPaths = RecentPathStore()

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
        setupRightClick()
        if args.contains("--open-settings") {
            showSettingsWindow()
        } else if args.contains("--show-path-window") {
            DispatchQueue.main.async { [weak self] in
                self?.showPathJumpWindow()
            }
        } else {
            // 若是被右键菜单动作（qingtengrightclick://）唤起，稍后 application(_:open:) 会抑制默认的“回到访达”
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) { [weak self] in
                guard let self = self else { return }
                if Date() < self.suppressReturnUntil { return }
                self.scheduleReturn()
            }
        }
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

    func setupRightClick() {
        let rc = RightClickService.shared
        rc.beforeInteractiveUI = { [weak self] in
            guard let self = self else { return }
            self.suppressReturnUntil = Date().addingTimeInterval(6)
            if self.settingsWindow?.isVisible != true { NSApp.activate(ignoringOtherApps: true) }
        }
        rc.afterInteractiveUI = { [weak self] in
            guard let self = self else { return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.9) { [weak self] in
                guard let self = self else { return }
                if self.settingsWindow?.isVisible == true || self.pathWindow?.isVisible == true { return }
                if NSApp.isActive { NSApp.hide(nil) }
            }
        }
    }

    // MARK: - 右键菜单（访达扩展 → qingtengrightclick://）

    func application(_ application: NSApplication, open urls: [URL]) {
        let rcURLs = urls.filter { ($0.scheme ?? "").lowercased() == "qingtengrightclick" }
        guard !rcURLs.isEmpty else { return }
        suppressReturnUntil = Date().addingTimeInterval(2.5)
        let allowedActions: Set<String> = ["cut", "paste", "delete", "newfile", "terminal", "move", "copy", "togglehidden", "toggleext", "extract", "airdrop", "movepick", "copypick"]
        for u in rcURLs {
            let op = URLComponents(url: u, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "op" })?.value
            if op == "pathjump" {
                // 访达右键「前往路径…」：只打开路径窗口，不走上报（统计动作白名单保持不变）。
                DispatchQueue.main.async { [weak self] in self?.showPathJumpWindow() }
                continue
            }
            if let op = op, allowedActions.contains(op) {
                usage?.recordAction(op) // 只上报动作名（白名单），不上报任何文件或路径
            }
            RightClickService.shared.handle(u)
        }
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
        if pathWindow?.isVisible == true { return true }
        scheduleReturn()
        return true
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        if settingsWindow?.isVisible == true { return }
        if pathWindow?.isVisible == true { return }
        if Date() < suppressReturnUntil { return }
        scheduleReturn()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationDockMenu(_ sender: NSApplication) -> NSMenu? {
        let menu = NSMenu()
        let itemLast = NSMenuItem(title: localize("打开上次的文件夹", "Open Last Folder"),
                                  action: #selector(menuOpenLast), keyEquivalent: "")
        itemLast.target = self
        menu.addItem(itemLast)
        let itemNew = NSMenuItem(title: localize("打开新访达窗口", "New Finder Window"),
                                 action: #selector(menuOpenNew), keyEquivalent: "")
        itemNew.target = self
        menu.addItem(itemNew)
        let itemPath = NSMenuItem(title: localize("前往路径…", "Go to Path…"),
                                  action: #selector(menuOpenPath), keyEquivalent: "")
        itemPath.target = self
        menu.addItem(itemPath)
        menu.addItem(.separator())
        let itemSettings = NSMenuItem(title: localize("设置…", "Settings…"),
                                      action: #selector(menuOpenSettings), keyEquivalent: "")
        itemSettings.target = self
        menu.addItem(itemSettings)
        let usageOn = usage?.isEnabled() ?? UsageSettings.isEnabled(.standard)
        let itemUsage = NSMenuItem(title: localize("匿名使用统计", "Anonymous Usage Statistics"),
                                   action: #selector(menuToggleUsage), keyEquivalent: "")
        itemUsage.target = self
        itemUsage.state = usageOn ? .on : .off
        menu.addItem(itemUsage)
        menu.addItem(.separator())
        let itemQuit = NSMenuItem(title: localize("退出青藤右键", "Quit Qingteng Right Click"),
                                  action: #selector(NSApplication.terminate(_:)), keyEquivalent: "")
        itemQuit.target = NSApp
        menu.addItem(itemQuit)
        return menu
    }

    func setupMenu() {
        let main = NSMenu()
        let appItem = NSMenuItem()
        main.addItem(appItem)
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: localize("打开上次的文件夹", "Open Last Folder"),
                        action: #selector(menuOpenLast), keyEquivalent: "o").target = self
        appMenu.addItem(withTitle: localize("打开新访达窗口", "New Finder Window"),
                        action: #selector(menuOpenNew), keyEquivalent: "n").target = self
        let pathItem = NSMenuItem(title: localize("前往路径…", "Go to Path…"),
                                  action: #selector(menuOpenPath), keyEquivalent: "l")
        pathItem.target = self
        appMenu.addItem(pathItem)
        appMenu.addItem(.separator())
        let settingsItem = NSMenuItem(title: localize("设置…", "Settings…"),
                                      action: #selector(menuOpenSettings), keyEquivalent: ",")
        settingsItem.target = self
        appMenu.addItem(settingsItem)
        let usageItem = NSMenuItem(title: localize("匿名使用统计", "Anonymous Usage Statistics"),
                                   action: #selector(menuToggleUsage), keyEquivalent: "")
        usageItem.target = self
        usageItem.state = (usage?.isEnabled() ?? UsageSettings.isEnabled(.standard)) ? .on : .off
        usageMenuItem = usageItem
        appMenu.addItem(usageItem)
        let usageAboutItem = NSMenuItem(title: localize("关于匿名使用统计…", "About Anonymous Usage Statistics…"),
                                        action: #selector(menuOpenSettings), keyEquivalent: "")
        usageAboutItem.target = self
        usageAboutItem.state = .off
        self.usageAboutItem = usageAboutItem
        appMenu.addItem(usageAboutItem)
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: localize("退出青藤右键", "Quit Qingteng Right Click"),
                        action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appItem.submenu = appMenu
        NSApp.mainMenu = main
    }

    @objc func menuToggleUsage(_ sender: NSMenuItem) {
        let on = !(usage?.isEnabled() ?? UsageSettings.isEnabled(.standard))
        applyUsageEnabled(on)
        sender.state = on ? .on : .off
    }

    func applyUsageEnabled(_ on: Bool) {
        if let usage = usage {
            usage.setEnabled(on)
        } else {
            UsageSettings.setEnabled(on, .standard)
        }
        usageMenuItem?.state = on ? .on : .off
        settingsUsageCheckbox?.state = on ? .on : .off
    }

    @objc func toggleUsageFromSettings(_ sender: NSButton) {
        applyUsageEnabled(sender.state == .on)
    }

    @objc func menuOpenSettings() {
        showSettingsWindow()
    }

    @objc func openAppPage() {
        let zh = (Locale.preferredLanguages.first ?? "zh-CN").hasPrefix("zh")
        let urlString = zh
            ? "https://www.jianqingteng.com/qingtengfang/app/backtofinder?c=backtofinder"
            : "https://www.jianqingteng.com/qingtengfang/en/app/backtofinder?c=backtofinder"
        if let url = URL(string: urlString) { NSWorkspace.shared.open(url) }
    }

    @objc func openOfficialSite() {
        if let url = URL(string: "https://www.jianqingteng.com/qingtengfang/?c=backtofinder") {
            NSWorkspace.shared.open(url)
        }
    }

    /// 手动检查更新：走官网统一的发布清单接口，与其它青藤坊应用的检查更新走同一套数据。
    @objc func checkForUpdates(_ sender: NSButton) {
        guard !updateChecking else { return }
        updateChecking = true
        let current = appVersionString()
        sender.isEnabled = false
        sender.title = localize("检查中…", "Checking…")
        settingsUpdateTip?.isHidden = false
        settingsUpdateTip?.stringValue = localize("正在检查更新…", "Checking for updates…")
        settingsUpdateTip?.textColor = .secondaryLabelColor
        var comps = URLComponents(string: "https://www.jianqingteng.com/qingtengfang/api/updates")
        comps?.queryItems = [
            URLQueryItem(name: "app", value: "backtofinder"),
            URLQueryItem(name: "platform", value: "macos"),
            URLQueryItem(name: "arch", value: "arm64"),
            URLQueryItem(name: "current", value: current),
        ]
        guard let url = comps?.url else {
            finishUpdateCheck(data: nil, response: nil, error: nil, current: current)
            sender.isEnabled = true
            sender.title = localize("检查更新", "Check for Updates")
            updateChecking = false
            return
        }
        var req = URLRequest(url: url)
        req.timeoutInterval = 12
        req.cachePolicy = .reloadIgnoringLocalCacheData
        req.setValue("backtofinder/\(current)", forHTTPHeaderField: "User-Agent")
        URLSession.shared.dataTask(with: req) { [weak self] data, resp, err in
            DispatchQueue.main.async {
                guard let self = self else { return }
                self.updateChecking = false
                sender.isEnabled = true
                sender.title = localize("检查更新", "Check for Updates")
                self.finishUpdateCheck(data: data, response: resp, error: err, current: current)
            }
        }.resume()
    }

    private func finishUpdateCheck(data: Data?, response: URLResponse?, error: Error?, current: String) {
        let zh = (Locale.preferredLanguages.first ?? "zh-CN").hasPrefix("zh")
        let status = (response as? HTTPURLResponse)?.statusCode
        let r = parseUpdateCheck(data: data, status: status, error: error, current: current, zh: zh)
        settingsUpdateTip?.textColor = .secondaryLabelColor
        settingsUpdateTip?.stringValue = r.text
        guard let s = r.openURL, let u = URL(string: s) else { return }
        if !NSWorkspace.shared.open(u) {
            let ver = r.newVersion ?? ""
            settingsUpdateTip?.stringValue = zh
                ? "发现新版本 \(ver)，但打不开下载页，请手动打开青藤坊官网"
                : "New version \(ver) is available, but the download page could not be opened. Please open the official site manually."
        }
    }

    @objc func openAutomationSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Automation") {
            NSWorkspace.shared.open(url)
        }
    }

    func showSettingsWindow() {
        if settingsWindow == nil { buildSettingsWindow() }
        let on = usage?.isEnabled() ?? UsageSettings.isEnabled(.standard)
        settingsUsageCheckbox?.state = on ? .on : .off
        settingsVersionLabel?.stringValue = appVersionString()
        updateExtensionStatus()
        NSApp.activate(ignoringOtherApps: true)
        settingsWindow?.center()
        settingsWindow?.makeKeyAndOrderFront(nil)
    }

    func updateExtensionStatus() {
        let on = FIFinderSyncController.isExtensionEnabled
        settingsExtensionStatusLabel?.stringValue = on
            ? localize("访达扩展：已启用", "Finder extension: enabled")
            : localize("访达扩展：未启用", "Finder extension: not enabled")
        settingsExtensionStatusLabel?.textColor = on ? .systemGreen : .secondaryLabelColor
    }

    @objc func openFinderExtensionSettings() {
        FIFinderSyncController.showExtensionManagementInterface()
    }

    private func label(_ text: String, size: CGFloat, weight: NSFont.Weight = .regular,
                       color: NSColor = .labelColor) -> NSTextField {
        let l = NSTextField(wrappingLabelWithString: text)
        l.font = .systemFont(ofSize: size, weight: weight)
        l.textColor = color
        l.isSelectable = false
        return l
    }

    private func button(_ title: String, action: Selector) -> NSButton {
        let b = NSButton(title: title, target: self, action: action)
        b.bezelStyle = .rounded
        return b
    }

    private func buildSettingsWindow() {
        let win = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 520, height: 580),
                           styleMask: [.titled, .closable], backing: .buffered, defer: false)
        win.title = localize("青藤右键设置", "Qingteng Right Click Settings")
        win.isReleasedWhenClosed = false
        win.center()
        let root = NSView()
        win.contentView = root
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 10
        stack.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 24),
            stack.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -24),
            stack.topAnchor.constraint(equalTo: root.topAnchor, constant: 22),
        ])

        stack.addArrangedSubview(label(localize("青藤右键", "Qingteng Right Click"), size: 20, weight: .semibold))
        stack.addArrangedSubview(label(localize("访达右键菜单：剪切、粘贴、彻底删除、新建文件、拷贝路径、在终端中打开；点击 Dock 图标回到上次打开的访达文件夹。", "Finder context menu: cut, paste, delete permanently, new file, copy path and open in Terminal; click the Dock icon to reopen your last Finder folder."), size: 12, color: .secondaryLabelColor))
        let div1 = NSBox(); div1.boxType = .separator; stack.addArrangedSubview(div1)
        div1.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true

        stack.addArrangedSubview(label(localize("通用", "General"), size: 12, weight: .semibold, color: .secondaryLabelColor))
        let usageBox = NSButton(checkboxWithTitle: localize("匿名使用统计", "Anonymous Usage Statistics"), target: self, action: #selector(toggleUsageFromSettings(_:)))
        usageBox.state = (usage?.isEnabled() ?? UsageSettings.isEnabled(.standard)) ? .on : .off
        settingsUsageCheckbox = usageBox
        stack.addArrangedSubview(usageBox)
        let privacy = label(localize("开启时会匿名上报启动、回到访达与右键菜单动作、活跃区间与退出事件；不会上报文件、文件夹名称、路径、剪贴板或屏幕内容。关闭后立即停止上报并清空本地待发送队列。", "When on, anonymous events (launch, return and context-menu actions, active intervals, exit) are reported. File or folder names, paths, clipboard and screen contents are never uploaded. Turning it off stops reporting and clears the local queue immediately."), size: 11, color: .secondaryLabelColor)
        privacy.preferredMaxLayoutWidth = 460
        stack.addArrangedSubview(privacy)
        let permRow = NSStackView()
        permRow.orientation = .horizontal
        permRow.spacing = 10
        let permText = label(localize("需要允许「青藤右键」控制「访达」才能自动记住文件夹。", "Allow Qingteng Right Click to control Finder to remember your folder automatically."), size: 11, color: .secondaryLabelColor)
        permRow.addArrangedSubview(permText)
        permRow.addArrangedSubview(button(localize("打开系统设置", "Open System Settings"), action: #selector(openAutomationSettings)))
        stack.addArrangedSubview(permRow)

        let div2 = NSBox(); div2.boxType = .separator; stack.addArrangedSubview(div2)
        div2.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true

        stack.addArrangedSubview(label(localize("访达右键菜单", "Finder Context Menu"), size: 12, weight: .semibold, color: .secondaryLabelColor))
        let extRow = NSStackView(); extRow.orientation = .horizontal; extRow.spacing = 10
        let extStatus = label("", size: 11, color: .secondaryLabelColor)
        settingsExtensionStatusLabel = extStatus
        extRow.addArrangedSubview(extStatus)
        extRow.addArrangedSubview(button(localize("打开扩展设置…", "Open Extension Settings…"), action: #selector(openFinderExtensionSettings)))
        stack.addArrangedSubview(extRow)
        let extHint = label(localize("在访达里点右键（选中文件，或在空白处点右键）会出现「剪切 / 粘贴 / 彻底删除 / 新建文件 / 拷贝路径 / 在终端中打开」等菜单。若菜单没有出现，请在「系统设置 → 通用 → 登录项与扩展 → 访达扩展」里勾选「青藤右键」。", "Right-click in Finder to use Cut, Paste, Delete Permanently, New File, Copy Path and Open in Terminal. If the menu items don't appear, enable Qingteng Right Click under System Settings → General → Login Items & Extensions → Finder Extensions."), size: 11, color: .secondaryLabelColor)
        extHint.preferredMaxLayoutWidth = 460
        stack.addArrangedSubview(extHint)

        let div3 = NSBox(); div3.boxType = .separator; stack.addArrangedSubview(div3)
        div3.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true

        stack.addArrangedSubview(label(localize("关于", "About"), size: 12, weight: .semibold, color: .secondaryLabelColor))
        let verRow = NSStackView(); verRow.orientation = .horizontal; verRow.spacing = 8
        verRow.addArrangedSubview(label(localize("版本", "Version"), size: 12))
        let ver = label(appVersionString(), size: 12, color: .secondaryLabelColor)
        settingsVersionLabel = ver
        verRow.addArrangedSubview(ver)
        stack.addArrangedSubview(verRow)
        let aboutBtns = NSStackView(); aboutBtns.orientation = .horizontal; aboutBtns.spacing = 8
        let checkBtn = button(localize("检查更新", "Check for Updates"), action: #selector(checkForUpdates(_:)))
        settingsCheckButton = checkBtn
        aboutBtns.addArrangedSubview(checkBtn)
        aboutBtns.addArrangedSubview(button(localize("青藤坊官网", "Official Site"), action: #selector(openOfficialSite)))
        aboutBtns.addArrangedSubview(button(localize("打开应用页面", "Open App Page"), action: #selector(openAppPage)))
        stack.addArrangedSubview(aboutBtns)
        let updTip = label("", size: 11, color: .secondaryLabelColor)
        updTip.preferredMaxLayoutWidth = 460
        updTip.isHidden = true
        settingsUpdateTip = updTip
        stack.addArrangedSubview(updTip)
        stack.addArrangedSubview(label(localize("青藤坊 · 自己做的工具，自己每天在用", "Vineyard · Small tools, made for daily use"), size: 11, color: .tertiaryLabelColor))

        settingsWindow = win
    }

    @objc func menuUsageAbout() {
        let alert = NSAlert()
        alert.messageText = localize("匿名使用统计", "Anonymous Usage Statistics")
        alert.informativeText = localize(
            "「青藤右键」为改进产品，默认启用匿名使用统计。\n\n开启时会上报：随机生成的安装 ID、应用版本、系统平台与架构、系统版本、语言地区、时区偏移；以及启动、回到访达与右键菜单动作、活跃区间结束、退出的匿名事件与耗时。\n\n不会上报：文件、文件夹名称、路径、访达窗口内容或任何其他个人信息，也不会上传剪贴板、输入或屏幕内容。\n\n可在菜单「青藤右键 → 匿名使用统计」随时关闭；关闭后立即停止上报并清空本地待发送队列。数据仅用于功能使用情况统计。",
            "Qingteng Right Click collects anonymous usage statistics by default to improve the product.\n\nWhen enabled it reports: a randomly generated install ID, app version, platform and architecture, OS version, locale and time-zone offset; and anonymous events (launch, return-to-Finder and context-menu actions, end of an active interval, exit) with durations.\n\nIt never reports file or folder names, paths, Finder window contents or any other personal information, nor clipboard, input or screen contents.\n\nYou can turn it off at any time in the menu Qingteng Right Click → Anonymous Usage Statistics; turning it off immediately stops reporting and clears the local pending queue. Data is used only for usage statistics."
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

    @objc func menuOpenPath() {
        showPathJumpWindow()
    }

    // MARK: - 前往路径

    private func pathAbbreviate(_ p: String) -> String {
        let home = NSHomeDirectory()
        if p == home { return "~" }
        if p.hasPrefix(home + "/") { return "~" + String(p.dropFirst(home.count)) }
        return p
    }

    private func showPathError(_ msg: String) {
        pathErrorLabel?.stringValue = msg
        pathErrorLabel?.isHidden = msg.isEmpty
    }

    func showPathJumpWindow() {
        if pathWindow == nil { buildPathJumpWindow() }
        guard let win = pathWindow else { return }
        var files: [String] = []
        if let urls = NSPasteboard.general.readObjects(forClasses: [NSURL.self],
                                                        options: [.urlReadingFileURLsOnly: true]) as? [URL] {
            files = urls.filter { $0.isFileURL }.map { $0.path }
        }
        if let candidate = clipboardPathCandidate(NSPasteboard.general.string(forType: .string), filePaths: files) {
            pathField?.stringValue = candidate
        }
        reloadPathRecentPopup()
        showPathError("")
        NSApp.activate(ignoringOtherApps: true)
        win.center()
        win.makeKeyAndOrderFront(nil)
        win.makeFirstResponder(pathField)
        if let editor = pathField?.currentEditor() as? NSTextView {
            editor.selectAll(nil)
        }
    }

    private func buildPathJumpWindow() {
        let win = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 580, height: 200),
                           styleMask: [.titled, .closable], backing: .buffered, defer: false)
        win.title = localize("前往路径", "Go to Path")
        win.isReleasedWhenClosed = false
        win.center()
        let root = NSView()
        win.contentView = root
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 10
        stack.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 20),
            stack.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -20),
            stack.topAnchor.constraint(equalTo: root.topAnchor, constant: 18),
        ])

        let help = label(localize("输入或粘贴文件夹 / 文件路径（支持 ~ 与 file://，多个路径每行一个；文件会在访达中定位并选中）",
                                  "Enter or paste a folder / file path (~ and file:// supported; one per line; files are revealed and selected in Finder)"),
                         size: 12, color: .secondaryLabelColor)
        stack.addArrangedSubview(help)

        let field = NSTextField()
        field.font = .systemFont(ofSize: 14)
        field.placeholderString = localize("例如 ~/工作 或 /Users/you/Desktop/file.pdf", "e.g. ~/Work or /Users/you/Desktop/file.pdf")
        field.translatesAutoresizingMaskIntoConstraints = false
        field.widthAnchor.constraint(equalToConstant: 540).isActive = true
        field.heightAnchor.constraint(equalToConstant: 28).isActive = true
        stack.addArrangedSubview(field)
        self.pathField = field

        let recentRow = NSStackView()
        recentRow.orientation = .horizontal
        recentRow.spacing = 8
        recentRow.alignment = .centerY
        let recentLabel = label(localize("最近前往：", "Recent:"), size: 12, color: .secondaryLabelColor)
        let popup = NSPopUpButton(frame: .zero, pullsDown: false)
        popup.controlSize = .small
        popup.font = .systemFont(ofSize: 12)
        popup.target = self
        popup.action = #selector(pathRecentPicked(_:))
        popup.translatesAutoresizingMaskIntoConstraints = false
        popup.widthAnchor.constraint(equalToConstant: 470).isActive = true
        recentRow.addArrangedSubview(recentLabel)
        recentRow.addArrangedSubview(popup)
        recentRow.isHidden = true
        stack.addArrangedSubview(recentRow)
        self.pathRecentRow = recentRow
        self.pathRecentPopup = popup

        let err = label("", size: 12, color: .systemRed)
        err.maximumNumberOfLines = 2
        err.isHidden = true
        stack.addArrangedSubview(err)
        self.pathErrorLabel = err

        let buttons = NSStackView()
        buttons.orientation = .horizontal
        buttons.spacing = 10
        buttons.alignment = .centerY
        let spacer = NSView()
        spacer.translatesAutoresizingMaskIntoConstraints = false
        spacer.widthAnchor.constraint(greaterThanOrEqualToConstant: 10).isActive = true
        let cancel = NSButton(title: localize("取消", "Cancel"), target: self, action: #selector(pathJumpCancel))
        cancel.bezelStyle = .rounded
        cancel.keyEquivalent = "\u{1b}"
        let go = NSButton(title: localize("前往", "Go"), target: self, action: #selector(pathJumpGo))
        go.bezelStyle = .rounded
        go.keyEquivalent = "\r"
        buttons.addArrangedSubview(spacer)
        buttons.addArrangedSubview(cancel)
        buttons.addArrangedSubview(go)
        buttons.translatesAutoresizingMaskIntoConstraints = false
        buttons.widthAnchor.constraint(equalToConstant: 540).isActive = true
        stack.addArrangedSubview(buttons)
        win.initialFirstResponder = field
        self.pathWindow = win
    }

    private func reloadPathRecentPopup() {
        guard let popup = pathRecentPopup else { return }
        let list = recentPaths.load()
        popup.removeAllItems()
        for p in list {
            popup.addItem(withTitle: pathAbbreviate(p))
            popup.lastItem?.representedObject = p
        }
        pathRecentRow?.isHidden = list.isEmpty
    }

    @objc func pathRecentPicked(_ sender: NSPopUpButton) {
        if let p = sender.selectedItem?.representedObject as? String {
            pathField?.stringValue = p
            showPathError("")
            pathField?.selectText(nil)
        }
    }

    @objc func pathJumpCancel() {
        pathWindow?.orderOut(nil)
        if settingsWindow?.isVisible != true { NSApp.hide(nil) }
    }

    @objc func pathJumpGo() {
        let raw = pathField?.stringValue ?? ""
        let urls = parsePathJumpInput(raw)
        if urls.isEmpty {
            showPathError(localize("请输入以 / 或 ~ 开头的路径", "Enter a path starting with / or ~"))
            return
        }
        let fm = FileManager.default
        var dirs: [URL] = []
        var files: [URL] = []
        var missing: [String] = []
        for u in urls {
            var isDir: ObjCBool = false
            if fm.fileExists(atPath: u.path, isDirectory: &isDir) {
                if isDir.boolValue { dirs.append(u) } else { files.append(u) }
            } else {
                missing.append(u.path)
            }
        }
        if !missing.isEmpty {
            let shown = missing.prefix(2).map { pathAbbreviate($0) }.joined(separator: localize("、", ", "))
            showPathError(localize("路径不存在：", "Path not found: ") + shown + (missing.count > 2 ? " …" : ""))
            return
        }
        for u in urls { recentPaths.add(u.path) }
        pathWindow?.orderOut(nil)
        for d in dirs { NSWorkspace.shared.open(d) }
        if !files.isEmpty { NSWorkspace.shared.activateFileViewerSelecting(files) }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
            guard let self = self else { return }
            if self.settingsWindow?.isVisible != true && self.pathWindow?.isVisible != true && NSApp.isActive {
                NSApp.hide(nil)
            }
        }
    }

    func scheduleReturn() {
        if pathWindow?.isVisible == true { return }
        if Date() < suppressReturnUntil { return }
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
        if Date() < suppressReturnUntil { return }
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
        alert.messageText = localize("需要允许「青藤右键」访问访达", "Allow Qingteng Right Click to control Finder")
        alert.informativeText = localize(
            "请在「系统设置 → 隐私与安全性 → 自动化」里允许「青藤右键」控制「访达」，之后就能记住上次打开的文件夹。当前先为你打开一个新的访达窗口。",
            "Turn on Qingteng Right Click under System Settings → Privacy & Security → Automation so it can remember your last Finder folder. For now a new Finder window will open."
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
        // 前往路径：解析 ~ / 引号 / 转义空格 / file:// / 去重 / 忽略相对路径 / 剪贴板候选
        let h = "/Users/btf-test"
        let parsed = parsePathJumpInput("~/工作\n\"/tmp/a b\"\n/tmp/e\\ sc\nfile:///tmp/x\n/tmp/dup\n/tmp/dup\nrelative/path", home: h).map { $0.path }
        let expect = [h + "/工作", "/tmp/a b", "/tmp/e sc", "/tmp/x", "/tmp/dup"]
        let clip1 = clipboardPathCandidate("/tmp/a b")
        let clip2 = clipboardPathCandidate("hello world")
        let clip3 = clipboardPathCandidate("ignored", filePaths: ["/tmp/one", "/tmp/two"])
        ok = ok && parsed == expect
        ok = ok && clip1 == "/tmp/a b" && clip2 == nil && clip3 == "/tmp/one\n/tmp/two"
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
