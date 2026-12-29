import AppKit
import XCTest
@testable import DesktopProbe

final class DesktopSignalsTests: XCTestCase {
    private let target = UUID(uuidString:"11111111-1111-1111-1111-111111111111")!
    private let other = UUID(uuidString:"22222222-2222-2222-2222-222222222222")!
    private let third = UUID(uuidString:"33333333-3333-3333-3333-333333333333")!

    private func link(_ id: UUID) -> String {
        "codex://threads/" + id.uuidString.lowercased()
    }

    private func summary(focused: Bool? = true, links: [String?] = [],
                         marked: Bool = true, attachment: Bool = false,
                         busy: Bool? = false,
                         hints: DesktopSignals.IdentityHints? = nil) -> DesktopSignals.Summary {
        .init(focused:focused, locations:links, markedRangeAdvertised:marked,
              attachmentAttributeAdvertised:attachment, elementBusy:busy,
              identityHints:hints)
    }

    func testLinkHintRequiresExactPageLevelDeepLinkAndDetectsConflicts() {
        let targetLink = link(target), otherLink = link(other)
        XCTAssertEqual(DesktopSignals.linkHint([targetLink], target:target), .matched)
        XCTAssertEqual(DesktopSignals.linkHint([nil,targetLink,targetLink], target:target), .matched)
        XCTAssertEqual(DesktopSignals.linkHint(["codex://threads/" + target.uuidString], target:target), .matched)
        XCTAssertEqual(DesktopSignals.linkHint([otherLink], target:target), .otherUUID)
        XCTAssertEqual(DesktopSignals.linkHint([nil, "", "https://example.com",
                                                "https://example.com/?next=" + targetLink,
                                                targetLink + "/extra",
                                                "codex://threads/not-a-uuid"], target:target), .none)
        XCTAssertEqual(DesktopSignals.linkHint([targetLink, otherLink], target:target), .conflict)
        XCTAssertEqual(DesktopSignals.linkHint([otherLink, link(third)], target:target), .conflict)
    }

    func testIdentifierHintRequiresExactASCIIUUIDOrThreadLink() {
        let upper = target.uuidString
        let lower = target.uuidString.lowercased()
        XCTAssertEqual(DesktopSignals.identifierHint([upper], target:target), .matched)
        XCTAssertEqual(DesktopSignals.identifierHint([lower], target:target), .matched)
        XCTAssertEqual(DesktopSignals.identifierHint([link(target)], target:target), .matched)
        XCTAssertEqual(DesktopSignals.identifierHint(["codex://threads/" + upper], target:target), .matched)
        XCTAssertEqual(DesktopSignals.identifierHint([upper, link(target)], target:target), .matched)
        XCTAssertEqual(DesktopSignals.identifierHint([other.uuidString], target:target), .otherUUID)
        XCTAssertEqual(DesktopSignals.identifierHint([target.uuidString, other.uuidString],
                                                     target:target), .conflict)
        XCTAssertEqual(DesktopSignals.identifierHint([other.uuidString, third.uuidString],
                                                     target:target), .conflict)
        let invalid: [String?] = [
            nil, "", "not-a-uuid", String(lower.dropLast()), lower + "0",
            "x" + lower, " " + lower, lower + " ", lower + "\n",
            "https://example.com/" + lower,
            "codex://threads/" + lower + "/extra",
            "codex://threads/" + lower + "?next=1",
            "codex://threads/" + lower + "\n",
            "codex://threads/" + String(lower.dropLast()),
            lower.replacingOccurrences(of:"-", with:""),
            "codex://threads/" + lower.replacingOccurrences(of:"1", with:"１")
        ]
        for raw in invalid {
            XCTAssertEqual(DesktopSignals.identifierHint([raw], target:target), .none, raw ?? "nil")
        }
    }

