import AppKit
import CoreGraphics
import ApplicationServices
import SwiftUI
import UserNotifications
import ResumeCore
import CodexWire

@MainActor
final class Controller: ObservableObject {
    @Published var account: Account?
    @Published var usage: Usage?
    @Published var jobs: [Job] = []
    @Published var selection: UUID?
    @Published var all = false
    @Published var enabled = false
    @Published var running = false
    @Published var status = "正在读取本机登录状态"
    @Published var connecting = false
    @Published var next: Date?
    @Published var draft = ""
    private var bound: Account?
    private var engine: Task<Void,Never>?
    private var pending = UserDefaults.standard.dictionary(forKey:"ready-text") as? [String:String] ?? [:]
    private var notices = Set<String>()
    private var historyCursor: String?
    private var consecutiveReadTimeouts = 0
    private let ledger = Ledger()

    func refresh() async {
        guard !connecting else { return }
        connecting = true
        defer { connecting = false }
        if !enabled { status = "正在读取本机登录状态" }
        do {
            let found = try await Task.detached { try RPC().account() }.value
            account = found
            guard found != nil else { usage = nil; status = "请连接 ChatGPT"; return }
        } catch {
            status = "读取登录状态失败：" + error.localizedDescription
            return
        }
        do {
            let u = try await Task.detached { try RPC().usage() }.value
            usage = u; account = u.account
            if !enabled { status = "已读到额度，正在加载最近任务" }
        } catch {
            usage = nil
            status = "已连接，读取额度失败：" + error.localizedDescription
            return
        }
        do {
            jobs = try await Task.detached { try RPC().recentJobs() }.value
            if !enabled { status = "已读取额度，可以选任务" }
        } catch {
            if !enabled { status = "额度已读到；任务列表失败，可粘贴原对话链接" }
        }
    }

    func login() {
        guard !running else { return }
        pause()
        status = "在官方页面完成登录"
        running = true
        Task {
            do {
                try await Task.detached {
                    try RPC().login { url in DispatchQueue.main.async { NSWorkspace.shared.open(url) } }
                }.value
                await refresh()
            } catch { status = error.localizedDescription }
            running = false
        }
    }

    func useCurrent() {
        guard let id = Desktop.selectedID() else { status = "系统没提供当前对话标识。可从列表选，或粘贴原对话链接。"; return }
        select(id)
    }

    func pasteLink(_ input: String) {
        let raw = input.trimmingCharacters(in:.whitespacesAndNewlines)
        if let id = UUID(uuidString:raw) { select(id); return }
        guard let url = URL(string:raw), url.scheme == "codex", url.host == "threads",
              url.pathComponents.count == 2, let id = UUID(uuidString:url.lastPathComponent) else {
            status = "请粘贴 Codex 对话链接或任务 UUID"; return
        }
        select(id)
    }

    private func select(_ id: UUID) {
        selection = id
        draft = pending[id.uuidString] ?? ""
        if enabled && !all { pause(); status = "任务已更换，重新开启后生效" }
    }

    func selectedChanged() {
        draft = selection.flatMap { pending[$0.uuidString] } ?? ""
    }

    func saveDraft() {
        guard let selection else { status = "先选一条原任务"; return }
        pending[selection.uuidString] = draft
        UserDefaults.standard.set(pending,forKey:"ready-text")
        notices.removeAll()
        status = draft.isEmpty ? "续航 App 的待发内容已清空" : "待发内容已绑定原任务"
    }

    func enable() {
        guard !enabled,!running, !connecting, usage != nil, let account, all || selection != nil else { return }
        bound = account
        enabled = true
        notices.removeAll()
        historyCursor = nil
        consecutiveReadTimeouts = 0
        UNUserNotificationCenter.current().requestAuthorization(options:[.alert,.sound]) { _,_ in }
        engine = Task { [weak self] in await self?.cycle() }
    }

    func pause() {
        enabled = false
        next = nil
        engine?.cancel()
        engine = nil
        if !running { status = "已暂停" }
    }

