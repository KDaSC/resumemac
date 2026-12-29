import Foundation
import ResumeCore

/// A snapshot of the last turn, not a dispatch credential. Event reads are
/// bounded and only an explicit null nextCursor establishes completeness.
/// Partial pages cannot establish that there was just one user message.
package struct TurnEvidence {
    enum Phase: String {
        case running, completed, failed, interrupted, unresolved
    }
    let phase: Phase
    let responseObserved: Bool
    let complete: Bool
    private let pagesRead: Int
    private let eventsRead: Int
    let latest: UUID
    let previousQuotaFailure: UUID?
    private let clientID: UUID?
    private let text: Data?
    private let openHistory: Bool
    private let threadID: UUID
    private let account: Account

    package var diagnostic: String {
        "phase=\(phase.rawValue) responseObserved=\(responseObserved) completePage=\(complete) " +
        "pagesRead=\(pagesRead) eventsRead=\(eventsRead) " +
        "clientIDPresent=\(clientID != nil) previousQuotaFailure=\(previousQuotaFailure != nil) attribution=unknown"
    }

    struct Headers: Equatable {
        let revision: String
        let rows: [[String:Any]]
        let ids: [UUID]

        init(_ page: [String:Any]) throws {
            guard let revision = Account.key(page["itemsRevision"]),
                  let rows = page["data"] as? [[String:Any]], (1...2).contains(rows.count),
                  rows.allSatisfy({ row in
                      row["itemsView"] as? String == "notLoaded" &&
                      (row["items"] as? [Any])?.isEmpty == true &&
                      row["status"] is String
                  }) else { throw Problem("无法确认最新回合的读取版本") }
            let ids = rows.compactMap { ($0["id"] as? String).flatMap(UUID.init(uuidString:)) }
            guard Set(ids).count == rows.count else { throw Problem("最新回合编号缺失或重复") }
            self.ids = ids
            self.revision = revision
            self.rows = rows
        }

        static func == (lhs: Headers, rhs: Headers) -> Bool {
            lhs.revision.utf8.elementsEqual(rhs.revision.utf8) &&
            (lhs.rows as NSArray).isEqual(to:rhs.rows)
        }
    }

    private struct EventState {
        let latest: UUID
        private(set) var messages = 0
        private(set) var response = false
        private(set) var firstClient: UUID?
        private(set) var body: Data?
        private var seen = Set<String>()
        private(set) var position = 0
        private(set) var pages = 0

        init(latest: UUID) {
            self.latest = latest
        }

        mutating func consume(_ entries: [[String:Any]]) throws {
            pages += 1
            for entry in entries {
                let index = position
                position += 1
                guard let raw = entry["turnId"] as? String, UUID(uuidString:raw) == latest,
                      let item = entry["item"] as? [String:Any],
                      let id = Account.key(item["id"]), seen.insert(id).inserted,
                      let type = Account.key(item["type"]) else { throw Problem("事件归属不明或重复") }
                if type == "userMessage" {
                    messages += 1
                    guard index == 0 else { continue }
                    firstClient = (item["clientId"] as? String).flatMap(UUID.init(uuidString:))
                    if let content = item["content"] as? [[String:Any]], content.count == 1,
                       content[0]["type"] as? String == "text", let value = content[0]["text"] as? String,
                       !value.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty,
                       ["text_elements","textElements"].allSatisfy({ key in
                           content[0][key] == nil || (content[0][key] as? [Any])?.isEmpty == true
                       }) {
                        body = Data(value.utf8)
                    }
                } else if messages == 1 && type == "agentMessage",
                          let reply = item["text"] as? String, !reply.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty {
                    response = true
                }
            }
        }
    }

    init(thread: UUID, account: Account, before: Headers, items: [String:Any], after: Headers) throws {
        guard let entries = items["data"] as? [[String:Any]], entries.count <= Self.limit else {
            throw Problem("最新回合的事件页不可读")
        }
        var state = EventState(latest:before.ids[0])
        try state.consume(entries)
        try self.init(thread:thread,account:account,before:before,after:after,
                      state:state,complete:items["nextCursor"] is NSNull)
    }

    /// Reads bounded event pages (16 items each, at most 4 pages). The first
    /// fetch has no cursor; later fetches receive only the exact non-blank
    /// server `nextCursor` string. Ambiguous continuations stay incomplete.
    init(thread: UUID, account: Account, before: Headers,
         fetchPage: (String?) throws -> [String:Any],
         readAfter: () throws -> Headers) throws {
        var state = EventState(latest: before.ids[0])
        var cursor: String?
        var seenCursors = Set<String>()
        var complete = false
        for _ in 0..<Self.maxPages {
            try Task.checkCancellation()
            let page = try fetchPage(cursor)
            guard let entries = page["data"] as? [[String:Any]], entries.count <= Self.limit else {
                throw Problem("最新回合的事件页不可读")
            }
            try state.consume(entries)
            if page["nextCursor"] is NSNull {
                complete = true
                break
            }
            guard !entries.isEmpty, let next = page["nextCursor"] as? String,
                  !next.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty,
                  seenCursors.insert(next).inserted else { break }
            cursor = next
        }
        try self.init(thread:thread,account:account,before:before,after:readAfter(),
                      state:state,complete:complete)
    }

    private init(thread: UUID, account: Account, before: Headers, after: Headers,
                 state: EventState, complete: Bool) throws {
        guard before == after, account.keyIssue == nil else { throw Problem("读取期间回合或账号已变化") }
        self.account = account
        threadID = thread
        latest = before.ids[0]
        let head = before.rows[0]
        openHistory = head["status"] as? String == "interrupted" && head["completedAt"] is NSNull
        if before.rows.count == 2, before.rows[1]["status"] as? String == "failed",
           (before.rows[1]["error"] as? [String:Any])?["codexErrorInfo"] as? String == "usageLimitExceeded" {
            previousQuotaFailure = before.ids[1]
        } else { previousQuotaFailure = nil }

        if let error = head["error"], !(error is NSNull) { phase = .failed }
        else {
            switch head["status"] as? String {
            case "inProgress": phase = .running
            case "completed": phase = .completed
            case "failed": phase = .failed
            case "interrupted" where RPC.observedOutcome(head) == .failed: phase = .interrupted
            default: phase = .unresolved
            }
        }
        self.complete = complete
        pagesRead = state.pages
        eventsRead = state.position
        clientID = state.messages == 1 ? state.firstClient : nil
        text = state.messages == 1 ? state.body : nil
        responseObserved = state.response
    }

    static let limit = 16
    static let maxPages = 4

    /// The expected ID must originate independently at submission. Reading one
    /// from history and comparing it with itself would misattribute manual work.
    package func receipt(for binding: SubmissionBinding, expectedClientID: UUID?,
                         expectedText: String, successor: UUID?) -> (UUID,SubmissionJournal.Receipt)? {
        guard account.userID == binding.user, account.selectedID == binding.workspace,
              threadID == binding.task, previousQuotaFailure == binding.interruptedTurn,
              successor == nil || successor == latest, complete,
              let expectedClientID, expectedClientID == clientID,
              text == Data(expectedText.utf8) else { return nil }
        switch phase {
        case .running, .completed: return (latest,.started)
        case .interrupted, .failed: return (latest,.failed)
        // The matched user message proves delivery, but this projection can
        // correspond to a live desktop turn. Never infer failure or a retry.
        case .unresolved: return openHistory ? (latest,.delivered) : nil
        }
    }
}

