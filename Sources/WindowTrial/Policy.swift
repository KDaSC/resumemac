import Foundation
import CodexWire

enum Halt: String, Error {
    case arguments, account, baseline, build, desktop, activity, expired, journal, write, unknown
}

struct Trial {
    static let id = UUID(uuidString:"00000000-0000-4000-8000-000000000001")!
    static let base = "00000000-0000-4000-8000-000000000002"
    static let original = "ResumeMac Fixture"
    static let text = "继续"
    let marker: String
    let execute: Bool
    var title: String { Self.original + " " + marker }

    init(_ args:[String]) throws {
        guard let token = args.first, token.range(of:#"\A[A-Za-z0-9]{12}\z"#, options:.regularExpression) != nil,
              args == [token] || args == [token,"--execute-once"] else { throw Halt.arguments }
        marker = token
        execute = args.count == 2
    }

    func check(_ t:[String:Any]) throws {
        guard (t["id"] as? String)?.lowercased() == Self.id.uuidString.lowercased(),
              t["archived"] as? Bool != true, t["ephemeral"] as? Bool != true,
              t["parentThreadId"] == nil || t["parentThreadId"] is NSNull,
              let name = t["name"] as? String, name.utf8.elementsEqual(title.utf8),
              let state = (t["status"] as? [String:Any])?["type"] as? String,
              ["idle","notLoaded"].contains(state),
              let turns = t["turns"] as? [[String:Any]], turns.count == 1,
              Self.validBase(turns[0]) else { throw Halt.baseline }
    }

    static func validBase(_ turn:[String:Any]) -> Bool {
        guard turn["id"] as? String == base, turn["status"] as? String == "completed",
              turn["error"] == nil || turn["error"] is NSNull,
              let items = turn["items"] as? [[String:Any]],
              !items.isEmpty, items.allSatisfy({ ($0["type"] as? String).map { $0 != "userMessage" } == true })
        else { return false }
        return true
    }

    static func match(_ usage:Usage, _ supplied:String, _ previous:Account?) throws {
        guard !supplied.isEmpty, usage.attributionIssue == nil, usage.account.selectedID == supplied,
              usage.quotaID == supplied, previous == nil || previous == usage.account else { throw Halt.account }
        guard usage.allowed else { throw Halt.expired }
    }

    static func observation(_ t:[String:Any]) -> String {
        guard let rows = t["turns"] as? [[String:Any]], rows.count >= 2, validBase(rows[0]) else {
            return "successor=unknown latest=unknown attribution=unknown"
        }
        let result = RPC.successorReceipt(t,after:base) { $0.utf8.elementsEqual(text.utf8) }
        let phase = result?.status ?? ""
        let safe = ["inProgress","completed","failed","interrupted"].contains(phase) ? phase : "unknown"
        let latest = rows.count == 2 && result != nil
        let messages = rows.dropFirst().flatMap { ($0["items"] as? [[String:Any]] ?? []) }
            .filter { $0["type"] as? String == "userMessage" }
        let content = messages.last?["content"] as? [[String:Any]]
        let match = content?.count == 1 && content?.first?["type"] as? String == "text" &&
            content?.first?["text"] as? String == text
        return "latestMessageMatches=\(match) successorObserved=\(result != nil) phase=\(safe) latestIsSuccessor=\(latest) attribution=unknown"
    }
}
