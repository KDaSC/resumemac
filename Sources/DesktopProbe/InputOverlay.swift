import AppKit

enum InputOverlay {
    static let cursorLevel = Int(CGWindowLevelForKey(.cursorWindow))

    // This path identifies the window owner. No private framework is loaded or called.
    private static let server = "/System/Library/PrivateFrameworks/SkyLight.framework/Versions/A/Resources/WindowServer"
    private static func executable(_ pid:pid_t) -> String? {
        var buffer = [UInt8](repeating:0,count:4 * Int(MAXPATHLEN))
        let length = buffer.withUnsafeMutableBytes { proc_pidpath(pid,$0.baseAddress,UInt32($0.count)) }
        guard length > 0, length < buffer.count, buffer[Int(length)] == 0 else { return nil }
        return String(bytes:buffer.prefix(Int(length)),encoding:.utf8)
    }

    // CG orders windows front to back. Keep checking after a verified pointer or input icon.
    static func icon(in rows:[[String:Any]], editor:CGRect, main:CGRect, pid:pid_t, allowCursor:Bool,
                     path:(pid_t) -> String? = executable,
                     pointer:() -> CGPoint? = { CGEvent(source:nil)?.location }) throws -> CGRect? {
        let region = editor.insetBy(dx:-48,dy:-160)
        var icon: CGRect?
        for row in rows {
            guard let owner = row["kCGWindowOwnerPID"] as? Int32,
                  let layer = row["kCGWindowLayer"] as? Int,
                  let bounds = row["kCGWindowBounds"] as? NSDictionary,
                  let box = CGRect(dictionaryRepresentation:bounds),
                  box.origin.x.isFinite, box.origin.y.isFinite, box.size.width.isFinite, box.size.height.isFinite,
                  box.size.width >= 0, box.size.height >= 0, layer != cursorLevel || !box.isEmpty else {
                throw Report.unknown("窗口归属或边界不可读")
            }
            if owner == pid && layer == 0 && box == main { return icon }
            guard !box.isEmpty, box.intersects(region) else { continue }
            if layer == 20 { throw Report.paused("输入区附近有疑似选字浮窗") }
            if layer == cursorLevel {
                guard allowCursor, owner > 0, owner != pid,
                      row["kCGWindowOwnerName"] as? String == "Window Server",
                      row["kCGWindowName"] as? String == "Cursor",
                      (8...48).contains(box.width), (8...48).contains(box.height),
                      rows.lazy.filter({ $0["kCGWindowLayer"] as? Int == cursorLevel }).prefix(2).count == 1,
                      path(owner) == server, let point = pointer(), box.contains(point) else {
                    throw Report.unknown("无法确认输入区附近的系统光标")
                }
                continue
            }
            guard owner == pid, layer == 3, icon == nil else {
                throw Report.unknown("输入区附近有未确认浮窗")
            }
            icon = box
        }
        throw Report.unknown("公开窗口列表未匹配当前窗口边界")
    }
}
