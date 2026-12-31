import Foundation
import Security

// 回到访达 · 匿名使用统计（青藤坊使用统计 v2 协议）
//
// 只发送白名单字段：install_id / app / version / platform / arch / os_version / locale /
// channel / tz_offset，以及事件 eid / type / t / session / aid / seq / active_s / reason /
// action / uptime_s / duration_s。绝不发送文件、文件夹名称、路径或输入内容。
//
// 设计：
//   · 先写持久队列再发；发送成功按逐事件回执删除（accepted / duplicate / rejected 都删）。
//   · 失败退避重试；429 遵循 Retry-After（并持久化，重启后仍尊重）。
//   · 旧 v1 服务端（响应没有 supported_events / results）自动改用 v1 open/exit 兼容路径。
//   · 关闭开关：立即停止采集与请求、删除队列和 install_id；再次开启生成新 install_id。
//   · 退出前尽力 flush，最多等待 flushTimeout（默认 1.5s），不阻塞退出过久。

let USAGE_DEFAULT_ENDPOINT = "https://www.jianqingteng.com/qingtengfang/api/usage.php"
let USAGE_ENABLED_KEY = "BTFUsageEnabled"
let USAGE_SCHEMA = 2
let USAGE_QUEUE_MAX = 2000
let USAGE_MAX_BATCH = 100
let USAGE_MAX_BODY = 60000
let USAGE_TTL_SECONDS = 14 * 86400

enum UsageSettings {
    /// 默认开启；用户可在菜单里关闭。
    static func isEnabled(_ defaults: UserDefaults = .standard) -> Bool {
        guard let v = defaults.object(forKey: USAGE_ENABLED_KEY) else { return true }
        if let b = v as? Bool { return b }
        if let n = v as? NSNumber { return n.boolValue }
        return true
    }

    static func setEnabled(_ enabled: Bool, _ defaults: UserDefaults = .standard) {
        defaults.set(enabled, forKey: USAGE_ENABLED_KEY)
    }
}

struct UsageEvent: Codable, Equatable {
    let eid: String
    let type: String
    let t: Int
    let version: String
    let session: String
    var aid: String? = nil
    var seq: Int? = nil
    var active_s: Int? = nil
    var reason: String? = nil
    var action: String? = nil
    var uptime_s: Int? = nil
    var duration_s: Int? = nil
}

struct UsagePayload: Codable {
    let schema: Int
    let app: String
    let install_id: String
    let version: String
    let platform: String
    let arch: String
    let os_version: String
    let locale: String
    let channel: String
    let tz_offset: Int
    let device_id: String?
    let events: [UsageEvent]
}

struct UsageQueueState: Codable {
    var schema: Int
    var version: String?
    var retry_at: Int?
    var events: [UsageEvent]
}

/// 跨应用共享匿名设备 ID（随机 32 位 hex；只做同机多应用归并，不采集硬件信息）。
func sharedDeviceId() -> String {
    let fm = FileManager.default
    guard let appSup = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else { return "" }
    let dir = appSup.appendingPathComponent("QingTengFang", isDirectory: true)
    let file = dir.appendingPathComponent("device-id")
    if let raw = try? String(contentsOf: file, encoding: .utf8) {
        let t = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if t.count == 32 && t.allSatisfy({ $0.isHexDigit }) { return t }
    }
    try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
    var bytes = [UInt8](repeating: 0, count: 16)
    if SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) != errSecSuccess {
        for i in 0..<16 { bytes[i] = UInt8.random(in: 0...255) }
    }
    let id = bytes.map { String(format: "%02x", $0) }.joined()
    let tmp = dir.appendingPathComponent("device-id.\(ProcessInfo.processInfo.processIdentifier).tmp")
    if (try? id.write(to: tmp, atomically: false, encoding: .utf8)) != nil {
        _ = try? fm.replaceItemAt(file, withItemAt: tmp)
    } else {
        try? id.write(to: file, atomically: true, encoding: .utf8)
    }
    if let raw = try? String(contentsOf: file, encoding: .utf8) {
        let t = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if t.count == 32 && t.allSatisfy({ $0.isHexDigit }) { return t }
    }
    return id
}

