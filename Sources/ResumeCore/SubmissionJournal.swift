import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

/// Tracks a single interrupted turn across attempts and restarts. The caller
/// must still check the account, original turn, window and editor immediately
/// before acting. A local reservation cannot make a desktop action atomic.
public struct SubmissionBinding: Codable, Equatable, Sendable {
    public let user: String
    public let workspace: String
    public let desktop: String
    public let task: UUID
    public let interruptedTurn: UUID
    public init(user: String, workspace: String, desktop: String, task: UUID, interruptedTurn: UUID) {
        self.user = user; self.workspace = workspace; self.desktop = desktop
        self.task = task; self.interruptedTurn = interruptedTurn
    }
    var valid: Bool { [user, workspace, desktop].allSatisfy { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty } }
}

public struct SubmissionRecord: Codable, Equatable, Sendable {
    public enum Stage: String, Codable, Sendable {
        case reserved, prepared, invocationPossible, notSubmitted, unknown, submitted, started, failed
    }
    public let binding: SubmissionBinding
    public let attempt: Int
    public let token: UUID
    public var stage: Stage
    public var updatedAt: Date
    public var successorTurn: UUID?
    // The same successor can fail after a confirmed start. Older journals
    // have no such timestamp and still decode without migration.
    var observedStartAt: Date?
    public var canRetry: Bool { stage == .notSubmitted && attempt < 2 }
}

public enum SubmissionEvidence: Sendable {
    /// Positive evidence that the transport submission invocation never happened.
    /// An error/timeout after invocation MUST instead be `.uncertain`.
    case definitelyNotInvoked
    case uncertain
    /// Only a response correlated to the actual request, never matching message text.
    case accepted(successor: UUID)
    case started(successor: UUID)
}

public enum SubmissionJournalError: Error { case invalidBinding, blocked, stale, invalidTransition, inaccessible }

/// Transactions use a common file lock even across independent processes/instances.
/// Any persistence failure throws before a caller can receive a dispatch reservation.
public final class SubmissionJournal {
    private let root: URL
    private var liveTokens = Set<UUID>()
    public init(directory: URL) { root = directory }

