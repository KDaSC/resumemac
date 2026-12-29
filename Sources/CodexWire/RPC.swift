import Foundation
import CoreFoundation
import ResumeCore
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

public struct Problem: LocalizedError {
    public let message: String
    public init(_ message: String) { self.message = message }
    public var errorDescription: String? { message }
}

public enum ThreadScopeError: LocalizedError {
    case unavailable, notVisible

    public var errorDescription: String? {
        switch self {
        case .unavailable: return "无法确认当前账号的未归档任务范围"
        case .notVisible: return "指定聊天未在当前账号的未归档任务中核实"
        }
    }
}

public struct Account: Equatable, Sendable {
    public var identity: String
    public var label: String
    public internal(set) var userID: String? = nil
    public internal(set) var selectedID: String? = nil
    var routingConflict = false

    static func key(_ input: Any?) -> String? {
        guard let key = input as? String, !key.isEmpty,
              key == key.trimmingCharacters(in:.whitespacesAndNewlines) else { return nil }
        return key
    }

    static func parse(_ result: [String:Any]) -> Account? {
        guard let a = result["account"] as? [String:Any], a["type"] as? String == "chatgpt" else { return nil }
        let user = key(result["userId"])
        let route = key((result["workspaceRouting"] as? [String:Any])?["chatgptAccountId"])
        let nested = key((a["workspaceRouting"] as? [String:Any])?["chatgptAccountId"])
        let email = a["email"] as? String ?? ""
        return Account(identity:email.lowercased() + "|" + (user ?? "") + "|" + (route ?? nested ?? ""),
                       label:email, userID:user, selectedID:route ?? nested,
                       routingConflict:route != nil && nested != nil && route != nested)
    }

    public var keyIssue: String? {
        if routingConflict { return "账户路由冲突" }
        if userID == nil { return "缺少用户标识" }
        if selectedID == nil { return "缺少所选账户标识" }
        return nil
    }
    public static func == (lhs: Account, rhs: Account) -> Bool {
        guard lhs.userID == rhs.userID, lhs.selectedID == rhs.selectedID,
              lhs.routingConflict == rhs.routingConflict else { return false }
        return lhs.keyIssue == nil || lhs.identity == rhs.identity
    }
}

public struct Usage: Sendable {
    public struct Window: Sendable {
        public let period: Int
        public let used: Double
        public let reset: Date?
    }
    public let account: Account
    public let windows: [Window]
    public let ordinaryUsageAllowed: Bool?
    public let restrictionsClear: Bool
    public let sampledAt: Date
    public internal(set) var quotaID: String? = nil
    public var attributionIssue: String? {
        if let issue = account.keyIssue { return issue }
        guard let quotaID, Account.key(quotaID) != nil else { return "缺少额度归属标识" }
        return quotaID == account.selectedID ? nil : "额度归属冲突"
    }
    public func fresh(at now: Date) -> Bool {
        let age = now.timeIntervalSince(sampledAt)
        return age >= 0 && age < 15
    }
    // Diagnostic only: this does not authorize a desktop submission.
    public var allowed: Bool { allowed(at:Date()) }
    func allowed(at now: Date) -> Bool {
        ordinaryUsageAllowed == true && restrictionsClear && fresh(at:now) && windows.count == 2 &&
            Set(windows.map(\.period)) == [300,10_080] && windows.allSatisfy { (0..<100).contains($0.used) }
    }
    public var exhausted: [Date?] { windows.filter { $0.used >= 100 }.map(\.reset) }
}

public struct Job: Identifiable, Sendable {
    public let id: UUID
    public let title: String
    public let turn: String
    public let phase: String
    public let modelBlocked: Bool
    public let modelError: String?
    public let quotaInterrupted: Bool
    public func matches(_ other: Job) -> Bool {
        id == other.id && title.utf8.elementsEqual(other.title.utf8) && turn == other.turn &&
        phase == other.phase && quotaInterrupted == other.quotaInterrupted && modelBlocked == other.modelBlocked
    }
    public var resumable: Bool { quotaInterrupted && !modelBlocked }
}

public struct TurnStatus: Sendable {
    public let id: String
    public let status: String
    public let hasUserMessage: Bool
}

public struct WireTimeout: LocalizedError {
    public let method: String
    public var errorDescription: String? { "Codex 未及时回复：\(method)" }
}

