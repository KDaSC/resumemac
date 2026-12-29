import Foundation
import CodexWire
import ResumeCore

// In-memory editor only. It drives the same SendAdapter dispatch against a
// real SubmissionJournal in a temporary directory; no AX, window, network or
// real account is touched.
private struct FillSnapshot {
    let window: UUID
    let field: UUID
    let text: String
    let revision: String
}

private enum FillMutation {
    case none, replace(String), restoreRevision, marked, attachment, sameTitle, button
}

private final class FillAdapter: SendAdapter {
    typealias State = FillSnapshot
    typealias PressTarget = UUID
    let binding: SubmissionBinding
    let windowID = UUID()
    let fieldID = UUID()
    var text: String
    var revision = 0
    var marked = false
    var attachment = false
    var focused = true
    let title = "隔离发送"
    var chatID: UUID
    var sendID = UUID()
    var writes = 0
    var clicks = 0
    var buttonReads = 0
    var verifyCount = 0
    var injects = 0
    var writesAtInject: Int?
    var failVerifyAt: Int?
    var wrongReadback = false
    var mutation = FillMutation.none
    var journalAtPress: SubmissionJournal?
    var stageAtPress: SubmissionRecord.Stage?
    var onVerify: (() throws -> Void)?
    var onPress: (() throws -> Void)?
    var pressFailure: Error?
    let startedEmpty: Bool

    init(text: String, binding: SubmissionBinding) {
        self.text = text
        self.binding = binding
        self.chatID = binding.task
        self.startedEmpty = text.isEmpty
    }

    func inspect() throws -> FillSnapshot {
        guard title == "隔离发送" else { throw Stop("window") }
        guard chatID == binding.task else { throw Stop("sameTitle") }
        guard focused else { throw Stop("focus") }
        guard !marked, !attachment else { throw Stop("editing") }
        guard text.isEmpty || !text.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty else { throw Stop("spaces") }
        return FillSnapshot(window: windowID, field: fieldID, text: text, revision: "idle-\(revision)")
    }

    func verify() throws {
        verifyCount += 1
        if failVerifyAt == verifyCount { throw Stop("advanced") }
        try onVerify?()
    }

    func stable(_ old: FillSnapshot) throws {
        let current = try inspect()
        guard sameTarget(old, current) else { throw Stop("changed") }
        guard current.text.utf8.elementsEqual(old.text.utf8) else { throw Stop("changed") }
        guard current.revision == old.revision else { throw Stop("revision") }
    }

    func isEmpty(_ snapshot: FillSnapshot) -> Bool { snapshot.text.isEmpty }

    func writeContinue(_ snapshot: FillSnapshot) throws {
        writes += 1
        text = wrongReadback ? "继续!" : "继续"
        revision += 1
    }

    func sameTarget(_ old: FillSnapshot, _ new: FillSnapshot) -> Bool {
        old.window == new.window && old.field == new.field
    }

    func isExactContinue(_ snapshot: FillSnapshot) -> Bool {
        snapshot.text.utf8.elementsEqual("继续".utf8)
    }

    func sendButton(_ snapshot: FillSnapshot) throws -> UUID {
        buttonReads += 1
        return sendID
    }

    func inject(_ snapshot: FillSnapshot) throws {
        injects += 1
        writesAtInject = writes
        switch mutation {
        case .none: break
        case let .replace(next):
            text = next
            revision += 1
        case .restoreRevision:
            let original = text
            text = original + "x"
            revision += 1
            text = original
            revision += 1
        case .marked: marked = true
        case .attachment: attachment = true
        case .sameTitle: chatID = UUID()
        case .button: sendID = UUID()
        }
    }

    func sameButton(_ old: UUID, _ new: UUID) -> Bool { old == new }

    func press(_ button: UUID) {
        if let journal = journalAtPress, let row = try? journal.read(binding) {
            stageAtPress = row.stage
        }
        clicks += 1
        do { try onPress?() }
        catch { pressFailure = error }
    }
}

enum FillChecks {
    static let draft = "  原稿\n\n第二行 e\u{301} 🐈  \n"
    static let newDraft = "新稿 e\u{301}\n\n第三行 🐈\n"

