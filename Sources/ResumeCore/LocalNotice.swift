import Foundation

public struct LocalNotice: Equatable, Sendable {
    public let title: String
    public let body: String
    public init(title: String, body: String) { self.title = title; self.body = body }
}

public enum NoticeResult: String, Codable, Sendable {
    // Accepted by the OS notification center is not proof the user saw it.
    case accepted, permissionDenied, authorizationFailed, deliveryFailed
}

@MainActor public protocol LocalNoticeCenter {
    func authorize() async throws -> Bool
    func deliver(_ notice: LocalNotice) async throws
}

@MainActor public enum NoticePipeline {
    public static func send(_ notice: LocalNotice, through center: any LocalNoticeCenter) async -> NoticeResult {
        do { guard try await center.authorize() else { return .permissionDenied } }
        catch { return .authorizationFailed }
        do { try await center.deliver(notice); return .accepted }
        catch { return .deliveryFailed }
    }
}


public struct NoticeDiagnostic: Codable, Equatable, Sendable {
    public let at: Date
    public let result: NoticeResult
    public init(at: Date = Date(), result: NoticeResult) { self.at = at; self.result = result }
}
