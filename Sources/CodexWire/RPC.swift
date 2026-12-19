import Foundation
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

public struct Account: Equatable, Sendable {
    public var identity: String
    public var label: String
}

public struct Usage: Sendable {
    public struct Window: Sendable {
        public let period: Int
        public let used: Double
        public let reset: Date?
    }
    public let account: Account
    public let windows: [Window]
    public var allowed: Bool { windows.count == 2 && windows.allSatisfy { $0.used < 100 } }
    public var exhausted: [Date?] { windows.filter { $0.used >= 100 }.map(\.reset) }
}

public struct Job: Identifiable, Sendable {
    public let id: UUID
    public let title: String
    public let turn: String
    public let phase: String
    public let modelBlocked: Bool
    public var resumable: Bool { (phase == "interrupted" || phase == "failed") && !modelBlocked }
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
            _ = try call("initialize", ["clientInfo": ["name": "resume_mac", "title": "续航", "version": "0.4.0"]])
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
    public func call(_ method: String, _ params: [String: Any] = [:]) throws -> [String: Any] {
        id += 1
        let rid = id
        try write(["id": rid, "method": method, "params": params])
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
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
        guard let a = result["account"] as? [String: Any],
              a["type"] as? String == "chatgpt",
              let email = a["email"] as? String, !email.isEmpty else { return nil }
        let workspace = (a["workspaceId"] ?? a["accountId"] ?? a["organizationId"]) as? String ?? ""
        return Account(identity: email.lowercased() + "|" + workspace, label: email)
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
    public func usage() throws -> Usage {
        guard let account = try account() else { throw Problem("请先连接 ChatGPT") }
        let d = try call("account/rateLimits/read")
        guard (try self.account()) == account else { throw Problem("账号已变更") }
        let buckets = d["rateLimitsByLimitId"] as? [String: [String: Any]]
        guard let quota = buckets?["codex"] ?? (buckets == nil ? d["rateLimits"] as? [String: Any] : nil) else {
            throw Problem("Codex 未返回账户额度")
        }
        let windows = ["primary", "secondary"].compactMap { key -> Usage.Window? in
            guard let w = quota[key] as? [String: Any],
                  let period = w["windowDurationMins"] as? Int,
                  let used = w["usedPercent"] as? Double, (0...100).contains(used) else { return nil }
            let reset = (w["resetsAt"] as? Double).map { Date(timeIntervalSince1970: $0) }
            return Usage.Window(period: period, used: used, reset: reset)
        }
        guard Set(windows.map(\.period)) == Set([300, 10_080]), windows.count == 2 else {
            throw Problem("5 小时或每周额度不完整")
        }
        return Usage(account: account, windows: windows)
    }
    public func thread(_ id: UUID) throws -> [String: Any] {
        let d = try call("thread/read", ["threadId": id.uuidString.lowercased(), "includeTurns": true])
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
    public func job(_ t: [String: Any], fallback: String) -> Job? {
        guard let identifier = t["id"] as? String, let id = UUID(uuidString: identifier),
              let latest = latest(t), let end = (t["turns"] as? [[String: Any]])?.last else { return nil }
        let status = (t["status"] as? [String: Any])?["type"] as? String
        guard ["idle", "notLoaded", "systemError"].contains(status ?? "") else { return nil }
        let e = (end["error"] as? [String: Any])?["message"] as? String ?? ""
        let blocked = e.range(of: "model.{0,45}(unavailable|not available|not supported)|模型.{0,12}(不可用|不支持)",
                              options: [.regularExpression, .caseInsensitive]) != nil
        let title = (t["name"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? fallback
        return Job(id: id, title: title, turn: latest.id, phase: latest.status, modelBlocked: blocked)
    }
    public func recentJobs() throws -> [Job] {
        let response = try call("thread/list", ["limit": 20, "archived": false, "sortKey": "updated_at"])
        return (response["data"] as? [[String: Any]] ?? []).compactMap { row in
            guard let value = row["id"] as? String, let id = UUID(uuidString:value) else { return nil }
            let name = (row["name"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            let preview = (row["preview"] as? String).map { String($0.prefix(48)) }
            return Job(id:id,title:name ?? preview ?? "原任务",turn:"",phase:"",modelBlocked:false)
        }
    }
    public func candidates(startingAt start: String? = nil) throws -> (jobs: [Job], nextCursor: String?) {
        var cursor = start
        var seen = Set<UUID>()
        var jobs: [Job] = []
        let started = ProcessInfo.processInfo.systemUptime
        var pages = 0
        repeat {
            pages += 1
            var p: [String: Any] = ["limit": 25, "archived": false, "sortKey": "updated_at"]
            if let cursor { p["cursor"] = cursor }
            let r = try call("thread/list", p)
            for item in r["data"] as? [[String: Any]] ?? [] {
                let status = (item["status"] as? [String: Any])?["type"] as? String
                let source = item["source"] as? String
                guard ["idle","systemError","notLoaded"].contains(status ?? ""),
                      let source, ["cli","vscode","appServer","desktop"].contains(source),
                      let value = item["id"] as? String, let id = UUID(uuidString: value),
                      seen.insert(id).inserted else { continue }
                do {
                    if let candidate = job(try thread(id), fallback: item["name"] as? String ?? "原任务"), candidate.resumable {
                        jobs.append(candidate)
                    }
                } catch let error as WireTimeout {
                    // Do not silently skip this history page on transport failure.
                    if jobs.isEmpty { throw error }
                    return (jobs, cursor)
                } catch {
                    // An archived/deleted chat between list and read no longer qualifies.
                    continue
                }
            }
            let next = r["nextCursor"] as? String
            if next == cursor { return (jobs, nil) }
            cursor = next
        } while cursor != nil && pages < 1 && ProcessInfo.processInfo.systemUptime - started < 12
        return (jobs, cursor)
    }
}