    func testIdentityHintsSeparateFieldsAndMarkCombinedConflict() {
        let matched = DesktopSignals.identityHints(
            markers:[link(target), nil, target.uuidString, nil, nil, other.uuidString],
            locations:[link(target)], target:target)
        XCTAssertEqual(matched.page, .matched)
        XCTAssertEqual(matched.header, .matched)
        XCTAssertEqual(matched.field, .otherUUID)
        XCTAssertTrue(matched.combinedConflict)

        let consistent = DesktopSignals.identityHints(
            markers:[other.uuidString, nil, link(other), nil, nil, nil],
            locations:[link(other)], target:target)
        XCTAssertEqual(consistent.page, .otherUUID)
        XCTAssertEqual(consistent.header, .otherUUID)
        XCTAssertEqual(consistent.field, .none)
        XCTAssertFalse(consistent.combinedConflict)

        let elementConflict = DesktopSignals.identityHints(
            markers:Array(repeating:nil, count:6),
            locations:[nil, link(target)], target:target)
        XCTAssertEqual(elementConflict.page, .none)
        XCTAssertEqual(elementConflict.header, .none)
        XCTAssertEqual(elementConflict.field, .none)
        XCTAssertFalse(elementConflict.combinedConflict)
        XCTAssertEqual(DesktopSignals.identityHints(
            markers:[target.uuidString, other.uuidString, nil, nil, nil, nil],
            locations:[link(target)], target:target).page, .conflict)
    }

    func testRawMarkerComparisonUsesExactUTF8BytesForSameHintChanges() {
        let otherA = [other.uuidString, nil, nil, nil, nil, nil]
        let otherB = [third.uuidString, nil, nil, nil, nil, nil]
        XCTAssertEqual(DesktopSignals.identifierHint([otherA[0]], target:target), .otherUUID)
        XCTAssertEqual(DesktopSignals.identifierHint([otherB[0]], target:target), .otherUUID)
        XCTAssertFalse(DesktopSignals.markersEqual(otherA, otherB))
        let noneA = ["malformed-one", nil, nil, nil, nil, nil]
        let noneB = ["malformed-two", nil, nil, nil, nil, nil]
        XCTAssertEqual(DesktopSignals.identifierHint([noneA[0]], target:target), .none)
        XCTAssertEqual(DesktopSignals.identifierHint([noneB[0]], target:target), .none)
        XCTAssertFalse(DesktopSignals.markersEqual(noneA, noneB))
        XCTAssertFalse(DesktopSignals.markersEqual([nil], [""]))
        let composed = ["e\u{301}"]
        let decomposed = ["\u{E9}"]
        XCTAssertEqual(composed[0], decomposed[0])
        XCTAssertFalse(DesktopSignals.markersEqual(composed, decomposed))
        XCTAssertTrue(DesktopSignals.markersEqual(otherA, otherA))
    }

    func testDiagnosticHintsAreAnonymousAndAnnotatedFailuresHaveNoDuplicates() {
        let hints = DesktopSignals.IdentityHints(page:.matched, header:.otherUUID,
                                                 field:.none, combinedConflict:true)
        let sample = summary(focused:true, links:[link(target), link(other)],
                             hints:hints)
        let preliminary = sample.preliminary(target:target, build:"49173")
        for field in ["provisional=true", "unverifiedVersion=49173",
                      "pageLinkHint=conflict", "pageIdentifierHint=matched",
                      "headerIdentifierHint=otherUUID", "fieldIdentifierHint=none",
                      "combinedHintConflict=true", "desktopIdentity=unknown",
                      "attachments=unknown", "dispatch=false"] {
            XCTAssertTrue(preliminary.split(separator:" ").contains(Substring(field)), field)
        }
        for field in ["unverifiedVersion=", "pageLinkHint=", "pageIdentifierHint=",
                      "headerIdentifierHint=", "fieldIdentifierHint=", "combinedHintConflict="] {
            XCTAssertEqual(preliminary.split(separator:" ").filter {
                $0.hasPrefix(field)
            }.count, 1, field)
        }
        for secret in [target.uuidString, target.uuidString.lowercased(), other.uuidString,
                       third.uuidString, link(target), link(other), "codex://threads/",
                       "https://", "malformed"] {
            XCTAssertFalse(preliminary.contains(secret), secret)
        }
        let paused = DesktopSignals.annotate(.paused("核对期间变化"), sample:sample,
                                             target:target, build:"49173")
        guard case .paused(let reason) = paused else { return XCTFail("类别不应改变") }
        XCTAssertTrue(reason.contains("unverifiedVersion=49173"))
        XCTAssertTrue(reason.contains("pageIdentifierHint=matched"))
        XCTAssertTrue(reason.contains("headerIdentifierHint=otherUUID"))
        XCTAssertTrue(reason.contains("combinedHintConflict=true"))
        let unknown = DesktopSignals.annotate(.unknown("编辑器属性不可读"), sample:sample,
                                              target:target, build:"49173")
        guard case .unknown(let unknownReason) = unknown else { return XCTFail("类别不应改变") }
        XCTAssertTrue(unknownReason.contains("unverifiedVersion=49173"))
        XCTAssertTrue(unknownReason.contains("fieldIdentifierHint=none"))
        XCTAssertFalse(unknownReason.contains("unverifiedVersion=49173 unverifiedVersion"))
        let diagnostic = DesktopSignals.diagnosticReport(build:"49173", sample:sample,
                                                         target:target, structure:.single,
                                                         explicitNoMark:false)
        guard case .paused(let diagnosticText) = diagnostic else { return XCTFail("诊断应暂停") }
        XCTAssertEqual(diagnosticText.split(separator:" ").filter {
            $0.hasPrefix("unverifiedVersion=")
        }.count, 1)
        XCTAssertTrue(diagnosticText.contains("headerIdentifierHint=otherUUID"))
        XCTAssertTrue(diagnosticText.contains("combinedHintConflict=true"))
    }

