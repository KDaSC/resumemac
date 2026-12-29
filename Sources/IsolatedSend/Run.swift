import AppKit
import ResumeCore

@main enum Run {
    @MainActor static func main() {
        let args = CommandLine.arguments
        do {
            switch args.dropFirst().first {
            case "app-server": try Fixture.server()
            case "race" where args.count == 2:
                guard AXIsProcessTrusted() else { throw Stop("AX unavailable") }
                let dir = try receiptRoot(UUID().uuidString).appendingPathComponent("lateSwitch")
                let lab = try Sandbox(mode:"lateSwitch",directory:dir)
                defer { lab.close() }
                try lab.ready()
                try lab.attempt()
                Thread.sleep(forTimeInterval:0.25)
                try "started".write(to:dir.appendingPathComponent("mock-phase"),atomically:true,encoding:.utf8)
                let event = try JSONDecoder().decode(MockEvent.self,from:Data(contentsOf:MockEvent.url(dir)))
                guard let receiver = event.receivingTask, receiver != event.binding.task, event.clicks == 1,
                      event.request == (try lab.record()?.token), event.clientID != nil, try lab.windowMatchesTask(),
                      try lab.title() == "lateSwitch=true clicks=1 targetMatches=false",
                      try Readback(directory:dir).recover().stage == .unknown else { throw Stop("race not observed") }
                do { try lab.attempt(); throw Stop("retried") }
                catch let reason as Stop where reason.description == "duplicate" {}
                print("GAP afterFinalCheck=true handlerEntered=1 targetMatches=false restored=true receipt=unknown retries=0")
            case "timed" where args.count == 2 || (args.count == 3 && args[2] == "draft"):
                guard AXIsProcessTrusted() else { throw Stop("AX unavailable") }
                let hasDraft = args.count == 3
                let dir = try receiptRoot(UUID().uuidString).appendingPathComponent(hasDraft ? "timed-draft" : "timed")
                try FileManager.default.createDirectory(at:dir,withIntermediateDirectories:true,attributes:[.posixPermissions:0o700])
                try "started".write(to:dir.appendingPathComponent("mock-phase"),atomically:true,encoding:.utf8)
                try run(hasDraft ? "receipt" : "empty",dir,timed:true)
                try checkReceipt(dir,.started)
                let proof = try Readback(directory:dir).recover()
                guard proof.stage == .started, proof.attempt == 1, !proof.canRetry else { throw Stop("unstable receipt") }
                print("input=\(hasDraft ? "originalDraft" : "continue") exactUTF8=true attempts=1 receiverMatched=true started=true")
            case "window" where args.count == 5:
                let app = NSApplication.shared
                app.setActivationPolicy(.regular)
                let chat = Chat(mode:args[2], title:args[3], directory:URL(fileURLWithPath:args[4]))
                withExtendedLifetime(chat) { app.run() }
            case "receipts" where args.count == 3:
                guard AXIsProcessTrusted() else { throw Stop("AX unavailable") }
                let root = try receiptRoot(args[2])
                guard !FileManager.default.fileExists(atPath:root.path) else { throw Stop("existing run: use recover") }
                for phase in ["delivered","failed","unrelated","timeout","wrongText","error","lateFailure"] {
                    let dir = root.appendingPathComponent(phase)
                    try FileManager.default.createDirectory(at:dir,withIntermediateDirectories:true,
                                                           attributes:[.posixPermissions:0o700])
                    try phase.write(to:dir.appendingPathComponent("mock-phase"),atomically:true,encoding:.utf8)
                    try run("receipt",dir)
                    let expected: SubmissionRecord.Stage
                    switch phase {
                    case "failed","error": expected = .failed
                    case "delivered": expected = .submitted
                    case "lateFailure": expected = .started
                    default: expected = .unknown
                    }
                    try checkReceipt(dir, expected)
                    if phase == "delivered" {
                        try "started".write(to:dir.appendingPathComponent("mock-phase"),atomically:true,encoding:.utf8)
                        try checkReceipt(dir,.started)
                    }
                }
            case "recover" where args.count == 3:
                let root = try receiptRoot(args[2])
                let names = try FileManager.default.contentsOfDirectory(atPath:root.path)
                for name in names.sorted() {
                    let dir = root.appendingPathComponent(name)
                    let files = try FileManager.default.contentsOfDirectory(atPath:dir.path)
                    guard files.contains(where: { $0.hasSuffix(".json") }) else { continue }
                    let row = try Readback(directory:dir).resume()
                    print("\(name) \(row.stage.rawValue) attempts=\(row.attempt)")
                }
            case "fill-checks" where args.count == 2:
                try FillChecks.run()
            case "timed-headless" where args.count == 2:
                try FillChecks.runTimedHeadless()
            case "test":
                guard AXIsProcessTrusted() else { throw Stop("AX unavailable") }
                let root = FileManager.default.homeDirectoryForCurrentUser
                    .appendingPathComponent("Library/Application Support/ResumeMacLab0411/" + UUID().uuidString)
                print(root.path)
                for mode in ["draft","empty","changed","editing","marked","attachment","spaces","focus","window","sameTitle","advanced"] {
                    try run(mode, root.appendingPathComponent(mode))
                }
            default: throw Stop("usage: IsolatedSend fill-checks | timed-headless | test | timed [draft] | race | receipts RUN_UUID | recover RUN_UUID")
            }
        } catch {
            fputs("FAIL \(error)\n",stderr)
            exit(1)
        }
    }

    static func receiptRoot(_ raw: String) throws -> URL {
        guard let id = UUID(uuidString:raw) else { throw Stop("invalid run") }
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/ResumeMacLab0411/" + id.uuidString)
    }

    static func checkReceipt(_ dir: URL, _ expected: SubmissionRecord.Stage) throws {
        let row = try Readback(directory:dir).recover()
        let event = try JSONDecoder().decode(MockEvent.self, from:Data(contentsOf:MockEvent.url(dir)))
        guard row.stage == expected, row.attempt == 1, event.clicks == 1,
              row.token == event.request, row.binding == event.binding,
              row.successorTurn == (expected == .unknown ? nil : event.successor) else { throw Stop("receipt mismatch") }
        print("PASS \(dir.lastPathComponent) -> \(row.stage.rawValue)")
    }

    static func run(_ mode: String, _ directory: URL, timed:Bool = false) throws {
        let lab = try Sandbox(mode:mode,directory:directory,timed:timed)
        defer { lab.close() }
        try lab.ready()
        let click = ["draft","empty","receipt"].contains(mode)
        do {
            try lab.attempt()
            if !click { throw Stop("unexpected click") }
        } catch let reason as Stop {
            let expected = ["marked","attachment"].contains(mode) ? "editing" : mode
            guard !click, reason.description == expected else { throw Stop(mode + ": " + reason.description) }
        }
        Thread.sleep(forTimeInterval:0.25)
        let stage = try lab.record()?.stage
        if click {
            guard stage == .unknown else { throw Stop("unknown missing") }
            do { try lab.attempt(); throw Stop("retried") }
            catch let reason as Stop where reason.description == "duplicate" {}
            guard try lab.title() == "armed=true untouched=true clicks=1 exact=true" else { throw Stop("click mismatch") }
        } else {
            guard !(try lab.title()).contains("clicks="),
                  stage == (["editing","marked","attachment","spaces"].contains(mode) ? nil : .notSubmitted) else { throw Stop("unsafe") }
        }
        print("PASS \(mode) clicks=\(click ? 1 : 0) stage=\(stage?.rawValue ?? "none")")
    }
}
