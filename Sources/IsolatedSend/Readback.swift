import Foundation
import CodexWire
import ResumeCore

// Only the fixture creates this event. The reader never sends a token in a query.
struct MockEvent: Codable {
    let binding: SubmissionBinding
    let request: UUID
    let successor: UUID
    let clientID: UUID?
    // Captured by the receiving control, independently of the sender's
    // journal. A matching request token alone cannot establish the target.
    let receivingTask: UUID?
    let clicks: Int
    let wasEmpty: Bool?
    // Fixed stand-in for a different submission's client id. Used only in
    // simulated event data so the mismatch assertion is reproducible.
    static let unrelatedClientID = UUID(uuidString: "00000000-0000-4000-8000-0000000000ff")!
    static func url(_ dir: URL) -> URL { dir.appendingPathComponent("mock-event") }

    static func readPage(_ method: String, params: [String:Any]) throws -> [String:Any]? {
        guard let path = ProcessInfo.processInfo.environment["MOCK_RECEIPT_DIR"] else { return nil }
        let directory = URL(fileURLWithPath:path)
        let event = try JSONDecoder().decode(Self.self, from:Data(contentsOf:url(directory)))
        guard event.binding == Fixture.binding, event.clicks == 1 else { return nil }
        let phase = try String(contentsOf:directory.appendingPathComponent("mock-phase"), encoding:.utf8)
        if phase == "timeout" { return nil }
        if phase == "disconnect" { exit(0) }
        if method == "thread/turns/list" {
            guard params["itemsView"] as? String == "notLoaded", params["limit"] as? Int == 2,
                  params["sortDirection"] as? String == "desc" else { exit(4) }
            let old: [String:Any] = ["id":event.binding.interruptedTurn.uuidString,"status":"failed",
                "itemsView":"notLoaded","items":[],"error":["codexErrorInfo":"usageLimitExceeded"]]
            let latest: [String:Any] = ["id":event.successor.uuidString,"itemsView":"notLoaded","items":[],
                "status":phase == "delivered" ? "interrupted" : phase == "failed" ? "failed" : "inProgress",
                "completedAt":NSNull(),"error":phase == "error" ? ["message":"fixture"] as Any : NSNull()]
            return ["data":[latest,old],"itemsRevision":phase,"nextCursor":NSNull()]
        }
        guard params["turnId"] as? String == event.successor.uuidString.lowercased(),
              params["sortDirection"] as? String == "asc" else { exit(4) }
        let text = event.wasEmpty == true ? "继续" : Fixture.draft
        if phase == "missingUser" {
            let entries: [[String: Any]] = [
                ["turnId": event.successor.uuidString,
                 "item": ["id": "fixture-tool", "type": "functionCallOutput", "output": "fixture"] as [String: Any]],
                ["turnId": event.successor.uuidString,
                 "item": ["id": "fixture-reply", "type": "agentMessage", "text": "已开始"] as [String: Any]]
            ]
            return ["data": entries, "nextCursor": NSNull()]
        }
        let message: [String:Any] = [
            "type":"userMessage","id":"fixture-message",
            "clientId":phase == "unrelated" ? Self.unrelatedClientID.uuidString : (event.clientID?.uuidString ?? ""),
            "content":[["type":"text","text":phase == "wrongText" ? text + "!" : text]]
        ]
        return ["data":[["turnId":event.successor.uuidString,"item":message]],"nextCursor":NSNull()]
    }
}

struct Readback {
    let directory: URL
    var journal: SubmissionJournal { SubmissionJournal(directory:directory) }

    // A bounded follow-up only. Later invocations resume the same on-disk attempt.
    func resume() throws -> SubmissionRecord {
        let first = try recover()
        guard [.invocationPossible,.unknown,.submitted].contains(first.stage) else { return first }
        Thread.sleep(forTimeInterval:0.25)
        return try recover()
    }

    func recover(onEvidence: ((TurnEvidence) -> Void)? = nil) throws -> SubmissionRecord {
        let files = try FileManager.default.contentsOfDirectory(at:directory, includingPropertiesForKeys:nil)
            .filter { $0.pathExtension == "json" }
        guard files.count == 1 else { throw Stop("ambiguous record") }
        let binding = try JSONDecoder().decode(SubmissionRecord.self, from:Data(contentsOf:files[0])).binding
        guard binding.desktop == "isolated", binding.user == Fixture.user,
              binding.workspace == Fixture.workspace, binding.interruptedTurn == Fixture.turn,
              let row = try journal.read(binding) else { throw Stop("invalid record") }
        guard [.invocationPossible,.unknown,.submitted,.started].contains(row.stage) else { return row }
        guard let event = try? JSONDecoder().decode(MockEvent.self,from:Data(contentsOf:MockEvent.url(directory))),
              event.binding == binding, event.request == row.token, event.clicks == 1,
              event.receivingTask == binding.task else { return row }
        setenv("ISOLATED_CHAT_ID", binding.task.uuidString, 1)
        setenv("MOCK_RECEIPT_DIR", directory.path, 1)
        defer { unsetenv("MOCK_RECEIPT_DIR") }
        let observation: TurnEvidence
        do {
            let rpc = try RPC(binary:Fixture.executable,timeout:1)
            observation = try rpc.turnEvidence(binding.task)
        } catch {
            print("read-only pending")
            return row
        }
        onEvidence?(observation)
        let expected = event.wasEmpty == true ? "继续" : Fixture.draft
        guard let (successor,receipt) = observation.receipt(for:binding,expectedClientID:event.clientID,
                expectedText:expected,successor:row.successorTurn),
              successor == event.successor else { return row }
        return try journal.reconcile(binding,request:row.token,successor:successor,receipt:receipt)
    }
}