    static func run() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("IsolatedSend-fill-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        var cleaned = false
        defer { if !cleaned { try? FileManager.default.removeItem(at: root) } }
        try checkResumeGap(root)
        try checkContinue(root)
        try checkDraft(root)
        try checkReadback(root)
        try checkVerifyFailure(root)
        let reasons = [
            try checkMutation(root, "armNewMultiline", expected: "changed", expectedText: newDraft,
                              mutation: .replace(newDraft)),
            try checkMutation(root, "armRevisionRestore", expected: "revision", expectedText: "继续",
                              mutation: .restoreRevision),
            try checkMutation(root, "armMarked", expected: "editing", expectedText: "继续",
                              mutation: .marked),
            try checkMutation(root, "armAttachment", expected: "editing", expectedText: "继续",
                              mutation: .attachment),
            try checkMutation(root, "armSameTitle", expected: "sameTitle", expectedText: "继续",
                              mutation: .sameTitle),
            try checkMutation(root, "armButtonChanged", expected: "button", expectedText: "继续",
                              mutation: .button)
        ]
        let expectedReasons: Set<String> = ["changed","revision","editing","sameTitle","button"]
        guard Set(reasons) == expectedReasons else { throw Stop("indistinct reasons") }
        try FileManager.default.removeItem(at: root)
        cleaned = true
        guard !FileManager.default.fileExists(atPath: root.path) else { throw Stop("temp cleanup") }
        print("PASS fill-checks continue/draft/receipt/readback/verify/arm mutations distinctReasons=\(expectedReasons.count) tempCleaned=true")
    }

    private static func checkResumeGap(_ root: URL) throws {
        let keys = ["MOCK_RECEIPT_DIR","FIXTURE_ADVANCED","FIXTURE_RESET","ISOLATED_CHAT_ID"]
        for key in keys { unsetenv(key) }
        defer { for key in keys { unsetenv(key) } }
        let task = UUID()
        setenv("ISOLATED_CHAT_ID", task.uuidString, 1)
        setenv("FIXTURE_ADVANCED", "yes", 1)

        let dir = root.appendingPathComponent("resumeGap")
        let binding = SubmissionBinding(user: Fixture.user, workspace: Fixture.workspace,
                                        desktop: "isolated", task: task, interruptedTurn: Fixture.turn)
        let journal = SubmissionJournal(directory: dir)
        let adapter = FillAdapter(text: "", binding: binding)
        adapter.journalAtPress = journal
        let rpc = try RPC(binary: Fixture.executable, timeout: 3)
        let first = try ResumeWatch.Reading(rpc: rpc, id: task)
        let watch = try ResumeWatch(id: task, initial: first)
        guard first.usage.account.userID == binding.user,
              first.usage.account.selectedID == binding.workspace,
              UUID(uuidString: watch.job.turn) == binding.interruptedTurn,
              watch.due == nil else { throw Stop("resume fixture baseline") }
        var refreshes = 0
        var reservedAtDiscovery = false
        adapter.onVerify = {
            refreshes += 1
            do { _ = try watch.refresh(rpc: rpc) }
            catch ResumeWatch.Stop.interruption {
                if let row = try journal.read(binding), row.stage == .reserved, row.attempt == 1 {
                    reservedAtDiscovery = true
                }
                throw ResumeWatch.Stop.interruption
            }
        }
        do {
            try adapter.dispatch(journal: journal, binding: binding)
            throw Stop("resume gap no interruption")
        } catch ResumeWatch.Stop.interruption {
        } catch {
            throw error
        }
        guard adapter.writes == 0 else {
            throw Stop("resume gap writes=\(adapter.writes) reason=interruption")
        }
        guard adapter.clicks == 0, adapter.buttonReads == 0, adapter.injects == 0,
              adapter.text.isEmpty, adapter.verifyCount == 2, refreshes == 2,
              reservedAtDiscovery else { throw Stop("resume gap safety") }
        guard let row = try journal.read(binding), row.stage == .notSubmitted,
              row.attempt == 1, row.canRetry else { throw Stop("resume gap record") }
        let reopened = SubmissionJournal(directory: dir)
        try expect("resume gap duplicate", "duplicate") {
            try adapter.dispatch(journal: reopened, binding: binding)
        }
        let after = try reopened.read(binding)
        guard adapter.writes == 0, adapter.clicks == 0, adapter.buttonReads == 0,
              adapter.verifyCount == 2, refreshes == 2,
              after?.stage == .notSubmitted, after?.attempt == 1,
              after?.token == row.token else { throw Stop("resume gap duplicate state") }
        print("PASS resumeGap reads=3 interruption=fixture reservedAtDiscovery=true writes=0 clicks=0 buttonReads=0 stage=notSubmitted duplicate=blocked")

        let (_, editBinding, editJournal, edit) = setup(root, "resumeGapEdit", "")
        var editCalls = 0
        var reservedAtEdit = false
        defer { edit.onVerify = nil }
        edit.onVerify = {
            editCalls += 1
            if editCalls == 2 {
                if let row = try? editJournal.read(editBinding), row.stage == .reserved {
                    reservedAtEdit = true
                }
                edit.text = newDraft
                edit.revision += 1
            }
        }
        try expect("resume gap edit", "changed") {
            try edit.dispatch(journal: editJournal, binding: editBinding)
        }
        let editRow = try editJournal.read(editBinding)
        guard edit.writes == 0, edit.clicks == 0, edit.buttonReads == 0, edit.injects == 0,
              edit.verifyCount == 2, editCalls == 2, reservedAtEdit,
              edit.text.utf8.elementsEqual(newDraft.utf8),
              editRow?.stage == .notSubmitted, editRow?.attempt == 1,
              editRow?.canRetry == true else { throw Stop("resume gap edit state") }
        print("PASS resumeGapEdit inputExactUTF8=true writes=0 clicks=0 buttonReads=0 stage=notSubmitted")

        let timeout: Error
        do {
            _ = try rpc.call("account/read", ["refreshToken": false], timeout: 0)
            throw Stop("timeout fixture")
        } catch let error as WireTimeout {
            timeout = error
        }
        func checkExtraError(_ name: String, _ thrown: Error,
                             _ matches: (Error) -> Bool) throws {
            let (_, errorBinding, errorJournal, errorAdapter) = setup(root, "resumeGap-" + name, "")
            var calls = 0
            errorAdapter.onVerify = {
                calls += 1
                if calls == 2 { throw thrown }
            }
            do {
                try errorAdapter.dispatch(journal: errorJournal, binding: errorBinding)
                throw Stop("resume gap \(name) no failure")
            } catch let error where matches(error) {
            } catch {
                throw error
            }
            let errorRow = try errorJournal.read(errorBinding)
            guard errorAdapter.writes == 0, errorAdapter.clicks == 0,
                  errorAdapter.buttonReads == 0, errorAdapter.injects == 0,
                  errorAdapter.verifyCount == 2, calls == 2, errorAdapter.text.isEmpty,
                  errorRow?.stage == .notSubmitted, errorRow?.attempt == 1,
                  errorRow?.canRetry == true else { throw Stop("resume gap \(name) state") }
        }
        try checkExtraError("account", ResumeWatch.Stop.identity) { error in
            guard let stop = error as? ResumeWatch.Stop else { return false }
            if case .identity = stop { return true }
            return false
        }
        try checkExtraError("quota", ResumeWatch.Stop.restricted) { error in
            guard let stop = error as? ResumeWatch.Stop else { return false }
            if case .restricted = stop { return true }
            return false
        }
        try checkExtraError("timeout", timeout) { $0 is WireTimeout }
        print("PASS resumeGapErrors account=true quota=true timeout=true writes=0 clicks=0 buttonReads=0 notSubmitted=true")
    }

