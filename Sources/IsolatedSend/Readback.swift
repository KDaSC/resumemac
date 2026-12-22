import Foundation
import CodexWire
import ResumeCore

// Only the fixture creates this event. The reader never sends a token in a query.
struct MockEvent: Codable {
    let binding: SubmissionBinding
    let request: UUID
    let successor: UUID
    let clicks: Int
    static func url(_ dir: URL) -> URL { dir.appendingPathComponent("mock-event") }

    static func append(to turns: inout [[String:Any]]) throws -> Bool {
        guard let path = ProcessInfo.processInfo.environment["MOCK_RECEIPT_DIR"] else { return true }
        let directory = URL(fileURLWithPath:path)
        guard let bytes = try? Data(contentsOf:url(directory)) else { return true }
        let event = try JSONDecoder().decode(Self.self, from:bytes)
        guard event.binding == Fixture.binding, event.clicks == 1 else { return true }
        let phase = try String(contentsOf:directory.appendingPathComponent("mock-phase"), encoding:.utf8)
        if phase == "timeout" { return false }
        if phase == "disconnect" { exit(0) }
        let token = phase == "unrelated" ? UUID() : event.request
        let message: [String:Any] = [
            "type":"userMessage", "requestId":token.uuidString,
            "content":[["type":"text","text":Fixture.draft]]
        ]
        turns.append(["id":event.successor.uuidString,
                      "sourceTurnId":event.binding.interruptedTurn.uuidString,
                      "status":phase == "unrelated" ? "started" : phase,
                      "items":[message]])
        return true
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

    func recover() throws -> SubmissionRecord {
        let files = try FileManager.default.contentsOfDirectory(at:directory, includingPropertiesForKeys:nil)
            .filter { $0.pathExtension == "json" }
        guard files.count == 1 else { throw Stop("ambiguous record") }
        let binding = try JSONDecoder().decode(SubmissionRecord.self, from:Data(contentsOf:files[0])).binding
        guard binding.desktop == "isolated", binding.user == Fixture.user,
              binding.workspace == Fixture.workspace, binding.interruptedTurn == Fixture.turn,
              let row = try journal.read(binding) else { throw Stop("invalid record") }
        guard [.invocationPossible,.unknown,.submitted].contains(row.stage) else { return row }
        setenv("ISOLATED_CHAT_ID", binding.task.uuidString, 1)
        setenv("MOCK_RECEIPT_DIR", directory.path, 1)
        defer { unsetenv("MOCK_RECEIPT_DIR") }
        let thread: [String:Any]
        do {
            let rpc = try RPC(binary:Fixture.executable, timeout:2)
            guard let account = try rpc.account(),
                  account.userID == binding.user, account.selectedID == binding.workspace else { return row }
            thread = try rpc.thread(binding.task, timeout:0.5)
            guard try rpc.account() == account else { return row }
        } catch {
            print("read-only pending: \(error.localizedDescription)")
            return row
        }
        guard let turns = thread["turns"] as? [[String:Any]],
              let index = turns.firstIndex(where: { $0["id"] as? String == binding.interruptedTurn.uuidString }),
              turns.indices.contains(index + 1),
              turns[index]["status"] as? String == "failed",
              (turns[index]["error"] as? [String:Any])?["codexErrorInfo"] as? String == "usageLimitExceeded"
        else { return row }
        let ids = turns.compactMap { ($0["id"] as? String).flatMap(UUID.init(uuidString:)) }
        guard Set(ids).count == turns.count else { return row }
        let next = turns[index + 1]
        let messages = (next["items"] as? [[String:Any]] ?? []).filter { $0["type"] as? String == "userMessage" }
        guard next["sourceTurnId"] as? String == binding.interruptedTurn.uuidString,
              let id = next["id"] as? String, let successor = UUID(uuidString:id),
              successor != binding.interruptedTurn,
              row.successorTurn == nil || row.successorTurn == successor,
              messages.count == 1, messages[0]["requestId"] as? String == row.token.uuidString,
              let state = next["status"] as? String,
              let receipt = SubmissionJournal.Receipt(rawValue:state) else { return row }
        return try journal.reconcile(binding,request:row.token,successor:successor,receipt:receipt)
    }
}
