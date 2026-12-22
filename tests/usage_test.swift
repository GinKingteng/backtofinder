import Foundation

// 回到访达 · 匿名使用统计自测（配合 tests/mock_usage_server.py，仅用本地 127.0.0.1 与临时目录）
// 编译运行见 scripts/test-usage.sh。不访问真实服务端，不写入真实数据目录或真实偏好设置域。

var passCount = 0
var failCount = 0

func check(_ cond: Bool, _ name: String, _ detail: @autoclosure () -> String = "") {
    if cond {
        passCount += 1
        print("PASS \(name)")
    } else {
        failCount += 1
        print("FAIL \(name) \(detail())")
    }
}

final class LogBox {
    private let lock = NSLock()
    private var items: [String] = []
    func add(_ s: String) { lock.lock(); items.append(s); lock.unlock() }
    func snapshot() -> [String] { lock.lock(); defer { lock.unlock() }; return items }
}

struct ServerLog {
    let logPath: String
    func entries() -> [[String: Any]] {
        guard let text = try? String(contentsOfFile: logPath, encoding: .utf8) else { return [] }
        var out: [[String: Any]] = []
        for line in text.split(separator: "\n") {
            if let d = line.data(using: .utf8), let obj = try? JSONSerialization.jsonObject(with: d) as? [String: Any] {
                out.append(obj)
            }
        }
        return out
    }
    func forScenario(_ s: String) -> [[String: Any]] {
        entries().filter { ($0["scenario"] as? String) == s }
    }
    func events(_ s: String) -> [[String: Any]] {
        var out: [[String: Any]] = []
        for e in forScenario(s) {
            if let body = e["body"] as? [String: Any], let evs = body["events"] as? [[String: Any]] {
                out.append(contentsOf: evs)
            }
        }
        return out
    }
}

func waitUntil(_ timeout: Double, _ cond: () -> Bool) -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        if cond() { return true }
        usleep(20_000)
    }
    return cond()
}

func isHex(_ v: Any?, _ len: Int) -> Bool {
    guard let s = v as? String, s.count == len else { return false }
    return s.allSatisfy { ("0"..."9").contains($0) || ("a"..."f").contains($0) }
}

func recursiveKeys(_ v: Any) -> Set<String> {
    var out = Set<String>()
    if let d = v as? [String: Any] {
        for (k, val) in d {
            out.insert(k)
            out.formUnion(recursiveKeys(val))
        }
    } else if let a = v as? [Any] {
        for x in a { out.formUnion(recursiveKeys(x)) }
    }
    return out
}

func bodyOf(_ entry: [String: Any]?) -> [String: Any] {
    (entry?["body"] as? [String: Any]) ?? [:]
}

func eventsOf(_ entry: [String: Any]?) -> [[String: Any]] {
    (bodyOf(entry)["events"] as? [[String: Any]]) ?? []
}

func readQueue(_ dir: URL) -> [String: Any]? {
    let u = dir.appendingPathComponent("usage/queue.json")
    guard let d = try? Data(contentsOf: u),
          let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else { return nil }
    return o
}

func queueEvents(_ dir: URL) -> [[String: Any]] {
    (readQueue(dir)?["events"] as? [[String: Any]]) ?? []
}

func retryAtOf(_ dir: URL) -> Int { (readQueue(dir)?["retry_at"] as? Int) ?? 0 }
func queueURL(_ dir: URL) -> URL { dir.appendingPathComponent("usage/queue.json") }
func installURL(_ dir: URL) -> URL { dir.appendingPathComponent("usage/install-id.json") }

var suiteNames: [String] = []

func freshDefaults() -> UserDefaults {
    let name = "btf-usage-test-\(UUID().uuidString)"
    let d = UserDefaults(suiteName: name)!
    d.removePersistentDomain(forName: name)
    suiteNames.append(name)
    return d
}

func cleanupSuites() {
    for n in suiteNames { UserDefaults().removePersistentDomain(forName: n) }
}

func startMockServer(script: String, logPath: String) throws -> (Process, Int) {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/env")
    p.arguments = ["python3", script, "--log", logPath]
    let pipe = Pipe()
    p.standardOutput = pipe
    p.standardError = FileHandle.nullDevice
    try p.run()
    let fh = pipe.fileHandleForReading
    var buffer = Data()
    let deadline = Date().addingTimeInterval(10)
    while Date() < deadline {
        let chunk = fh.availableData
        if chunk.isEmpty { break }
        buffer.append(chunk)
        if let s = String(data: buffer, encoding: .utf8), let r = s.range(of: "PORT=") {
            let rest = s[r.upperBound...]
            if let nl = rest.firstIndex(of: "\n"), let port = Int(rest[..<nl].trimmingCharacters(in: .whitespaces)), port > 0 {
                return (p, port)
            }
        }
    }
    p.terminate()
    throw NSError(domain: "mock", code: 1, userInfo: [NSLocalizedDescriptionKey: "mock server did not print PORT="])
}