    private static func setup(_ root: URL, _ name: String, _ text: String) -> (URL, SubmissionBinding, SubmissionJournal, FillAdapter) {
        let dir = root.appendingPathComponent(name)
        let binding = SubmissionBinding(user: "fill@example.invalid", workspace: "fill",
                                        desktop: "simulated", task: UUID(), interruptedTurn: UUID())
        let journal = SubmissionJournal(directory: dir)
        let adapter = FillAdapter(text: text, binding: binding)
        adapter.journalAtPress = journal
        return (dir, binding, journal, adapter)
    }

    static func expect(_ name: String, _ expected: String, _ body: () throws -> Void) throws {
        do {
            try body()
        } catch let reason as Stop {
            guard reason.description == expected else { throw Stop("\(name): \(reason.description)") }
            return
        } catch {
            throw error
        }
        throw Stop("\(name): expected \(expected)")
    }

    static func checkContinue(_ root: URL) throws {
        let (_, binding, journal, a) = setup(root, "continue", "")
        try a.dispatch(journal: journal, binding: binding)
        let row = try journal.read(binding)
        guard a.clicks == 1, a.writes == 1, a.injects == 1, a.stageAtPress == .invocationPossible,
              a.buttonReads == 2, a.verifyCount == 4,
              a.text.utf8.elementsEqual("继续".utf8),
              row?.stage == .unknown, row?.attempt == 1 else { throw Stop("continue result") }
        try expect("continue retry", "duplicate") { try a.dispatch(journal: journal, binding: binding) }
        let after = try journal.read(binding)
        guard a.clicks == 1, a.writes == 1, a.verifyCount == 4, after?.stage == .unknown,
              a.text.utf8.elementsEqual("继续".utf8) else { throw Stop("continue duplicate") }
        print("PASS fillContinue clicks=1 writes=1 verify=4 receipt=unknown retry=blocked inputExactUTF8=true")
    }

