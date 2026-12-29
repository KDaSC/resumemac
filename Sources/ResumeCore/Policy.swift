import Foundation
public enum Submission { case notSubmitted, submitted, unknown }
public enum Policy {
    package static func resetDeadline(_ exhaustedResets: [Date?]) -> Date? {
        guard exhaustedResets.allSatisfy({ $0?.timeIntervalSince1970.isFinite == true }),
              let last = exhaustedResets.compactMap({ $0 }).max() else { return nil }
        return last.addingTimeInterval(60)
    }
    public static func next(now: Date, exhaustedResets: [Date?]) -> Date {
        guard let due = resetDeadline(exhaustedResets), due > now else {
            return now.addingTimeInterval(3600)
        }
        return due
    }
    public static func canRetry(_ signal: Submission, attempts: Int) -> Bool {
        signal == .notSubmitted && attempts == 1
    }
}

public enum FinalCheck: Equatable {
    case ready, account, quota, quotaUnknown, task, input, wake
}

extension Policy {
    public static func finalCheck(accountMatches: Bool, allowance: Bool?, taskMatches: Bool,
                                  inputClear: Bool, sameWake: Bool) -> FinalCheck {
        guard sameWake else { return .wake }
        guard inputClear else { return .input }
        guard accountMatches else { return .account }
        guard let allowance else { return .quotaUnknown }
        guard allowance else { return .quota }
        return taskMatches ? .ready : .task
    }
}

public enum WindowBlock: String, CaseIterable {
    case permission, appClosed, loading, wrongTask, obstructed, ambiguous, noComposer, otherEditor, userActive
    public var shouldRetry: Bool { self == .loading }
}

public enum ReceiptProgress: String, Codable, Equatable, Sendable {
    case pending, delivered, started, expired, rejected
    public static func resolve(previous: Self, evidence: String?, now: Date, until: Date) -> Self {
        guard previous == .pending || previous == .delivered else { return previous }
        guard now < until else { return .expired }
        if let evidence {
            if ["failed", "interrupted"].contains(evidence) { return .rejected }
            return ["inProgress", "completed"].contains(evidence) ? .started : .delivered
        }
        return previous
    }
}