final class Harness {
    let port: Int
    let log: ServerLog
    let root: URL
    init(port: Int, logPath: String, root: URL) {
        self.port = port
        self.log = ServerLog(logPath: logPath)
        self.root = root
    }
    func dir(_ name: String) -> URL {
        let u = root.appendingPathComponent(name, isDirectory: true)
        try? FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
        return u
    }
    func endpoint(_ scenario: String) -> URL {
        URL(string: "http://127.0.0.1:\(port)/\(scenario)/usage.php")!
    }
    func tracker(_ dir: URL, _ scenario: String, defaults: UserDefaults, box: LogBox,
                 requestTimeout: TimeInterval = 1.5, heartbeat: TimeInterval = 30,
                 retryBase: TimeInterval = 5, retryMax: TimeInterval = 60) -> UsageTracker {
        UsageTracker(dataDir: dir, endpoint: endpoint(scenario), version: "1.0.0", defaults: defaults,
                     requestTimeout: requestTimeout, heartbeatInterval: heartbeat,
                     retryBaseDelay: retryBase, retryMaxDelay: retryMax,
                     log: { line in box.add(line) })
    }
}

// MARK: - 测试

func testLaunchFieldsAndInstallId(_ h: Harness, _ tmp: URL) {
    let dir = h.dir("t-launch")
    let d = freshDefaults()
    let box = LogBox()
    let u = h.tracker(dir, "accept__launch", defaults: d, box: box)
    check(u.isEnabled() && UsageSettings.isEnabled(d), "默认开启")
    u.start()
    u.start()
    check(waitUntil(5) { u.debugQueueCount() == 0 && u.debugIsIdle() }, "launch 发送并收到回执后队列清空")
    let entries = h.log.forScenario("accept__launch")
    check(entries.count == 1, "start 调用两次只发一次 launch 请求", "\(entries.count)")
    guard let first = entries.first else { return }
    let body = bodyOf(first)
    check((body["schema"] as? Int) == 2, "schema == 2")
    check(body["app"] as? String == "backtofinder", "app == backtofinder")
    check(body["channel"] as? String == "backtofinder", "channel == backtofinder")
    check(body["platform"] as? String == "macos", "platform == macos")
    check(body["version"] as? String == "1.0.0", "version == 1.0.0")
    check(isHex(body["install_id"], 32), "install_id 为 32 位小写 hex", "\(body["install_id"] ?? "nil")")
    check(["arm64", "x64"].contains(body["arch"] as? String ?? ""), "arch 合法", "\(body["arch"] ?? "nil")")
    let osv = body["os_version"] as? String ?? ""
    check(osv.split(separator: ".").count == 3, "os_version 形如 x.y.z", osv)
    check(!(body["locale"] as? String ?? "").isEmpty, "locale 非空")
    let tz = body["tz_offset"] as? Int ?? -9999
    check(tz >= -720 && tz <= 840, "tz_offset 在 -720..840", "\(tz)")
    let topAllowed: Set<String> = ["schema", "app", "install_id", "version", "platform", "arch",
                                   "os_version", "locale", "channel", "tz_offset", "device_id", "events"]
    check(Set(body.keys).isSubset(of: topAllowed), "payload 仅含白名单字段", "\(body.keys)")
    let evs = eventsOf(first)
    check(evs.count == 1, "首个请求只含一个事件")
    if let ev = evs.first {
        check(ev["type"] as? String == "launch", "事件类型 launch")
        check(isHex(ev["eid"], 16), "eid 为 16 位小写 hex")
        check(isHex(ev["session"], 16), "session 为 16 位小写 hex")
        check(ev["version"] as? String == "1.0.0", "事件带 version")
        check(Set(ev.keys).isSubset(of: ["eid", "type", "t", "version", "session"]), "launch 仅含白名单字段", "\(ev.keys)")
        let t = Double(ev["t"] as? Int ?? 0)
        check(abs(t - Date().timeIntervalSince1970) < 10, "t 为当前 unix 秒")
    }
    // install_id 落盘
    let iid = body["install_id"] as? String ?? ""
    if let data = try? Data(contentsOf: installURL(dir)),
       let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
        check(obj["install_id"] as? String == iid, "install_id 持久化到 usage/install-id.json")
    } else {
        check(false, "install-id.json 存在")
    }
    // 回执后队列文件为空
    check((readQueue(dir)?["events"] as? [[String: Any]])?.isEmpty == true, "回执后 queue.json 事件为空")
    u.shutdown(flushTimeout: 1.0)
    check(waitUntil(3) { u.debugQueueCount() == 0 && u.debugIsIdle() }, "退出事件也发送完成")
    check(h.log.events("accept__launch").filter { ($0["type"] as? String) == "exit" }.count == 1, "退出时补发一条 exit")
    // 新实例复用同一 install_id 与已持久化的开关
    let before = h.log.forScenario("accept__launch").count
    let u2 = h.tracker(dir, "accept__launch", defaults: d, box: box)
    u2.start()
    check(waitUntil(5) { u2.debugQueueCount() == 0 && u2.debugIsIdle() && h.log.forScenario("accept__launch").count == before + 1 },
          "新实例启动后发送 launch")
    let last = h.log.forScenario("accept__launch").last
    check(bodyOf(last)["install_id"] as? String == iid, "新实例复用持久化的 install_id")
    check(u2.debugInstalledId() == iid, "内存中 install_id 与首实例一致")
    // 版本由版本号常量传入；校验与 Info.plist/构建一致（1.0.0）
    u2.shutdown(flushTimeout: 1.0)
    check(waitUntil(3) { u2.debugIsIdle() }, "第二实例退出完成")
}