    static func checkDraft(_ root: URL) throws {
        let (_, binding, journal, a) = setup(root, "draft", draft)
        try a.dispatch(journal: journal, binding: binding)
        let row = try journal.read(binding)
        guard a.clicks == 1, a.writes == 0, a.injects == 1, a.stageAtPress == .invocationPossible,
              a.verifyCount == 3,
              a.text.utf8.elementsEqual(draft.utf8),
              row?.stage == .unknown, row?.attempt == 1 else { throw Stop("draft result") }
        try expect("draft retry", "duplicate") { try a.dispatch(journal: journal, binding: binding) }
        let after = try journal.read(binding)
        guard a.clicks == 1, a.writes == 0, after?.stage == .unknown,
              a.text.utf8.elementsEqual(draft.utf8) else { throw Stop("draft duplicate") }
        print("PASS fillDraft clicks=1 writes=0 receipt=unknown retry=blocked inputExactUTF8=true")
    }

    static func checkReadback(_ root: URL) throws {
        let (_, binding, journal, a) = setup(root, "readback", "")
        a.wrongReadback = true
        try expect("readback", "readback") { try a.dispatch(journal: journal, binding: binding) }
        let row = try journal.read(binding)
        guard a.clicks == 0, a.writes == 1, a.injects == 0, a.writesAtInject == nil,
              a.buttonReads == 0, a.verifyCount == 2,
              row?.stage == .notSubmitted, row?.attempt == 1, row?.canRetry == true else {
            throw Stop("readback state")
        }
        print("PASS preArmReadback reason=readback clicks=0 writes=1 verify=2 stage=notSubmitted")
    }

    static func checkVerifyFailure(_ root: URL) throws {
        let (_, binding, journal, a) = setup(root, "verify", draft)
        a.failVerifyAt = 2
        try expect("verify failure", "advanced") { try a.dispatch(journal: journal, binding: binding) }
        let row = try journal.read(binding)
        guard a.clicks == 0, a.writes == 0, a.injects == 0, a.writesAtInject == nil,
              a.buttonReads == 1, a.verifyCount == 2,
              a.text.utf8.elementsEqual(draft.utf8),
              row?.stage == .notSubmitted, row?.attempt == 1, row?.canRetry == true else {
            throw Stop("verify state")
        }
        print("PASS preArmVerify reason=advanced clicks=0 writes=0 stage=notSubmitted")
    }

    private static func checkMutation(_ root: URL, _ name: String, expected: String,
                                      expectedText: String, mutation: FillMutation) throws -> String {
        let (_, binding, journal, a) = setup(root, name, "")
        a.mutation = mutation
        try expect(name, expected) { try a.dispatch(journal: journal, binding: binding) }
        let row = try journal.read(binding)
        guard a.clicks == 0, a.injects == 1, a.writes == 1, a.writesAtInject == 1,
              a.writes == a.writesAtInject, a.buttonReads == 2, a.verifyCount == 4,
              a.stageAtPress == nil, a.text.utf8.elementsEqual(expectedText.utf8),
              row?.stage == .notSubmitted, row?.attempt == 1, row?.canRetry == true else {
            throw Stop(name + " state")
        }
        print("PASS \(name) reason=\(expected) clicks=0 postArmWrites=0 verify=4 stage=notSubmitted inputExactUTF8=true")
        return expected
    }