    func testPreliminaryEvidenceIsAnonymousStructuredAndProvisional() {
        let summary = summary(focused:true, links:[link(target)], marked:true,
                              attachment:false, busy:false)
        let evidence = summary.preliminary(target:target)
        for field in ["provisional=true", "focused=true", "pageLinkHint=matched",
                      "editorStructure=unknown", "outerControlsStable=unknown",
                      "markedRangeAdvertised=true", "attachmentAttributeAdvertised=false",
                      "editorAXElementBusy=false", "explicitNoMark=unknown",
                      "desktopIdentity=unknown", "attachments=unknown", "dispatch=false"] {
            XCTAssertTrue(evidence.split(separator:" ").contains(Substring(field)), field)
        }
        for secret in [target.uuidString, target.uuidString.lowercased(), other.uuidString,
                       "codex://threads/", "https://", "title", "source", "count"] {
            XCTAssertFalse(evidence.contains(secret), secret)
        }
        XCTAssertFalse(evidence.contains("unverifiedVersion"))
        XCTAssertFalse(evidence.contains("pageIdentifierHint"))
    }

    func testFocusedAndBusyTriStatesAndWeakEvidenceDoNotImplyAbsence() {
        for (flag, text) in [(true as Bool?, "true"), (false, "false"), (nil, "unknown")] {
            let evidence = summary(focused:flag, marked:false, attachment:false,
                                   busy:flag).preliminary(target:target)
            XCTAssertTrue(evidence.contains("focused=\(text)"))
            XCTAssertTrue(evidence.contains("editorAXElementBusy=\(text)"))
            XCTAssertTrue(evidence.contains("markedRangeAdvertised=false"))
            XCTAssertTrue(evidence.contains("attachmentAttributeAdvertised=false"))
            XCTAssertTrue(evidence.contains("explicitNoMark=unknown"))
            XCTAssertTrue(evidence.contains("attachments=unknown"))
            XCTAssertTrue(evidence.contains("dispatch=false"))
        }
        let empty = summary(focused:nil, marked:false, attachment:false,
                            busy:nil).preliminary(target:target)
        XCTAssertTrue(empty.contains("pageLinkHint=none"))
        XCTAssertFalse(empty.contains("attachments=false"))
        XCTAssertFalse(empty.contains("attachments=none"))
        XCTAssertFalse(empty.contains("explicitNoMark=true"))
    }

    func testBusyFlagRequiresCFBoolean() {
        XCTAssertEqual(DesktopSignals.flag(kCFBooleanTrue), true)
        XCTAssertEqual(DesktopSignals.flag(kCFBooleanFalse), false)
        for raw: Any in [NSNumber(value:1), NSNumber(value:0), NSNumber(value:1.0),
                         "true", NSNull()] {
            XCTAssertNil(DesktopSignals.flag(raw))
        }
        XCTAssertNil(DesktopSignals.flag(nil))
        XCTAssertEqual(DesktopSignals.text(DesktopSignals.flag(NSNumber(value:1))), "unknown")
    }

