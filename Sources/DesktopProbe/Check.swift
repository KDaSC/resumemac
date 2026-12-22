import Foundation

public enum Report: Error, Equatable, Sendable {
    case paused(String), unknown(String), observed(String)
    public var message: String {
        switch self {
        case .paused(let reason): return "暂停 · " + reason
        case .unknown(let reason): return "未知 · " + reason
        case .observed(let detail): return "仅观察 · 标记匹配 · " + detail + " · 编辑状态未确认"
        }
    }
}

struct Binding {
    let id: UUID
    let marker: String

    func validateMarker() throws {
        guard marker.range(of: #"\A[A-Za-z0-9_-]{8,64}\z"#, options:.regularExpression) != nil else {
            throw Report.unknown("需要已登记的 8–64 位 ASCII 标记")
        }
    }

    func validate(_ name: String?) throws -> String {
        try validateMarker()
        guard let name, !name.isEmpty else { throw Report.unknown("无法读取聊天名称") }
        guard name.hasSuffix(" " + marker), name.components(separatedBy:marker).count == 2 else {
            throw Report.paused("RPC 名称缺少本次唯一标记或标记错位")
        }
        return name
    }

    func checkTitle(_ name: String, window: String?, headers: [String]) throws {
        guard let window, !headers.isEmpty else { throw Report.unknown("当前窗口或顶部标题不可读") }
        guard window == name, headers.filter({ $0 == name }).count == 1 else {
            throw Report.paused("窗口或顶部当前聊天与 RPC 不一致")
        }
    }
}

struct Probe {
    static func excluded(_ role: String, _ subrole: String?) -> Bool {
        ["AXList","AXOutline","AXTable","AXRow","AXLink","AXMenu"].contains(role) || subrole == "AXSidebar"
    }

    static func header(_ rect: CGRect, window: CGRect) -> Bool {
        !rect.isEmpty && rect.minX > window.minX + 250 &&
            rect.minY >= window.minY && rect.minY < window.minY + 48 && window.contains(rect)
    }

    static func requireFocus(_ stable: Bool) throws {
        guard stable else { throw Report.paused("输入焦点错位") }
    }

}

extension Probe {
    // Only nil (a shell without a web area, header or editor) can retry.
    static func waitForBody<T>(retry: Bool, sleep: (Double) -> Void = Thread.sleep(forTimeInterval:),
                               sample: () throws -> T?) throws -> T {
        let deadline = ProcessInfo.processInfo.systemUptime + 2
        for i in 0...(retry ? 4 : 0) {
            if i > 0 {
                let remaining = deadline - ProcessInfo.processInfo.systemUptime
                guard remaining > 0 else { break }
                sleep(min(0.48,remaining))
            }
            try Task.checkCancellation()
            if let body = try sample() { return body }
        }
        throw Report.unknown("仅见窗口外层，缺少 AXWebArea、顶部标题及输入区，无法核对焦点和几何")
    }
}
