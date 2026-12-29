import AppKit
import CoreGraphics
import DesktopProbe
import Combine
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
    @Published var selection: UUID? { didSet { if oldValue != selection { invalidateRegistration() } } }
    @Published var all = false
    @Published var enabled = false
    @Published var running = false
    @Published var status = "正在读取本机登录状态"
    @Published var connecting = false
    @Published var next: Date?
    @Published var quotaStatus = "未检查"
    @Published var taskStatus = "未检查"
    @Published private(set) var candidates: [Job] = []
    @Published private(set) var quotaDue: Date?
    private var scanDue: Date?
    private var scanFinished = false
    private var review: [Job] = []
    var readIdentity: @Sendable () throws -> Account? = { try RPC().account() }
    typealias Page = (jobs: [Job], nextCursor: String?)
    var readUsage: @Sendable () throws -> Usage = { try RPC().usage() }
    var readTasks: @Sendable (UUID?, String?) throws -> Page = { id, cursor in
        let rpc = try RPC()
        guard let id else { return try rpc.candidates(startingAt: cursor) }
        return ([try rpc.selectedJob(id)], nil)
    }

    private func describe(_ u: Usage) -> String {
        if let issue = u.attributionIssue { return issue + "，仅展示读数" }
        if !u.exhausted.isEmpty { return "已耗尽，等待恢复" }
        if !u.restrictionsClear || u.ordinaryUsageAllowed == false { return "受限" }
        return u.allowed ? "可用" : "可用性未确认"
    }
    @Published private(set) var lastCheck: Date?
    @Published private(set) var desktopStatus = "未检查"
    @Published private(set) var registeredID: UUID?
    @Published var marker = "" {
        didSet { if marker != oldValue { invalidateRegistration() } }
    }
    private var registeredAccount: Account?
    private var registeredJob: Job?
    // The two independent reads can fail on different ticks. Remember the
    // interrupted turn and reset deadline separately until the user pauses.
    private struct SelectedWatch {
        var original: Job?
        var deadline: Date?
        var unknownResets = Set<Int>()
        var changed = false

        mutating func observe(_ id: UUID, job: Job?, usage: Usage?) {
            if let job, let original, !original.matches(job) { changed = true }
            if let job, original == nil, job.id == id, job.resumable,
               job.phase == "failed", UUID(uuidString:job.turn) != nil { original = job }
            guard let usage, usage.attributionIssue == nil else { return }
            for window in usage.windows where window.used >= 100 {
                if let due = Policy.resetDeadline([window.reset]) {
                    unknownResets.remove(window.period)
                    deadline = max(deadline ?? .distantPast,due)
                } else {
                    unknownResets.insert(window.period)
                }
            }
        }
    }
    private var selectedWatch = SelectedWatch()
    var inspectPreview: @Sendable (ResumeWatch, ConsoleGuard) throws -> Report = {
        try ResumePreview.inspect($0,console:$1)
    }
    var makeConsole: () -> ConsoleGuard = { ConsoleGuard() }
    var inspectDesktop: @Sendable (Job, String, Usage, ConsoleGuard) throws -> Report = {
        try Preflight.inspect($0, marker:$1, usage:$2, console:$3)
    }
    var inspectLink: @Sendable (UUID, Account?, ConsoleGuard) throws -> String = {
        try NativeLinkProbe.inspect(id:$0,expectedAccount:$1,console:$2)
    }
    var countdownTick: () async throws -> Void = { try await Task.sleep(for:.seconds(1)) }
    var watchCountdown: () -> (() throws -> Void) = ConsoleGuard.watchCountdown
    private var linkTask: Task<Void,Never>?

    private func invalidateRegistration() {
        registeredID = nil
        registeredAccount = nil
        registeredJob = nil
        desktopStatus = "未登记本次标记"
    }

    func register() async {
        guard !enabled, !connecting, !running, !all, let id = selection, let account else { return }
        invalidateRegistration()
        let text = marker, tasks = readTasks, identity = readIdentity
        running = true
        defer { running = false }
        do {
            if let issue = account.keyIssue { throw Report.unknown(issue) }
            let page = try await Task.detached {
                guard try identity() == account else { throw Report.paused("登记账号不一致") }
                let result = try tasks(id,nil)
                guard try identity() == account else { throw Report.paused("登记期间账号变化") }
                return result
            }.value
            guard selection == id, self.account == account, text == marker,
                  page.jobs.count == 1, let job = page.jobs.first, job.id == id else {
                throw Report.paused("登记目标变化")
            }
            guard !job.turn.isEmpty else { throw Report.unknown("缺少原回合标识") }
            try Preflight.validate(job, marker:text)
            registeredID = id
            registeredAccount = account
            registeredJob = job
            desktopStatus = "本次标记已与原聊天核对"
        } catch let report as Report { desktopStatus = report.message }
        catch let issue as ThreadScopeError { desktopStatus = "登记失败 · " + issue.localizedDescription }
        catch { desktopStatus = "登记失败 · 无法读取指定聊天" }
    }

    func diagnose() {
        guard !enabled, !connecting, !running, !all, let id = selection,
              registeredID == id, let account, registeredAccount == account else { return }
        bound = account
        enabled = true
        historyCursor = nil
        review = []
        candidates = []
        next = nil
        engine = Task { [weak self] in
            guard let self else { return }
            await self.singleCheck(delay:13)
        }
    }

    private func countdown(_ delay:Int, action:String) async throws -> ConsoleGuard {
        try Task.checkCancellation()
        let checkSession = watchCountdown()
        for seconds in (0..<delay).reversed() {
            try Task.checkCancellation()
            try checkSession()
            status = "请切回原聊天并停止操作 · 约 \(seconds + 1) 秒后" + action
            try await countdownTick()
        }
        try Task.checkCancellation()
        // Overlap the two watches to avoid a gap when the foreground PID is bound.
        let console = makeConsole()
        try checkSession()
        return console
    }

    private func singleCheck(delay: Int, console: ConsoleGuard? = nil) async {
        let epoch = wakeEpoch
        do {
            let active: ConsoleGuard?
            if delay > 0 { active = try await countdown(delay,action:"只读检查") }
            else { active = console }
            try Task.checkCancellation()
            guard epoch == wakeEpoch else { throw Report.paused("倒计时期间系统唤醒") }
            _ = await self.check(manual:true,initialConsole:active)
        } catch {
            guard !Task.isCancelled else { return }
            desktopStatus = (error as? Report ?? .unknown("无法核实诊断会话")).message
            status = "只读检查已停止 · 请重新诊断"
        }
        guard !Task.isCancelled else { return }
        self.enabled = false
        self.engine = nil
        self.quotaDue = nil
    }

    // An explicit, one-shot action. It never sets a marker, registers a job or starts the monitor.
    @discardableResult func diagnoseLink() -> Task<Void,Never>? {
        guard linkTask == nil, !enabled, !connecting, !running, !all, let id = selection,
              let account, account.keyIssue == nil else { return nil }
        let epoch = wakeEpoch
        enabled = true
        running = true
        desktopStatus = "等待核对聊天链接 · 可点暂停取消"
        let task = Task { [weak self] in
            guard let self else { return }
            let result = await self.linkResult(id:id,account:account,epoch:epoch)
            switch result {
            case .success(let text): self.desktopStatus = text
            case .failure(let report): self.desktopStatus = report.message
            }
            self.status = "单次链接核对结束 · 未填写或发送"
            self.linkTask = nil
            self.running = false
            self.enabled = false
        }
        linkTask = task
        return task
    }

    func cliLinkResult(id:UUID) async -> Result<String,Report> {
        await linkResult(id:id,account:nil,epoch:wakeEpoch)
    }

    private func linkResult(id:UUID, account expected:Account?, epoch:Int) async -> Result<String,Report> {
        func stillSelected() -> Bool {
            expected == nil || (!all && selection == id && account == expected)
        }
        do {
            let console = try await countdown(13,action:"核对聊天链接")
            guard epoch == wakeEpoch, stillSelected() else {
                throw Report.paused("倒计时期间系统唤醒或核对目标变化")
            }
            let probe = inspectLink
            status = "正在核对聊天链接 · 请勿操作剪贴板"
            let worker = Task.detached {
                try Task.checkCancellation()
                try console.uninterrupted()
                return try probe(id,expected,console)
            }
            // The worker may have copied the link. Wait for its restoration attempt even on pause.
            let text = try await withTaskCancellationHandler(operation:{ try await worker.value },
                                                              onCancel:{ worker.cancel() })
            guard !Task.isCancelled, epoch == wakeEpoch, stillSelected() else {
                throw Report.paused("剪贴板已恢复 · 已取消、系统唤醒或目标变化，本次结果失效")
            }
            try console.uninterrupted()
            return .success(text)
        } catch let report as Report {
            return .failure(report)
        } catch is CancellationError {
            return .failure(.paused("已取消链接核对"))
        } catch {
            return .failure(.unknown("核对聊天链接失败，请检查客户端状态和剪贴板"))
        }
    }

    func acceptance(id: UUID, suffix: String, console: ConsoleGuard) async -> String {
        let epoch = wakeEpoch
        selection = id
        marker = suffix
        do { account = try await Task.detached { [readIdentity] in try readIdentity() }.value }
        catch { return "未知 · 登录读取失败" }
        guard let account else { return "未知 · 未检测到登录" }
        await register()
        guard epoch == wakeEpoch, !Task.isCancelled else { return "暂停 · 登记中断或系统唤醒" }
        guard registeredID == id else { return "登记未通过 · " + desktopStatus }
        bound = account
        enabled = true
        await singleCheck(delay:0,console:console)
        guard !Task.isCancelled, epoch == wakeEpoch else { return "暂停 · 检查中断或系统唤醒" }
        do { try console.uninterrupted() }
        catch let report as Report { return report.message }
        catch { return "未知 · 无法复查当前会话" }
        let quota = usage?.attributionIssue ?? (usage == nil ? "不可读" : "归属匹配")
        let task = candidates.isEmpty ? "无有效中断候选" : "有中断候选"
        return "登记通过 · 额度" + quota + " · " + task + " · " + desktopStatus
    }

    private var bound: Account?
    private var engine: Task<Void,Never>?
    private var historyCursor: String?
    private var consecutiveReadTimeouts = 0
    private var sleepTimer: Task<Void,Never>?
    private var wakeToken: AnyCancellable?
    private var wakeEpoch = 0

    init() {
        wakeToken = NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didWakeNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.didWake()
                }
            }
    }

    func didWake() {
        wakeEpoch += 1
        sleepTimer?.cancel()
    }

    func refresh() async {
        guard !enabled, !running, !connecting else { return }
        invalidateRegistration()
        connecting = true
        account = nil
        usage = nil
        jobs = []
        quotaStatus = "未确认"
        taskStatus = "待开启检查"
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
            usage = u; account = u.account; quotaStatus = describe(u)
            if !enabled { status = "已读到额度，正在加载最近任务" }
        } catch {
            usage = nil
            quotaStatus = "读取失败：" + error.localizedDescription
        }
        do {
            jobs = try await Task.detached { try RPC().recentJobs() }.value
            if !enabled { status = "请选择检测范围" }
        } catch let issue as ThreadScopeError {
            if !enabled { status = issue.localizedDescription }
        } catch {
            if !enabled { status = "任务列表失败，可粘贴原对话链接" }
        }
    }

    func pasteLink(_ input: String) {
        guard linkTask == nil else { return }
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
        taskStatus = "待开启检查"
    }

    func enable() {
        guard !enabled,!running, !connecting, let account, all || selection != nil else { return }
        startWatch(account)
    }

    private func startWatch(_ account: Account) {
        bound = account
        selectedWatch = SelectedWatch()
        enabled = true
        status = "监听已开启，正在检查"
        desktopStatus = "等待检查"
        historyCursor = nil
        quotaDue = nil
        scanFinished = false
        scanDue = nil
        review = []
        candidates = []
        consecutiveReadTimeouts = 0
        engine = Task { [weak self] in await self?.cycle() }
    }

    func pause() {
        selectedWatch = SelectedWatch()
        if let linkTask {
            status = "正在停止核对 · 等待剪贴板检查结束"
            linkTask.cancel()
            return
        }
        invalidateRegistration()
        desktopStatus = "已暂停，请重新登记"
        if running {
            quotaStatus = "检查已暂停"
            taskStatus = "检查已暂停"
        }
        quotaDue = nil
        candidates = []
        review = []
        enabled = false
        next = nil
        engine?.cancel()
        sleepTimer?.cancel()
        engine = nil
        status = "已暂停；候选仅检测，不提交"
    }

    private func cycle() async {
        while enabled && !Task.isCancelled {
            next = nil
            let epoch = wakeEpoch
            let nextDate = await check()
            guard enabled && !Task.isCancelled else { return }
            if wakeEpoch != epoch { continue }
            next = nextDate
            let wait = max(1, nextDate.timeIntervalSinceNow)
            // Waking the Mac cancels the timer, not an in-flight read.
            let nap = Task<Void,Never> { try? await Task.sleep(for: .seconds(min(wait, 2_592_000))) }
            sleepTimer = nap
            await nap.value
            sleepTimer = nil
        }
    }

    private func identityChanged() {
        pause()
        account = nil
        usage = nil
        jobs = []
        selection = nil
        historyCursor = nil
        quotaStatus = "账号已变化，请刷新"
        desktopStatus = "暂停 · 账号已变化，请重新登记"
        taskStatus = "原候选已失效"
    }

    func check(now: Date = Date(), manual: Bool = false, initialConsole: ConsoleGuard? = nil) async -> Date {
        let epoch = wakeEpoch
        let fallback = now.addingTimeInterval(3600)
        guard enabled, !running, all || selection != nil else { return fallback }
        running = true
        defer { running = false }
        lastCheck = now
        status = "只读检查中"
        desktopStatus = "等待额度与任务结果"
        var selectedJob: Job?
        var scopeIssue: ThreadScopeError?
        let target = all ? nil : selection
        // Start a passive watch before RPC. An interrupted watch can veto desktop
        // observations, but never prevents quota or candidate updates.
        let console: ConsoleGuard?
        if let target, !manual || target == registeredID {
            console = initialConsole ?? makeConsole()
        } else {
            console = nil
        }
        let cursor = historyCursor
        let quota = readUsage, tasks = readTasks, identity = readIdentity
        let refreshQuota = !all || (quotaDue ?? .distantPast) <= now
        if refreshQuota {
            quotaStatus = "读取中"
            usage = nil
            do {
                let u = try await Task.detached { try quota() }.value
                guard enabled, !Task.isCancelled else { return fallback }
                guard (bound ?? account) == u.account || u.account.keyIssue != nil else {
                    identityChanged()
                    return fallback
                }
                if u.attributionIssue != nil { invalidateRegistration() }
                usage = u
                quotaStatus = describe(u)
                consecutiveReadTimeouts = 0
                quotaDue = Policy.next(now: now, exhaustedResets: u.exhausted)
            } catch {
                guard enabled, !Task.isCancelled else { return fallback }
                consecutiveReadTimeouts = error is WireTimeout ? consecutiveReadTimeouts + 1 : 0
                quotaDue = consecutiveReadTimeouts == 1 ? now.addingTimeInterval(60) : fallback
                quotaStatus = "读取失败：" + error.localizedDescription
            }
        }
        // Reconfirm the exact interrupted turn before counting it again.
        if !all {
            candidates = []
        } else if refreshQuota || scanFinished {
            scanFinished = false
            review.append(contentsOf: candidates)
            candidates = []
        }
        taskStatus = "读取中"
        do {
            let batch = Array(review.prefix(3))
            let expected = bound ?? account
            let (page, invalid) = try await Task.detached { () -> (Page, [String]) in
                var invalid: [String] = []
                if target == nil || (!manual && expected?.keyIssue == nil) {
                    guard try identity() == expected else { throw IdentityMismatch() }
                }
                let result: Page
                if batch.isEmpty {
                    result = try tasks(target, cursor)
                } else {
                    var confirmed: [Job] = []
                    for old in batch {
                        let latest: Job?
                        do { latest = try tasks(old.id, nil).jobs.first }
                        catch {
                            invalid.append(old.title)
                            continue
                        }
                        if let latest, latest.id == old.id, latest.turn == old.turn, latest.resumable {
                            confirmed.append(old)
                        }
                    }
                    result = (confirmed, cursor)
                }
                if target == nil || (!manual && expected?.keyIssue == nil) {
                    guard try identity() == expected else { throw IdentityMismatch() }
                }
                return (result, invalid)
            }.value
            guard enabled, !Task.isCancelled else { return fallback }
            if target != nil, page.jobs.count == 1 { selectedJob = page.jobs.first }
            review.removeFirst(batch.count)
            historyCursor = page.nextCursor
            for job in page.jobs {
                candidates.removeAll { $0.id == job.id }
                if job.resumable { candidates.append(job) }
            }
            scanFinished = batch.isEmpty && historyCursor == nil
            scanDue = scanFinished ? fallback : now.addingTimeInterval(60)
            if !candidates.isEmpty {
                taskStatus = "待续 \(candidates.count) 条 · " + candidates.map(\.title).joined(separator: "、")
            } else if page.jobs.contains(where: \.modelBlocked) {
                taskStatus = "模型不可用"
            } else if let job = page.jobs.first {
                switch job.phase {
                case "completed": taskStatus = "最新回合已完成"
                case "inProgress": taskStatus = "最新回合进行中"
                case "failed", "interrupted": taskStatus = "最新回合无可确认的额度中断"
                default: taskStatus = "最新状态无法确认"
                }
            } else {
                taskStatus = "本批未发现待续任务"
            }
            if !invalid.isEmpty {
                taskStatus += "（回查失败，已失效：" + invalid.joined(separator: "、") + "）"
            }
            if !review.isEmpty { taskStatus += "（另有 \(review.count) 条待重新确认）" }
            if historyCursor != nil { taskStatus += "（仍有任务待核查）" }
        } catch is IdentityMismatch {
            guard enabled, !Task.isCancelled else { return fallback }
            identityChanged()
            return fallback
        } catch {
            guard enabled, !Task.isCancelled else { return fallback }
            review.append(contentsOf: candidates)
            candidates = []
            scopeIssue = error as? ThreadScopeError
            taskStatus = "读取失败：" + error.localizedDescription + "，待重新确认 \(review.count) 条"
            if !all, error is WireTimeout, usage?.exhausted.isEmpty == true {
                consecutiveReadTimeouts += 1
                if consecutiveReadTimeouts == 1 { quotaDue = min(quotaDue ?? fallback, now.addingTimeInterval(60)) }
            }
            scanDue = now.addingTimeInterval(60)
        }
        let result: Report
        if !manual, let target, epoch == wakeEpoch {
            selectedWatch.observe(target,job:selectedJob,usage:usage)
            if let due = selectedWatch.deadline, due > now {
                quotaDue = selectedWatch.unknownResets.isEmpty ? due : min(due,quotaDue ?? fallback)
            }
            if selectedWatch.changed {
                candidates = []
                taskStatus = "监听的原中断已变化，请暂停后重新选择"
            }
        }
        if let scopeIssue {
            invalidateRegistration()
            result = .unknown(scopeIssue.localizedDescription)
        } else {
            result = epoch == wakeEpoch ? await desktopCheck(target, selectedJob, manual:manual,console:console) : .paused("检查期间系统唤醒")
        }
        guard enabled, !Task.isCancelled else { return fallback }
        if epoch != wakeEpoch {
            desktopStatus = Report.paused("检查期间系统唤醒").message
        } else if case .observed = result, usage?.allowed != true {
            desktopStatus = Report.paused("返回时额度快照无效").message
        } else if case .observed = result {
            do {
                guard let console else { throw Report.unknown("缺少当前会话检查") }
                try console.uninterrupted()
                desktopStatus = result.message
            } catch let report as Report { desktopStatus = report.message }
            catch { desktopStatus = "未知 · 无法复查当前会话" }
        } else { desktopStatus = result.message }
        status = manual ? "单次诊断结束 · 未发送" : "仅检测，不填写、不发送"
        return min(quotaDue ?? fallback, all ? scanDue ?? fallback : .distantFuture)
    }

    private struct IdentityMismatch: Error {}
    private struct ChangedTurn: Error {}

    private func desktopCheck(_ id: UUID?, _ job: Job?, manual: Bool, console: ConsoleGuard?) async -> Report {
        guard let id else { return .paused("全部任务模式只扫描，不检查桌面") }
        guard let job, job.id == id, !job.turn.isEmpty else { return .unknown("原任务状态无法核对") }
        if let old = registeredJob, !old.matches(job) {
            invalidateRegistration()
            candidates = []
            taskStatus = "原登记已失效"
            return .paused("原中断回合已变化或名称、状态不匹配，请重新登记")
        }
        if let issue = usage?.attributionIssue { return .unknown(issue) }
        if !manual && selectedWatch.changed { return .paused(taskStatus) }
        if !manual && !job.resumable { return .paused(taskStatus) }
        if manual && (job.modelBlocked || !["completed","failed","interrupted"].contains(job.phase)) {
            return .paused("当前回合状态不适合诊断")
        }
        guard let usage else { return .unknown("额度读取失败") }
        guard usage.fresh(at:Date()) else { return .paused("额度快照已过期或时间异常") }
        guard usage.allowed else { return .paused("额度未确认可用 · " + describe(usage)) }
        if !manual && !selectedWatch.unknownResets.isEmpty {
            return .paused("原阻塞窗口重置时间不明，请暂停后重新核对")
        }
        if !manual, let original = selectedWatch.original {
            let watch: ResumeWatch
            do {
                watch = try ResumeWatch(id:id,initial:.init(usage:usage,job:original),
                                        notBefore:selectedWatch.deadline)
                try watch.verify(.init(usage:usage,job:job))
            }
            catch { return .paused("等待重置后 60 秒的新额度读数") }
            if registeredJob == nil {
                guard let console else { return .unknown("缺少当前会话检查") }
                let inspect = inspectPreview
                let worker = Task.detached { try inspect(watch,console) }
                do {
                    return try await withTaskCancellationHandler(operation:{ try await worker.value },
                                                                 onCancel:{ worker.cancel() })
                } catch let report as Report { return report }
                catch { return .paused("无法再次确认原聊天、账号或额度") }
            }
        }
        guard registeredJob != nil, registeredID == id, registeredAccount == usage.account else { return .paused("请先登记指定聊天的完整标记") }
        guard let console else { return .unknown("缺少当前会话检查") }
        let tasks = readTasks, identity = readIdentity, probe = inspectDesktop, text = marker
        do {
            try Preflight.validate(job, marker:text)
            try console.uninterrupted()
            let worker = Task.detached { () throws -> Report in
                let latest = try tasks(id,nil)
                guard latest.jobs.count == 1, let current = latest.jobs.first,
                      job.matches(current), !current.modelBlocked else {
                    throw ChangedTurn()
                }
                try Preflight.validate(current, marker:text)
                guard try identity() == usage.account else { throw IdentityMismatch() }
                try Task.checkCancellation()
                guard usage.allowed else { throw Report.paused("额度快照已过期") }
                try console.uninterrupted()
                return try probe(current,text,usage,console)
            }
            return try await withTaskCancellationHandler(operation:{ try await worker.value }, onCancel:{ worker.cancel() })
        } catch is IdentityMismatch {
            invalidateRegistration()
            return .paused("回查时账号已变化，请重新登记")
        } catch let issue as ThreadScopeError {
            invalidateRegistration()
            candidates = []
            taskStatus = issue.localizedDescription
            return .unknown(issue.localizedDescription)
        } catch is ChangedTurn {
            if enabled && !Task.isCancelled {
                invalidateRegistration()
                candidates = []
                taskStatus = "原回合已失效"
            }
            return .paused("回查时原回合或状态已变化，请重新登记")
        } catch let report as Report { return report }
        catch { return .unknown("预检读取失败") }
    }
}