func testLifecycleAndPrivacy(_ h: Harness, _ tmp: URL) {
    let dir = h.dir("t-life")
    let d = freshDefaults()
    let box = LogBox()
    let u = h.tracker(dir, "accept__life", defaults: d, box: box)
    u.start()
    check(waitUntil(5) { u.debugQueueCount() == 0 && u.debugIsIdle() }, "launch 已确认")
    u.recordAction("return")
    u.recordAction("/Users/secret/Private Folder-123")
    u.recordAction("/etc/passwd")
    u.beginActive(reason: "open")
    u.beginActive(reason: "open") // 重复开启应被忽略
    u.endActive(reason: "other")
    u.endActive(reason: "other") // 无活跃区间时忽略
    check(waitUntil(5) { u.debugQueueCount() == 0 && u.debugIsIdle() }, "动作与活跃区间事件已确认")
    let beforeShutdownCount = h.log.forScenario("accept__life").count
    let t0 = Date()
    u.shutdown(flushTimeout: 1.5)
    let elapsed = Date().timeIntervalSince(t0)
    check(elapsed < 2.6, "shutdown 等待受控（< 2.6s）", String(format: "%.2fs", elapsed))
    check(u.debugIsShutdown(), "shutdown 后标记为已关闭")
    u.shutdown(flushTimeout: 1.5)
    check(h.log.forScenario("accept__life").count == beforeShutdownCount + 1, "重复 shutdown 不重复入队 exit")
    check(waitUntil(5) { u.debugQueueCount() == 0 && u.debugIsIdle() }, "exit 已确认")
    let entries = h.log.forScenario("accept__life")
    let evs = h.log.events("accept__life")
    let types = evs.compactMap { $0["type"] as? String }
    check(types == ["launch", "action", "active_start", "active_end", "exit"], "事件序列完整且无重复（非法动作被忽略）", "\(types)")
    if evs.count == 5 {
        let action = evs[1], AS = evs[2], AE = evs[3], ex = evs[4]
        check(action["action"] as? String == "return", "action 为白名单值 return")
        check(Set(action.keys).isSubset(of: ["eid", "type", "t", "version", "session", "action"]), "action 事件无其它字段", "\(action.keys)")
        check(isHex(AS["aid"], 16) && AS["reason"] as? String == "open", "active_start 带 aid 与 reason=open")
        check(AE["aid"] as? String == AS["aid"] as? String, "active_end 的 aid 与 active_start 一致")
        check(AE["reason"] as? String == "other", "active_end reason=other")
        check((AE["active_s"] as? Int ?? -1) >= 0, "active_end 带 active_s >= 0")
        check((ex["uptime_s"] as? Int) != nil && ex["uptime_s"] as? Int == ex["duration_s"] as? Int, "exit 带 uptime_s 且等于 duration_s")
        check(ex["reason"] as? String == "quit", "exit reason=quit")
        let sessions = Set(evs.compactMap { $0["session"] as? String })
        check(sessions.count == 1, "同一进程事件共享 session")
        let eids = Set(evs.compactMap { $0["eid"] as? String })
        check(eids.count == evs.count, "eid 互不重复")
    } else {
        check(false, "事件数量应为 5", "\(evs.count)")
    }
    // 隐私：任何请求原始报文中都不含路径/文件夹名/文件名
    let raws = entries.compactMap { ($0["raw"] as? String)?.lowercased() }
    let forbidden = ["secret", "private folder", "passwd", "/users/", "path", "file", "folder", "name"]
    for token in forbidden {
        check(!raws.contains { $0.contains(token) }, "请求报文不含敏感词 '\(token)'")
    }
    var allKeys = Set<String>()
    for e in entries { allKeys.formUnion(recursiveKeys(bodyOf(e))) }
    check(!allKeys.contains { k in
        let l = k.lowercased()
        return l.contains("path") || l.contains("name") || l.contains("file") || l.contains("folder")
    }, "所有事件键名不含 path/file/folder/name 语义", "\(allKeys.sorted())")
}

