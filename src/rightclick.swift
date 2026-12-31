import AppKit
import Foundation

// 青藤右键 · 右键菜单动作
// 访达扩展运行在沙盒里，只负责弹出菜单；真正的移动 / 复制 / 删除 / 新建等动作
// 通过 qingtengrightclick:// URL 交给常驻的主 App（本文件）执行。

struct RightClickRequest {
    let op: String
    let paths: [String]
    let dir: String?
}

enum RightClickConflictChoice {
    case keepBoth, replace, cancel
}

enum RightClickTransferMode {
    case move, copy
}

final class RightClickService {
    static let shared = RightClickService(dataDir: RightClickService.defaultDataDir())

    let dataDir: URL
    let cutFileURL: URL
    private let fm = FileManager.default

    // 可替换的界面钩子（便于自动化测试）
    var confirmDelete: ((_ paths: [String], _ names: [String]) -> Bool)?
    var chooseConflict: ((_ destination: URL, _ isDirectory: Bool) -> RightClickConflictChoice)?
    var reportAlert: ((_ title: String, _ message: String) -> Void)?
    var hud: ((_ text: String) -> Void)?
    var beforeInteractiveUI: (() -> Void)?
    var afterInteractiveUI: (() -> Void)?
    var revealFiles: (([URL]) -> Void)?
    var chooseFolder: ((_ mode: RightClickTransferMode) -> String?)?
    var shareViaAirDrop: (([URL]) -> Void)?
    private var pendingAfterUI = false

    init(dataDir: URL, cutFileURL: URL? = nil) {
        self.dataDir = dataDir
        if let c = cutFileURL {
            self.cutFileURL = c
        } else if let env = ProcessInfo.processInfo.environment["BTF_CUT_STATE_FILE"], !env.isEmpty {
            self.cutFileURL = URL(fileURLWithPath: env)
        } else {
            let home = FileManager.default.homeDirectoryForCurrentUser
            self.cutFileURL = home
                .appendingPathComponent("Library/Containers/com.qingtengfang.backtofinder.FinderSync/Data/Library/Application Support/BackToFinder", isDirectory: true)
                .appendingPathComponent("cut-items.json")
        }
    }

