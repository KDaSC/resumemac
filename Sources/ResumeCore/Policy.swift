import Foundation
public enum Origin: String, Codable, Equatable { case automatic, desktop, app }
public enum Choice: Equatable { case send(String, Origin), conflict, unknown }
public enum Submission { case notSubmitted, submitted, unknown }
public enum Policy {
    public static func choose(desktop: String?, app: String) -> Choice {
        guard let desktop else { return .unknown }
        let d = !desktop.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let a = !app.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        switch (d, a) {
        case (true, true): return .conflict
        case (true, false): return .send(desktop, .desktop)
        case (false, true): return .send(app, .app)
        case (false, false): return .send("继续", .automatic)
        }
    }
    public static func next(now: Date, exhaustedResets: [Date?]) -> Date {
        guard !exhaustedResets.isEmpty, exhaustedResets.allSatisfy({ $0 != nil }),
              let last = exhaustedResets.compactMap({ $0 }).max(), last.addingTimeInterval(60) > now else {
            return now.addingTimeInterval(3600)
        }
        return last.addingTimeInterval(60)
    }
    public static func canRetry(_ signal: Submission, attempts: Int) -> Bool {
        signal == .notSubmitted && attempts == 1
    }
}