func testHeartbeat(_ h: Harness, _ tmp: URL) {
    let dir = h.dir("t-hb")
    let d = freshDefaults()
    let box = LogBox()
    let u = h.tracker(dir, "accept__hb", defaults: d, box: box, heartbeat: 0.15, retryBase: 0.05, retryMax: 0.3)
    u.start()
    check(waitUntil(5) { u.debugQueueCount() == 0 && u.debugIsIdle() }, "launch 已确认")
    u.beginActive(reason: "foreground")
    check(waitUntil(4) { h.log.events("accept__hb").filter { ($0["type"] as? String) == "heartbeat" }.count >= 3 },
          "活跃区间超过心跳间隔后补发 heartbeat（测试加速为 0.15s）")
    u.endActive(reason: "other")
    check(waitUntil(4) { u.debugQueueCount() == 0 && u.debugIsIdle()
        && h.log.events("accept__hb").contains { ($0["type"] as? String) == "active_end" } }, "active_end 已确认")
    let hbCount = h.log.events("accept__hb").filter { ($0["type"] as? String) == "heartbeat" }.count
    usleep(400_000)
    check(h.log.events("accept__hb").filter { ($0["type"] as? String) == "heartbeat" }.count == hbCount, "active_end 后不再发 heartbeat")
    u.shutdown(flushTimeout: 1.0)
    check(waitUntil(4) { u.debugQueueCount() == 0 && u.debugIsIdle() }, "exit 已确认")
    let evs = h.log.events("accept__hb")
    let hbs = evs.filter { ($0["type"] as? String) == "heartbeat" }
    let AS = evs.first { ($0["type"] as? String) == "active_start" }
    let AE = evs.first { ($0["type"] as? String) == "active_end" }
    let aids = Set(([AS] + hbs.map { Optional($0) } + [AE]).compactMap { $0?["aid"] as? String })
    check(aids.count == 1 && isHex(AS?["aid"], 16), "active_start/heartbeat/active_end 共享同一 aid")
    check(AS?["reason"] as? String == "foreground", "active_start reason 透传 foreground")
    let seqs = hbs.compactMap { $0["seq"] as? Int }
    check(seqs == Array(1...max(1, hbs.count)), "heartbeat seq 从 1 递增", "\(seqs)")
    let actives = hbs.compactMap { $0["active_s"] as? Int }
    check(actives == actives.sorted(), "active_s 单调不减", "\(actives)")
    check((AE?["seq"] as? Int) == (seqs.last ?? 0) + 1, "active_end seq = 末次 heartbeat seq + 1", "\(String(describing: AE?["seq"]))")
    check((AE?["active_s"] as? Int ?? -1) >= (actives.last ?? 0), "active_end active_s >= 末次 heartbeat active_s")
}

func testReceiptsDelete(_ h: Harness, _ tmp: URL) {
    let dir = h.dir("t-receipts")
    let d = freshDefaults()
    let box = LogBox()
    let u = h.tracker(dir, "receipts", defaults: d, box: box, retryBase: 0.05, retryMax: 0.3)
    u.start()
    check(waitUntil(5) { u.debugQueueCount() == 0 && u.debugIsIdle() }, "launch(accepted) 已删除")
    u.recordAction("return") // → duplicate
    check(waitUntil(5) { u.debugQueueCount() == 0 && u.debugIsIdle() }, "action(duplicate) 回执后删除")
    u.beginActive() // → rejected
    u.endActive(reason: "other") // → accepted
    check(waitUntil(5) { u.debugQueueCount() == 0 && u.debugIsIdle()
        && h.log.events("receipts").filter { ($0["type"] as? String) == "active_end" }.count == 1 }, "rejected 的 active_start 不阻塞后续事件，队列清空")
    usleep(300_000)
    check(h.log.events("receipts").filter { ($0["type"] as? String) == "active_start" }.count == 1, "rejected 的事件不被重发")
    let logs = box.snapshot().joined(separator: "\n")
    check(logs.contains("usage: event rejected") && logs.contains("bad_field"), "rejected 记录原因到日志")
    u.shutdown(flushTimeout: 1.0)
    check(waitUntil(4) { u.debugQueueCount() == 0 && u.debugIsIdle() }, "exit 已确认，队列为空")
    let evs = h.log.events("receipts")
    let types = evs.compactMap { $0["type"] as? String }
    check(types == ["launch", "action", "active_start", "active_end", "exit"], "每个入队事件恰好发送一次", "\(types)")
    check((readQueue(dir)?["events"] as? [[String: Any]])?.isEmpty == true, "queue.json 为空")
}

func testPartialReceiptsRetry(_ h: Harness, _ tmp: URL) {
    let dir = h.dir("t-partial")
    let d = freshDefaults()
    let box = LogBox()
    let u = h.tracker(dir, "partial", defaults: d, box: box, retryBase: 0.08, retryMax: 0.4)
    u.start()
    check(waitUntil(3) { h.log.forScenario("partial").count == 1 }, "首个请求发出（服务端延迟 0.3s）")
    // 首个请求在途期间连续入队 3 个动作，服务端只回第一个 accepted（存在多事件批次）
    u.recordAction("return")
    u.recordAction("return")
    u.recordAction("return")
    check(waitUntil(6) { u.debugQueueCount() == 0 && u.debugIsIdle() && h.log.forScenario("partial").count >= 4 }, "缺回执的事件被保留并重试至全部确认")
    usleep(250_000)
    let entries = h.log.forScenario("partial")
    let evs = h.log.events("partial")
    let actionSends = evs.filter { ($0["type"] as? String) == "action" }
    let actionEids = actionSends.compactMap { $0["eid"] as? String }
    check(actionEids.count == 6 && Set(actionEids).count == 3, "3 个 action 分 3 批共发送 6 次（3+2+1），仅 3 个唯一 eid", "\(actionEids)")
    if entries.count >= 4 {
        let e2 = eventsOf(entries[1]).compactMap { $0["eid"] as? String }
        let e3 = eventsOf(entries[2]).compactMap { $0["eid"] as? String }
        let e4 = eventsOf(entries[3]).compactMap { $0["eid"] as? String }
        check(e2.count == 3 && e3 == Array(e2.dropFirst()) && e4 == Array(e3.dropFirst()), "已回执事件从队列移除，重试批次只含未确认事件", "\(e2) / \(e3) / \(e4)")
    }
    check(evs.filter { ($0["type"] as? String) == "launch" }.count == 1, "已回执的 launch 未被重发")
    let counts = entries.map { eventsOf($0).count }
    check(counts == [1, 3, 2, 1], "第 2 次请求 3 个事件只确认 1 个 → 余下 2 个重试 → 余下 1 个重试", "\(counts)")
    check(u.debugQueueCount() == 0, "队列清空")
    u.shutdown(flushTimeout: 1.0)
    check(waitUntil(4) { u.debugQueueCount() == 0 && u.debugIsIdle() }, "exit 已确认")
}

