import AppKit

// A file tray can be a sibling of the composer body, outside AXTextArea.
// The 48034 layout is a veto only. A match cannot prove there is no upload.
struct ComposerBoundary<Node> {
    private let nodes: [Node]
    private let styles: [Set<String>]

    init(field: Node, parent: (Node) throws -> Node, role: (Node) -> String?,
         classes: (Node) throws -> Set<String>, children: (Node) throws -> [Node],
         equal: (Node,Node) -> Bool) throws {
        let body = try parent(field), wrapper = try parent(body), stack = try parent(wrapper)
        let containers = [body,wrapper,stack]
        let styles = try containers.map(classes)
        guard containers.allSatisfy({ role($0) == kAXGroupRole }),
              styles[0].contains(where:{ $0.hasPrefix("ComposerLayoutBody-") }),
              styles[1].contains("relative"),
              styles[2].isSuperset(of:["flex","flex-col","w-full","gap-2","relative"]) else {
            throw Report.paused("无法确认输入区外围结构")
        }
        for (container,expected) in [(wrapper,body),(stack,wrapper)] {
            let items = try children(container)
            guard items.count == 1, equal(items[0],expected) else {
                throw Report.paused("输入区外围存在额外项目、附件或控件变化")
            }
        }
        let controls = try children(body)
        guard [7,8].contains(controls.count), equal(controls[0],field) else {
            throw Report.paused("输入区控件变化或存在未确认附件")
        }
        let nodes = containers + controls
        for i in nodes.indices where nodes[..<i].contains(where:{ equal($0,nodes[i]) }) {
            throw Report.paused("输入区控件重复或层级循环")
        }
        self.nodes = nodes
        self.styles = styles
    }

    func matches(_ other: Self, equal: (Node,Node) -> Bool) -> Bool {
        styles == other.styles && nodes.elementsEqual(other.nodes,by:equal)
    }
}