extension RPC {
    func readHeaders(_ id: UUID) throws -> TurnEvidence.Headers {
        try TurnEvidence.Headers(call("thread/turns/list", [
            "threadId":id.uuidString.lowercased(), "sortDirection":"desc",
            "itemsView":"notLoaded", "limit":2
        ]))
    }

    package func turnEvidence(_ id: UUID) throws -> TurnEvidence {
        guard let original = try account(), original.keyIssue == nil else { throw ResumeWatch.Stop.identity }
        _ = try scopedMetadata(id)
        let before = try readHeaders(id)
        return try TurnEvidence(thread: id, account: original, before: before, fetchPage: { cursor in
            var arguments: [String:Any] = [
                "threadId": id.uuidString.lowercased(),
                "turnId": before.ids[0].uuidString.lowercased(),
                "sortDirection": "asc",
                "limit": TurnEvidence.limit
            ]
            if let cursor {
                guard try account() == original else { throw ResumeWatch.Stop.identity }
                _ = try scopedRow(id)
                arguments["cursor"] = cursor
            }
            return try call("thread/items/list", arguments)
        }, readAfter: {
            try Task.checkCancellation()
            let after = try readHeaders(id)
            _ = try scopedRow(id)
            guard try account() == original else { throw ResumeWatch.Stop.identity }
            return after
        })
    }
}
