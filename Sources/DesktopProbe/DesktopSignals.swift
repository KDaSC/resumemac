import AppKit
import CodexWire

/// A separate passive capability check, including for a completed test chat.
/// No message content, draft, attachment names, menu actions or clipboard.
package enum DesktopSignals {
    enum LinkHint: String, Equatable {
        case matched, otherUUID, none, conflict
    }

    struct IdentityHints: Equatable {
        let page: LinkHint
        let header: LinkHint
        let field: LinkHint
        let combinedConflict: Bool

        static let none = IdentityHints(page:.none, header:.none, field:.none,
                                        combinedConflict:false)
        var fields: String {
            "pageIdentifierHint=\(page.rawValue) headerIdentifierHint=\(header.rawValue) " +
            "fieldIdentifierHint=\(field.rawValue) combinedHintConflict=\(combinedConflict)"
        }
    }

    struct Summary: Equatable {
        let focused: Bool?
        let locations: [String?]
        let markedRangeAdvertised: Bool
        let attachmentAttributeAdvertised: Bool
        let elementBusy: Bool?
        let identityHints: IdentityHints?

        init(focused: Bool?, locations: [String?], markedRangeAdvertised: Bool,
             attachmentAttributeAdvertised: Bool, elementBusy: Bool?,
             identityHints: IdentityHints? = nil) {
            self.focused = focused
            self.locations = locations
            self.markedRangeAdvertised = markedRangeAdvertised
            self.attachmentAttributeAdvertised = attachmentAttributeAdvertised
            self.elementBusy = elementBusy
            self.identityHints = identityHints
        }

        func preliminary(target: UUID, build: String? = nil) -> String {
            var fields = ["provisional=true"]
            if let build { fields.append("unverifiedVersion=\(build)") }
            fields += ["focused=\(DesktopSignals.text(focused))",
                       "pageLinkHint=\(DesktopSignals.linkHint(locations,target:target).rawValue)"]
            if build != nil || identityHints != nil {
                fields.append((identityHints ?? .none).fields)
            }
            fields += ["editorStructure=unknown", "outerControlsStable=unknown",
                       "markedRangeAdvertised=\(markedRangeAdvertised)",
                       "attachmentAttributeAdvertised=\(attachmentAttributeAdvertised)",
                       "editorAXElementBusy=\(DesktopSignals.text(elementBusy))",
                       "explicitNoMark=unknown", "desktopIdentity=unknown",
                       "attachments=unknown", "dispatch=false"]
            return fields.joined(separator:" ")
        }

        func success(target: UUID, structure: EditorPreflight.Structure?, explicitNoMark: Bool) -> String {
            var fields = ["sameReadOnlyScope=true", "titleMatched=true",
                          "pageLinkHint=\(DesktopSignals.linkHint(locations,target:target).rawValue)"]
            if identityHints != nil { fields.append((identityHints ?? .none).fields) }
            fields += ["focused=\(DesktopSignals.text(focused))",
                       "editorStructure=\(structure?.rawValue ?? "unknown")",
                       "outerControlsStable=true",
                       "markedRangeAdvertised=\(markedRangeAdvertised)",
                       "attachmentAttributeAdvertised=\(attachmentAttributeAdvertised)",
                       "editorAXElementBusy=\(DesktopSignals.text(elementBusy))",
                       "explicitNoMark=\(explicitNoMark)", "desktopIdentity=unknown",
                       "attachments=unknown", "dispatch=false"]
            return fields.joined(separator:" ")
        }

        func diagnostic(target: UUID, build: String, structure: EditorPreflight.Structure?,
                        explicitNoMark: Bool) -> String {
            var fields = ["diagnosticOnly=true", "unverifiedVersion=\(build)",
                          "readOnly=true", "titleMatched=true",
                          "pageLinkHint=\(DesktopSignals.linkHint(locations,target:target).rawValue)",
                          (identityHints ?? .none).fields]
            fields += ["focused=\(DesktopSignals.text(focused))",
                       "editorStructure=\(structure?.rawValue ?? "unknown")",
                       "outerControlsStable=true",
                       "markedRangeAdvertised=\(markedRangeAdvertised)",
                       "attachmentAttributeAdvertised=\(attachmentAttributeAdvertised)",
                       "editorAXElementBusy=\(DesktopSignals.text(elementBusy))",
                       "explicitNoMark=\(explicitNoMark)", "desktopIdentity=unknown",
                       "attachments=unknown", "dispatch=false"]
            return fields.joined(separator:" ")
        }
    }

    static func location(_ desktop:Desktop, _ controls:WindowControls) -> [String?] {
        // Do not treat a content link, sidebar item or title as a location.
        [value(controls.webArea,"AXURL"), value(controls.webArea,"AXDocument"),
         value(desktop.window,"AXDocument")].map {
            ($0 as? URL)?.absoluteString ?? ($0 as? String)
        }
    }

    static func linkHint(_ locations: [String?], target: UUID) -> LinkHint {
        var ids = Set<UUID>()
        for value in locations.compactMap({ $0 }) {
            if let id = threadLinkUUID(value) { ids.insert(id) }
        }
        guard let only = ids.first else { return .none }
        guard ids.count == 1 else { return .conflict }
        return only == target ? .matched : .otherUUID
    }

    static func identifierHint(_ values: [String?], target: UUID) -> LinkHint {
        var ids = Set<UUID>()
        for raw in values.compactMap({ $0 }) {
            if let id = identifierUUID(raw) { ids.insert(id) }
        }
        guard let only = ids.first else { return .none }
        guard ids.count == 1 else { return .conflict }
        return only == target ? .matched : .otherUUID
    }

    static func identityHints(markers: [String?], locations: [String?],
                              target: UUID) -> IdentityHints {
        guard markers.count == 6 else { return .none }
        var ids = Set<UUID>()
        for value in locations.compactMap({ $0 }) {
            if let id = threadLinkUUID(value) { ids.insert(id) }
        }
        for raw in markers.compactMap({ $0 }) {
            if let id = identifierUUID(raw) { ids.insert(id) }
        }
        return IdentityHints(
            page:identifierHint(Array(markers[0..<2]), target:target),
            header:identifierHint(Array(markers[2..<4]), target:target),
            field:identifierHint(Array(markers[4..<6]), target:target),
            combinedConflict:ids.count > 1)
    }

    static func markersEqual(_ lhs: [String?], _ rhs: [String?]) -> Bool {
        guard lhs.count == rhs.count else { return false }
        for (a,b) in zip(lhs,rhs) {
            switch (a,b) {
            case (nil,nil): continue
            case let (a?,b?):
                guard a.utf8.elementsEqual(b.utf8) else { return false }
            default: return false
            }
        }
        return true
    }

    static func identifierMarkers(_ controls: WindowControls) -> [String?] {
        [controls.webArea, controls.header, controls.field].flatMap { item in
            [value(item,kAXIdentifierAttribute) as? String,
             value(item,"AXDOMIdentifier") as? String]
        }
    }

    private static let threadPrefix: [UInt8] = Array("codex://threads/".utf8)

    private static func identifierUUID(_ raw: String) -> UUID? {
        let bytes = Array(raw.utf8)
        if bytes.count == 36 { return exactUUID(bytes[...]) }
        if bytes.count == 52, bytes.starts(with:threadPrefix) {
            return exactUUID(bytes[16...])
        }
        return nil
    }

    private static func threadLinkUUID(_ raw: String) -> UUID? {
        let bytes = Array(raw.utf8)
        guard bytes.count == 52, bytes.starts(with:threadPrefix) else { return nil }
        return exactUUID(bytes[16...])
    }

    private static func exactUUID(_ bytes: ArraySlice<UInt8>) -> UUID? {
        guard bytes.count == 36 else { return nil }
        let raw = Array(bytes)
        for (index,byte) in raw.enumerated() {
            if [8,13,18,23].contains(index) {
                guard byte == 45 else { return nil }
            } else {
                let hex = (48...57).contains(byte) || (65...70).contains(byte) ||
                    (97...102).contains(byte)
                guard hex else { return nil }
            }
        }
        return UUID(uuidString:String(decoding:raw,as:UTF8.self))
    }

    static func text(_ flag: Bool?) -> String {
        flag.map(String.init) ?? "unknown"
    }

    static func flag(_ raw: Any?) -> Bool? {
        ConsoleEvidence.flag(raw)
    }

    static func annotate(_ error: Report, sample: Summary?, target: UUID,
                         build: String? = nil) -> Report {
        guard let sample else { return error }
        let evidence = sample.preliminary(target:target, build:build)
        switch error {
        case .paused(let reason): return .paused(reason + " " + evidence)
        case .unknown(let reason): return .unknown(reason + " " + evidence)
        case .observed(let detail): return .observed(detail + " " + evidence)
        }
    }

    static func diagnosticReport(build: String, sample: Summary, target: UUID,
                                 structure: EditorPreflight.Structure?,
                                 explicitNoMark: Bool) -> Report {
        .paused("版本 \(build) 尚未验收，仅匿名只读诊断 " +
                sample.diagnostic(target:target, build:build, structure:structure,
                                  explicitNoMark:explicitNoMark))
    }

    struct Sample: Equatable {
        var focused: Bool? { summary.focused }
        let source: String
        let summary: Summary
        let markers: [String?]?

        init(_ desktop:Desktop, _ controls:WindowControls, target: UUID) throws {
            guard let source = Activity().source else { throw Report.unknown("输入源不可读") }
            self.source = source
            let locations = DesktopSignals.location(desktop,controls)
            var raw: CFArray?
            guard AXUIElementCopyAttributeNames(controls.field,&raw) == .success,
                  let names = raw as? [String] else { throw Report.unknown("编辑器属性不可读") }
            let focusedFlag = DesktopSignals.flag(value(controls.field,kAXFocusedAttribute))
            var focused: Bool?
            if let current = try? element(desktop.app,kAXFocusedUIElementAttribute),
               let focusedFlag, CFEqual(current,controls.field) == focusedFlag {
                focused = focusedFlag
            }
            let markerValues: [String?]?
            let hints: DesktopSignals.IdentityHints?
            if desktop.diagnosticBuild == "49173" {
                let read = DesktopSignals.identifierMarkers(controls)
                markerValues = read
                hints = DesktopSignals.identityHints(markers:read, locations:locations,
                                                     target:target)
            } else {
                markerValues = nil
                hints = nil
            }
            markers = markerValues
            summary = Summary(
                focused:focused, locations:locations,
                markedRangeAdvertised:!Set(names).isDisjoint(with:["AXMarkedRange","AXMarkedTextRange"]),
                attachmentAttributeAdvertised:names.contains { $0.localizedCaseInsensitiveContains("attachment") },
                elementBusy:DesktopSignals.flag(value(controls.field,kAXElementBusyAttribute)),
                identityHints:hints)
        }

        // Keep the existing stability comparison independent of the extra busy diagnostic.
        static func == (lhs: Sample, rhs: Sample) -> Bool {
            let locationsEqual: Bool
            if lhs.markers == nil && rhs.markers == nil {
                locationsEqual = lhs.summary.locations == rhs.summary.locations
            } else {
                locationsEqual = DesktopSignals.markersEqual(lhs.summary.locations,
                                                             rhs.summary.locations)
            }
            guard lhs.focused == rhs.focused && lhs.source == rhs.source &&
                  locationsEqual &&
                  lhs.summary.markedRangeAdvertised == rhs.summary.markedRangeAdvertised &&
                  lhs.summary.attachmentAttributeAdvertised == rhs.summary.attachmentAttributeAdvertised
            else { return false }
            switch (lhs.markers, rhs.markers) {
            case (nil,nil): return true
            case let (a?,b?): return DesktopSignals.markersEqual(a,b)
            default: return false
            }
        }
    }

    package static func inspect(id: UUID) throws -> String {
        let console = ConsoleGuard()
        if let stop = Preflight.initialStop(console) { throw stop }
        let rpc = try RPC(timeout:5)
        guard let account = try rpc.account(), account.keyIssue == nil else { throw Report.unknown("账号归属不明") }
        let job = try rpc.selectedJob(id)
        guard !job.title.isEmpty, job.title != "指定任务", try rpc.account() == account else {
            throw Report.unknown("无法核对指定聊天")
        }
        let desktop = try Desktop(Binding(id:id,marker:""),name:job.title,console:console,
                                  readOnly:true, diagnostic49173:true)
        let controls = try Probe.waitForBody(retry:true,sample:desktop.visibleControls)
        let events = try EditorEventGuard(pid:desktop.pid,field:controls.field,context:controls)
        defer { events.close() }
        let first = try Sample(desktop,controls,target:id)
        let build = desktop.diagnosticBuild
        let boundary: ComposerBoundary<AXUIElement>
        do {
            boundary = try desktop.composerBoundary(controls.field)
        } catch let report as Report {
            throw DesktopSignals.annotate(report, sample:first.summary, target:id, build:build)
        }
        var structure: EditorPreflight.Structure?
        var explicitNoMark = false
        var success = ""
        do {
            try events.verify()
            // The passive preflight reads selection/structure only. It does not
            // traverse draft text or fetch the editor's AXValue.
            let before = first.focused == true ? try desktop.editorPreflight(
                controls.field,source:first.source,allowMultipleParagraphs:true) : nil
            structure = before?.structure
            explicitNoMark = before?.explicitNoMark == true
            guard job.matches(try rpc.selectedJob(id)), try rpc.account() == account else {
                throw Report.paused("核对期间原回合或账号变化")
            }
            guard let last = try desktop.visibleControls(), controls.matches(last),
                  try boundary.matches(desktop.composerBoundary(last.field),equal:{ CFEqual($0,$1) }),
                  try Sample(desktop,last,target:id) == first else { throw Report.paused("核对期间页面、焦点或编辑器结构变化") }
            if let before, try desktop.editorPreflight(
                last.field,source:first.source,allowMultipleParagraphs:true) != before {
                throw Report.paused("编辑器状态发生变化")
            }
            try events.verify()
            try console.uninterrupted()
            try events.verifyNow()
            success = first.summary.success(target:id, structure:structure,
                                            explicitNoMark:explicitNoMark)
        } catch let report as Report {
            throw DesktopSignals.annotate(report, sample:first.summary, target:id, build:build)
        }
        if let build {
            throw DesktopSignals.diagnosticReport(build:build, sample:first.summary, target:id,
                                                  structure:structure, explicitNoMark:explicitNoMark)
        }
        return success
    }
}