    func testReportCategorySurvivesWithProvisionalEvidence() {
        let summary = summary(focused:true, links:[link(target)])
        let paused = DesktopSignals.annotate(.paused("输入区附近有未确认浮窗"),
                                             sample:summary, target:target)
        guard case .paused(let pausedReason) = paused else {
            return XCTFail("暂停类别不应改变")
        }
        XCTAssertTrue(pausedReason.hasPrefix("输入区附近有未确认浮窗 "))
        XCTAssertTrue(pausedReason.contains("provisional=true"))
        XCTAssertTrue(pausedReason.contains("dispatch=false"))

        let unknown = DesktopSignals.annotate(.unknown("编辑器属性不可读"),
                                              sample:summary, target:target)
        guard case .unknown(let unknownReason) = unknown else {
            return XCTFail("未知类别不应改变")
        }
        XCTAssertTrue(unknownReason.hasPrefix("编辑器属性不可读 "))
        XCTAssertTrue(unknownReason.contains("provisional=true"))
        XCTAssertTrue(unknownReason.contains("dispatch=false"))

        XCTAssertEqual(DesktopSignals.annotate(.paused("启动前暂停"),
                                               sample:nil, target:target),
                       .paused("启动前暂停"))
        XCTAssertEqual(DesktopSignals.annotate(.unknown("无初步样本"),
                                               sample:nil, target:target),
                       .unknown("无初步样本"))
    }

    func testSuccessKeepsOriginalFieldsAndNeverClaimsPermission() {
        let matched = summary(focused:true, links:[link(target)], marked:true,
                              attachment:true, busy:true)
        let success = matched.success(target:target, structure:.single, explicitNoMark:false)
        for field in ["sameReadOnlyScope=true", "titleMatched=true", "pageLinkHint=matched",
                      "focused=true", "editorStructure=single", "outerControlsStable=true",
                      "markedRangeAdvertised=true", "attachmentAttributeAdvertised=true",
                      "explicitNoMark=false", "desktopIdentity=unknown",
                      "attachments=unknown", "dispatch=false"] {
            XCTAssertTrue(success.split(separator:" ").contains(Substring(field)), field)
        }
        XCTAssertFalse(success.contains("provisional=true"))
        XCTAssertFalse(success.contains(target.uuidString.lowercased()))
        XCTAssertFalse(success.contains("unverifiedVersion"))
        XCTAssertFalse(success.contains("pageIdentifierHint"))

        let unfocused = summary(focused:nil, links:[link(target), link(other)])
            .success(target:target, structure:nil, explicitNoMark:false)
        XCTAssertTrue(unfocused.contains("pageLinkHint=conflict"))
        XCTAssertTrue(unfocused.contains("focused=unknown"))
        XCTAssertTrue(unfocused.contains("editorStructure=unknown"))
        XCTAssertTrue(unfocused.contains("explicitNoMark=false"))
    }

    func testDiagnostic49173IsPausedAnonymousAndNotPermission() {
        let matched = summary(focused:true, links:[link(target)], marked:true,
                              attachment:true, busy:true)
        let report = DesktopSignals.diagnosticReport(build:"49173", sample:matched, target:target,
                                                     structure:.single, explicitNoMark:true)
        guard case .paused(let reason) = report else {
            return XCTFail("诊断必须以暂停报告退出")
        }
        XCTAssertTrue(reason.contains("尚未验收"))
        for field in ["diagnosticOnly=true", "unverifiedVersion=49173", "readOnly=true",
                      "pageLinkHint=matched", "editorStructure=single", "outerControlsStable=true",
                      "editorAXElementBusy=true", "desktopIdentity=unknown",
                      "attachments=unknown", "dispatch=false"] {
            XCTAssertTrue(reason.split(separator:" ").contains(Substring(field)), field)
        }
        XCTAssertFalse(reason.contains("sameReadOnlyScope=true"))
        XCTAssertFalse(reason.contains("dispatch=true"))
        for secret in [target.uuidString, target.uuidString.lowercased(), link(target),
                       "codex://threads/", "https://", "ChatGPT"] {
            XCTAssertFalse(reason.contains(secret), secret)
        }
    }

    func testSuccessfulDiagnosticKeepsBusyTriState() {
        for (flag,text) in [(true as Bool?, "true"), (false, "false"), (nil, "unknown")] {
            let sample = summary(focused:true, links:[link(target)], marked:false,
                                 attachment:false, busy:flag)
            let diagnostic = DesktopSignals.diagnosticReport(build:"49173", sample:sample,
                                                             target:target, structure:.multiple,
                                                             explicitNoMark:false)
            guard case .paused(let reason) = diagnostic else {
                return XCTFail("诊断成功仍应暂停")
            }
            XCTAssertTrue(reason.contains("editorAXElementBusy=\(text)"))
            XCTAssertTrue(reason.contains("editorStructure=multiple"))
            XCTAssertTrue(reason.contains("dispatch=false"))
            XCTAssertTrue(sample.success(target:target, structure:.single, explicitNoMark:true)
                .contains("editorAXElementBusy=\(text)"))
        }
    }
}
