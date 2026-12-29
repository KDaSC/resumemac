import AppKit

// A generic native title is usable only in the observed read-only layout.
// The caller still checks the registered marker and RPC scope independently.
struct WindowIdentity {
    let name: String
    let title: String
    private let webTitleRequired: Bool
    let diagnosticBuild: String?

    init(name: String, title: String?, readOnly: Bool,
         bundleID: String?, path: String?, build: String?,
         diagnostic49173: Bool = false) throws {
        guard let title, !name.isEmpty else { throw Report.unknown("窗口或聊天标题不可读") }
        guard !diagnostic49173 || readOnly else { throw Report.paused("诊断模式仅支持只读") }
        self.name = name
        self.title = title
        webTitleRequired = title == "ChatGPT"
        if webTitleRequired {
            guard readOnly, bundleID == "com.openai.codex", path == "/Applications/ChatGPT.app" else {
                throw Report.paused("无法核对当前版本的通用窗口标题")
            }
            if build == "49173" {
                guard diagnostic49173 else {
                    throw Report.paused("无法核对当前版本的通用窗口标题")
                }
                diagnosticBuild = "49173"
            } else {
                guard build == "48034" else {
                    throw Report.paused("无法核对当前版本的通用窗口标题")
                }
                diagnosticBuild = nil
            }
        } else {
            // 49173 is only eligible for the generic-title read-only diagnostic.
            guard build != "49173", title.utf8.elementsEqual(name.utf8) else {
                throw Report.paused("窗口标题不匹配")
            }
            diagnosticBuild = nil
        }
    }

    func headerIndex(pages: [String?], headers: [String]) throws -> Int {
        guard pages.count == 1 else { throw Report.unknown("无法确认唯一网页区域") }
        if webTitleRequired {
            guard let page = pages[0], page.utf8.elementsEqual(name.utf8) else {
                throw Report.paused("当前网页标题与原聊天不一致")
            }
        }
        // Canonically equivalent names count as duplicate candidates, but only exact bytes match.
        let possible = headers.indices.filter { headers[$0] == name }
        guard possible.count == 1, let index = possible.first,
              headers[index].utf8.elementsEqual(name.utf8) else {
            throw Report.paused("顶部当前聊天缺失、重复或与原聊天不一致")
        }
        return index
    }

    func checkParents<Node>(header: Node, field: Node, web: Node,
                            parent: (Node) throws -> Node, role: (Node) -> String?,
                            equal: (Node, Node) -> Bool) throws {
        for start in [header, field] {
            var node = start
            var matched = false
            for depth in 0..<64 {
                node = try parent(node)
                guard let kind = role(node) else { throw Report.unknown("界面层级不可读") }
                if webTitleRequired, depth == 0, equal(start,header), kind != "AXToolbar" {
                    throw Report.paused("聊天标题不在顶部工具栏")
                }
                if kind == "AXWebArea" { matched = equal(node,web); break }
                if kind == "AXWindow" || Probe.excluded(kind,nil) { break }
            }
            guard matched else { throw Report.paused("标题与输入框不在同一网页区域") }
        }
    }
}

struct WindowControls {
    let header: AXUIElement
    let webArea: AXUIElement
    let field: AXUIElement

    func matches(_ other: WindowControls) -> Bool {
        CFEqual(header,other.header) && CFEqual(webArea,other.webArea) && CFEqual(field,other.field)
    }
}
