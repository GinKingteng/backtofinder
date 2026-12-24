import Foundation

/// 检查更新解析测试：swiftc src/updatecheck.swift tests/updatecheck_test.swift -o /tmp/updatecheck_test
/// 加 --online 时额外请求真实官网接口（中文「已是最新」与「发现新版本」两个分支）。
@main
struct UpdateCheckTests {
    static func main() {
        var failed = 0
        func check(_ cond: Bool, _ name: String) {
            print((cond ? "PASS " : "FAIL ") + name)
            if !cond { failed += 1 }
        }

        let latestJSON = Data("""
        {"ok":true,"app":"backtofinder","update_available":false,"current":"1.0.3","latest":{"version":"1.0.3"},"download_page_url":"/qingtengfang/app/backtofinder/download?platform=macos"}
        """.utf8)
        let r1 = parseUpdateCheck(data: latestJSON, status: 200, error: nil, current: "1.0.3", zh: true)
        check(r1.text == "已是最新版本 1.0.3" && r1.openURL == nil && !r1.failed, "latest zh")
        let r1en = parseUpdateCheck(data: latestJSON, status: 200, error: nil, current: "1.0.3", zh: false)
        check(r1en.text == "You are on the latest version 1.0.3" && r1en.openURL == nil, "latest en")

        let newerJSON = Data("""
        {"ok":true,"update_available":true,"latest":{"version":"1.0.4"},"download_page_url":"/qingtengfang/app/backtofinder/download?platform=macos"}
        """.utf8)
        let r2 = parseUpdateCheck(data: newerJSON, status: 200, error: nil, current: "1.0.3", zh: true)
        check(r2.text == "发现新版本 1.0.4（当前 1.0.3），正在打开下载页…", "newer zh text")
        check(r2.openURL == "https://www.jianqingteng.com/qingtengfang/app/backtofinder/download?platform=macos", "newer zh url")
        check(r2.failed == false && r2.newVersion == "1.0.4", "newer not failed")

        let r3 = parseUpdateCheck(data: nil, status: nil, error: NSError(domain: "t", code: -1), current: "1.0.3", zh: true)
        check(r3.failed && r3.text.contains("连不上更新服务器"), "network error")
        let r4 = parseUpdateCheck(data: Data("not json".utf8), status: 200, error: nil, current: "1.0.3", zh: true)
        check(r4.failed && r4.text.contains("连不上更新服务器"), "bad json")
        let r5 = parseUpdateCheck(data: Data("{\"ok\":true}".utf8), status: 200, error: nil, current: "1.0.3", zh: true)
        check(r5.failed && r5.text.contains("版本信息不完整"), "missing latest")
        let r6 = parseUpdateCheck(data: latestJSON, status: 500, error: nil, current: "1.0.3", zh: false)
        check(r6.failed, "http 500")

        if CommandLine.arguments.contains("--online") {
            func online(_ current: String) -> UpdateCheckResult {
                let sem = DispatchSemaphore(value: 0)
                var out = UpdateCheckResult(text: "no response", openURL: nil, newVersion: nil, failed: true)
                let url = URL(string: "https://www.jianqingteng.com/qingtengfang/api/updates?app=backtofinder&platform=macos&arch=arm64&current=\(current)")!
                var req = URLRequest(url: url)
                req.timeoutInterval = 20
                req.cachePolicy = .reloadIgnoringLocalCacheData
                req.setValue("backtofinder/\(current)", forHTTPHeaderField: "User-Agent")
                URLSession.shared.dataTask(with: req) { data, resp, err in
                    let status = (resp as? HTTPURLResponse)?.statusCode
                    out = parseUpdateCheck(data: data, status: status, error: err, current: current, zh: true)
                    sem.signal()
                }.resume()
                _ = sem.wait(timeout: .now() + 25)
                return out
            }
            let r = online("1.0.3")
            print("ONLINE:", r.text, "|", r.openURL ?? "-", "|", r.newVersion ?? "-")
            check(r.text == "已是最新版本 1.0.3", "online latest")
            let rNew = online("1.0.2")
            print("ONLINE newer:", rNew.text, "|", rNew.openURL ?? "-")
            check(rNew.text.hasPrefix("发现新版本 1.0.3") && (rNew.openURL ?? "").hasPrefix("https://www.jianqingteng.com/"), "online newer")
        }

        print(failed == 0 ? "ALL PASS" : "FAILED \(failed)")
        exit(failed == 0 ? 0 : 1)
    }
}