enum UsageDeviceInfo {
    static let app = "backtofinder"
    static let channel = "backtofinder"
    static let platform = "macos"

    static var arch: String {
        #if arch(arm64)
        return "arm64"
        #elseif arch(x86_64)
        return "x64"
        #else
        return "unknown"
        #endif
    }

    static var osVersion: String {
        let v = ProcessInfo.processInfo.operatingSystemVersion
        return "\(v.majorVersion).\(v.minorVersion).\(v.patchVersion)"
    }

    /// 形如 zh-CN / en-US，服务端只接受 2-5 位语言 + 可选 2-8 位地区。
    static var locale: String {
        let raw = Locale.current.identifier.replacingOccurrences(of: "_", with: "-")
        let parts = raw.split(separator: "-").map(String.init)
        let lang = parts.first(where: { $0.count >= 2 && $0.count <= 5 && $0.allSatisfy { $0.isLetter } }) ?? "zh"
        let region = parts.last(where: { $0.count == 2 && $0.allSatisfy { $0.isLetter } }) ?? ""
        let s = region.isEmpty ? lang : "\(lang)-\(region)"
        return s.isEmpty ? "zh-CN" : s
    }

    /// 分钟，东八区为 480。
    static var tzOffset: Int {
        let minutes = TimeZone.current.secondsFromGMT() / 60
        return max(-720, min(840, minutes))
    }
}

final class UsageTracker {
    private enum Mode { case v2, legacy }

    private let usageDir: URL
    private let queueURL: URL
    private let installURL: URL
    private let endpoint: URL
    private let version: String
    private let defaults: UserDefaults
    private let requestTimeout: TimeInterval
    private let heartbeatInterval: TimeInterval
    private let retryBaseDelay: TimeInterval
    private let retryMaxDelay: TimeInterval
    private let clock: () -> Double
    private let monotonic: () -> Double
    private let processStartUptime: Double
    private let log: (String) -> Void
    private let queue = DispatchQueue(label: "com.qingtengfang.backtofinder.usage")
    private let workQueue: OperationQueue
    private let urlSession: URLSession

    // 以下状态只在 queue 上访问
    private var enabled: Bool
    private var loaded = false
    private var installedId: String?
    private var events: [UsageEvent] = []
    private var retryAt: Double = 0
    private var consecutiveFailures = 0
    private var launched = false
    private var isShutdown = false
    private var session: String
    private var activeAid: String?
    private var activeStartUptime: Double = 0
    private var activeLastSeq = 0
    private var heartbeatTimer: DispatchSourceTimer?
    private var retryTimer: DispatchSourceTimer?
    private var inFlight = false
    private var inFlightBatch: [UsageEvent] = []
    private var inFlightMode: Mode = .v2
    private var inFlightTask: URLSessionDataTask?
    private var requestSeq = 0
    private var pendingKick = false
    private var shutdownGroup: DispatchGroup?
    private var shutdownDeadline: Date?