func testToggleOffAndOn(_ h: Harness, _ tmp: URL) {
    let dir = h.dir("t-toggle")
    let d = freshDefaults()
    let box = LogBox()
    let u = h.tracker(dir, "slow", defaults: d, box: box)
    u.start()
    check(waitUntil(2) { h.log.forScenario("slow").count == 1 }, "slow 场景：首个请求已到达服务端（响应延迟 0.5s）")
    let pending = queueEvents(dir)
    check(pending.count == 1 && pending.first?["type"] as? String == "launch", "先写队列再发：请求在途时 queue.json 已含 launch", "\(pending.count)")
    let firstId = u.debugInstalledId() ?? ""
    check(isHex(firstId, 32), "install_id 已生成并落盘")
    u.recordAction("return")
    check(queueEvents(dir).count == 2, "在途期间追加的事件已持久化", "\(queueEvents(dir).count)")
    // 关闭
    u.setEnabled(false)
    check(!u.isEnabled() && !UsageSettings.isEnabled(d), "关闭后开关为 false 且写入偏好设置")
    check(!FileManager.default.fileExists(atPath: queueURL(dir).path), "关闭即删除 queue.json（清空队列）")
    check(!FileManager.default.fileExists(atPath: installURL(dir).path), "关闭即删除 install_id")
    check(u.debugQueueCount() == 0 && u.debugInstalledId() == nil, "内存状态清空")
    usleep(900_000)
    check(h.log.forScenario("slow").count == 1, "关闭后不再发送新请求（在途响应被忽略）", "\(h.log.forScenario("slow").count)")
    check(!FileManager.default.fileExists(atPath: queueURL(dir).path) && u.debugQueueCount() == 0, "在途响应回来后不会重建队列")
    u.recordAction("return")
    u.beginActive(reason: "open")
    u.endActive(reason: "other")
    u.flushNow()
    usleep(150_000)
    check(h.log.forScenario("slow").count == 1 && u.debugQueueCount() == 0, "关闭期间采集被忽略、不发请求")
    // 重新开启
    check(u.setEnabled(true) && u.isEnabled() && UsageSettings.isEnabled(d), "再次开启写回偏好设置")
    check(waitUntil(5) { h.log.forScenario("slow").count == 2 && u.debugQueueCount() == 0 && u.debugIsIdle() }, "再次开启后重新发 launch")
    let entries = h.log.forScenario("slow")
    if entries.count >= 2 {
        let b0 = bodyOf(entries[0]), b1 = bodyOf(entries[1])
        check(b1["install_id"] as? String != firstId && isHex(b1["install_id"], 32), "再次开启生成新的 install_id")
        check(eventsOf(entries[1]).count == 1 && eventsOf(entries[1]).first?["type"] as? String == "launch", "再次开启只补发 launch")
        let s0 = eventsOf(entries[0]).first?["session"] as? String
        let s1 = eventsOf(entries[1]).first?["session"] as? String
        check(s0 != nil && s1 != nil && s0 != s1, "再次开启使用新 session")
        check(b0["schema"] as? Int == 2 && b1["schema"] as? Int == 2, "新旧请求均为 schema 2")
    }
    u.shutdown(flushTimeout: 1.0)
    check(waitUntil(4) { u.debugIsIdle() }, "退出完成")
    let lastEntry = h.log.forScenario("slow").last
    let lastTypes = eventsOf(lastEntry).compactMap { $0["type"] as? String }
    check(lastTypes == ["exit"], "关闭再开启后的退出事件只含 exit", "\(lastTypes)")
}