public final class RPC {
    private let server = Process()
    private let input = Pipe()
    private let output = Pipe()
    private var bytes = Data()
    private var id = 0
    public static var executable: URL? {
        let candidates = ["/Applications/ChatGPT.app/Contents/Resources/codex-cli/bin/codex",
                          "/Applications/Codex.app/Contents/Resources/codex",
                          "/opt/homebrew/bin/codex", "/usr/local/bin/codex"]
        return candidates.first(where: { FileManager.default.isExecutableFile(atPath: $0) }).map { URL(fileURLWithPath: $0) }
    }
    private let timeout: TimeInterval
    public init(binary override: URL? = nil, timeout: TimeInterval = 18) throws {
        self.timeout = timeout
        guard let binary = override ?? Self.executable else { throw Problem("找不到本机 Codex CLI") }
        server.executableURL = binary
        server.arguments = ["app-server", "--listen", "stdio://"]
        server.currentDirectoryURL = FileManager.default.homeDirectoryForCurrentUser
        server.standardInput = input
        server.standardOutput = output
        server.standardError = FileHandle.nullDevice
        try server.run()
        do {
            _ = try call("initialize", ["clientInfo": ["name": "resume_mac", "title": "续航", "version": "0.4.4"]])
            try write(["method": "initialized"])
        } catch {
            if server.isRunning { server.terminate() }
            throw error
        }
    }
    deinit {
        try? input.fileHandleForWriting.close()
        if server.isRunning { server.terminate() }
    }
    private func write(_ request: [String: Any]) throws {
        var data = try JSONSerialization.data(withJSONObject: request)
        data.append(10)
        try input.fileHandleForWriting.write(contentsOf: data)
    }
    private func packet(until deadline: TimeInterval, method: String) throws -> [String: Any] {
        let fd = output.fileHandleForReading.fileDescriptor
        while true {
            if let end = bytes.firstIndex(of: 10) {
                let line = bytes[..<end]
                bytes.removeSubrange(...end)
                if let p = (try? JSONSerialization.jsonObject(with: Data(line))) as? [String: Any] { return p }
            } else {
                let left = deadline - ProcessInfo.processInfo.systemUptime
                guard left > 0 else { throw WireTimeout(method: method) }
                var descriptor = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
                let ready = poll(&descriptor, 1, Int32(min(left * 1000, 120_000)))
                if ready < 0 && errno == EINTR { continue }
                guard ready > 0 else { throw WireTimeout(method: method) }
                var buffer = [UInt8](repeating: 0, count: 16_384)
                let size = buffer.withUnsafeMutableBytes { read(fd, $0.baseAddress, $0.count) }
                guard size > 0 else { throw Problem("Codex 接口已关闭") }
                bytes.append(contentsOf: buffer.prefix(size))
                guard bytes.count < 32_000_000 else { throw Problem("Codex 返回的数据过大") }
            }
        }
    }
    public func call(_ method: String, _ params: [String: Any] = [:], timeout limit: TimeInterval? = nil) throws -> [String: Any] {
        id += 1
        let rid = id
        try write(["id": rid, "method": method, "params": params])
        let deadline = ProcessInfo.processInfo.systemUptime + min(timeout, limit ?? timeout)
        while ProcessInfo.processInfo.systemUptime < deadline {
            let p = try packet(until: deadline, method: method)
            guard p["id"] as? Int == rid, p["method"] == nil else { continue }
            if let error = p["error"] as? [String: Any] {
                let code = error["code"] as? Int ?? 0
                throw Problem("Codex 拒绝「\(method)」(\(code))")
            }
            return p["result"] as? [String: Any] ?? [:]
        }
        throw WireTimeout(method: method)
    }
    public func account() throws -> Account? {
        let result = try call("account/read", ["refreshToken": false])
        return Account.parse(result)
    }
    public func login(open: (URL) -> Void) throws {
        let response = try call("account/login/start", ["type": "chatgpt"])
        guard let auth = response["authUrl"] as? String, let url = URL(string: auth),
              url.scheme == "https",
              let host = url.host?.lowercased(),
              ["chatgpt.com","openai.com"].contains(where: { host == $0 || host.hasSuffix("." + $0) }) else {
            throw Problem("官方登录链接无效")
        }
        open(url)
        let deadline = ProcessInfo.processInfo.systemUptime + 180
        while ProcessInfo.processInfo.systemUptime < deadline {
            let p = try packet(until: deadline, method: "登录确认")
            if p["method"] as? String == "account/login/completed" {
                guard (p["params"] as? [String: Any])?["success"] as? Bool == true else {
                    throw Problem("ChatGPT 登录未完成")
                }
                return
            }
        }
        throw Problem("登录超时")
    }
    // Foundation bridges JSON 0/1 to Bool and true/false to numbers. Permission
    // and consumption are distinct facts and must keep their wire types.
    private static func flag(_ raw: Any?) -> Bool? {
        guard let n = raw as? NSNumber, CFGetTypeID(n) == CFBooleanGetTypeID() else { return nil }
        return n.boolValue
    }
    private static func number(_ raw: Any?) -> Double? {
        guard let n = raw as? NSNumber, CFGetTypeID(n) == CFNumberGetTypeID(), n.doubleValue.isFinite else { return nil }
        return n.doubleValue
    }
    public func usage() throws -> Usage {
        guard let account = try account() else { throw Problem("请先连接 ChatGPT") }
        // A slow pre-deadline request must never qualify as the post-reset read.
        let sampledAt = Date()
        let d = try call("account/rateLimits/read")
        guard (try self.account()) == account else { throw Problem("账号已变更") }
        let buckets = d["rateLimitsByLimitId"] as? [String: [String: Any]]
        if let raw = d["rateLimitsByLimitId"], !(raw is NSNull), buckets == nil {
            throw Problem("无法核对额度分组")
        }
        guard let quota = buckets?["codex"] ?? (buckets == nil ? d["rateLimits"] as? [String: Any] : nil) else {
            throw Problem("Codex 未返回账户额度")
        }
        let windows = ["primary", "secondary"].compactMap { key -> Usage.Window? in
            guard let w = quota[key] as? [String: Any],
                  let period = w["windowDurationMins"] as? Int,
                  let used = Self.number(w["usedPercent"]), (0...100).contains(used) else { return nil }
            let reset = Self.number(w["resetsAt"]).flatMap { $0 > 0 ? Date(timeIntervalSince1970:$0) : nil }
            return Usage.Window(period: period, used: used, reset: reset)
        }
        guard Set(windows.map(\.period)) == Set([300, 10_080]), windows.count == 2 else {
            throw Problem("5 小时或每周额度不完整")
        }
        let restrictionsClear = (buckets ?? ["codex": quota]).values.allSatisfy { bucket in
            let reason = bucket["rateLimitReachedType"]
            return (reason == nil || reason is NSNull) && ["primary", "secondary"].allSatisfy { key in
                guard let raw = bucket[key], !(raw is NSNull) else { return true }
                guard let w = raw as? [String: Any], let used = Self.number(w["usedPercent"]) else { return false }
                return (0..<100).contains(used)
            }
        }
        return Usage(account: account, windows: windows, ordinaryUsageAllowed: Self.flag(d["ordinaryUsageAllowed"]),
                     restrictionsClear: restrictionsClear, sampledAt: sampledAt, quotaID:Account.key(d["accountId"]))
    }
    public func thread(_ id: UUID, timeout: TimeInterval? = nil) throws -> [String: Any] {
        let d = try call("thread/read", ["threadId": id.uuidString.lowercased(), "includeTurns": true], timeout: timeout)
        guard let thread = d["thread"] as? [String: Any], (thread["id"] as? String)?.lowercased() == id.uuidString.lowercased() else {
            throw Problem("找不到原任务")
        }
        return thread
    }
    public func latest(_ t: [String: Any], matching text: String? = nil) -> TurnStatus? {
        guard let turn = (t["turns"] as? [[String: Any]])?.last,
              let id = turn["id"] as? String, let status = turn["status"] as? String else { return nil }
        let userMessage = text.map { message in
            ((turn["items"] as? [[String: Any]]) ?? []).contains { item in
                item["type"] as? String == "userMessage" &&
                ((item["content"] as? [[String: Any]]) ?? []).compactMap { $0["text"] as? String }.joined() == message
            }
        } ?? false
        return TurnStatus(id: id, status: status, hasUserMessage: userMessage)
    }
    /// Match only the immediate successor of the exact interrupted turn. Later unrelated
    /// turns (even with identical text) are never proof of this particular dispatch.
    public static func successorReceipt(_ t: [String: Any], after source: String,
                                        matches: (String) -> Bool) -> TurnStatus? {
        guard let turns = t["turns"] as? [[String: Any]],
              let index = turns.firstIndex(where: { $0["id"] as? String == source }),
              turns.indices.contains(index + 1) else { return nil }
        let turn = turns[index + 1]
        guard let id = turn["id"] as? String, id != source,
              let state = turn["status"] as? String else { return nil }
        let messages = ((turn["items"] as? [[String: Any]]) ?? []).filter { $0["type"] as? String == "userMessage" }
        guard messages.count == 1, let content = messages[0]["content"] as? [[String: Any]],
              !content.isEmpty, content.allSatisfy({ $0["type"] as? String == "text" && $0["text"] is String }),
              matches(content.compactMap { $0["text"] as? String }.joined()) else { return nil }
        return TurnStatus(id: id, status: state, hasUserMessage: true)
    }
    public func job(_ t: [String: Any], fallback: String) -> Job? {
        guard let identifier = t["id"] as? String, let id = UUID(uuidString: identifier),
              let latest = latest(t), let end = (t["turns"] as? [[String: Any]])?.last else { return nil }
        guard Self.isInactive(t) else { return nil }
        let error = end["error"] as? [String: Any] ?? [:]
        let e = error["message"] as? String ?? ""
        let code = error["codexErrorInfo"] as? String
        guard Self.isOriginal(t), t["source"] == nil || Self.interactiveSource(t) else { return nil }
        let blocked = e.range(of: "model.{0,45}(unavailable|not available|not supported)|模型.{0,12}(不可用|不支持)",
                              options: [.regularExpression, .caseInsensitive]) != nil
        let title = (t["name"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? fallback
        return Job(id: id, title: title, turn: latest.id, phase: latest.status, modelBlocked: blocked, modelError: blocked ? e : nil,
                   quotaInterrupted: latest.status == "failed" && code == "usageLimitExceeded")
    }
    // threadSource is an analytics label. A desktop-created original can be
    // "agent_created_thread" without being a subagent.
    private static func isOriginal(_ row: [String: Any]) -> Bool {
        ["archived","ephemeral"].allSatisfy({ row[$0] == nil || flag(row[$0]) == false }) &&
            (row["parentThreadId"] == nil || row["parentThreadId"] is NSNull)
    }

    private static func interactiveSource(_ row: [String: Any]) -> Bool {
        let sourceObject = row["source"] as? [String: String]
        let source = row["source"] as? String ?? (sourceObject?.count == 1 ? sourceObject?["custom"] : nil)
        return ["cli", "vscode", "appServer", "desktop", "chatgpt"].contains(source ?? "")
    }

    private static func isInactive(_ row: [String: Any]) -> Bool {
        let status = (row["status"] as? [String: Any])?["type"] as? String
        return ["idle", "notLoaded", "systemError"].contains(status ?? "")
    }

    private static func originalID(_ row: [String: Any]) -> UUID? {
        guard isOriginal(row), interactiveSource(row), let value = row["id"] as? String else { return nil }
        return UUID(uuidString: value)
    }

    private func indexedThreads(limit: Int, cursor: String? = nil, only id: UUID? = nil,
                                timeout: TimeInterval? = nil) throws -> (rows: [[String: Any]], nextCursor: String?) {
        var params: [String: Any] = ["limit": limit, "archived": false, "sortKey": "updated_at",
                                     "currentAccountOnly": true, "useStateDbOnly": true]
        if let cursor { params["cursor"] = cursor }
        if let id { params["includedThreadIds"] = [id.uuidString.lowercased()] }
        let response: [String: Any]
        do {
            response = try call("thread/list", params, timeout: timeout)
        } catch is Problem {
            // A rejected filter must never cause a retry with a wider scope.
            throw ThreadScopeError.unavailable
        }
        guard let rows = response["data"] as? [[String: Any]],
              response["nextCursor"] == nil || response["nextCursor"] is NSNull ||
              Account.key(response["nextCursor"]) != nil else { throw ThreadScopeError.unavailable }
        return (rows, response["nextCursor"] as? String)
    }

    func scopedRow(_ id: UUID) throws -> [String:Any] {
        let page = try indexedThreads(limit: 1, only: id)
        guard page.nextCursor == nil, page.rows.count == 1,
              let row = page.rows.first, Self.originalID(row) == id else {
            throw ThreadScopeError.notVisible
        }
        return row
    }

    public func selectedJob(_ id: UUID) throws -> Job {
        // The title and scope come from the thread. Only the newest descending
        // header can establish an interruption. Never download the conversation
        // or fall back to an older failure if this lookup is inconclusive.
        var detail = try scopedMetadata(id,requireInactive:true)
        let headers = try readHeaders(id)
        detail["turns"] = [headers.rows[0]]
        guard let job = job(detail, fallback: "指定任务") else {
            throw Problem("无法确认原任务最新状态或任务不符合条件")
        }
        return job
    }

    // A pending submission can already be running. Unlike selectedJob, a readback
    // may inspect an active original but it may not change scope or read a child.
    func scopedMetadata(_ id: UUID, requireInactive: Bool = false) throws -> [String:Any] {
        let row = try scopedRow(id)
        guard !requireInactive || Self.isInactive(row) else { throw Problem("原任务仍在运行或状态不明") }
        let response = try call("thread/read", ["threadId":id.uuidString.lowercased(),"includeTurns":false])
        guard let thread = response["thread"] as? [String:Any], Self.originalID(thread) == id else {
            throw ThreadScopeError.notVisible
        }
        guard !requireInactive || Self.isInactive(thread) else { throw Problem("原任务仍在运行或状态不明") }
        return thread
    }

    public func recentJobs() throws -> [Job] {
        try indexedThreads(limit: 20).rows.compactMap { row in
            guard let id = Self.originalID(row) else { return nil }
            let name = (row["name"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            let preview = (row["preview"] as? String).map { String($0.prefix(48)) }
            return Job(id:id,title:name ?? preview ?? "原任务",turn:"",phase:"",modelBlocked:false,modelError:nil,quotaInterrupted:false)
        }
    }
    private struct ScanItem: Codable { let id: UUID; let title: String }
    private struct ScanContinuation: Codable {
        var pending: [ScanItem]
        var nextPage: String?
        var deferred: [ScanItem]
    }
    private static let scanPrefix = "resumemac-queue-v1:"
    /// A continuation is application state, never a server cursor. Failed items rotate
    /// behind untouched work, including later pages. No failure implies completion.
    public func candidates(startingAt start: String? = nil) throws -> (jobs: [Job], nextCursor: String?) {
        var state: ScanContinuation
        if let start, start.hasPrefix(Self.scanPrefix) {
            guard let bytes = Data(base64Encoded: String(start.dropFirst(Self.scanPrefix.count))),
                  bytes.count < 1_000_000,
                  let decoded = try? JSONDecoder().decode(ScanContinuation.self, from: bytes) else {
                throw Problem("候选队列记录无法核对")
            }
            state = decoded
        } else {
            state = ScanContinuation(pending: [], nextPage: start, deferred: [])
        }
        // Deferred failures are read only after every untouched page has advanced.
        if state.pending.isEmpty && state.nextPage == nil && !state.deferred.isEmpty {
            state.pending = state.deferred
            state.deferred = []
        }
        let deadline = ProcessInfo.processInfo.systemUptime + 6
        var jobs: [Job] = []
        var retries: [ScanItem] = []
        var loadedPage = false
        var attempted = 0
        repeat {
            if state.pending.isEmpty && !loadedPage {
                let previous = state.nextPage
                let page = try indexedThreads(limit: 25, cursor: previous,
                                              timeout: max(0.01, deadline - ProcessInfo.processInfo.systemUptime))
                state.nextPage = page.nextCursor
                if let previous, previous == state.nextPage { throw Problem("候选分页游标未前进") }
                var seen = Set<UUID>()
                state.pending = page.rows.compactMap { row in
                    guard Self.isInactive(row), let id = Self.originalID(row), seen.insert(id).inserted else { return nil }
                    return ScanItem(id: id, title: row["name"] as? String ?? "原任务")
                }
                loadedPage = true
            }
            guard !state.pending.isEmpty, attempted < 3,
                  ProcessInfo.processInfo.systemUptime < deadline else { break }
            let item = state.pending.removeFirst()
            attempted += 1
            do {
                let remaining = deadline - ProcessInfo.processInfo.systemUptime
                if let candidate = job(try thread(item.id, timeout: min(1.5, remaining)), fallback: item.title),
                   candidate.resumable || candidate.modelBlocked { jobs.append(candidate) }
            } catch {
                // Unknown transport/protocol failures are retryable read work, never
                // permission to submit and never grounds to drop a candidate.
                retries.append(item)
            }
        } while !state.pending.isEmpty
        state.deferred.append(contentsOf: retries)
        if state.pending.isEmpty, state.deferred.isEmpty { return (jobs, state.nextPage) }
        let bytes = try JSONEncoder().encode(state)
        return (jobs, Self.scanPrefix + bytes.base64EncodedString())
    }
}
