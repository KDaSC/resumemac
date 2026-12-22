import Foundation

public enum WatchScope: Codable, Equatable, Sendable {
    case task(UUID)
    case all

    public var taskID: UUID? {
        if case let .task(id) = self { return id }
        return nil
    }
}

public struct WatchSession: Codable, Equatable, Sendable {
    public let scope: WatchScope
    private let accountKey: String
    public init(scope: WatchScope, accountKey: String) {
        self.scope = scope
        self.accountKey = accountKey
    }
    public func belongs(to key: String) -> Bool { !key.isEmpty && accountKey == key }
}

public struct WatchOutcome: Codable, Equatable, Sendable {
    public enum Kind: String, Codable, Sendable { case notSent, checkingReceipt, delivered, started, needsAttention }
    public let at: Date
    public let kind: Kind
    public let detail: String
    public init(at: Date = Date(), kind: Kind, detail: String) {
        self.at = at; self.kind = kind; self.detail = detail
    }
}

extension Policy {
    public static func isQuotaInterruption(phase: String, message: String) -> Bool {
        guard ["failed", "interrupted"].contains(phase) else { return false }
        return message.range(of: #"hit your usage limit|usage limit (reached|exceeded)|rate.limit.{0,15}(reached|exceeded)|rate_limit_exceeded|额度.{0,8}(不足|耗尽|用完|已达)|达到.{0,8}(额度|用量)上限"#,
                             options: [.regularExpression, .caseInsensitive]) != nil
    }
}