func testLegacyFallback(_ h: Harness, _ tmp: URL) {
    let dir = h.dir("t-legacy")
    let d = freshDefaults()
    let box = LogBox()
    let u = h.tracker(dir, "legacy", defaults: d, box: box, retryBase: 0.05, retryMax: 0.3)
    u.start()
    check(waitUntil(5) { u.debugQueueCount() == 0 && u.debugIsIdle() && h.log.forScenario("legacy").count == 2 }, "旧服务端：schema 2 被回旧式响应后自动改用 schema 1 发 open")
    var entries = h.log.forScenario("legacy")
    if entries.count >= 2 {
        let b0 = bodyOf(entries[0]), b1 = bodyOf(entries[1])
        check(b0["schema"] as? Int == 2 && eventsOf(entries[0]).first?["type"] as? String == "launch", "首个请求是 schema 2 launch")
        check(b1["schema"] as? Int == 1, "兼容请求 schema == 1")
        let v0 = eventsOf(entries[0]).first
        let v1 = eventsOf(entries[1]).first
        check(v1?["type"] as? String == "open", "兼容事件类型 open（不再发 launch）")
        check(v1?["eid"] as? String == v0?["eid"] as? String && v1?["t"] as? Int == v0?["t"] as? Int, "兼容事件沿用原 eid 与 t")
        check(b1["install_id"] as? String == b0["install_id"] as? String && b1["channel"] as? String == "backtofinder", "兼容请求共用 install_id 与 channel")
        check(eventsOf(entries[1]).count == 1, "兼容请求只含 1 个事件")
    }
    u.recordAction("return")
    u.beginActive(reason: "open")
    u.endActive(reason: "other")
    check(waitUntil(5) { u.debugQueueCount() == 0 && u.debugIsIdle() }, "旧服务端下 v2 专属事件被消费，不无限重试")
    usleep(200_000)
    entries = h.log.forScenario("legacy")
    let v2Only = entries.flatMap { eventsOf($0) }.filter { ["action", "active_start", "active_end", "heartbeat"].contains($0["type"] as? String ?? "") }
    check(!v2Only.isEmpty, "v2 专属事件只以 schema 2 试探发送过")
    let v1Types = entries.filter { (bodyOf($0)["schema"] as? Int) == 1 }.flatMap { eventsOf($0) }.compactMap { $0["type"] as? String }
    check(v1Types == ["open"], "旧服务端只收到 schema 1 的 open（v2 专属事件不伪装成 open/exit）", "\(v1Types)")
    u.shutdown(flushTimeout: 1.0)
    check(waitUntil(5) { u.debugQueueCount() == 0 && u.debugIsIdle() }, "旧服务端 exit 已确认")
    let finalEntries = h.log.forScenario("legacy")
    let v1 = finalEntries.filter { (bodyOf($0)["schema"] as? Int) == 1 }
    check(v1.count == 2, "兼容路径共 2 个请求（open、exit）", "\(v1.count)")
    if let last = v1.last, let ev = eventsOf(last).first {
        check(eventsOf(last).count == 1 && ev["type"] as? String == "exit", "退出兼容事件为 exit")
        check((ev["duration_s"] as? Int ?? -1) >= 0, "退出兼容事件带 duration_s")
        let v2exit = finalEntries.filter { (bodyOf($0)["schema"] as? Int) == 2 }.flatMap { eventsOf($0) }.first { ($0["type"] as? String) == "exit" }
        check(ev["eid"] as? String == v2exit?["eid"] as? String, "退出兼容事件沿用 v2 exit 的 eid")
        check(ev["duration_s"] as? Int == v2exit?["uptime_s"] as? Int, "duration_s 取 uptime_s")
    }
    check((readQueue(dir)?["events"] as? [[String: Any]])?.isEmpty == true, "兼容路径完成后队列清空")
}

func testBackoffRetry(_ h: Harness, _ tmp: URL) {
    let dir = h.dir("t-backoff")
    let d = freshDefaults()
    let box = LogBox()
    let u = h.tracker(dir, "failtwice", defaults: d, box: box, retryBase: 0.05, retryMax: 1.0)
    u.start()
    check(waitUntil(6) { h.log.forScenario("failtwice").count == 3 && u.debugQueueCount() == 0 && u.debugIsIdle() }, "500 两次后按退避重试成功")
    let entries = h.log.forScenario("failtwice")
    if entries.count == 3 {
        let t1 = entries[0]["ts"] as? Double ?? 0, t2 = entries[1]["ts"] as? Double ?? 0, t3 = entries[2]["ts"] as? Double ?? 0
        check(t2 - t1 >= 0.035, "第 1 次重试至少等待基础退避 0.05s", String(format: "%.3f", t2 - t1))
        check(t3 - t2 >= 0.08, "第 2 次重试等待翻倍退避 0.10s", String(format: "%.3f", t3 - t2))
        let eids = entries.map { eventsOf($0).first?["eid"] as? String }
        check(eids[0] != nil && eids[0] == eids[1] && eids[1] == eids[2], "重试沿用同一 eid（服务端可幂等去重）")
        let ts = entries.map { eventsOf($0).first?["t"] as? Int }
        check(ts[0] != nil && ts[0] == ts[1] && ts[1] == ts[2], "重试保留最初 t")
        check(eventsOf(entries[0]).first?["type"] as? String == "launch", "事件类型保持 launch")
    } else {
        check(false, "应有 3 次请求", "\(entries.count)")
    }
    check(box.snapshot().contains { $0.contains("usage: report failed status=500") }, "500 失败记录日志")
    check((readQueue(dir)?["events"] as? [[String: Any]])?.isEmpty == true, "最终队列清空且不重复")
    u.shutdown(flushTimeout: 1.0)
    check(waitUntil(4) { u.debugQueueCount() == 0 && u.debugIsIdle() }, "exit 已确认")
}