    init(dataDir: URL,
         endpoint: URL? = nil,
         version: String,
         defaults: UserDefaults = .standard,
         requestTimeout: TimeInterval = 1.5,
         heartbeatInterval: TimeInterval = 30.0,
         retryBaseDelay: TimeInterval = 5.0,
         retryMaxDelay: TimeInterval = 300.0,
         clock: @escaping () -> Double = { Date().timeIntervalSince1970 },
         monotonic: @escaping () -> Double = { ProcessInfo.processInfo.systemUptime },
         processStartUptime: Double? = nil,
         log: @escaping (String) -> Void = { line in
             FileHandle.standardError.write((line + "\n").data(using: .utf8) ?? Data())
         }) {
        self.usageDir = dataDir.appendingPathComponent("usage", isDirectory: true)
        self.queueURL = self.usageDir.appendingPathComponent("queue.json")
        self.installURL = self.usageDir.appendingPathComponent("install-id.json")
        let envEndpoint = ProcessInfo.processInfo.environment["BTF_USAGE_ENDPOINT"].flatMap { URL(string: $0) }
        self.endpoint = endpoint ?? envEndpoint ?? URL(string: USAGE_DEFAULT_ENDPOINT)!
        self.version = version
        self.defaults = defaults
        self.requestTimeout = max(0.2, requestTimeout)
        self.heartbeatInterval = max(0.05, heartbeatInterval)
        self.retryBaseDelay = max(0.01, retryBaseDelay)
        self.retryMaxDelay = max(self.retryBaseDelay, retryMaxDelay)
        self.clock = clock
        self.monotonic = monotonic
        self.processStartUptime = processStartUptime ?? monotonic()
        self.log = log
        self.session = UsageTracker.randomHex(8)
        self.enabled = UsageSettings.isEnabled(defaults)

        let opq = OperationQueue()
        opq.maxConcurrentOperationCount = 1
        opq.underlyingQueue = queue
        self.workQueue = opq
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = self.requestTimeout
        cfg.timeoutIntervalForResource = self.requestTimeout + 0.5
        cfg.waitsForConnectivity = false
        cfg.httpCookieStorage = nil
        cfg.urlCache = nil
        cfg.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        self.urlSession = URLSession(configuration: cfg, delegate: nil, delegateQueue: opq)
    }

    deinit {
        heartbeatTimer?.cancel()
        retryTimer?.cancel()
        inFlightTask?.cancel()
        urlSession.invalidateAndCancel()
    }

    // MARK: - 工具

    static func randomHex(_ bytes: Int) -> String {
        var gen = SystemRandomNumberGenerator()
        var out = ""
        out.reserveCapacity(bytes * 2)
        for _ in 0..<bytes {
            out += String(format: "%02x", UInt8.random(in: 0...255, using: &gen))
        }
        return out
    }

    private func newEid() -> String { UsageTracker.randomHex(8) }
    private func nowSec() -> Int { Int(clock()) }

    private static func isValidInstallId(_ s: String) -> Bool {
        guard s.count >= 16 && s.count <= 64 else { return false }
        return s.allSatisfy { ("0"..."9").contains($0) || ("a"..."f").contains($0) }
    }

    private static func isValidEvent(_ ev: UsageEvent) -> Bool {
        let types: Set<String> = ["launch", "active_start", "heartbeat", "active_end", "exit", "action"]
        guard types.contains(ev.type), ev.t > 0 else { return false }
        guard ev.eid.count >= 8 && ev.eid.count <= 32, ev.eid.allSatisfy({ ("a"..."z").contains($0) || ("0"..."9").contains($0) }) else { return false }
        guard ev.session.count >= 12 && ev.session.count <= 32 else { return false }
        return true
    }

    // MARK: - 公开 API（线程安全，均在 queue 上串行执行）

    /// 进程启动时调用：开关开启则入队 launch 并异步 flush；只生效一次。
    func start() {
        queue.sync { startLocked() }
    }

    private func startLocked() {
        guard enabled, !isShutdown, !launched else { return }
        ensureLoadedLocked()
        launched = true
        enqueueLocked(UsageEvent(eid: newEid(), type: "launch", t: nowSec(), version: version, session: session))
        kickFlushLocked()
    }