    private func transaction<T>(_ body: () throws -> T) throws -> T {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let fd = open(root.appendingPathComponent("journal.lock").path, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw SubmissionJournalError.inaccessible }
        defer { close(fd) }
        guard flock(fd, LOCK_EX) == 0 else { throw SubmissionJournalError.inaccessible }
        defer { _ = flock(fd, LOCK_UN) }
        return try body()
    }
    private func path(_ b: SubmissionBinding) -> URL {
        root.appendingPathComponent(b.task.uuidString + "_" + b.interruptedTurn.uuidString + ".json")
    }
    private func load(_ b: SubmissionBinding) throws -> SubmissionRecord? {
        let url = path(b)
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        let r = try JSONDecoder().decode(SubmissionRecord.self, from: Data(contentsOf: url))
        guard r.binding == b, (1...2).contains(r.attempt) else { throw SubmissionJournalError.blocked }
        if [.submitted, .started, .failed].contains(r.stage) {
            guard let successor = r.successorTurn, successor != b.interruptedTurn else {
                throw SubmissionJournalError.blocked
            }
        } else if r.successorTurn != nil {
            throw SubmissionJournalError.blocked
        }
        return r
    }
    private func persist(_ r: SubmissionRecord) throws {
        let url = path(r.binding)
        try JSONEncoder().encode(r).write(to: url, options: .atomic)
        let file = try FileHandle(forWritingTo: url)
        defer { try? file.close() }
        try file.synchronize()
        let directory = open(root.path, O_RDONLY | O_CLOEXEC)
        guard directory >= 0 else { throw SubmissionJournalError.inaccessible }
        defer { close(directory) }
        guard fsync(directory) == 0 else { throw SubmissionJournalError.inaccessible }
    }
    public func read(_ b: SubmissionBinding) throws -> SubmissionRecord? {
        try transaction { try load(b) }
    }
    /// A reservation consumes an attempt. A crash before a positive non-invocation
    /// result leaves it blocked, conservatively, instead of silently reusing it.
    public func reserve(_ b: SubmissionBinding, now: Date = Date()) throws -> SubmissionRecord {
        try transaction {
            guard b.valid else { throw SubmissionJournalError.invalidBinding }
            let old = try load(b)
            guard old == nil || old!.canRetry else { throw SubmissionJournalError.blocked }
            let r = SubmissionRecord(binding: b, attempt: (old?.attempt ?? 0) + 1,
                                     token: UUID(), stage: .reserved, updatedAt: now, successorTurn: nil)
            try persist(r)
            liveTokens.insert(r.token)
            return r
        }
    }
    private func update(_ b: SubmissionBinding, token: UUID, _ edit: (inout SubmissionRecord) throws -> Void) throws -> SubmissionRecord {
        try transaction {
            guard liveTokens.contains(token), var r = try load(b), r.token == token else { throw SubmissionJournalError.stale }
            try edit(&r)
            r.updatedAt = Date()
            try persist(r)
            return r
        }
    }
    public func prepared(_ b: SubmissionBinding, token: UUID) throws -> SubmissionRecord {
        try update(b, token: token) { r in
            guard r.stage == .reserved else { throw SubmissionJournalError.invalidTransition }
            r.stage = .prepared
        }
    }
    /// Must succeed immediately before any invocation that may submit.
    public func arm(_ b: SubmissionBinding, token: UUID) throws -> SubmissionRecord {
        try update(b, token: token) { r in
            guard [.reserved, .prepared].contains(r.stage) else { throw SubmissionJournalError.invalidTransition }
            r.stage = .invocationPossible
        }
    }
    public func finish(_ b: SubmissionBinding, token: UUID, evidence: SubmissionEvidence) throws -> SubmissionRecord {
        try update(b, token: token) { r in
            switch evidence {
            case .definitelyNotInvoked:
                guard [.reserved, .prepared, .invocationPossible].contains(r.stage) else { throw SubmissionJournalError.invalidTransition }
                r.stage = .notSubmitted
            case .uncertain:
                guard [.reserved, .prepared, .invocationPossible].contains(r.stage) else { throw SubmissionJournalError.invalidTransition }
                r.stage = .unknown
            case let .accepted(successor):
                guard r.stage == .invocationPossible else { throw SubmissionJournalError.invalidTransition }
                if successor == r.binding.interruptedTurn {
                    r.stage = .unknown; r.successorTurn = nil
                } else {
                    r.stage = .submitted; r.successorTurn = successor
                }
            case let .started(successor):
                guard r.stage == .submitted, r.successorTurn == successor,
                      successor != r.binding.interruptedTurn else { throw SubmissionJournalError.invalidTransition }
                r.stage = .started
                r.observedStartAt = Date()
            }
        }
    }

    /// Readback may advance a durable attempt after restart. Never recreate a live dispatch token.
    public enum Receipt: String { case delivered, started, failed }
    public func reconcile(_ binding: SubmissionBinding, request: UUID, successor: UUID,
                          receipt: Receipt) throws -> SubmissionRecord {
        try transaction {
            guard var row = try load(binding), row.token == request,
                  successor != binding.interruptedTurn,
                  row.successorTurn == nil || row.successorTurn == successor else {
                throw SubmissionJournalError.stale
            }
            switch row.stage {
            case .unknown, .invocationPossible, .submitted: break
            case .started:
                guard receipt == .failed else { return row }
                row.observedStartAt = row.observedStartAt ?? row.updatedAt
            case .failed: return row
            default: throw SubmissionJournalError.invalidTransition
            }
            row.successorTurn = successor
            switch receipt {
            case .delivered: row.stage = .submitted
            case .started:
                row.stage = .started
                row.observedStartAt = Date()
            case .failed: row.stage = .failed
            }
            row.updatedAt = Date()
            try persist(row)
            return row
        }
    }
}
