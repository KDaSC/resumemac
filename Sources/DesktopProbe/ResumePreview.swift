import AppKit
import CodexWire

/// Inspect only current window metadata. Never open a menu, read the pasteboard,
/// or read AXValue from a composer whose identity is unproven.
package enum ResumePreview {
    package static func run(id: UUID, wait: Bool) throws -> String {
        let initial = try ResumeWatch.Reading(rpc: RPC(), id: id)
        let watch = try ResumeWatch(id: id, initial: initial)
        print("quotaInterruption=true accountScope=matched windows=2 waiting=\(watch.due != nil)")
        if let due = watch.due {
            print("recheckAt=\(ISO8601DateFormatter().string(from: due))")
        }
        print(initialTrace(usage: initial.usage, due: watch.due))
        fflush(stdout)
        if watch.due != nil {
            guard wait else { return "仅预演 · 等待最晚重置后 60 秒复查" }
            try watch.waitUntilDue()
        }
        return try inspect(watch,console:ConsoleGuard(),trace:true).message
    }

    static func traceTime(_ date: Date) -> String {
        let interval = date.timeIntervalSince1970
        let minimum: TimeInterval = -62_135_596_800
        let maximum: TimeInterval = 253_402_300_799
        guard interval.isFinite, interval >= minimum, interval < maximum + 1 else {
            return "unknown"
        }
        let whole = floor(interval)
        let micros = Int(((interval - whole) * 1_000_000).rounded())
        var seconds = Int(whole)
        var fraction = micros
        if fraction == 1_000_000 {
            seconds += 1
            fraction = 0
        }
        guard TimeInterval(seconds) >= minimum, TimeInterval(seconds) <= maximum else {
            return "unknown"
        }
        let base = ISO8601DateFormatter().string(from: Date(timeIntervalSince1970: TimeInterval(seconds)))
        guard !base.isEmpty else { return "unknown" }
        return String(base.dropLast()) + "." +
            String(format: "%06d", locale: Locale(identifier: "en_US_POSIX"), arguments: [fraction]) + "Z"
    }

    private static func traceSeconds(_ value: TimeInterval) -> String {
        guard value.isFinite else { return "unknown" }
        return String(format: "%.6f", locale: Locale(identifier: "en_US_POSIX"), arguments: [value])
    }

    static func initialTrace(usage: Usage, due: Date?) -> String {
        let blocked = usage.windows.filter { $0.used >= 100 }.sorted { $0.period < $1.period }
        var fields = ["initialSampledAt=\(traceTime(usage.sampledAt))",
                      "blockedWindows=\(blocked.count)"]
        guard !blocked.isEmpty else {
            fields += ["naturalReset=notObserved", "due=none"]
            return fields.joined(separator: " ")
        }
        for window in blocked {
            fields.append("blocked\(window.period)Reset=\(window.reset.map(traceTime) ?? "none")")
        }
        let latest = blocked.compactMap(\.reset).max()
        fields.append("latestReset=\(latest.map(traceTime) ?? "none")")
        fields.append("due=\(due.map(traceTime) ?? "none")")
        return fields.joined(separator: " ")
    }

    static func recheckTrace(sampledAt: Date, due: Date?) -> String {
        guard let due else {
            return "recheckSampledAt=\(traceTime(sampledAt)) naturalReset=notObserved due=none"
        }
        let reached = sampledAt >= due
        let delta = sampledAt.timeIntervalSince(due)
        return "recheckSampledAt=\(traceTime(sampledAt)) " +
            "recheckAfterDueSeconds=\(traceSeconds(delta)) dueReached=\(reached) " +
            (reached ? "postResetRecheck=verified" : "naturalReset=notObserved")
    }

    package static func inspect(_ watch:ResumeWatch, console:ConsoleGuard, trace:Bool = false) throws -> Report {
        let id = watch.job.id
        let rpc = try RPC()
        let fresh = try watch.refresh(rpc: rpc)
        if trace {
            print("sameInterruption=true allowance=true dueRecheck=\(watch.due != nil)")
            print(recheckTrace(sampledAt: fresh.usage.sampledAt, due: watch.due))
        }
        if let stop = Preflight.initialStop(console) { throw stop }
        guard !watch.job.title.isEmpty, watch.job.title != "指定任务" else {
            throw Report.unknown("无法核对原聊天标题")
        }
        let desktop = try Desktop(Binding(id:id,marker:""), name:watch.job.title, console:console, readOnly:true, diagnostic49173:true)
        let controls = try Probe.waitForBody(retry:true, sample:desktop.checkedControls)
        let events = try EditorEventGuard(pid:desktop.pid, field:controls.field, context:controls)
        defer { events.close() }
        let first = DesktopSignals.location(desktop,controls)
        guard let source = Activity().source else { throw Report.unknown("输入源不可读") }
        let diagnosticBuild = desktop.diagnosticBuild
        let firstSample: DesktopSignals.Sample?
        if diagnosticBuild != nil {
            let sample = try DesktopSignals.Sample(desktop, controls, target: id)
            guard sample.focused == true else { throw Report.paused("桌面焦点未确认") }
            guard sample.summary.elementBusy == false else { throw Report.paused("编辑区忙碌或忙碌状态未知") }
            guard sample.source == source else { throw Report.paused("输入源变化") }
            firstSample = sample
        } else {
            firstSample = nil
        }
        try events.verify()
        let boundary = try desktop.composerBoundary(controls.field)
        let baseline = try desktop.editorPreflight(controls.field,source:source,allowMultipleParagraphs:true)
        Thread.sleep(forTimeInterval:0.4)
        let latest = try watch.refresh(rpc:rpc)
        try desktop.verify(controls.field)
        guard first == DesktopSignals.location(desktop,controls), Activity().source == source,
              try desktop.editorPreflight(controls.field,source:source,allowMultipleParagraphs:true) == baseline else {
            throw Report.paused("页面或编辑区信号变化")
        }
        try events.verify()
        try desktop.verify(controls.field)
        guard try boundary.matches(desktop.composerBoundary(controls.field),equal:{ CFEqual($0,$1) }),
              first == DesktopSignals.location(desktop,controls), Activity().source == source else {
            throw Report.paused("页面、输入源或输入区外围控件变化")
        }
        if let firstSample {
            let latestSample = try DesktopSignals.Sample(desktop, controls, target: id)
            guard latestSample == firstSample, latestSample.summary.elementBusy == false else {
                throw Report.paused("桌面诊断信号变化或忙碌")
            }
        }
        try console.uninterrupted()
        try watch.verify(fresh)
        try watch.verify(latest)
        try events.verifyNow()
        if let diagnosticBuild {
            guard let firstSample else { throw Report.paused("桌面诊断采样缺失") }
            return DesktopSignals.diagnosticReport(build: diagnosticBuild,
                                                   sample: firstSample.summary,
                                                   target: id,
                                                   structure: baseline.structure,
                                                   explicitNoMark: baseline.explicitNoMark)
        }
        let hint = first.contains("codex://threads/" + id.uuidString.lowercased())
        let identity = hint ? "仅见页面链接线索" : "缺少当前聊天编号"
        let composition = baseline.explicitNoMark ? "" : "、组字"
        let layout = baseline.structure == .multiple ? "检测到多个段落，" : ""
        return .paused(layout + identity + "，桌面账号" + composition + "和附件状态未确认")
    }
}