func testRateLimitRetryAfter(_ h: Harness, _ tmp: URL) {
    let dir = h.dir("t-429")
    let d = freshDefaults()
    let box = LogBox()
    let u = h.tracker(dir, "rate429", defaults: d, box: box, retryBase: 0.05, retryMax: 0.2)
    let startWall = Date()
    u.start()
    check(waitUntil(2) { h.log.forScenario("rate429").count == 1 }, "首个请求收到 429")
    let q1 = readQueue(dir)
    let retryAt = q1?["retry_at"] as? Int ?? 0
    check(Double(retryAt) > Date().timeIntervalSince1970, "429 后 retry_at 已持久化", "retry_at=\(retryAt)")
    check(queueEvents(dir).count == 1, "429 的事件保留在队列中")
    usleep(300_000)
    check(h.log.forScenario("rate429").count == 1, "Retry-After 期间不重发（未按 0.05s 基础退避抢跑）")
    let tShut = Date()
    u.shutdown(flushTimeout: 1.0)
    check(Date().timeIntervalSince(tShut) < 0.6, "Retry-After 未到时退出不等待")
    check(h.log.forScenario("rate429").count == 1, "退出时不绕过 Retry-After")
    let pending = queueEvents(dir)
    check(pending.count == 2 && pending.map { $0["type"] as? String } == ["launch", "exit"], "退出时 exit 入队，队列持久保留 launch+exit", "\(pending.map { $0["type"] as? String })")
    // 重启（新实例）后仍尊重持久化的 Retry-After，并在到期后一次性补发
    let u2 = h.tracker(dir, "rate429", defaults: d, box: box, retryBase: 0.05, retryMax: 0.2)
    u2.start()
    usleep(150_000)
    check(h.log.forScenario("rate429").count == 1, "重启后仍未提前发送")
    check(waitUntil(4) { h.log.forScenario("rate429").count == 2 && u2.debugQueueCount() == 0 && u2.debugIsIdle() }, "Retry-After 到期后补发")
    let entries = h.log.forScenario("rate429")
    if entries.count >= 2 {
        let t1 = entries[0]["ts"] as? Double ?? 0, t2 = entries[1]["ts"] as? Double ?? 0
        check(t2 - t1 >= 0.9, "第二次请求在首次之后约 1s（Retry-After: 1）", String(format: "%.3f", t2 - t1))
        check(t2 - startWall.timeIntervalSince1970 >= 1.0, "相对首次发送也至少等待 1s", String(format: "%.3f", t2 - startWall.timeIntervalSince1970))
        let evs = eventsOf(entries[1])
        let types = evs.compactMap { $0["type"] as? String }
        check(types == ["launch", "exit", "launch"], "补发批次含原 launch、exit 与新 launch", "\(types)")
        check(evs.first?["eid"] as? String == eventsOf(entries[0]).first?["eid"] as? String, "原 launch 的 eid 与 t 原样补发")
        check(evs.first?["t"] as? Int == eventsOf(entries[0]).first?["t"] as? Int, "补发保留原 t")
        check(bodyOf(entries[1])["install_id"] as? String == bodyOf(entries[0])["install_id"] as? String, "install_id 保持不变")
        check(eventsOf(entries[1]).last?["type"] as? String == "launch" && (eventsOf(entries[1]).last?["session"] as? String) != (eventsOf(entries[0]).first?["session"] as? String), "新进程 launch 使用新 session")
    }
    check((readQueue(dir)?["events"] as? [[String: Any]])?.isEmpty == true, "补发后队列清空")
    u2.shutdown(flushTimeout: 1.0)
    check(waitUntil(4) { u2.debugQueueCount() == 0 && u2.debugIsIdle() }, "第二实例 exit 已确认")
}

func testPendingAcrossRestart(_ h: Harness, _ tmp: URL) {
    let dir = h.dir("t-restart")
    let d = freshDefaults()
    let box = LogBox()
    let u = h.tracker(dir, "failtwice__restart", defaults: d, box: box, retryBase: 0.3, retryMax: 1.5)
    u.start()
    check(waitUntil(3) { h.log.forScenario("failtwice__restart").count == 1 && retryAtOf(dir) > 0 }, "首次 500，退避 0.3s 写入 retry_at")
    let firstLaunch = eventsOf(h.log.forScenario("failtwice__restart").first).first
    u.shutdown(flushTimeout: 1.0)
    check(h.log.forScenario("failtwice__restart").count == 1, "退出时因退避未到不抢跑")
    check(queueEvents(dir).map { $0["type"] as? String } == ["launch", "exit"], "launch 与 exit 留在持久队列")
    // 新实例（模拟重启）继续重试
    let u2 = h.tracker(dir, "failtwice__restart", defaults: d, box: box, retryBase: 0.3, retryMax: 1.5)
    u2.start()
    usleep(120_000)
    check(h.log.forScenario("failtwice__restart").count == 1, "重启后先遵守剩余退避时间")
    check(waitUntil(2.5) { h.log.forScenario("failtwice__restart").count == 2 }, "退避到期后重试（第 2 次 500）")
    check(waitUntil(5) { h.log.forScenario("failtwice__restart").count == 3 && u2.debugQueueCount() == 0 && u2.debugIsIdle() }, "翻倍退避后成功")
    let entries = h.log.forScenario("failtwice__restart")
    if entries.count == 3 {
        let e2 = eventsOf(entries[1])
        check(e2.map { $0["type"] as? String } == ["launch", "exit", "launch"], "重启后的批次含原 launch、原 exit、新 launch")
        check(e2.first?["eid"] as? String == firstLaunch?["eid"] as? String && e2.first?["t"] as? Int == firstLaunch?["t"] as? Int, "跨重启保留原 launch 的 eid 与 t")
        let t2 = entries[1]["ts"] as? Double ?? 0, t3 = entries[2]["ts"] as? Double ?? 0
        check(t3 - t2 >= 0.25 && t3 - t2 < 1.0, "重启后再次失败按基础退避 0.3s 重试", String(format: "%.3f", t3 - t2))
        let e3 = eventsOf(entries[2])
        check(e3.count == 3, "第三次请求重发同一批 3 个事件")
    }
    check((readQueue(dir)?["events"] as? [[String: Any]])?.isEmpty == true, "最终队列清空")
    u2.shutdown(flushTimeout: 1.0)
    check(waitUntil(4) { u2.debugQueueCount() == 0 && u2.debugIsIdle() }, "exit 已确认")
}

