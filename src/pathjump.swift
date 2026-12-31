import Foundation

/// 把「前往路径」输入解析为去重后的标准化文件 URL。
/// 支持：每行一个路径、`~` / `~/`、成对引号、shell 的 `\ ` 空格转义、`file://` URL；
/// 忽略空行与相对路径。
func parsePathJumpInput(_ raw: String, home: String = NSHomeDirectory()) -> [URL] {
    var out: [URL] = []
    var seen = Set<String>()
    for line in raw.split(whereSeparator: { $0.isNewline }) {
        var s = line.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.isEmpty { continue }
        if s.count >= 2, (s.hasPrefix("\"") && s.hasSuffix("\"")) || (s.hasPrefix("'") && s.hasSuffix("'")) {
            s = String(s.dropFirst().dropLast())
        }
        s = s.replacingOccurrences(of: "\\ ", with: " ")
        if s == "~" {
            s = home
        } else if s.hasPrefix("~/") {
            s = home + String(s.dropFirst())
        }
        var url: URL?
        if s.lowercased().hasPrefix("file:") {
            if let u = URL(string: s), u.isFileURL {
                url = u.standardizedFileURL
            }
        } else if s.hasPrefix("/") {
            url = URL(fileURLWithPath: s).standardizedFileURL
        }
        guard let u = url else { continue }
        if !seen.contains(u.path) {
            seen.insert(u.path)
            out.append(u)
        }
    }
    return out
}

/// 从剪贴板猜一个「前往路径」的预填内容：
/// - 优先：从访达拷贝的文件 URL（多个文件每行一个）；
/// - 其次：文本以 `/`、`~`、`file:` 开头（多行也可以，只要第一行像路径）。
func clipboardPathCandidate(_ text: String?, filePaths: [String] = []) -> String? {
    let files = filePaths.filter { !$0.isEmpty }
    if !files.isEmpty { return files.joined(separator: "\n") }
    guard let raw = text?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else { return nil }
    let first = raw.split(whereSeparator: { $0.isNewline })
        .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        .first { !$0.isEmpty } ?? ""
    if first.hasPrefix("/") || first == "~" || first.hasPrefix("~/") || first.lowercased().hasPrefix("file:") {
        return raw
    }
    return nil
}

/// 最近前往的路径（存在数据目录的 recent-paths.txt，最多 8 条）。
final class RecentPathStore {
    private let dir: URL = dataDirectory()
    private let limit = 8
    private var fileURL: URL { dir.appendingPathComponent("recent-paths.txt") }

    func load() -> [String] {
        guard let text = try? String(contentsOf: fileURL, encoding: .utf8) else { return [] }
        return text.split(whereSeparator: { $0.isNewline })
            .map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }

    func add(_ raw: String) {
        let p = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !p.isEmpty else { return }
        var list = load().filter { $0 != p }
        list.insert(p, at: 0)
        if list.count > limit { list = Array(list.prefix(limit)) }
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try (list.joined(separator: "\n") + "\n").write(to: fileURL, atomically: true, encoding: .utf8)
        } catch {
            // 最近记录只是便利，写失败不影响前往功能。
        }
    }
}