    private func notify(_ key: String, _ title: String, _ body: String) {
        status = body
        guard notices.insert(key).inserted else { return }
        let content = UNMutableNotificationContent()
        content.title = title; content.body = body; content.sound = .default
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: UUID().uuidString,content:content,trigger:nil))
    }

    private func idle() -> Bool {
        [CGEventType.keyDown,.leftMouseDown,.rightMouseDown,.mouseMoved,.scrollWheel].allSatisfy {
            CGEventSource.secondsSinceLastEventType(.combinedSessionState,eventType:$0) > 8
        }
    }

    private func cycle() async {
        while enabled && !Task.isCancelled {
            next = nil
            let nextDate = await check()
            guard enabled && !Task.isCancelled else { return }
            next = nextDate
            let wait = max(1, nextDate.timeIntervalSinceNow)
            try? await Task.sleep(nanoseconds: UInt64(min(wait, 2_592_000) * 1_000_000_000))
        }
    }

    private func check() async -> Date {
        let fallback = { Date().addingTimeInterval(3600) }
        guard !running else { return fallback() }
        running = true
        defer { running = false }
        let target = selection
        let global = all
        status = "检查额度"
        do {
            let u = try await Task.detached { try RPC().usage() }.value
            guard enabled && !Task.isCancelled else { return fallback() }
            guard bound == u.account else {
                notify("account","续航已暂停","ChatGPT 登录账号发生变化，重新确认后再开启。")
                pause()
                return fallback()
            }
            usage = u
            if !u.allowed {
                consecutiveReadTimeouts = 0
                status = "等待额度恢复"
                return Policy.next(now:Date(),exhaustedResets:u.exhausted)
            }
            let cursor = historyCursor
            status = "检查待续任务"
            let page = try await Task.detached { () -> (jobs: [Job], nextCursor: String?) in
                let rpc = try RPC()
                if global { return try rpc.candidates(startingAt: cursor) }
                guard let target else { return ([],nil) }
                return (try rpc.job(rpc.thread(target),fallback:"选定任务").map { [$0] } ?? [],nil)
            }.value
            let work = page.jobs
            historyCursor = page.nextCursor
            consecutiveReadTimeouts = 0
            guard enabled && !Task.isCancelled else { return fallback() }
            if global { jobs = work }
            if let blocked = work.first(where: \.modelBlocked) {
                notify(blocked.id.uuidString + blocked.turn,"模型不可用","原任务的模型不可用，未发送。")
            }
            let eligible = work.filter(\.resumable)
            guard !eligible.isEmpty else {
                if !work.contains(where: \.modelBlocked) { status = "没找到明确中断的待续任务" }
                return historyCursor != nil ? Date().addingTimeInterval(60) : fallback()
            }
            // Prefer the already-open original conversation to avoid unnecessary navigation.
            let current = Desktop.selectedID()
            let job = try eligible.first { $0.id == current && (try? ledger.count($0)) == 0 }
                ?? eligible.first { try ledger.count($0) == 0 }
            guard let job else {
                status = "没有新的待续回合"
                return historyCursor != nil ? Date().addingTimeInterval(60) : fallback()
            }
            guard idle() else { status = "等你用完再检查"; return Date().addingTimeInterval(60) }
            guard AXIsProcessTrusted() else {
                notify("accessibility","续航需要辅助功能权限","没有 macOS 辅助功能权限，未向任何任务发送。")
                return fallback()
            }
            if Desktop.inspect(job.id) == nil, Desktop.selectedID() != job.id,
               let url = URL(string:"codex://threads/" + job.id.uuidString.lowercased()) {
                NSWorkspace.shared.open(url)
                try? await Task.sleep(nanoseconds: 2_000_000_000)
            }
            guard enabled, !Task.isCancelled, idle(), let composer = Desktop.inspect(job.id) else {
                notify(job.id.uuidString+"editor","没有续跑","没找到原任务专属的消息框，没动任何输入。")
                return fallback()
            }
            let appText = pending[job.id.uuidString] ?? ""
            let result = Policy.choose(desktop: composer.text,app: appText)
            switch result {
            case .unknown: return fallback()
            case .conflict:
                notify(job.id.uuidString+job.turn+"conflict","两边都有待发内容","「\(job.title)」的 Codex 草稿和 App 待发内容都保留了，请选一个。")
                return fallback()
            case let .send(message,origin):
                await submit(job:job, first:composer, message:message, origin:origin, pendingText:appText)
                return Date().addingTimeInterval(60)
            }
        } catch let error as WireTimeout {
            consecutiveReadTimeouts += 1
            if consecutiveReadTimeouts == 1 {
                status = error.localizedDescription + "，一分钟后只重查状态"
                return Date().addingTimeInterval(60)
            }
            notify("read-timeout:"+error.method,"续航未执行",error.localizedDescription + "；本轮没有发送。")
            return fallback()
        } catch {
            notify("read:"+error.localizedDescription,"续航未执行",error.localizedDescription)
            return fallback()
        }
    }

    private func submit(job: Job, first: Composer, message: String, origin: Origin, pendingText: String) async {
        var known = first
        for attempt in 1...2 {
            let same = try? await Task.detached {
                let rpc = try RPC()
                let account = try rpc.account()
                return (account, try rpc.job(rpc.thread(job.id),fallback:job.title))
            }.value
            guard enabled && !Task.isCancelled, same?.0 == bound, same?.1?.turn == job.turn,
                  same?.1?.resumable == true, pending[job.id.uuidString,default:""] == pendingText,
                  idle() else { status = "原任务状态有变化，未提交"; return }
            do { try ledger.reserve(job, attempt:attempt) }
            catch { status = error.localizedDescription; return }
            let result = Desktop.apply(task:job.id,known:known,original:first.text,text:message,from:origin)
            switch result {
            case .unknown:
                notify(job.id.uuidString+job.turn+"unknown","发送待确认","「\(job.title)」没有确认发送结果，不会补发。")
                return
            case .notSubmitted:
                if Policy.canRetry(result,attempts:attempt), let fresh = Desktop.inspect(job.id),fresh.text == first.text {
                    known = fresh; continue
                }
                notify(job.id.uuidString+job.turn+"retry","未能发送","「\(job.title)」的发送未执行，请检查原窗口。")
                return
            case .submitted:
                status = "已按发送，确认原任务回执"
                for _ in 0..<5 {
                    let receipt = try? await Task.detached {
                        let rpc = try RPC()
                        return try rpc.latest(rpc.thread(job.id),matching:message)
                    }.value
                    if let receipt, receipt.id != job.turn, receipt.hasUserMessage {
                        if origin == .app, pending[job.id.uuidString] == pendingText {
                            pending.removeValue(forKey:job.id.uuidString)
                            UserDefaults.standard.set(pending,forKey:"ready-text")
                            selectedChanged()
                        }
                        status = ["inProgress","completed"].contains(receipt.status) ? "已发送，新回合已启动" : "消息已发出，未确认新回合启动"
                        return
                    }
                    try? await Task.sleep(nanoseconds: 1_400_000_000)
                }
                notify(job.id.uuidString+job.turn+"receipt","发送待确认","「\(job.title)」未读到新回合，不会补发。")
                return
            }
        }
    }
}

struct Ledger {
    private func url(_ job: Job) throws -> URL {
        guard UUID(uuidString:job.turn) != nil else { throw Problem("失败回合没有可保存的稳定标识") }
        let box = try FileManager.default.url(for:.applicationSupportDirectory,in:.userDomainMask,appropriateFor:nil,create:true)
            .appendingPathComponent("ResumeMac").appendingPathComponent("Attempts")
        try FileManager.default.createDirectory(at:box,withIntermediateDirectories:true,attributes:[.posixPermissions:0o700])
        return box.appendingPathComponent(job.id.uuidString + "_" + job.turn)
    }
    func count(_ job: Job) throws -> Int {
        let p = try url(job)
        guard FileManager.default.fileExists(atPath:p.path) else { return 0 }
        guard let n = Int(try String(contentsOf:p,encoding:.utf8)), (1...2).contains(n) else { throw Problem("续跑记录无法核对") }
        return n
    }
    func reserve(_ job: Job, attempt: Int) throws {
        let p = try url(job)
        guard try count(job) == attempt-1 else { throw Problem("这次续跑已记录") }
        try Data(String(attempt).utf8).write(to:p,options:attempt == 1 ? .withoutOverwriting : .atomic)
    }
}