    static func runTimedHeadless() throws {
        for key in ["MOCK_RECEIPT_DIR","FIXTURE_ADVANCED","FIXTURE_RESET","ISOLATED_CHAT_ID"] { unsetenv(key) }
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("IsolatedSend-timed-headless-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        var cleaned = false
        defer {
            for key in ["MOCK_RECEIPT_DIR","FIXTURE_ADVANCED","FIXTURE_RESET","ISOLATED_CHAT_ID"] { unsetenv(key) }
            if !cleaned { try? FileManager.default.removeItem(at: root) }
        }
        let attrs = try FileManager.default.attributesOfItem(atPath: root.path)
        guard (attrs[.posixPermissions] as? NSNumber)?.intValue == 0o700 else { throw Stop("temp permissions") }
        let task = UUID()
        setenv("ISOLATED_CHAT_ID", task.uuidString, 1)
        let resetAt = Date().timeIntervalSince1970 + 3
        setenv("FIXTURE_RESET", String(resetAt), 1)
        let binding = SubmissionBinding(user: Fixture.user, workspace: Fixture.workspace,
                                        desktop: "isolated", task: task, interruptedTurn: Fixture.turn)
        let rpc = try RPC(binary: Fixture.executable, timeout: 3)
        let first = try ResumeWatch.Reading(rpc: rpc, id: task)
        let watch = try ResumeWatch(id: task, initial: first)
        guard first.usage.account.userID == binding.user,
              first.usage.account.selectedID == binding.workspace,
              UUID(uuidString: watch.job.turn) == binding.interruptedTurn,
              let due = watch.due else { throw Stop("fixture baseline") }
        let resets = first.usage.exhausted
        guard resets.count == 2, let lastReset = resets.compactMap({ $0 }).max(),
              abs(lastReset.timeIntervalSince1970 - resetAt) < 0.001,
              due == lastReset.addingTimeInterval(60) else { throw Stop("wrong deadline") }
        print("blocked=2 delayAfterLastReset=60 waiting=true")
        fflush(stdout)
        try watch.waitUntilDue()
        let recheckAt = Date()
        let elapsed = recheckAt.timeIntervalSince(lastReset)
        guard elapsed >= 60 else { throw Stop("early recheck") }
        let sample = try watch.refresh(rpc: rpc)
        guard sample.usage.sampledAt >= due, sample.job.matches(watch.job),
              sample.usage.account == watch.account else { throw Stop("recheck mismatch") }
        print("recheckedAfterLastResetSeconds=\(elapsed) sameAccountWorkspace=true sameTurn=true")
        fflush(stdout)

        let journal = SubmissionJournal(directory: root)
        let adapter = FillAdapter(text: "", binding: binding)
        adapter.journalAtPress = journal
        var refreshCount = 0
        adapter.onVerify = {
            _ = try watch.refresh(rpc: rpc)
            refreshCount += 1
        }
        var event: MockEvent?
        adapter.onPress = { [weak adapter] in
            guard let adapter else { throw Stop("press state") }
            let receivedTask = adapter.chatID
            let content = adapter.text
            guard adapter.clicks == 1, let row = try journal.read(binding),
                  row.stage == .invocationPossible, row.attempt == 1,
                  receivedTask == binding.task else { throw Stop("press state") }
            guard adapter.startedEmpty, content.utf8.elementsEqual("继续".utf8) else { throw Stop("press content") }
            let next = MockEvent(binding: row.binding, request: row.token, successor: UUID(),
                                 clientID: UUID(), receivingTask: receivedTask,
                                 clicks: adapter.clicks, wasEmpty: adapter.startedEmpty)
            try JSONEncoder().encode(next).write(to: MockEvent.url(root), options: .atomic)
            event = next
        }
        try adapter.dispatch(journal: journal, binding: binding)
        if let failure = adapter.pressFailure { throw failure }
        guard let written = event else { throw Stop("missing event") }
        let armed = try journal.read(binding)
        guard adapter.writes == 1, adapter.clicks == 1, adapter.injects == 1,
              adapter.verifyCount == 4, refreshCount == 4,
              adapter.stageAtPress == .invocationPossible,
              adapter.text.utf8.elementsEqual("继续".utf8),
              armed?.stage == .unknown, armed?.attempt == 1, armed?.token == written.request,
              written.clicks == 1, written.receivingTask == binding.task,
              written.clientID != nil, written.successor != binding.interruptedTurn else { throw Stop("headless fill") }
        print("PASS headlessFill fill=continue clicks=1 writes=1 attempt=1 verifyRefresh=4 stage=unknown")
        fflush(stdout)

        let expectedText = "继续"
        guard let requestClientID = written.clientID,
              requestClientID != MockEvent.unrelatedClientID else { throw Stop("client identity") }

        func requireReceipt(_ evidence: TurnEvidence, client: UUID,
                            _ expectedReceipt: SubmissionJournal.Receipt?) throws {
            let found = evidence.receipt(for: binding, expectedClientID: client,
                                         expectedText: expectedText, successor: nil)
            if let expectedReceipt {
                guard let found, found.0 == written.successor,
                      found.1 == expectedReceipt else { throw Stop("receipt mismatch") }
            } else {
                guard found == nil else { throw Stop("receipt not nil") }
            }
        }

        func recoverStep(_ label: String, _ phase: String?, _ expected: SubmissionRecord.Stage,
                         observations: Int, verify: ((TurnEvidence) throws -> Void)? = nil) throws {
            let phaseURL = root.appendingPathComponent("mock-phase")
            if let phase { try phase.write(to: phaseURL, atomically: true, encoding: .utf8) }
            else { try? FileManager.default.removeItem(at: phaseURL) }
            var seen: [TurnEvidence] = []
            let recovered: SubmissionRecord
            if label == "noReceipt" {
                let eventURL = MockEvent.url(root)
                let original = try Data(contentsOf: eventURL)
                try FileManager.default.removeItem(at: eventURL)
                do {
                    recovered = try Readback(directory: root).recover(onEvidence: { seen.append($0) })
                    try original.write(to: eventURL, options: .atomic)
                } catch {
                    try? original.write(to: eventURL, options: .atomic)
                    throw error
                }
                guard try Data(contentsOf: eventURL) == original else {
                    throw Stop("\(label): event restore")
                }
            } else {
                recovered = try Readback(directory: root).recover(onEvidence: { seen.append($0) })
            }
            guard seen.count == observations else {
                throw Stop("\(label): observed \(seen.count)")
            }
            for evidence in seen { try verify?(evidence) }
            guard recovered.stage == expected, recovered.attempt == 1,
                  recovered.token == written.request,
                  recovered.successorTurn == (expected == .unknown ? nil : written.successor) else {
                throw Stop("\(label): stage")
            }
            let reopened = SubmissionJournal(directory: root)
            try expect("\(label) duplicate", "duplicate") {
                try adapter.dispatch(journal: reopened, binding: binding)
            }
            let after = try reopened.read(binding)
            guard adapter.writes == 1, adapter.clicks == 1,
                  adapter.verifyCount == 4, refreshCount == 4,
                  after?.stage == expected, after?.attempt == 1,
                  after?.token == written.request,
                  after?.successorTurn == (expected == .unknown ? nil : written.successor) else {
                throw Stop("\(label): duplicate state")
            }
            print("PASS recover \(label) stage=\(recovered.stage.rawValue) observed=\(!seen.isEmpty) attempt=1 writes=1 clicks=1 verifyRefresh=4 duplicate=blocked")
            fflush(stdout)
        }
        try recoverStep("noReceipt", "started", .unknown, observations: 0)
        try recoverStep("disconnect", "disconnect", .unknown, observations: 0)
        try recoverStep("missingUserMessage", "missingUser", .unknown, observations: 1) { evidence in
            try requireReceipt(evidence, client: requestClientID, nil)
        }
        try recoverStep("sameTextDifferentClient", "unrelated", .unknown, observations: 1) { evidence in
            try requireReceipt(evidence, client: requestClientID, nil)
            let alternate = evidence.receipt(for: binding, expectedClientID: MockEvent.unrelatedClientID,
                                             expectedText: expectedText, successor: nil)
            guard let alternate, alternate.0 == written.successor,
                  alternate.1 == .started else { throw Stop("unrelated mock receipt") }
        }
        try recoverStep("delivered", "delivered", .submitted, observations: 1) { evidence in
            try requireReceipt(evidence, client: requestClientID, .delivered)
        }
        try recoverStep("started", "started", .started, observations: 1) { evidence in
            try requireReceipt(evidence, client: requestClientID, .started)
        }
        try recoverStep("recheckStarted", "started", .started, observations: 1) { evidence in
            try requireReceipt(evidence, client: requestClientID, .started)
        }
        try recoverStep("sameSuccessorError", "error", .failed, observations: 1) { evidence in
            try requireReceipt(evidence, client: requestClientID, .failed)
        }
        try recoverStep("reopenFailed", "error", .failed, observations: 0)

        try FileManager.default.removeItem(at: root)
        cleaned = true
        guard !FileManager.default.fileExists(atPath: root.path) else { throw Stop("temp cleanup") }
        print("PASS timed-headless resetDelaySeconds=\(elapsed) verifyRefresh=4 fills=1 attempts=1 duplicate=blocked tempCleaned=true")
    }
}