    /// 真实开关：关闭会立即停掉计时器与在途请求并删除队列和 install_id；开启会重置身份并重新发 launch。
    @discardableResult
    func setEnabled(_ on: Bool) -> Bool {
        queue.sync {
            if on {
                guard !isShutdown else { return false }
                if enabled { return true }
                UsageSettings.setEnabled(true, defaults)
                resetAllLocked(removeFiles: true)
                enabled = true
                session = UsageTracker.randomHex(8)
                startLocked()
                return true
            }
            UsageSettings.setEnabled(false, defaults)
            enabled = false
            resetAllLocked(removeFiles: true)
            return false
        }
    }

    func isEnabled() -> Bool {
        queue.sync { enabled }
    }

    /// 白名单动作：只接受 "return"。
    func recordAction(_ action: String) {
        queue.sync {
            guard enabled, !isShutdown else { return }
            let allowedActions: Set<String> = ["return", "cut", "paste", "delete", "newfile", "terminal", "move", "copy", "togglehidden", "toggleext", "extract", "airdrop", "movepick", "copypick"]
            guard allowedActions.contains(action) else { return }
            ensureLoadedLocked()
            enqueueLocked(UsageEvent(eid: newEid(), type: "action", t: nowSec(), version: version, session: session, action: action))
            kickFlushLocked()
        }
    }

    /// 开始一段活跃区间（“回到访达”动作完成时）。已有活跃区间时不重复开启。
    func beginActive(reason: String = "open") {
        queue.sync {
            guard enabled, !isShutdown else { return }
            let r = ["open", "foreground", "visible"].contains(reason) ? reason : "open"
            ensureLoadedLocked()
            guard activeAid == nil else { return }
            let aid = UsageTracker.randomHex(8)
            activeAid = aid
            activeStartUptime = monotonic()
            activeLastSeq = 0
            enqueueLocked(UsageEvent(eid: newEid(), type: "active_start", t: nowSec(), version: version, session: session, aid: aid, reason: r))
            scheduleHeartbeatLocked()
            kickFlushLocked()
        }
    }

    /// 结束当前活跃区间；没有活跃区间时无操作。
    func endActive(reason: String = "other") {
        queue.sync {
            guard enabled, !isShutdown else { return }
            let r = ["idle", "hidden", "minimized", "window_closed", "suspend", "lock", "quit", "logout", "page_hidden", "other"].contains(reason) ? reason : "other"
            guard activeAid != nil else { return }
            ensureLoadedLocked()
            endActiveLocked(reason: r)
            kickFlushLocked()
        }
    }

    private func endActiveLocked(reason: String) {
        guard let aid = activeAid else { return }
        stopHeartbeatLocked()
        activeLastSeq += 1
        let s = currentActiveSecondsLocked()
        enqueueLocked(UsageEvent(eid: newEid(), type: "active_end", t: nowSec(), version: version, session: session, aid: aid, seq: activeLastSeq, active_s: s, reason: reason))
        activeAid = nil
    }

    private func currentActiveSecondsLocked() -> Int {
        let delta = monotonic() - activeStartUptime
        return max(0, min(86400, Int(delta.rounded())))
    }

    private func scheduleHeartbeatLocked() {
        stopHeartbeatLocked()
        let t = DispatchSource.makeTimerSource(queue: queue)
        let interval = heartbeatInterval
        t.schedule(deadline: .now() + interval, repeating: interval, leeway: .milliseconds(100))
        t.setEventHandler { [weak self] in self?.heartbeatLocked() }
        heartbeatTimer = t
        t.resume()
    }

    private func stopHeartbeatLocked() {
        heartbeatTimer?.cancel()
        heartbeatTimer = nil
    }

    private func heartbeatLocked() {
        guard enabled, !isShutdown, let aid = activeAid else { return }
        activeLastSeq += 1
        enqueueLocked(UsageEvent(eid: newEid(), type: "heartbeat", t: nowSec(), version: version, session: session, aid: aid, seq: activeLastSeq, active_s: currentActiveSecondsLocked()))
        kickFlushLocked()
    }

