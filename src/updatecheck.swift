import Foundation

/// 检查更新的接口返回解析结果。
struct UpdateCheckResult {
    let text: String
    let openURL: String?
    let newVersion: String?
    let failed: Bool
}

/// 解析官网统一更新接口（/api/updates）的返回；纯函数，便于测试。
func parseUpdateCheck(data: Data?, status: Int?, error: Error?, current: String, zh: Bool) -> UpdateCheckResult {
    let failNetwork = zh
        ? "检查更新失败：连不上更新服务器，请稍后再试"
        : "Update check failed: can't reach the update server, please try again later"
    let failIncomplete = zh
        ? "检查更新失败：版本信息不完整，请稍后再试"
        : "Update check failed: version information is incomplete, please try again later"
    guard error == nil, let data = data, let status = status, (200..<300).contains(status),
          let raw = try? JSONSerialization.jsonObject(with: data),
          let obj = raw as? [String: Any],
          (obj["ok"] as? Bool) == true else {
        return UpdateCheckResult(text: failNetwork, openURL: nil, newVersion: nil, failed: true)
    }
    guard let latest = obj["latest"] as? [String: Any], let version = latest["version"] as? String else {
        return UpdateCheckResult(text: failIncomplete, openURL: nil, newVersion: nil, failed: true)
    }
    if (obj["update_available"] as? Bool) == true {
        var page = obj["download_page_url"] as? String ?? ""
        if !page.isEmpty && !page.hasPrefix("http") {
            page = "https://www.jianqingteng.com" + page
        }
        if page.isEmpty {
            page = "https://www.jianqingteng.com/qingtengfang/app/backtofinder/download?platform=macos"
        }
        let text = zh
            ? "发现新版本 \(version)（当前 \(current)），正在打开下载页…"
            : "New version \(version) is available (current \(current)). Opening the download page…"
        return UpdateCheckResult(text: text, openURL: page, newVersion: version, failed: false)
    }
    let text = zh
        ? "已是最新版本 \(current)"
        : "You are on the latest version \(current)"
    return UpdateCheckResult(text: text, openURL: nil, newVersion: version, failed: false)
}
