import Foundation
import Testing
@testable import GestureCore

struct KeyShortcutTests {
    @Test func parsesModifiersAndKey() throws {
        let s = try KeyShortcut(parsing: "cmd+shift+]")
        #expect(s.modifiers == [.command, .shift])
        #expect(s.keyCode == 30)
    }

    @Test func isCaseAndSpaceInsensitive() throws {
        let s = try KeyShortcut(parsing: " Cmd + W ")
        #expect(s.modifiers == [.command])
        #expect(s.keyCode == 13)
    }

    @Test func acceptsRawKeyCode() throws {
        let s = try KeyShortcut(parsing: "ctrl+keycode:48")
        #expect(s.modifiers == [.control])
        #expect(s.keyCode == 48)
    }

    @Test func rejectsInvalidInput() {
        #expect(throws: KeyShortcut.ParseError.empty) { try KeyShortcut(parsing: "  ") }
        #expect(throws: KeyShortcut.ParseError.missingKey("cmd+shift")) { try KeyShortcut(parsing: "cmd+shift") }
        #expect(throws: KeyShortcut.ParseError.unknownToken("hyper")) { try KeyShortcut(parsing: "hyper+w") }
        #expect(throws: KeyShortcut.ParseError.multipleKeys("cmd+a+b")) { try KeyShortcut(parsing: "cmd+a+b") }
    }

    @Test func recordedShortcutRoundTripsThroughText() throws {
        for code in UInt16(0)...126 {
            let recorded = KeyShortcut(modifiers: [.control, .shift], keyCode: code)
            let parsed = try KeyShortcut(parsing: recorded.text)
            #expect(parsed.sameKeys(as: recorded), "\(recorded.text)")
        }
    }

    @Test func canonicalTextUsesPreferredNamesAndOrder() {
        #expect(KeyShortcut(modifiers: [.command, .shift, .control], keyCode: 48).text == "ctrl+shift+cmd+tab")
        #expect(KeyShortcut(modifiers: [.command], keyCode: 51).text == "cmd+delete")
        #expect(KeyShortcut(modifiers: [], keyCode: 10).text == "keycode:10")
    }

    @Test func defaultConfigResolvesToTheThreeMultitouchActions() throws {
        #expect(GestureConfig.default.excludedBundleIDs.isEmpty)
        let resolved = GestureConfig.default.resolve()
        #expect(resolved.warnings.isEmpty)
        let close = try KeyShortcut(parsing: "cmd+w")
        let newTab = try KeyShortcut(parsing: "cmd+t")
        #expect(resolved.bindings == [.threeFingerTap: .commandClick, .twoAnchorTipTapLeft: .focusedShortcut(close),
                                      .twoAnchorTipTapRight: .focusedShortcut(newTab)])
        let encoded = try JSONEncoder().encode(GestureConfig.default)
        #expect(try JSONDecoder().decode(GestureConfig.self, from: encoded) == .default)
    }

    @Test func customizedActionsRoundTripThroughTheSettingsField() throws {
        let focused = try GestureAction(parsing: " Focus + Cmd + W ")
        #expect(try GestureAction(parsing: focused.text) == focused)
        #expect(try GestureAction(parsing: "CMD + Click") == .commandClick)
        #expect(throws: KeyShortcut.ParseError.empty) { try GestureAction(parsing: "focus+") }
    }

    @Test func storedWindowChoiceAndCloseChordStayDistinct() throws {
        for key in ["cmd+w", "cmd+t", "shift+cmd+w", "cmd+[", "escape", "keycode:10"] {
            let shortcut = try KeyShortcut(parsing: key)
            let plain = try GestureAction(parsing: key), focused = try GestureAction(parsing: "focus+" + key)
            #expect(plain == .shortcut(shortcut))
            #expect(focused == .focusedShortcut(shortcut))
            #expect(try GestureAction(parsing: plain.text) == plain)
            #expect(try GestureAction(parsing: focused.text) == focused)
        }
        #expect(try KeyShortcut(parsing: "Command+keycode:13").sameKeys(as: .commandW))
        #expect(try !KeyShortcut(parsing: "shift+cmd+w").sameKeys(as: .commandW))
    }

    @Test func anInvalidThreeFingerHoldCannotDisableValidTipTaps() throws {
        let config = GestureConfig(gestures: ["threeFingerHold": "invalid", "threeAnchorTipTapRight": "focus+cmd+t",
                                              "threeAnchorTipTapLeft": "cmd+click"])
        let resolved = config.resolve()
        #expect(resolved.inactiveBindings.isEmpty)
        #expect(resolved.configuredBindings == resolved.bindings)
        #expect(resolved.bindings[.threeAnchorTipTapRight] == .focusedShortcut(try KeyShortcut(parsing: "cmd+t")))
        #expect(resolved.bindings[.threeAnchorTipTapLeft] == .commandClick)
        #expect(resolved.warnings == [.invalidShortcut(gesture: "threeFingerHold", .unknownToken("invalid"))])
    }

    @Test func upstreamConfigKeepsItsShortcutsAndHasNoExclusions() throws {
        let json = #"{"gestures":{"fourFingerTap":"cmd+w"}}"#
        let old = try JSONDecoder().decode(GestureConfig.self, from: Data(json.utf8))
        #expect(old.excludedBundleIDs.isEmpty)
        #expect(old.resolve().bindings == [.fourFingerTap: .shortcut(try KeyShortcut(parsing: "cmd+w"))])
    }

    @Test func configReportsBadEntriesAndKeepsGoodOnes() {
        let config = GestureConfig(gestures: ["fourFingerTap": "cmd+w", "bogus": "cmd+a", "tipTapLeft": "cmd+"])
        let resolved = config.resolve()
        #expect(resolved.bindings == [.fourFingerTap: .shortcut(try! KeyShortcut(parsing: "cmd+w"))])
        #expect(resolved.warnings.count == 2)
    }
}

extension KeyShortcutTests {
    @Test func onlyExactPointerCommandWRequestsTheCloseCompletion() throws {
        for chord in ["focus+cmd+w", "FOCUS+Command+keycode:13", "focus+⌘+w"] {
            #expect(try GestureAction(parsing: chord).isPointerClose)
        }
        for chord in ["cmd+w", "focus+shift+cmd+w", "focus+cmd+t", "cmd+click", "focus+cmd+fn+w"] {
            #expect(try !GestureAction(parsing: chord).isPointerClose)
        }
    }
}