    /// 进程退出时调用：补 active_end(quit) 与 exit，同步等待 flush 最多 flushTimeout 秒。
    func shutdown(flushTimeout: TimeInterval = 1.5) {
        let group = DispatchGroup()
        var waitForFlush = false
        group.enter()
        queue.sync {
            guard !isShutdown else { return }
            isShutdown = true
            stopHeartbeatLocked()
            stopRetryTimerLocked()
            if enabled {
                ensureLoadedLocked()
                if activeAid != nil { endActiveLocked(reason: "quit") }
                let up = max(0, Int((monotonic() - processStartUptime).rounded()))
                enqueueLocked(UsageEvent(eid: newEid(), type: "exit", t: nowSec(), version: version, session: session, reason: "quit", uptime_s: up, duration_s: up))
                shutdownGroup = group
                shutdownDeadline = Date().addingTimeInterval(max(0.05, flushTimeout))
                waitForFlush = true
                if inFlight {
                    pendingKick = true
                } else {
                    kickFlushLocked()
                }
            }
        }
        if waitForFlush {
            _ = group.wait(timeout: .now() + max(0.05, flushTimeout) + 0.4)
        } else {
            group.leave()
        }
    }

    /// 测试/诊断用。
    func flushNow() {
        queue.sync {
            guard enabled, !isShutdown else { return }
            pendingKick = true
            if !inFlight { pendingKick = false; kickFlushLocked() }
        }
    }

    func debugQueueCount() -> Int {
        queue.sync {
            ensureLoadedLocked()
            return events.count
        }
    }

    func debugInstalledId() -> String? {
        queue.sync { installedId }
    }

    func debugIsIdle() -> Bool {
        queue.sync { !inFlight && !pendingKick }
    }

    func debugIsShutdown() -> Bool {
        queue.sync { isShutdown }
    }

    // MARK: - 队列与持久化

    private func resetAllLocked(removeFiles: Bool) {
        requestSeq += 1
        inFlightTask?.cancel()
        inFlightTask = nil
        inFlight = false
        inFlightBatch = []
        pendingKick = false
        stopHeartbeatLocked()
        stopRetryTimerLocked()
        events = []
        retryAt = 0
        consecutiveFailures = 0
        activeAid = nil
        activeStartUptime = 0
        activeLastSeq = 0
        launched = false
        loaded = false
        if removeFiles {
            installedId = nil
            try? FileManager.default.removeItem(at: queueURL)
            try? FileManager.default.removeItem(at: installURL)
        }
    }

    private func ensureLoadedLocked() {
        guard !loaded else { return }
        loaded = true
        guard let data = try? Data(contentsOf: queueURL),
              let state = try? JSONDecoder().decode(UsageQueueState.self, from: data) else { return }
        let nowT = nowSec()
        var seen = Set<String>()
        var out: [UsageEvent] = []
        for ev in state.events where UsageTracker.isValidEvent(ev) {
            if seen.contains(ev.eid) { continue }
            if ev.t < nowT - USAGE_TTL_SECONDS { continue }
            seen.insert(ev.eid)
            out.append(ev)
        }
        events = Array(out.suffix(USAGE_QUEUE_MAX))
        let persisted = Double(state.retry_at ?? 0)
        retryAt = persisted > clock() ? persisted : 0
    }

    private func saveStateLocked() {
        guard enabled || isShutdown else { return }
        let state = UsageQueueState(schema: USAGE_SCHEMA,
                                    version: events.first?.version ?? version,
                                    retry_at: retryAt > clock() ? Int(ceil(retryAt)) : 0,
                                    events: events)
        do {
            try FileManager.default.createDirectory(at: usageDir, withIntermediateDirectories: true)
            let data = try JSONEncoder().encode(state)
            try data.write(to: queueURL, options: .atomic)
        } catch {
            log("usage: failed to persist queue: \(error.localizedDescription)")
        }
    }