func testNotFoundKeepsQueue(_ h: Harness, _ tmp: URL) {
    let dir = h.dir("t-404")
    let d = freshDefaults()
    let box = LogBox()
    let u = h.tracker(dir, "notfound", defaults: d, box: box, retryBase: 0.05, retryMax: 0.2)
    u.start()
    check(waitUntil(3) { h.log.forScenario("notfound").count == 1 && retryAtOf(dir) > 0 }, "404 后写 retry_at")
    let retryAt = Double(retryAtOf(dir))
    check(retryAt - Date().timeIntervalSince1970 > 3000, "404 使用长退避（约 1 小时）", String(format: "%.0f", retryAt - Date().timeIntervalSince1970))
    usleep(300_000)
    check(h.log.forScenario("notfound").count == 1, "404 不立即重试")
    check(queueEvents(dir).count == 1, "404 不丢事件")
    let t0 = Date()
    u.shutdown(flushTimeout: 1.0)
    check(Date().timeIntervalSince(t0) < 0.6, "404 退避中退出不等待")
    check(queueEvents(dir).count == 2, "退出后队列保留 launch+exit")
    u.setEnabled(false)
    check(!FileManager.default.fileExists(atPath: queueURL(dir).path), "关闭后清理 404 遗留队列")
}

func testShutdownBounded(_ h: Harness, _ tmp: URL) {
    let dir = h.dir("t-hang")
    let d = freshDefaults()
    let box = LogBox()
    let u = h.tracker(dir, "hang", defaults: d, box: box, requestTimeout: 2.5, retryBase: 0.2, retryMax: 1.0)
    u.start()
    check(waitUntil(2) { h.log.forScenario("hang").count == 1 }, "请求已发出（服务端挂起 3s）")
    let t0 = Date()
    u.shutdown(flushTimeout: 0.4)
    let elapsed = Date().timeIntervalSince(t0)
    check(elapsed < 1.2, "服务端挂起时退出最多等待 flushTimeout 左右", String(format: "%.2fs", elapsed))
    check(queueEvents(dir).map { $0["type"] as? String } == ["launch", "exit"], "超时未发出的 launch+exit 保留在队列")
    u.setEnabled(false)
    // 默认请求超时 1.5s：服务端挂起时不无限阻塞
    let dir2 = h.dir("t-timeout")
    let d2 = freshDefaults()
    let box2 = LogBox()
    let u2 = h.tracker(dir2, "hang", defaults: d2, box: box2, retryBase: 5, retryMax: 60)
    let t1 = Date()
    u2.start()
    check(waitUntil(4) { box2.snapshot().contains { $0.contains("usage: report failed network") } }, "默认超时 1.5s 后记为网络失败")
    let waitElapsed = Date().timeIntervalSince(t1)
    check(waitElapsed < 3.0, "默认请求超时不长（1.5s 左右）", String(format: "%.2fs", waitElapsed))
    check(u2.debugQueueCount() == 1, "超时后事件保留在队列")
    u2.setEnabled(false)
}

@main
struct UsageTestMain {
    static func main() {
        guard let mockScript = ProcessInfo.processInfo.environment["BTF_MOCK_SCRIPT"], !mockScript.isEmpty else {
            print("BTF_MOCK_SCRIPT not set")
            exit(2)
        }
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("btf-usage-test-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer {
            cleanupSuites()
            try? FileManager.default.removeItem(at: tmp)
        }
        let logPath = tmp.appendingPathComponent("requests.jsonl").path
        var server: Process?
        defer {
            server?.terminate()
            server?.waitUntilExit()
        }
        let port: Int
        do {
            let (p, pt) = try startMockServer(script: mockScript, logPath: logPath)
            server = p
            port = pt
        } catch {
            print("FAIL cannot start mock server: \(error.localizedDescription)")
            exit(1)
        }
        let h = Harness(port: port, logPath: logPath, root: tmp)
        print("mock server port=\(port), tmp=\(tmp.path)")

        testLaunchFieldsAndInstallId(h, tmp)
        testLifecycleAndPrivacy(h, tmp)
        testHeartbeat(h, tmp)
        testReceiptsDelete(h, tmp)
        testPartialReceiptsRetry(h, tmp)
        testToggleOffAndOn(h, tmp)
        testLegacyFallback(h, tmp)
        testBackoffRetry(h, tmp)
        testRateLimitRetryAfter(h, tmp)
        testPendingAcrossRestart(h, tmp)
        testNotFoundKeepsQueue(h, tmp)
        testShutdownBounded(h, tmp)

        print("BTF USAGE TEST SUMMARY pass=\(passCount) fail=\(failCount)")
        if failCount == 0 {
            print("BTF USAGE TEST OK")
            exit(0)
        } else {
            print("BTF USAGE TEST FAILED")
            exit(1)
        }
    }
}
