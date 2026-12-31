import AppKit
import Foundation
import FinderSync

// 青藤右键 · 访达扩展
// 这里只负责在访达右键菜单里放菜单项；真正的文件操作交给主 App（RightClickService）执行。

final class FinderSync: FIFinderSync {

    override init() {
        super.init()
        FIFinderSyncController.default().directoryURLs = [URL(fileURLWithPath: "/")]
    }

    private func t(_ zh: String, _ en: String) -> String {
        (Locale.preferredLanguages.first ?? "zh-CN").hasPrefix("zh") ? zh : en
    }

    /// 自绘彩色菜单图标（src/ext-icons/*.png，构建时拷进扩展资源）。
    /// 原图 64×64，菜单里按 16pt 显示；彩色图标不是模板图，不随菜单反色。
    private func customIcon(_ name: String) -> NSImage? {
        guard let url = Bundle(for: FinderSync.self).url(forResource: name, withExtension: "png"),
              let img = NSImage(contentsOf: url) else { return nil }
        img.size = NSSize(width: 16, height: 16)
        img.isTemplate = false
        return img
    }

    private func makeItem(_ title: String, _ action: Selector, symbol: String? = nil, icon: String? = nil) -> NSMenuItem {
        let it = NSMenuItem(title: title, action: action, keyEquivalent: "")
        it.target = self
        if let icon = icon, let img = customIcon(icon) {
            it.image = img
        } else if #available(macOS 11.0, *), let s = symbol {
            it.image = NSImage(systemSymbolName: s, accessibilityDescription: nil)
        }
        return it
    }

    /// 在右键菜单里给青藤右键自己的功能加一个可见的分组标题（小标题样式），
    /// 让用户一眼看出下面这一段都是青藤右键提供的，而不是系统或其他扩展的项。
    private func addGroupHeader(to menu: NSMenu) {
        let title = t("青藤右键", "Qingteng Right Click")
        if #available(macOS 14.0, *) {
            menu.addItem(NSMenuItem.sectionHeader(title: title))
        } else {
            let h = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            h.attributedTitle = NSAttributedString(string: title, attributes: [
                .font: NSFont.systemFont(ofSize: 11, weight: .semibold),
                .foregroundColor: NSColor.secondaryLabelColor,
            ])
            h.isEnabled = false
            menu.addItem(h)
        }
    }

    private func realHome() -> String {
        if let pw = getpwuid(getuid()), let dir = pw.pointee.pw_dir {
            return String(cString: dir)
        }
        return "/Users"
    }

    // MARK: - 菜单

    override func menu(for menuKind: FIMenuKind) -> NSMenu? {
        let ctl = FIFinderSyncController.default()
        let selected = (ctl.selectedItemURLs() ?? []).map { $0.standardizedFileURL }
        let targeted = ctl.targetedURL()?.standardizedFileURL

        let menu = NSMenu(title: "青藤右键")
        switch menuKind {
        case .contextualMenuForItems:
            guard !selected.isEmpty else { return nil }
            menu.addItem(.separator())
            addGroupHeader(to: menu)
            menu.addItem(makeItem(t("剪切", "Cut"), #selector(cutAction), icon: "rc-cut"))
            if selected.count == 1, isDirectory(selected[0]) {
                menu.addItem(makeItem(t("粘贴到「\(selected[0].lastPathComponent)」", "Paste into “\(selected[0].lastPathComponent)”"), #selector(pasteIntoSelectedFolderAction), icon: "rc-paste"))
            }
            menu.addItem(makeItem(t("彻底删除…", "Delete Permanently…"), #selector(deleteAction), icon: "rc-delete"))
            menu.addItem(.separator())
            menu.addItem(makeItem(t("拷贝文件名", "Copy File Name"), #selector(copyFileNamesAction), icon: "rc-copyname"))
            menu.addItem(makeItem(t("拷贝文件名（不含后缀）", "Copy File Name (No Extension)"), #selector(copyFileNamesNoExtAction), icon: "rc-copyname"))
            menu.addItem(makeItem(t("拷贝路径", "Copy Path"), #selector(copyItemsPathAction), icon: "rc-copypath"))
            menu.addItem(makeItem(t("前往路径…", "Go to Path…"), #selector(goToPathAction), symbol: "arrow.right.circle"))
            if let folder = targeted ?? (selected.count == 1 ? parentFolderIfFile(selected[0]) : nil) {
                _ = folder
                menu.addItem(makeItem(t("在终端中打开", "Open in Terminal"), #selector(terminalHereAction), icon: "rc-terminal"))
            }
            if selected.contains(where: { isSupportedArchive($0) }) {
                menu.addItem(makeItem(t("解压到单独文件夹", "Extract to Separate Folder"), #selector(extractAction), icon: "rc-extract"))
            }
            let moveMenu = NSMenu(title: t("移动到", "Move To"))
            addDestinationItems(to: moveMenu, action: #selector(moveToAction))
            moveMenu.addItem(.separator())
            moveMenu.addItem(makeItem(t("选择其他文件夹…", "Choose Other Folder…"), #selector(moveChooseAction), symbol: "folder.badge.plus"))
            let moveItem = NSMenuItem(title: t("移动到", "Move To"), action: nil, keyEquivalent: "")
            moveItem.image = customIcon("rc-move") ?? (NSImage(systemSymbolName: "folder", accessibilityDescription: nil))
            moveItem.submenu = moveMenu
            menu.addItem(moveItem)
            let copyMenu = NSMenu(title: t("拷贝到", "Copy To"))
            addDestinationItems(to: copyMenu, action: #selector(copyToAction))
            copyMenu.addItem(.separator())
            copyMenu.addItem(makeItem(t("选择其他文件夹…", "Choose Other Folder…"), #selector(copyChooseAction), symbol: "folder.badge.plus"))
            let copyItem = NSMenuItem(title: t("拷贝到", "Copy To"), action: nil, keyEquivalent: "")
            copyItem.image = customIcon("rc-copyto") ?? (NSImage(systemSymbolName: "doc.on.doc", accessibilityDescription: nil))
            copyItem.submenu = copyMenu
            menu.addItem(copyItem)
            menu.addItem(makeItem(t("隔空投送", "AirDrop"), #selector(airdropAction), icon: "rc-airdrop"))
            menu.addItem(.separator())
            menu.addItem(makeItem(t("显示/隐藏隐藏文件", "Show/Hide Hidden Files"), #selector(toggleHiddenAction), icon: "rc-eye"))
            menu.addItem(makeItem(t("显示/隐藏扩展名", "Show/Hide File Extensions"), #selector(toggleExtensionsAction), icon: "rc-ext"))
            menu.addItem(.separator())
        case .contextualMenuForContainer:
            guard let folder = targeted else { return nil }
            menu.addItem(.separator())
            addGroupHeader(to: menu)
            menu.addItem(makeItem(t("粘贴到此文件夹", "Paste Here"), #selector(pasteIntoContainerAction), icon: "rc-paste"))
            menu.addItem(.separator())
            let newMenu = NSMenu(title: t("新建文件", "New"))
            newMenu.addItem(makeItem(t("新建文本文件（TXT）", "New Text File (TXT)"), #selector(newTxtAction), symbol: "doc.text"))
            newMenu.addItem(makeItem(t("新建 Markdown（MD）", "New Markdown (MD)"), #selector(newMdAction), symbol: "doc.richtext"))
            newMenu.addItem(makeItem(t("新建文件夹", "New Folder"), #selector(newFolderAction), symbol: "folder.badge.plus"))
            let newItem = NSMenuItem(title: t("新建文件", "New"), action: nil, keyEquivalent: "")
            newItem.image = customIcon("rc-newfile") ?? (NSImage(systemSymbolName: "doc.badge.plus", accessibilityDescription: nil))
            newItem.submenu = newMenu
            menu.addItem(newItem)
            menu.addItem(.separator())
            menu.addItem(makeItem(t("拷贝文件夹路径", "Copy Folder Path"), #selector(copyContainerPathAction), icon: "rc-copypath"))
            menu.addItem(makeItem(t("拷贝文件夹名", "Copy Folder Name"), #selector(copyContainerNameAction), icon: "rc-copyname"))
            menu.addItem(makeItem(t("前往路径…", "Go to Path…"), #selector(goToPathAction), symbol: "arrow.right.circle"))
            _ = folder
            menu.addItem(makeItem(t("在终端中打开", "Open in Terminal"), #selector(terminalHereAction), icon: "rc-terminal"))
            menu.addItem(.separator())
            menu.addItem(makeItem(t("显示/隐藏隐藏文件", "Show/Hide Hidden Files"), #selector(toggleHiddenAction), icon: "rc-eye"))
            menu.addItem(makeItem(t("显示/隐藏扩展名", "Show/Hide File Extensions"), #selector(toggleExtensionsAction), icon: "rc-ext"))
            menu.addItem(.separator())
        default:
            return nil
        }
        return menu
    }

    private func isDirectory(_ url: URL) -> Bool {
        var d: ObjCBool = false
        return FileManager.default.fileExists(atPath: url.path, isDirectory: &d) && d.boolValue
    }

    private func parentFolderIfFile(_ url: URL) -> URL {
        isDirectory(url) ? url : url.deletingLastPathComponent()
    }

    private func isSupportedArchive(_ url: URL) -> Bool {
        guard !isDirectory(url) else { return false }
        let name = url.lastPathComponent.lowercased()
        let suffixes = [".tar.gz", ".tar.bz2", ".tar.xz", ".tgz", ".tbz2", ".txz", ".tar", ".zip"]
        return suffixes.contains { name.hasSuffix($0) && name.count > $0.count }
    }

    private func addDestinationItems(to menu: NSMenu, action: Selector) {
        let home = URL(fileURLWithPath: realHome(), isDirectory: true)
        let list: [(String, URL)] = [
            (t("桌面", "Desktop"), home.appendingPathComponent("Desktop", isDirectory: true)),
            (t("下载", "Downloads"), home.appendingPathComponent("Downloads", isDirectory: true)),
            (t("文稿", "Documents"), home.appendingPathComponent("Documents", isDirectory: true)),
            (t("主目录", "Home"), home)
        ]
        for (title, url) in list {
            let it = makeItem(title, action, symbol: "folder")
            it.representedObject = url.path
            it.isEnabled = FileManager.default.fileExists(atPath: url.path)
            menu.addItem(it)
        }
    }

    // MARK: - 取选中项目 / 发送指令

    private func selectedPaths() -> [String] {
        let ctl = FIFinderSyncController.default()
        let sel = (ctl.selectedItemURLs() ?? []).map { $0.standardizedFileURL.path }
        if !sel.isEmpty { return sel }
        if let t = ctl.targetedURL()?.standardizedFileURL.path { return [t] }
        return []
    }

    private func terminalFolder() -> String? {
        let ctl = FIFinderSyncController.default()
        if let t = ctl.targetedURL()?.standardizedFileURL.path { return t }
        let sel = (ctl.selectedItemURLs() ?? []).map { $0.standardizedFileURL }
        if sel.count == 1, !isDirectory(sel[0]) { return sel[0].deletingLastPathComponent().path }
        if sel.count == 1 { return sel[0].path }
        return nil
    }

    private func send(op: String, paths: [String] = [], dir: String? = nil) {
        var comps = URLComponents()
        comps.scheme = "qingtengrightclick"
        comps.host = "act"
        var items: [URLQueryItem] = [URLQueryItem(name: "op", value: op)]
        for p in paths { items.append(URLQueryItem(name: "p", value: p)) }
        if let d = dir { items.append(URLQueryItem(name: "dir", value: d)) }
        comps.queryItems = items
        guard let url = comps.url else { return }
        let cfg = NSWorkspace.OpenConfiguration()
        cfg.activates = false
        NSWorkspace.shared.open(url, configuration: cfg, completionHandler: nil)
    }

    // MARK: - 动作

    @objc private func cutAction(_ sender: Any?) {
        send(op: "cut", paths: selectedPaths())
    }

    @objc private func deleteAction(_ sender: Any?) {
        send(op: "delete", paths: selectedPaths())
    }

    @objc private func pasteIntoContainerAction(_ sender: Any?) {
        guard let dir = FIFinderSyncController.default().targetedURL()?.standardizedFileURL.path else { return }
        send(op: "paste", dir: dir)
    }

    @objc private func pasteIntoSelectedFolderAction(_ sender: Any?) {
        let ctl = FIFinderSyncController.default()
        guard let sel = ctl.selectedItemURLs()?.first, isDirectory(sel) else { return }
        send(op: "paste", dir: sel.standardizedFileURL.path)
    }

    @objc private func moveToAction(_ sender: NSMenuItem) {
        guard let dir = sender.representedObject as? String else { return }
        send(op: "move", paths: selectedPaths(), dir: dir)
    }

    @objc private func copyToAction(_ sender: NSMenuItem) {
        guard let dir = sender.representedObject as? String else { return }
        send(op: "copy", paths: selectedPaths(), dir: dir)
    }

    @objc private func copyItemsPathAction(_ sender: Any?) {
        let paths = selectedPaths()
        guard !paths.isEmpty else { return }
        writePasteboard(paths.joined(separator: "\n"))
    }

    @objc private func copyContainerPathAction(_ sender: Any?) {
        guard let dir = FIFinderSyncController.default().targetedURL()?.standardizedFileURL.path else { return }
        writePasteboard(dir)
    }

    private func writePasteboard(_ text: String) {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(text, forType: .string)
    }

    @objc private func copyFileNamesAction(_ sender: Any?) {
        let names = selectedPaths().map { URL(fileURLWithPath: $0).lastPathComponent }
        guard !names.isEmpty else { return }
        writePasteboard(names.joined(separator: "\n"))
    }

    @objc private func copyFileNamesNoExtAction(_ sender: Any?) {
        let names = selectedPaths().map { path -> String in
            let url = URL(fileURLWithPath: path)
            if isDirectory(url) { return url.lastPathComponent }
            return url.deletingPathExtension().lastPathComponent
        }
        guard !names.isEmpty else { return }
        writePasteboard(names.joined(separator: "\n"))
    }

    @objc private func copyContainerNameAction(_ sender: Any?) {
        guard let dir = FIFinderSyncController.default().targetedURL()?.standardizedFileURL else { return }
        writePasteboard(dir.lastPathComponent)
    }

    @objc private func goToPathAction(_ sender: Any?) {
        send(op: "pathjump")
    }

    @objc private func toggleExtensionsAction(_ sender: Any?) {
        send(op: "toggleext")
    }

    @objc private func extractAction(_ sender: Any?) {
        send(op: "extract", paths: selectedPaths())
    }

    @objc private func airdropAction(_ sender: Any?) {
        send(op: "airdrop", paths: selectedPaths())
    }

    @objc private func moveChooseAction(_ sender: Any?) {
        send(op: "movepick", paths: selectedPaths())
    }

    @objc private func copyChooseAction(_ sender: Any?) {
        send(op: "copypick", paths: selectedPaths())
    }

    @objc private func terminalHereAction(_ sender: Any?) {
        guard let dir = terminalFolder() else { return }
        send(op: "terminal", dir: dir)
    }

    @objc private func toggleHiddenAction(_ sender: Any?) {
        send(op: "togglehidden")
    }

    @objc private func newTxtAction(_ sender: Any?) {
        guard let dir = FIFinderSyncController.default().targetedURL()?.standardizedFileURL.path else { return }
        send(op: "newfile", paths: ["txt"], dir: dir)
    }

    @objc private func newMdAction(_ sender: Any?) {
        guard let dir = FIFinderSyncController.default().targetedURL()?.standardizedFileURL.path else { return }
        send(op: "newfile", paths: ["md"], dir: dir)
    }

    @objc private func newFolderAction(_ sender: Any?) {
        guard let dir = FIFinderSyncController.default().targetedURL()?.standardizedFileURL.path else { return }
        send(op: "newfile", paths: ["folder"], dir: dir)
    }
}