    private func enqueueLocked(_ ev: UsageEvent) {
        ensureLoadedLocked()
        events.append(ev)
        if events.count > USAGE_QUEUE_MAX {
            events.removeFirst(events.count - USAGE_QUEUE_MAX)
        }
        saveStateLocked()
    }

    private func ensureInstallIdLocked() -> String {
        if let id = installedId { return id }
        if let data = try? Data(contentsOf: installURL),
           let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
           let id = obj["install_id"] as? String,
           UsageTracker.isValidInstallId(id) {
            installedId = id
            return id
        }
        let id = UsageTracker.randomHex(16)
        installedId = id
        do {
            try FileManager.default.createDirectory(at: usageDir, withIntermediateDirectories: true)
            let obj: [String: Any] = ["install_id": id, "created_at": nowSec()]
            let data = try JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys])
            try data.write(to: installURL, options: .atomic)
        } catch {
            log("usage: failed to persist install id: \(error.localizedDescription)")
        }
        return id
    }

    private func pruneExpiredLocked() {
        let nowT = nowSec()
        let before = events.count
        events.removeAll { $0.t < nowT - USAGE_TTL_SECONDS }
        if events.count != before { saveStateLocked() }
    }

    // MARK: - 发送与回执

    private func kickFlushLocked() {
        if inFlight {
            pendingKick = true
            return
        }
        if isShutdown {
            guard enabled else { return }
            guard !events.isEmpty else { finishShutdownLocked(); return }
            if let dl = shutdownDeadline, Date() >= dl { finishShutdownLocked(); return }
            if retryAt > clock() { finishShutdownLocked(); return }
            startRequestLocked()
            return
        }
        guard enabled else { return }
        pruneExpiredLocked()
        guard !events.isEmpty else { return }
        if retryAt > clock() {
            if retryTimer == nil { scheduleRetryLocked(after: retryAt - clock()) }
            return
        }
        startRequestLocked()
    }

    private func commonPayload(schema: Int, installId: String, commonVersion: String, batch: [UsageEvent]) -> UsagePayload {
        UsagePayload(schema: schema, app: UsageDeviceInfo.app, install_id: installId, version: commonVersion,
                     platform: UsageDeviceInfo.platform, arch: UsageDeviceInfo.arch,
                     os_version: UsageDeviceInfo.osVersion, locale: UsageDeviceInfo.locale,
                     channel: UsageDeviceInfo.channel, tz_offset: UsageDeviceInfo.tzOffset,
                     device_id: sharedDeviceId(), events: batch)
    }

    private func startRequestLocked() {
        pruneExpiredLocked()
        guard !events.isEmpty else { finishShutdownLocked(); return }
        guard enabled else { return }
        if retryAt > clock() {
            if isShutdown { finishShutdownLocked() }
            return
        }
        let iid = ensureInstallIdLocked()
        var count = min(events.count, USAGE_MAX_BATCH)
        var batch: [UsageEvent] = []
        var body: Data?
        while count >= 1 {
            batch = Array(events[0..<count])
            let payload = commonPayload(schema: USAGE_SCHEMA, installId: iid, commonVersion: batch[0].version, batch: batch)
            if let d = try? JSONEncoder().encode(payload), d.count <= USAGE_MAX_BODY {
                body = d
                break
            }
            count -= 1
        }
        guard let body = body else {
            log("usage: failed to encode batch")
            events.removeFirst(1)
            saveStateLocked()
            if isShutdown { finishShutdownLocked() } else if !events.isEmpty {
                scheduleRetryLocked(after: retryBaseDelay)
            }
            return
        }
        sendLocked(body: body, batch: batch, mode: .v2)
    }

    private func sendLocked(body: Data, batch: [UsageEvent], mode: Mode) {
        requestSeq += 1
        let seq = requestSeq
        inFlight = true
        inFlightBatch = batch
        inFlightMode = mode
        pendingKick = false
        var req = URLRequest(url: endpoint, cachePolicy: .reloadIgnoringLocalAndRemoteCacheData, timeoutInterval: requestTimeout)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        req.httpBody = body
        req.timeoutInterval = requestTimeout
        let task = urlSession.dataTask(with: req) { [weak self] data, response, error in
            // URLSession 的 delegateQueue 以 self.queue 为底层队列，回调已在 queue 上。
            guard let self = self, seq == self.requestSeq else { return }
            self.handleResponseLocked(data: data, response: response, error: error)
        }
        inFlightTask = task
        task.resume()
    }

    private func parseRetryAfterLocked(_ raw: String?) -> TimeInterval? {
        guard let raw = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else { return nil }
        if let secs = Double(raw) {
            return max(0, secs)
        }
        let fmt = DateFormatter()
        fmt.locale = Locale(identifier: "en_US_POSIX")
        fmt.timeZone = TimeZone(identifier: "GMT")
        fmt.dateFormat = "EEE',' dd MMM yyyy HH':'mm':'ss z"
        if let d = fmt.date(from: raw) {
            return max(0, d.timeIntervalSinceNow)
        }
        return nil
    }

    private func handleResponseLocked(data: Data?, response: URLResponse?, error: Error?) {
        guard inFlight else { return }
        inFlight = false
        inFlightTask = nil
        guard error == nil, let http = response as? HTTPURLResponse else {
            handleFailureLocked(status: nil, retryAfter: nil, minDelay: 0)
            return
        }
        let status = http.statusCode
        if status == 429 {
            handleFailureLocked(status: 429, retryAfter: parseRetryAfterLocked(http.value(forHTTPHeaderField: "Retry-After")), minDelay: 0)
            return
        }
        if status == 404 {
            // 没有 usage 接口：不报错不打扰用户，保留队列稍后重试（长退避）。
            handleFailureLocked(status: 404, retryAfter: nil, minDelay: 3600)
            return
        }
        guard (200...299).contains(status), let data = data,
              let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            handleFailureLocked(status: status, retryAfter: nil, minDelay: 0)
            return
        }
        if let ok = json["ok"] as? Bool, ok == false {
            handleFailureLocked(status: status, retryAfter: nil, minDelay: 0)
            return
        }
        if inFlightMode == .legacy {
            if json["ok"] as? Bool == true {
                removeBatchLocked(inFlightBatch)
                markSuccessLocked()
                afterResponseLocked(success: true)
            } else {
                handleFailureLocked(status: status, retryAfter: nil, minDelay: 0)
            }
            return
        }
        if let results = json["results"] as? [[String: Any]] {
            var removed = Set<String>()
            for r in results {
                guard let eid = r["eid"] as? String, let st = (r["status"] as? String)?.lowercased() else { continue }
                switch st {
                case "accepted", "duplicate":
                    removed.insert(eid)
                case "rejected":
                    removed.insert(eid)
                    let reason = (r["reason"] as? String) ?? "unknown"
                    log("usage: event rejected eid=\(eid) reason=\(reason)")
                default:
                    break
                }
            }
            let toRemove = inFlightBatch.filter { removed.contains($0.eid) }
            removeBatchLocked(toRemove)
            markSuccessLocked()
            afterResponseLocked(success: true)
            return
        }
        if json["supported_events"] != nil {
            // v2 服务端但未逐事件回执：按顶层 ok 认为本批已处理。
            removeBatchLocked(inFlightBatch)
            markSuccessLocked()
            afterResponseLocked(success: true)
            return
        }
        // 旧 v1 服务端：响应没有 supported_events / results，改发 v1 open/exit 兼容请求。
        handleLegacyResponseLocked()
    }

    private func legacyEvent(from ev: UsageEvent) -> UsageEvent? {
        switch ev.type {
        case "launch":
            return UsageEvent(eid: ev.eid, type: "open", t: ev.t, version: ev.version, session: ev.session)
        case "exit":
            return UsageEvent(eid: ev.eid, type: "exit", t: ev.t, version: ev.version, session: ev.session,
                              duration_s: ev.uptime_s ?? ev.duration_s ?? 0)
        default:
            return nil
        }
    }

    private func handleLegacyResponseLocked() {
        let legacyBatch = inFlightBatch.compactMap { legacyEvent(from: $0) }
        if legacyBatch.isEmpty {
            // 这一批只有 v2 新事件，旧服务端不会处理，兼容路径下直接丢弃（不重复上报）。
            let batch = inFlightBatch
            removeBatchLocked(batch)
            markSuccessLocked()
            afterResponseLocked(success: true)
            return
        }
        let iid = ensureInstallIdLocked()
        let payload = commonPayload(schema: 1, installId: iid, commonVersion: inFlightBatch[0].version, batch: legacyBatch)
        guard let body = try? JSONEncoder().encode(payload) else {
            handleFailureLocked(status: nil, retryAfter: nil, minDelay: 0)
            return
        }
        sendLocked(body: body, batch: inFlightBatch, mode: .legacy)
    }

    private func removeBatchLocked(_ list: [UsageEvent]) {
        let ids = Set(list.map { $0.eid })
        events.removeAll { ids.contains($0.eid) }
        saveStateLocked()
    }

    private func markSuccessLocked() {
        consecutiveFailures = 0
        retryAt = 0
        stopRetryTimerLocked()
        saveStateLocked()
    }

    private func afterResponseLocked(success: Bool) {
        if isShutdown {
            guard success, enabled, !events.isEmpty else { finishShutdownLocked(); return }
            if let dl = shutdownDeadline, Date() >= dl { finishShutdownLocked(); return }
            if retryAt > clock() { finishShutdownLocked(); return }
            startRequestLocked()
            return
        }
        guard enabled else { return }
        if pendingKick {
            pendingKick = false
            kickFlushLocked()
            return
        }
        if !events.isEmpty && retryAt <= clock() && retryTimer == nil {
            // 成功响应里仍有事件没有回执：稍后重试，保留它们。
            scheduleRetryLocked(after: retryBaseDelay)
        }
    }

    private func handleFailureLocked(status: Int?, retryAfter: TimeInterval?, minDelay: TimeInterval) {
        consecutiveFailures += 1
        if isShutdown { finishShutdownLocked(); return }
        guard enabled else { return }
        let delay: TimeInterval
        if let ra = retryAfter, ra > 0 {
            delay = min(86400, max(0.05, ra))
        } else {
            let exp = retryBaseDelay * pow(2.0, Double(min(consecutiveFailures - 1, 16)))
            delay = min(86400, max(minDelay, min(retryMaxDelay, exp)))
        }
        if let s = status {
            log("usage: report failed status=\(s) attempts=\(consecutiveFailures) retry_in=\(String(format: "%.2f", delay))s")
        } else {
            log("usage: report failed network attempts=\(consecutiveFailures) retry_in=\(String(format: "%.2f", delay))s")
        }
        scheduleRetryLocked(after: delay)
        saveStateLocked()
    }

    private func scheduleRetryLocked(after seconds: TimeInterval) {
        stopRetryTimerLocked()
        let delay = max(0.01, seconds)
        retryAt = clock() + delay
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + delay, leeway: .milliseconds(50))
        t.setEventHandler { [weak self] in
            guard let self = self else { return }
            self.retryTimer = nil
            self.retryAt = 0
            self.kickFlushLocked()
        }
        retryTimer = t
        t.resume()
    }

    private func stopRetryTimerLocked() {
        retryTimer?.cancel()
        retryTimer = nil
    }

    private func finishShutdownLocked() {
        guard let g = shutdownGroup else { return }
        shutdownGroup = nil
        shutdownDeadline = nil
        stopRetryTimerLocked()
        stopHeartbeatLocked()
        g.leave()
    }
}
