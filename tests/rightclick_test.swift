import AppKit
import Foundation

@main
struct RightClickTests {
    static var failed = 0
    static let fm = FileManager.default

    static func check(_ cond: Bool, _ name: String) {
        if cond { print("PASS \(name)") } else { failed += 1; print("FAIL \(name)") }
    }
    static func mkdir(_ url: URL) {
        try! fm.createDirectory(at: url, withIntermediateDirectories: true)
    }
    static func write(_ url: URL, _ s: String) {
        try! s.write(to: url, atomically: true, encoding: .utf8)
    }
    static func read(_ url: URL) -> String? {
        try? String(contentsOf: url, encoding: .utf8)
    }
    static func exists(_ url: URL) -> Bool { fm.fileExists(atPath: url.path) }
    static func makeURL(_ op: String, paths: [String] = [], dir: String? = nil) -> URL {
        var c = URLComponents()
        c.scheme = "qingtengrightclick"
        c.host = "act"
        var q = [URLQueryItem(name: "op", value: op)]
        for p in paths { q.append(URLQueryItem(name: "p", value: p)) }
        if let d = dir { q.append(URLQueryItem(name: "dir", value: d)) }
        c.queryItems = q
        return c.url!
    }

    static func main() {
        let base = URL(fileURLWithPath: "/tmp/rc-test-\(UUID().uuidString)", isDirectory: true)
        mkdir(base)
        defer { try? fm.removeItem(at: base) }
        let cutFile = base.appendingPathComponent("cut.json")
        let svc = RightClickService(dataDir: base.appendingPathComponent("appdata"), cutFileURL: cutFile)
        var huds: [String] = []
        var reports: [String] = []
        var beforeUI = 0
        var afterUI = 0
        svc.hud = { huds.append($0) }
        svc.reportAlert = { reports.append($0 + "|" + $1) }
        svc.beforeInteractiveUI = { beforeUI += 1 }
        svc.afterInteractiveUI = { afterUI += 1 }
        svc.revealFiles = { _ in }

        // 1. URL 解析
        let weird = "/tmp/有 空格/中&文?x.txt"
        let u1 = makeURL("copy", paths: [weird, "/tmp/b"], dir: "/tmp/目标 目录")
        if let req = svc.parse(u1) {
            check(req.op == "copy" && req.paths == [weird, "/tmp/b"] && req.dir == "/tmp/目标 目录", "parse URL keeps unicode / spaces / & / ?")
        } else { check(false, "parse URL") }
        check(svc.parse(URL(string: "https://example.com/?op=cut")!) == nil, "reject other schemes")

        let src = base.appendingPathComponent("src"); let dst = base.appendingPathComponent("dst")
        mkdir(src); mkdir(dst)

        // 2. 剪切 → 粘贴（移动）
        let a = src.appendingPathComponent("a.txt"); write(a, "hello")
        svc.cut(paths: [a.path])
        check(svc.loadCutPaths() == [a.path], "cut saves state")
        svc.paste(into: dst.path)
        check(read(dst.appendingPathComponent("a.txt")) == "hello" && !exists(a), "paste moves file")
        check(svc.loadCutPaths().isEmpty, "cut state cleared after move")
        check(huds.last?.contains("1") ?? false, "hud after move")

        // 3. 同名冲突：保留两者
        let b = src.appendingPathComponent("b.txt"); write(b, "new")
        write(dst.appendingPathComponent("b.txt"), "old")
        svc.cut(paths: [b.path])
        svc.chooseConflict = { _, _ in .keepBoth }
        svc.paste(into: dst.path)
        check(read(dst.appendingPathComponent("b.txt")) == "old", "keepBoth keeps old")
        check(read(dst.appendingPathComponent("b 2.txt")) == "new", "keepBoth renames new")
        check(!exists(b) && svc.loadCutPaths().isEmpty, "keepBoth moved source and cleared state")
        svc.chooseConflict = nil

        // 4. 同名冲突：替换
        let c = src.appendingPathComponent("c.txt"); write(c, "fresh")
        write(dst.appendingPathComponent("c.txt"), "stale")
        svc.cut(paths: [c.path])
        svc.chooseConflict = { _, _ in .replace }
        svc.paste(into: dst.path)
        check(read(dst.appendingPathComponent("c.txt")) == "fresh" && !exists(c), "replace overwrites dest and moves source")
        svc.chooseConflict = nil

        // 5. 同名冲突：取消
        let d = src.appendingPathComponent("d.txt"); write(d, "dd")
        write(dst.appendingPathComponent("d.txt"), "keepme")
        svc.cut(paths: [d.path])
        svc.chooseConflict = { _, _ in .cancel }
        svc.paste(into: dst.path)
        check(read(dst.appendingPathComponent("d.txt")) == "keepme" && read(d) == "dd", "cancel leaves both files")
        check(svc.loadCutPaths() == [d.path], "cancel keeps cut state")
        svc.chooseConflict = nil

        // 6. 源已不存在
        let e = src.appendingPathComponent("e.txt"); write(e, "x")
        svc.cut(paths: [e.path])
        try? fm.removeItem(at: e)
        reports.removeAll()
        svc.paste(into: dst.path)
        check(reports.last?.contains("部分项目没有完成") ?? false, "missing source reported")
        check(svc.loadCutPaths().isEmpty, "missing source dropped from cut state")

        // 7. 粘贴回源文件夹
        let f = src.appendingPathComponent("f.txt"); write(f, "ff")
        svc.cut(paths: [f.path])
        svc.paste(into: src.path)
        check(exists(f) && svc.loadCutPaths() == [f.path], "paste in same folder keeps file and cut state")

        // 8. 文件夹放进自己里面
        let fold = src.appendingPathComponent("fold"); mkdir(fold.appendingPathComponent("sub"))
        write(fold.appendingPathComponent("inside.txt"), "i")
        svc.cut(paths: [fold.path])
        reports.removeAll()
        svc.paste(into: fold.appendingPathComponent("sub").path)
        check(reports.last?.contains("不能把文件夹放到它自己里面") ?? false, "refuse folder into itself")
        check(exists(fold.appendingPathComponent("inside.txt")) && svc.loadCutPaths() == [fold.path], "folder untouched after refusal")

        // 9. 复制到目标（不影响剪切状态）
        let g = src.appendingPathComponent("g.txt"); write(g, "gg")
        svc.transfer(sources: [g.path], targetDir: dst.path, mode: .copy, fromCut: false)
        check(exists(g) && read(dst.appendingPathComponent("g.txt")) == "gg", "copy keeps source and creates dest")

        // 10. 彻底删除：取消 / 确认 / 保护路径
        let del = src.appendingPathComponent("del.txt"); write(del, "bye")
        svc.confirmDelete = { _, _ in false }
        svc.delete(paths: [del.path])
        check(exists(del), "delete cancel keeps file")
        svc.confirmDelete = { _, _ in true }
        huds.removeAll()
        svc.delete(paths: [del.path])
        check(!exists(del) && (huds.last?.contains("1") ?? false), "delete confirm removes file")
        svc.cut(paths: [g.path])
        svc.delete(paths: [g.path])
        check(svc.loadCutPaths().isEmpty, "delete removes item from cut state")
        reports.removeAll()
        svc.confirmDelete = { _, _ in check(false, "confirm should not be called for protected path"); return true }
        svc.delete(paths: ["/"])
        check(reports.last?.contains("不能删除这个位置") ?? false, "protect root path")
        svc.delete(paths: [NSHomeDirectory()])
        check(reports.last?.contains("不能删除这个位置") ?? false, "protect home folder")
        svc.delete(paths: [base.appendingPathComponent("nope").path])
        check(huds.last?.contains("没有选中可删除") ?? false, "delete missing shows hud")

        // 11. 新建文件：txt / md / folder 重名自动加序号
        let nd = base.appendingPathComponent("newdir"); mkdir(nd)
        svc.newFile(in: nd.path, kind: "txt")
        svc.newFile(in: nd.path, kind: "txt")
        svc.newFile(in: nd.path, kind: "md")
        svc.newFile(in: nd.path, kind: "folder")
        svc.newFile(in: nd.path, kind: "folder")
        let names = (try? fm.contentsOfDirectory(atPath: nd.path)) ?? []
        check(names.filter { $0.hasSuffix(".txt") }.count == 2, "two txt files with unique names")
        check(names.filter { $0.hasSuffix(".md") }.count == 1, "one md file")
        var dirCount = 0
        for n in names {
            var isD: ObjCBool = false
            fm.fileExists(atPath: nd.appendingPathComponent(n).path, isDirectory: &isD)
            if isD.boolValue { dirCount += 1 }
        }
        check(dirCount == 2, "two folders with unique names")

        // 12. uniqueDestination
        let usrc = base.appendingPathComponent("u.txt"); write(usrc, "")
        let udst = base.appendingPathComponent("udst"); mkdir(udst)
        write(udst.appendingPathComponent("u.txt"), "1")
        write(udst.appendingPathComponent("u 2.txt"), "1")
        let uniq = svc.uniqueDestination(for: usrc, in: udst)
        check(uniq.lastPathComponent == "u 3.txt", "uniqueDestination increments suffix")

        // 13. handle(url:) 分发 + 交互回调
        let hsrc = src.appendingPathComponent("h.txt"); write(hsrc, "hh")
        svc.handle(makeURL("cut", paths: [hsrc.path]))
        check(svc.loadCutPaths() == [hsrc.path], "handle cut url")
        svc.handle(makeURL("paste", dir: dst.path))
        check(exists(dst.appendingPathComponent("h.txt")) && !exists(hsrc), "handle paste url")
        let dsrc = src.appendingPathComponent("z.txt"); write(dsrc, "z")
        svc.confirmDelete = { _, _ in true }   // 用钩子代替 NSAlert，避免阻塞 CLI 测试
        beforeUI = 0; afterUI = 0
        svc.handle(makeURL("delete", paths: [dsrc.path]))
        check(!exists(dsrc) && beforeUI >= 1 && afterUI == 1, "handle delete url + interactive hooks once")

        // 14. 报告 / 相对路径安全（不认识的 op 无动作）
        huds.removeAll()
        svc.handle(makeURL("unknown", paths: ["/"]))
        check(huds.isEmpty, "unknown op ignored")

        // 15. 压缩包文件名识别
        check(RightClickService.archiveBaseName(for: "报告.tar.gz") == "报告" && RightClickService.archiveKind(for: "报告.tar.gz") == "tar", "tar.gz archive naming")
        check(RightClickService.archiveBaseName(for: "素材.ZIP") == "素材" && RightClickService.archiveKind(for: "素材.ZIP") == "zip", "uppercase zip archive naming")
        check(RightClickService.archiveBaseName(for: "a.tgz") == "a" && RightClickService.archiveKind(for: "a.tgz") == "tar", "tgz archive naming")
        check(RightClickService.archiveBaseName(for: "普通.txt") == nil, "non-archive rejected")

        // 16. 移动到 / 拷贝到：选择其他文件夹
        let picksrc = base.appendingPathComponent("picksrc")
        let pickdst = base.appendingPathComponent("pickdst")
        mkdir(picksrc); mkdir(pickdst)
        let p1 = picksrc.appendingPathComponent("pick-me.txt"); write(p1, "pick")
        svc.chooseFolder = { mode in mode == .move ? pickdst.path : nil }
        svc.handle(makeURL("movepick", paths: [p1.path]))
        check(exists(pickdst.appendingPathComponent("pick-me.txt")) && !exists(p1), "movepick moves to chosen folder")
        let p2 = picksrc.appendingPathComponent("copy-me.txt"); write(p2, "copy")
        svc.chooseFolder = { mode in mode == .copy ? pickdst.path : nil }
        svc.handle(makeURL("copypick", paths: [p2.path]))
        check(exists(p2) && read(pickdst.appendingPathComponent("copy-me.txt")) == "copy", "copypick copies to chosen folder")
        let p3 = picksrc.appendingPathComponent("stay.txt"); write(p3, "stay")
        huds.removeAll()
        svc.chooseFolder = { _ in nil }
        svc.handle(makeURL("copypick", paths: [p3.path]))
        check(exists(p3) && !exists(pickdst.appendingPathComponent("stay.txt")) && (huds.last?.contains("已取消") ?? false), "cancel folder picker leaves files")
        svc.chooseFolder = nil

        // 17. 解压到单独文件夹（zip / tar.gz / 重名自动加序号 / 损坏包报错）
        let zdir = base.appendingPathComponent("ziptest"); mkdir(zdir)
        let zsrc = zdir.appendingPathComponent("hello.txt"); write(zsrc, "zip-content")
        let zip = zdir.appendingPathComponent("pack.zip")
        let zr = svc.runCommand("/usr/bin/ditto", ["-c", "-k", zsrc.path, zip.path])
        check(zr.status == 0, "test zip fixture created")
        huds.removeAll()
        svc.extractArchives(sources: [zip.path])
        check(read(zdir.appendingPathComponent("pack/hello.txt")) == "zip-content", "zip extracted into separate folder")
        check(exists(zip), "zip original kept after extraction")
        check(huds.last?.contains("已解压 1 个") ?? false, "extract hud reports count")
        svc.extractArchives(sources: [zip.path])
        check(read(zdir.appendingPathComponent("pack 2/hello.txt")) == "zip-content", "duplicate extract creates numbered folder")
        let tdir = base.appendingPathComponent("tartest"); mkdir(tdir)
        write(tdir.appendingPathComponent("note.txt"), "tar-content")
        let tgz = tdir.appendingPathComponent("arc.tar.gz")
        let tr = svc.runCommand("/usr/bin/tar", ["-czf", tgz.path, "-C", tdir.path, "note.txt"])
        check(tr.status == 0, "test tar.gz fixture created")
        huds.removeAll()
        svc.extractArchives(sources: [tgz.path])
        check(read(tdir.appendingPathComponent("arc/note.txt")) == "tar-content", "tar.gz extracted into separate folder")
        let broken = tdir.appendingPathComponent("broken.zip"); write(broken, "not a zip")
        reports.removeAll()
        svc.extractArchives(sources: [broken.path])
        check((reports.last?.contains("没有解压成功") ?? false) && !exists(tdir.appendingPathComponent("broken")), "broken archive reported and partial folder cleaned")
        huds.removeAll()
        svc.extractArchives(sources: [tdir.appendingPathComponent("note.txt").path])
        check(huds.last?.contains("没有选中可解压") ?? false, "non-archive shows hud")

        // 18. 隔空投送：只把存在的选中项交给系统服务
        var shared: [URL] = []
        svc.shareViaAirDrop = { shared = $0 }
        let air = base.appendingPathComponent("air.txt"); write(air, "air")
        svc.handle(makeURL("airdrop", paths: [air.path, base.appendingPathComponent("missing.txt").path]))
        check(shared.count == 1 && shared.first?.lastPathComponent == "air.txt", "airdrop passes existing files to service")
        svc.shareViaAirDrop = nil
        huds.removeAll()
        svc.airdrop(sources: [base.appendingPathComponent("missing.txt").path])
        check(huds.last?.contains("没有选中可隔空投送") ?? false, "airdrop with missing shows hud")

        print(failed == 0 ? "RIGHTCLICK TESTS OK" : "RIGHTCLICK TESTS FAILED: \(failed)")
        exit(failed == 0 ? 0 : 1)
    }
}