    static func defaultDataDir() -> URL {
        if let v = ProcessInfo.processInfo.environment["BTF_DATA_DIR"], !v.isEmpty {
            return URL(fileURLWithPath: v, isDirectory: true)
        }
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory() + "/Library/Application Support", isDirectory: true)
        return base.appendingPathComponent("BackToFinder", isDirectory: true)
    }

    private func zh(_ z: String, _ e: String) -> String {
        (Locale.preferredLanguages.first ?? "zh-CN").hasPrefix("zh") ? z : e
    }

    // MARK: - URL 协议

    func parse(_ url: URL) -> RightClickRequest? {
        guard url.scheme?.lowercased() == "qingtengrightclick" else { return nil }
        guard let comps = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
        let q = comps.queryItems ?? []
        let op = q.first(where: { $0.name == "op" })?.value ?? ""
        let paths = q.filter { $0.name == "p" }.compactMap { $0.value }
        let dir = q.first(where: { $0.name == "dir" })?.value
        return RightClickRequest(op: op, paths: paths, dir: dir)
    }

    func handle(_ url: URL) {
        guard let req = parse(url) else { return }
        pendingAfterUI = false
        switch req.op {
        case "cut":
            cut(paths: req.paths)
        case "paste":
            paste(into: req.dir)
        case "delete":
            delete(paths: req.paths)
        case "newfile":
            newFile(in: req.dir, kind: req.paths.first ?? "txt")
        case "terminal":
            openTerminal(dir: req.dir)
        case "move":
            transfer(sources: req.paths, targetDir: req.dir, mode: .move, fromCut: false)
        case "copy":
            transfer(sources: req.paths, targetDir: req.dir, mode: .copy, fromCut: false)
        case "togglehidden":
            toggleHiddenFiles()
        case "toggleext":
            toggleExtensions()
        case "movepick":
            chooseDestination(sources: req.paths, mode: .move)
        case "copypick":
            chooseDestination(sources: req.paths, mode: .copy)
        case "extract":
            extractArchives(sources: req.paths)
        case "airdrop":
            airdrop(sources: req.paths)
        default:
            break
        }
        if pendingAfterUI {
            pendingAfterUI = false
            afterInteractiveUI?()
        }
    }

    // MARK: - 剪切 / 粘贴状态

    private struct CutState: Codable {
        var paths: [String]
        var updatedAt: Double
    }

    func loadCutPaths() -> [String] {
        guard let data = try? Data(contentsOf: cutFileURL),
              let st = try? JSONDecoder().decode(CutState.self, from: data) else { return [] }
        return st.paths
    }

    private func saveCutPaths(_ paths: [String]) {
        if paths.isEmpty {
            try? fm.removeItem(at: cutFileURL)
            return
        }
        do {
            try fm.createDirectory(at: cutFileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            let data = try JSONEncoder().encode(CutState(paths: paths, updatedAt: Date().timeIntervalSince1970))
            try data.write(to: cutFileURL, options: .atomic)
        } catch {
            showReport(zh("无法保存剪切状态", "Could not save cut state"), error.localizedDescription)
        }
    }

    private func dedupe(_ paths: [String]) -> [String] {
        var seen = Set<String>()
        var out: [String] = []
        for p in paths {
            let s = URL(fileURLWithPath: p).standardizedFileURL.path
            if seen.insert(s).inserted { out.append(s) }
        }
        return out
    }

    private func existing(_ paths: [String]) -> [String] {
        dedupe(paths).filter { fm.fileExists(atPath: $0) }
    }

    func cut(paths: [String]) {
        let list = existing(paths)
        guard !list.isEmpty else {
            showHUD(zh("没有选中可剪切的文件", "Nothing to cut"))
            return
        }
        saveCutPaths(list)
        showHUD(zh("已剪切 \(list.count) 项，到目标文件夹点右键「粘贴到此文件夹」",
                   "Cut \(list.count) item(s). Right-click in the destination folder and choose Paste Here."))
    }

    func paste(into targetDir: String?) {
        let paths = loadCutPaths()
        guard !paths.isEmpty else {
            showHUD(zh("没有已剪切的内容", "Nothing cut"))
            return
        }
        transfer(sources: paths, targetDir: targetDir, mode: .move, fromCut: true)
    }

    // MARK: - 移动 / 复制

    func transfer(sources: [String], targetDir: String?, mode: RightClickTransferMode, fromCut: Bool) {
        guard let rawDir = targetDir, !rawDir.isEmpty else {
            showReport(zh("无法完成操作", "Cannot complete the operation"), zh("没有目标文件夹。", "No destination folder."))
            return
        }
        let dirURL = URL(fileURLWithPath: rawDir, isDirectory: true).standardizedFileURL
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: dirURL.path, isDirectory: &isDir), isDir.boolValue else {
            showReport(zh("目标文件夹不存在", "The destination folder doesn't exist"), dirURL.path)
            return
        }
        let list = fromCut ? sources : dedupe(sources)
        guard !list.isEmpty else {
            showHUD(zh("没有选中任何项目", "Nothing selected"))
            return
        }
        var succeeded: [String] = []
        var failed: [(String, String)] = []
        var missing: [String] = []
        var kept: [String] = []
        var cancelled = false

        for raw in list {
            let srcURL = URL(fileURLWithPath: raw).standardizedFileURL
            if cancelled { kept.append(srcURL.path); continue }
            var sIsDir: ObjCBool = false
            guard fm.fileExists(atPath: srcURL.path, isDirectory: &sIsDir) else {
                missing.append(srcURL.path)
                continue
            }
            let srcIsDir = sIsDir.boolValue
            if srcURL.deletingLastPathComponent().path == dirURL.path {
                // 已经在目标文件夹里
                kept.append(srcURL.path)
                continue
            }
            if srcIsDir {
                let prefix = srcURL.path.hasSuffix("/") ? srcURL.path : srcURL.path + "/"
                if dirURL.path == srcURL.path || dirURL.path.hasPrefix(prefix) {
                    failed.append((srcURL.lastPathComponent, zh("不能把文件夹放到它自己里面", "Cannot put a folder inside itself")))
                    kept.append(srcURL.path)
                    continue
                }
            }
            var dest = dirURL.appendingPathComponent(srcURL.lastPathComponent)
            var willProceed = true
            if fm.fileExists(atPath: dest.path) {
                let choice: RightClickConflictChoice
                if let hook = chooseConflict {
                    choice = hook(dest, srcIsDir)
                } else {
                    choice = askConflict(dest: dest)
                }
                switch choice {
                case .cancel:
                    cancelled = true
                    kept.append(srcURL.path)
                    willProceed = false
                case .replace:
                    do {
                        try fm.removeItem(at: dest)
                    } catch {
                        failed.append((srcURL.lastPathComponent, error.localizedDescription))
                        kept.append(srcURL.path)
                        willProceed = false
                    }
                case .keepBoth:
                    dest = uniqueDestination(for: srcURL, in: dirURL)
                }
            }
            if !willProceed || cancelled {
                if !kept.contains(srcURL.path) { kept.append(srcURL.path) }
                continue
            }
            do {
                if mode == .move {
                    try fm.moveItem(at: srcURL, to: dest)
                } else {
                    try fm.copyItem(at: srcURL, to: dest)
                }
                succeeded.append(srcURL.path)
            } catch {
                if mode == .move {
                    // 跨卷等情况：退回复制后删除原件
                    do {
                        try fm.copyItem(at: srcURL, to: dest)
                        try fm.removeItem(at: srcURL)
                        succeeded.append(srcURL.path)
                    } catch {
                        failed.append((srcURL.lastPathComponent, error.localizedDescription))
                        kept.append(srcURL.path)
                    }
                } else {
                    failed.append((srcURL.lastPathComponent, error.localizedDescription))
                    kept.append(srcURL.path)
                }
            }
        }

        if fromCut {
            saveCutPaths(dedupe(kept))
        }

        if !failed.isEmpty || !missing.isEmpty {
            var lines: [String] = []
            for (n, e) in failed { lines.append("· \(n)：\(e)") }
            for m in missing {
                lines.append("· \(URL(fileURLWithPath: m).lastPathComponent)：\(zh("源项目已不存在", "no longer exists"))")
            }
            let doneLine = succeeded.isEmpty ? "" : zh("已完成 \(succeeded.count) 项。\n\n", "\(succeeded.count) item(s) processed.\n\n")
            let tail = lines.count > 10 ? "\n…" : ""
            showReport(zh("部分项目没有完成", "Some items were not completed"),
                       doneLine + lines.prefix(10).joined(separator: "\n") + tail)
        } else if succeeded.isEmpty {
            if cancelled {
                showHUD(zh("已取消", "Cancelled"))
            } else if fromCut {
                showHUD(zh("没有可粘贴的项目", "Nothing to paste"))
            } else {
                showHUD(zh("没有可移动或复制的项目", "Nothing to move or copy"))
            }
        } else {
            if mode == .move {
                var text = zh("已移动 \(succeeded.count) 项", "Moved \(succeeded.count) item(s)")
                if cancelled { text += zh("（已取消剩余）", " (cancelled the rest)") }
                showHUD(text)
            } else {
                showHUD(zh("已复制 \(succeeded.count) 项", "Copied \(succeeded.count) item(s)"))
            }
        }
    }

    private func askConflict(dest: URL) -> RightClickConflictChoice {
        beginInteractiveUI()
        let alert = NSAlert()
        alert.messageText = zh("目标位置已存在「\(dest.lastPathComponent)」", "An item named “\(dest.lastPathComponent)” already exists here")
        alert.informativeText = zh("可以选择保留两者（新项目自动改名），或替换目标位置的现有项目。",
                                  "Keep both (rename the new item) or replace the existing item.")
        alert.addButton(withTitle: zh("保留两者", "Keep Both"))
        let rep = alert.addButton(withTitle: zh("替换", "Replace"))
        if #available(macOS 11.0, *) { rep.hasDestructiveAction = true }
        alert.addButton(withTitle: zh("取消", "Cancel"))
        switch alert.runModal() {
        case .alertFirstButtonReturn: return .keepBoth
        case .alertSecondButtonReturn: return .replace
        default: return .cancel
        }
    }

    func uniqueDestination(for url: URL, in dir: URL) -> URL {
        let name = url.lastPathComponent
        var candidate = dir.appendingPathComponent(name)
        if !fm.fileExists(atPath: candidate.path) { return candidate }
        let isDir = (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
        let ext = isDir ? "" : url.pathExtension
        let base: String
        if isDir {
            base = name
        } else if ext.isEmpty {
            base = name
        } else {
            base = String(name.dropLast(ext.count + 1))
        }
        var n = 2
        while true {
            let newName = ext.isEmpty ? "\(base) \(n)" : "\(base) \(n).\(ext)"
            candidate = dir.appendingPathComponent(newName)
            if !fm.fileExists(atPath: candidate.path) { return candidate }
            n += 1
        }
    }

    // MARK: - 选择目标文件夹 / 解压到单独文件夹 / 隔空投送

    func chooseDestination(sources: [String], mode: RightClickTransferMode) {
        guard !dedupe(sources).isEmpty else {
            showHUD(zh("没有选中任何项目", "Nothing selected"))
            return
        }
        beginInteractiveUI()
        let dir: String?
        if let hook = chooseFolder {
            dir = hook(mode)
        } else {
            dir = askDestinationFolder(mode: mode)
        }
        guard let target = dir, !target.isEmpty else {
            showHUD(zh("已取消", "Cancelled"))
            return
        }
        transfer(sources: sources, targetDir: target, mode: mode, fromCut: false)
    }

    private func askDestinationFolder(mode: RightClickTransferMode) -> String? {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.title = mode == .move ? zh("移动到其他文件夹", "Move to Another Folder") : zh("拷贝到其他文件夹", "Copy to Another Folder")
        panel.message = mode == .move
            ? zh("选择要把所选项目移动到的文件夹。", "Choose the folder to move the selected items into.")
            : zh("选择要把所选项目拷贝到的文件夹。", "Choose the folder to copy the selected items into.")
        panel.prompt = mode == .move ? zh("移动到这里", "Move Here") : zh("拷贝到这里", "Copy Here")
        return panel.runModal() == .OK ? panel.url?.path : nil
    }

    static func archiveSuffix(for fileName: String) -> String? {
        let lower = fileName.lowercased()
        let suffixes = [".tar.gz", ".tar.bz2", ".tar.xz", ".tgz", ".tbz2", ".txz", ".tar", ".zip"]
        return suffixes.first { lower.hasSuffix($0) && lower.count > $0.count }
    }

    static func archiveBaseName(for fileName: String) -> String? {
        guard let suffix = archiveSuffix(for: fileName) else { return nil }
        let base = String(fileName.dropLast(suffix.count))
        return base.isEmpty ? nil : base
    }

    static func archiveKind(for fileName: String) -> String? {
        guard let suffix = archiveSuffix(for: fileName) else { return nil }
        return suffix == ".zip" ? "zip" : "tar"
    }

    private func uniqueFolderDestination(base: String, in dir: URL) -> URL {
        var candidate = dir.appendingPathComponent(base, isDirectory: true)
        if !fm.fileExists(atPath: candidate.path) { return candidate }
        var n = 2
        while true {
            candidate = dir.appendingPathComponent("\(base) \(n)", isDirectory: true)
            if !fm.fileExists(atPath: candidate.path) { return candidate }
            n += 1
        }
    }

    func extractArchives(sources: [String]) {
        let archives = existing(sources).filter {
            RightClickService.archiveSuffix(for: URL(fileURLWithPath: $0).lastPathComponent) != nil
        }
        guard !archives.isEmpty else {
            showHUD(zh("没有选中可解压的压缩包", "No archives selected"))
            return
        }
        var extracted: [URL] = []
        var failed: [(String, String)] = []
        for raw in archives {
            let archive = URL(fileURLWithPath: raw).standardizedFileURL
            let parent = archive.deletingLastPathComponent()
            let base = RightClickService.archiveBaseName(for: archive.lastPathComponent) ?? archive.deletingPathExtension().lastPathComponent
            let dest = uniqueFolderDestination(base: base, in: parent)
            let kind = RightClickService.archiveKind(for: archive.lastPathComponent) ?? "zip"
            do {
                try fm.createDirectory(at: dest, withIntermediateDirectories: false)
                let r: (status: Int32, output: String)
                if kind == "tar" {
                    r = runCommand("/usr/bin/tar", ["-xf", archive.path, "-C", dest.path])
                } else {
                    r = runCommand("/usr/bin/ditto", ["-x", "-k", archive.path, dest.path])
                }
                if r.status != 0 {
                    throw NSError(domain: "QTRC", code: 2, userInfo: [NSLocalizedDescriptionKey: r.output.trimmingCharacters(in: .whitespacesAndNewlines)])
                }
                extracted.append(dest)
            } catch {
                try? fm.removeItem(at: dest)
                failed.append((archive.lastPathComponent, error.localizedDescription))
            }
        }
        if !failed.isEmpty {
            let doneLine = extracted.isEmpty ? "" : zh("已解压 \(extracted.count) 个。\n\n", "\(extracted.count) archive(s) extracted.\n\n")
            let lines = failed.prefix(10).map { "· \($0.0)：\($0.1)" }.joined(separator: "\n")
            showReport(zh("有压缩包没有解压成功", "Some archives could not be extracted"), doneLine + lines)
        } else if !extracted.isEmpty {
            showHUD(zh("已解压 \(extracted.count) 个到单独文件夹", "Extracted \(extracted.count) archive(s) into separate folders"))
        }
    }

    func airdrop(sources: [String]) {
        let urls = existing(sources).map { URL(fileURLWithPath: $0) }
        guard !urls.isEmpty else {
            showHUD(zh("没有选中可隔空投送的项目", "Nothing selected"))
            return
        }
        if let hook = shareViaAirDrop {
            hook(urls)
            return
        }
        guard let service = NSSharingService(named: .sendViaAirDrop) else {
            showReport(zh("无法使用隔空投送", "AirDrop is not available"), zh("系统没有提供隔空投送服务。", "The system did not provide the AirDrop service."))
            return
        }
        beforeInteractiveUI?()
        service.perform(withItems: urls)
    }

    // MARK: - 彻底删除

    private func protectedReason(_ path: String) -> String? {
        let p = URL(fileURLWithPath: path).standardizedFileURL.path
        let home = FileManager.default.homeDirectoryForCurrentUser.standardizedFileURL.path
        if p == home { return zh("这是你的用户主目录", "This is your home folder") }
        if p == "/" { return zh("这是系统根目录", "This is the system root") }
        let protected: Set<String> = ["/System", "/Library", "/Applications", "/Users", "/private", "/etc", "/bin", "/sbin", "/usr", "/var", "/Volumes"]
        if protected.contains(p) { return zh("这是系统或共享位置，不允许整体删除", "This is a system or shared location and cannot be removed here") }
        if p.hasPrefix("/Volumes/") && p.split(separator: "/").count == 2 { return zh("这是磁盘宗卷的根目录", "This is the root of a volume") }
        return nil
    }

    func delete(paths: [String]) {
        let list = existing(paths)
        guard !list.isEmpty else {
            showHUD(zh("没有选中可删除的项目", "Nothing selected"))
            return
        }
        for p in list {
            if let why = protectedReason(p) {
                showReport(zh("不能删除这个位置", "This location cannot be deleted"), "\(URL(fileURLWithPath: p).lastPathComponent) — \(why)")
                return
            }
        }
        let names = list.map { URL(fileURLWithPath: $0).lastPathComponent }
        beginInteractiveUI()
        let ok: Bool
        if let hook = confirmDelete {
            ok = hook(list, names)
        } else {
            ok = askDelete(paths: list, names: names)
        }
        guard ok else { return }

        var deleted: [String] = []
        var failed: [(String, String)] = []
        for p in list {
            do {
                try fm.removeItem(at: URL(fileURLWithPath: p))
                deleted.append(p)
            } catch {
                failed.append((URL(fileURLWithPath: p).lastPathComponent, error.localizedDescription))
            }
        }
        if !deleted.isEmpty {
            let cut = loadCutPaths()
            if !cut.isEmpty { saveCutPaths(cut.filter { !deleted.contains($0) }) }
        }
        if !failed.isEmpty {
            let doneLine = deleted.isEmpty ? "" : zh("已删除 \(deleted.count) 项。\n\n", "\(deleted.count) item(s) deleted.\n\n")
            let lines = failed.prefix(10).map { "· \($0.0)：\($0.1)" }.joined(separator: "\n")
            showReport(zh("有项目没有删除", "Some items could not be deleted"), doneLine + lines)
        } else if !deleted.isEmpty {
            showHUD(zh("已彻底删除 \(deleted.count) 项", "Permanently deleted \(deleted.count) item(s)"))
        }
    }

    private func askDelete(paths: [String], names: [String]) -> Bool {
        let shown = names.prefix(8).map { "· " + $0 }.joined(separator: "\n") + (names.count > 8 ? "\n" + zh("…等共 \(names.count) 项", "…and \(names.count) items in total") : "")
        let alert = NSAlert()
        alert.messageText = zh("彻底删除这 \(names.count) 个项目？", "Permanently delete \(names.count) item(s)?")
        alert.informativeText = zh("此操作不会把项目放入废纸篓，删除后无法恢复。\n\n\(shown)",
                                  "These items will NOT be moved to the Trash. This cannot be undone.\n\n\(shown)")
        alert.alertStyle = .critical
        let cancel = alert.addButton(withTitle: zh("取消", "Cancel"))
        let del = alert.addButton(withTitle: zh("彻底删除", "Delete Permanently"))
        if #available(macOS 11.0, *) { del.hasDestructiveAction = true }
        cancel.keyEquivalent = "\u{1b}"
        return alert.runModal() == .alertSecondButtonReturn
    }

    // MARK: - 新建文件

    func newFile(in dir: String?, kind: String) {
        guard let rawDir = dir, !rawDir.isEmpty else {
            showReport(zh("无法新建文件", "Cannot create the file"), zh("没有目标文件夹。", "No destination folder."))
            return
        }
        let dirURL = URL(fileURLWithPath: rawDir, isDirectory: true).standardizedFileURL
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: dirURL.path, isDirectory: &isDir), isDir.boolValue else {
            showReport(zh("目标文件夹不存在", "The destination folder doesn't exist"), dirURL.path)
            return
        }
        let k = kind.lowercased()
        let baseName: String
        let ext: String
        let makeDir: Bool
        switch k {
        case "md":
            baseName = zh("新建 Markdown", "New Markdown")
            ext = "md"
            makeDir = false
        case "folder":
            baseName = zh("新建文件夹", "New Folder")
            ext = ""
            makeDir = true
        default:
            baseName = zh("新建文本文件", "New Text File")
            ext = "txt"
            makeDir = false
        }
        var name = ext.isEmpty ? baseName : "\(baseName).\(ext)"
        var url = dirURL.appendingPathComponent(name)
        var n = 2
        while fm.fileExists(atPath: url.path) {
            name = ext.isEmpty ? "\(baseName) \(n)" : "\(baseName) \(n).\(ext)"
            url = dirURL.appendingPathComponent(name)
            n += 1
        }
        do {
            if makeDir {
                try fm.createDirectory(at: url, withIntermediateDirectories: false)
            } else if !fm.createFile(atPath: url.path, contents: Data(), attributes: nil) {
                throw NSError(domain: "QTRC", code: 1, userInfo: [NSLocalizedDescriptionKey: zh("无法创建文件", "Could not create the file")])
            }
            if let hook = revealFiles { hook([url]) } else { NSWorkspace.shared.activateFileViewerSelecting([url]) }
        } catch {
            showReport(zh("新建失败", "Could not create the item"), error.localizedDescription)
        }
    }

    // MARK: - 终端 / 显示隐藏文件

    @discardableResult
    func runCommand(_ path: String, _ arguments: [String]) -> (status: Int32, output: String) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: path)
        p.arguments = arguments
        let outPipe = Pipe()
        p.standardOutput = outPipe
        p.standardError = outPipe
        do { try p.run() } catch { return (-1, error.localizedDescription) }
        p.waitUntilExit()
        let data = outPipe.fileHandleForReading.readDataToEndOfFile()
        return (p.terminationStatus, String(data: data, encoding: .utf8) ?? "")
    }

    func openTerminal(dir: String?) {
        guard let rawDir = dir, !rawDir.isEmpty else {
            showReport(zh("无法打开终端", "Cannot open Terminal"), zh("没有目标文件夹。", "No destination folder."))
            return
        }
        let url = URL(fileURLWithPath: rawDir, isDirectory: true).standardizedFileURL
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue else {
            showReport(zh("文件夹不存在", "The folder doesn't exist"), url.path)
            return
        }
        let r = runCommand("/usr/bin/open", ["-a", "Terminal", url.path])
        if r.status != 0 {
            showReport(zh("无法打开终端", "Cannot open Terminal"), r.output)
        }
    }

    func toggleHiddenFiles() {
        let read = runCommand("/usr/bin/defaults", ["read", "com.apple.finder", "AppleShowAllFiles"])
        let shown = read.status == 0 && ["1", "true", "yes"].contains(read.output.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
        let next = !shown
        let w = runCommand("/usr/bin/defaults", ["write", "com.apple.finder", "AppleShowAllFiles", "-bool", next ? "YES" : "NO"])
        if w.status != 0 {
            showReport(zh("无法切换隐藏文件", "Cannot toggle hidden files"), w.output)
            return
        }
        _ = runCommand("/usr/bin/killall", ["Finder"])
        showHUD(next ? zh("已显示隐藏文件（访达已刷新）", "Showing hidden files (Finder restarted)")
                    : zh("已隐藏隐藏文件（访达已刷新）", "Hidden files are hidden again (Finder restarted)"))
    }

    func toggleExtensions() {
        let read = runCommand("/usr/bin/defaults", ["read", "-g", "AppleShowAllExtensions"])
        let shown = read.status == 0 && ["1", "true", "yes"].contains(read.output.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
        let next = !shown
        let w = runCommand("/usr/bin/defaults", ["write", "-g", "AppleShowAllExtensions", "-bool", next ? "YES" : "NO"])
        if w.status != 0 {
            showReport(zh("无法切换扩展名显示", "Cannot toggle file extension display"), w.output)
            return
        }
        _ = runCommand("/usr/bin/killall", ["Finder"])
        showHUD(next ? zh("已显示所有文件扩展名（访达已刷新）", "Showing all file extensions (Finder restarted)")
                    : zh("已隐藏文件扩展名（访达已刷新）", "Hiding file extensions (Finder restarted)"))
    }

    // MARK: - 界面反馈

    private func beginInteractiveUI() {
        pendingAfterUI = true
        beforeInteractiveUI?()
    }

    private func showReport(_ title: String, _ message: String) {
        if let hook = reportAlert {
            hook(title, message)
            return
        }
        beginInteractiveUI()
        let a = NSAlert()
        a.messageText = title
        a.informativeText = message
        a.alertStyle = .warning
        a.addButton(withTitle: zh("好", "OK"))
        _ = a.runModal()
    }

    private func showHUD(_ text: String) {
        if let hook = hud {
            hook(text)
            return
        }
        RightClickHUD.shared.show(text)
    }
}

/// 屏幕上方短暂出现的提示条（不抢焦点）。
final class RightClickHUD {
    static let shared = RightClickHUD()
    private var panel: NSPanel?
    private var hideWork: DispatchWorkItem?

    func show(_ text: String) {
        DispatchQueue.main.async {
            self.hideWork?.cancel()
            let p = self.panel ?? self.makePanel()
            self.panel = p
            guard let content = p.contentView, let label = content.viewWithTag(101) as? NSTextField else { return }
            label.stringValue = text
            label.sizeToFit()
            let w = label.frame.width + 32
            let h = label.frame.height + 24
            p.setContentSize(NSSize(width: w, height: h))
            label.frame = NSRect(x: 16, y: 12, width: label.frame.width, height: label.frame.height)
            if let screen = NSScreen.main?.visibleFrame {
                p.setFrameOrigin(NSPoint(x: screen.midX - w / 2, y: screen.maxY - h - 110))
            }
            p.orderFrontRegardless()
            let item = DispatchWorkItem { [weak self] in
                self?.panel?.orderOut(nil)
            }
            self.hideWork = item
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.7, execute: item)
        }
    }

    private func makePanel() -> NSPanel {
        let p = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 240, height: 44),
                        styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = true
        p.level = .statusBar
        p.ignoresMouseEvents = true
        p.collectionBehavior = [.canJoinAllSpaces, .transient]
        let content = NSView(frame: NSRect(x: 0, y: 0, width: 240, height: 44))
        content.wantsLayer = true
        content.layer?.backgroundColor = NSColor(calibratedWhite: 0.08, alpha: 0.88).cgColor
        content.layer?.cornerRadius = 12
        content.layer?.masksToBounds = true
        let label = NSTextField(labelWithString: "")
        label.tag = 101
        label.font = NSFont.systemFont(ofSize: 13, weight: .medium)
        label.textColor = .white
        label.alignment = .center
        label.isSelectable = false
        content.addSubview(label)
        p.contentView = content
        return p
    }
}
