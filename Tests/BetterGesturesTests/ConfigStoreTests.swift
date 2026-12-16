import Foundation
import GestureCore
import Testing
@testable import BetterGestures

struct ConfigStoreTests {
    private func withStore(_ body: (inout ConfigStore) throws -> Void) throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        var store = ConfigStore(fileURL: directory.appendingPathComponent("config.json"))
        try body(&store)
    }

    @Test func missingFileCreatesDefaultMappings() throws {
        try withStore { store in
            try store.reload()
            #expect(store.config == .default)
            let saved = try JSONDecoder().decode(GestureConfig.self, from: Data(contentsOf: store.fileURL))
            #expect(saved == .default)
        }
    }

    @Test func corruptColdStartKeepsGesturesInactiveUntilRepair() throws {
        try withStore { store in
            let broken = Data("{".utf8)
            try broken.write(to: store.fileURL)
            #expect(throws: DecodingError.self) { try store.reload() }
            #expect(store.config == nil)
            try store.save()
            #expect(try Data(contentsOf: store.fileURL) == broken)

            let repaired = GestureConfig(gestures: ["threeFingerTap": "cmd+click"])
            try JSONEncoder().encode(repaired).write(to: store.fileURL)
            try store.reload()
            #expect(store.config == repaired)
        }
    }

    @Test func corruptReloadKeepsCustomBindingsAndBacksUpBeforeSaving() throws {
        try withStore { store in
            let custom = GestureConfig(gestures: ["twoAnchorTipTapRight": "focus+cmd+t"])
            try JSONEncoder().encode(custom).write(to: store.fileURL)
            try store.reload()
            let broken = Data("invalid JSON".utf8)
            try broken.write(to: store.fileURL)
            #expect(throws: DecodingError.self) { try store.reload() }
            #expect(store.config == custom)
            try store.save()
            let backup = store.fileURL.deletingLastPathComponent().appendingPathComponent("config.json.bak")
            #expect(try Data(contentsOf: backup) == broken)
            #expect(try JSONDecoder().decode(GestureConfig.self, from: Data(contentsOf: store.fileURL)) == custom)
        }
    }

    @Test func repairWithoutAnEditRestoresTheLastValidDocumentExactly() throws {
        try withStore { store in
            let old = Data(#"{"gestures":{"tipTapLeft":"cmd+[","threeFingerSwipeUp":"cmd+t"},"tuning":{"doubleTapWindow":0.5},"other":1}"#.utf8)
            try old.write(to: store.fileURL)
            try store.reload()
            let broken = Data("{".utf8)
            try broken.write(to: store.fileURL)
            #expect(throws: DecodingError.self) { try store.reload() }
            try store.save()
            #expect(try Data(contentsOf: store.fileURL) == old)
            #expect(try Data(contentsOf: store.fileURL.appendingPathExtension("bak")) == broken)
            store.setBinding("cmd+]", for: .tipTapRight)
            try store.save()
            let edited = try String(contentsOf: store.fileURL, encoding: .utf8)
            #expect(!edited.contains("threeFingerSwipeUp") && !edited.contains("doubleTapWindow"))
        }
    }

    @Test func agreeingWithAnExternalEditDoesNotIntroduceANewConflict() throws {
        try withStore { store in
            try store.reload()
            let external = Data(#"{"gestures":{"threeFingerHold":"a","threeAnchorTipTapLeft":"b"}}"#.utf8)
            try external.write(to: store.fileURL)
            store.setBinding("a", for: .threeFingerHold)
            try store.save()
            #expect(try Data(contentsOf: store.fileURL) == external)
            #expect(store.config?.resolve().inactiveBindings == [.threeAnchorTipTapLeft])
        }
    }

    @Test func unrelatedExternalEditsAndUnknownFieldsSurviveSaving() throws {
        try withStore { store in
            try Data(#"{"gestures":{"threeFingerTap":"cmd+t"},"tuning":{"tapMaxDuration":0.3}}"#.utf8).write(to: store.fileURL)
            try store.reload()
            let external = #"{"gestures":{"threeFingerTap":"cmd+t","fourFingerTap":"cmd+q"},"tuning":{"tapMaxDuration":0.3,"holdDuration":3,"future":7},"futureFeature":true,"excludedBundleIDs":["other.app"]}"#
            try Data(external.utf8).write(to: store.fileURL)
            store.setBinding(nil, for: .threeFingerTap)
            store.tuning.tapMaxDuration = 0.6
            try store.save()
            #expect(store.config?.gestures == ["fourFingerTap": "cmd+q"])
            #expect(store.config?.tuning.holdDuration == 3)
            #expect(store.config?.tuning.tapMaxDuration == 0.6)
            #expect(store.config?.excludedBundleIDs == ["other.app"])
            let saved = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: store.fileURL)) as? [String: Any])
            #expect(saved["futureFeature"] as? Bool == true)
            #expect((saved["tuning"] as? [String: Double]) == ["tapMaxDuration": 0.6, "holdDuration": 3, "future": 7])
        }
    }

    @Test func sameFieldConflictKeepsDiskAndCanBeRetried() throws {
        try withStore { store in
            try store.reload()
            var other = ConfigStore(fileURL: store.fileURL)
            try other.reload()
            other.setBinding("cmd+t", for: .threeFingerTap)
            try other.save()
            let bytes = try Data(contentsOf: store.fileURL)
            store.setBinding(nil, for: .threeFingerTap)
            #expect(throws: ConfigStore.Conflict(field: "gestures.threeFingerTap")) { try store.save() }
            #expect(try Data(contentsOf: store.fileURL) == bytes)
            #expect(store.config == other.config)
            store.setBinding(nil, for: .threeFingerTap)
            try store.save()
            try other.reload()
            #expect(other.config?.gestures["threeFingerTap"] == nil)
        }
    }

    @Test func legacySwipeSettingsStayInactiveAndArePrunedOnTheNextEdit() throws {
        try withStore { store in
            let old = Data(#"{"gestures":{"threeFingerSwipeLeft":"cmd+w","threeFingerTap":"cmd+click","futureGesture":"cmd+t"},"tuning":{"swipeMinDistance":0,"swipeMaxOffAxisRatio":0.6,"swipeMinFingerAgreement":1.1,"futureThreshold":7}}"#.utf8)
            try old.write(to: store.fileURL)
            try store.reload()
            let config = try #require(store.config)
            #expect(config.resolve().bindings == [.threeFingerTap: .commandClick])
            #expect(config.resolve().warnings == [.unknownGesture("futureGesture")])
            #expect(try Data(contentsOf: store.fileURL) == old)

            store.tuning.holdDuration = 0.7
            try store.save()
            let saved = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: store.fileURL)) as? [String: Any])
            #expect(saved["gestures"] as? [String: String] == ["threeFingerTap": "cmd+click", "futureGesture": "cmd+t"])
            #expect(saved["tuning"] as? [String: Double] == ["holdDuration": 0.7, "futureThreshold": 7])
            #expect(saved["excludedBundleIDs"] == nil)
        }
    }

    @Test func conflictingTuningResetLeavesEntireExternalDocumentUntouched() throws {
        try withStore { store in
            try store.reload()
            var other = ConfigStore(fileURL: store.fileURL)
            try other.reload()
            other.tuning.holdDuration = 0.8
            try other.save()
            let bytes = try Data(contentsOf: store.fileURL)
            store.tuning.tapMaxDuration = 0.7
            store.tuning.holdDuration = 0.7
            #expect(throws: ConfigStore.Conflict(field: "tuning.holdDuration")) { try store.save() }
            #expect(try Data(contentsOf: store.fileURL) == bytes)
            #expect(store.config == other.config)
        }
    }

    @Test func aNewCorruptRevisionCannotReplaceAnUnreviewedFile() throws {
        try withStore { store in
            try store.reload()
            try Data("corrupt-A".utf8).write(to: store.fileURL)
            #expect(throws: DecodingError.self) { try store.reload() }
            let new = Data("corrupt-B".utf8)
            try new.write(to: store.fileURL)
            store.setBinding(nil, for: .threeFingerTap)
            #expect(throws: DecodingError.self) { try store.save() }
            #expect(try Data(contentsOf: store.fileURL) == new)
            #expect(!FileManager.default.fileExists(atPath: store.fileURL.appendingPathExtension("bak").path))
            #expect(store.config == .default)
        }
    }

    @Test func validatesTuningWhileKeepingSafeHandEditedValues() throws {
        for field in RecognizerTuning.Field.allCases {
            #expect(field.accepts(field.sliderRange.lowerBound))
            #expect(field.accepts(field.sliderRange.upperBound))
            #expect(!field.accepts(-1))
            #expect(!field.accepts(.infinity))
        }
        let input = #"{"gestures":{},"tuning":{"holdDuration":3,"tipTapMaxDuration":30,"tapMaxMovement":2}}"#
        let custom = try JSONDecoder().decode(GestureConfig.self, from: Data(input.utf8))
        #expect(custom.tuning.holdDuration == 3)
        #expect(custom.tuning.tipTapMaxDuration == 30)
        #expect(custom.tuning.tapMaxMovement == 2)
        for (field, value) in [("tapMaxDuration", "-1"), ("tipTapMaxDuration", "1e20")] {
            let bytes = Data("{\"gestures\":{},\"tuning\":{\"\(field)\":\(value)}}".utf8)
            #expect(throws: DecodingError.self) { try JSONDecoder().decode(GestureConfig.self, from: bytes) }
        }
        #expect(GestureMeasurement.duration(0.35) == "350 ms")
        #expect(!GestureMeasurement.duration(1e20).isEmpty)
        #expect(!GestureMeasurement.duration(.greatestFiniteMagnitude).isEmpty)
        let distances = GestureMeasurement.axisDistances(0.1, width: 140, height: 80)
        #expect(distances.contains("↔ ≈ 14") && distances.contains("↕ ≈ 8"))
    }

    @Test func concurrentStoresMergeIndependentFields() throws {
        try withStore { store in
            try store.reload()
            let original = store
            DispatchQueue.concurrentPerform(iterations: 2) { index in
                var editor = original
                editor.setBinding("cmd+t", for: index == 0 ? .fourFingerTap : .fiveFingerTap)
                do { try editor.save() } catch { Issue.record(error) }
            }
            try store.reload()
            #expect(store.config?.gestures["fourFingerTap"] == "cmd+t")
            #expect(store.config?.gestures["fiveFingerTap"] == "cmd+t")
        }
    }

    @Test func currentMappingsSurviveLoadingAndAPartialEditWithRetiredSettings() throws {
        try withStore { store in
            let original = Data(#"""
            {"gestures":{"threeFingerTap":"cmd+click","tipTapLeft":"cmd+[","twoAnchorTipTapLeft":"focus+cmd+w","twoAnchorTipTapRight":"focus+cmd+t",
            "threeFingerDoubleTap":"cmd+z","fourFingerDoubleTap":"cmd+x","fiveFingerDoubleTap":"a","twoFingerTipTapLeft":"cmd+q","twoFingerTipTapRight":"cmd+w","futureGesture":"b"},
            "tuning":{"doubleTapWindow":"old","tipTapPairWindow":-1,"tipTapAnchorMinHold":0.1,"futureThreshold":17},"future":{"keep":true},"excludedBundleIDs":["a","b"]}
            """#.utf8)
            try original.write(to: store.fileURL)
            try store.reload()
            try store.save() // No edit. Leave the rollback file byte-for-byte intact.
            #expect(try Data(contentsOf: store.fileURL) == original)
            let expected: [Gesture: GestureAction] = [
                .threeFingerTap: .commandClick, .tipTapLeft: .shortcut(try .init(parsing: "cmd+[")),
                .twoAnchorTipTapLeft: .focusedShortcut(try .init(parsing: "cmd+w")),
                .twoAnchorTipTapRight: .focusedShortcut(try .init(parsing: "cmd+t"))
            ]
            #expect(store.config?.resolve().bindings == expected)
            #expect(store.config?.resolve().warnings == [.unknownGesture("futureGesture")])
            store.tuning.holdDuration = 0.8
            try store.save()
            let json = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: store.fileURL)) as? [String: Any])
            let actions = Dictionary(uniqueKeysWithValues: expected.map { ($0.key.rawValue, $0.value.text) })
            #expect(json["gestures"] as? [String: String] == actions.merging(["futureGesture": "b"]) { _, b in b })
            #expect(json["excludedBundleIDs"] as? [String] == ["a", "b"])
            #expect(json["future"] as? [String: Bool] == ["keep": true])
            #expect(json["tuning"] as? [String: Double] == ["tipTapAnchorMinHold": 0.1, "holdDuration": 0.8, "futureThreshold": 17])
            try store.reload()
            #expect(store.config?.resolve().bindings == expected)
        }
    }

    @Test(arguments: [GestureCore.Gesture.threeAnchorTipTapLeft, .threeAnchorTipTapRight], [false, true])
    func secondIncompatibleAssignmentIsRejected(tip: GestureCore.Gesture, holdFirst: Bool) throws {
        try withStore { store in
            try store.reload()
            let first: Gesture = holdFirst ? .threeFingerHold : tip
            let second: Gesture = holdFirst ? tip : .threeFingerHold
            store.setBinding("cmd+t", for: first)
            try store.save()
            let saved = try Data(contentsOf: store.fileURL)
            store.setBinding("cmd+w", for: second)
            let error: ConfigStore.BindingConflict = holdFirst ? .removeHoldFirst : .removeTipTapsFirst
            #expect(throws: error) { try store.save() }
            #expect(try Data(contentsOf: store.fileURL) == saved)
            #expect(store.config?.gestures[first.rawValue] == "cmd+t")
            #expect(store.config?.gestures[second.rawValue] == nil)
        }
    }

    @Test(arguments: [true, false])
    func crossFieldConflictFromConcurrentEditorsNeverOverwritesDisk(holdSavedFirst: Bool) throws {
        try withStore { store in
            try store.reload()
            var concurrent = ConfigStore(fileURL: store.fileURL)
            try concurrent.reload()
            let first: Gesture = holdSavedFirst ? .threeFingerHold : .threeAnchorTipTapRight
            let second: Gesture = holdSavedFirst ? .threeAnchorTipTapRight : .threeFingerHold
            store.setBinding("a", for: first)
            concurrent.setBinding("b", for: second)
            try store.save()
            let saved = try Data(contentsOf: store.fileURL)
            let error: ConfigStore.BindingConflict = holdSavedFirst ? .removeHoldFirst : .removeTipTapsFirst
            #expect(throws: error) { try concurrent.save() }
            #expect(concurrent.config == store.config)
            #expect(try Data(contentsOf: store.fileURL) == saved)
        }
    }

    @Test func conflictMessageNamesOnlyTheOccupiedDirectionsInUIOrderAfterAConcurrentSave() throws {
        let left = Gesture.threeAnchorTipTapLeft, right = Gesture.threeAnchorTipTapRight
        for assignments in [[left], [right], [left, right], [right, left]] {
            try withStore { editor in
                try editor.reload()
                var other = editor
                editor.setBinding("a", for: .threeFingerHold)
                for gesture in assignments { other.setBinding("b", for: gesture) }
                try other.save()
                #expect(throws: ConfigStore.BindingConflict.removeTipTapsFirst) { try editor.save() }
                let error = ConfigStore.BindingConflict.removeTipTapsFirst
                let expectedTitles = [left, right].filter(assignments.contains).map(\.title)
                #expect(error.inlineMessage(for: editor.resolved, title: \.title)
                        == error.localizedDescription + "\n" + expectedTitles.joined(separator: " and "))
                let hold = ConfigStore.BindingConflict.removeHoldFirst
                #expect(hold.inlineMessage(for: editor.resolved, title: \.title) == hold.localizedDescription)
            }
        }
    }

    @Test(arguments: [true, false])
    func handEditedConflictsRemainVisibleUntilEitherSideIsCleared(clearHold: Bool) throws {
        try withStore { store in
            let old = Data(#"{"gestures":{"threeFingerHold":"a","threeAnchorTipTapLeft":"b","threeAnchorTipTapRight":"focus+c"},"future":1}"#.utf8)
            try old.write(to: store.fileURL)
            try store.reload()
            let hold: Gesture = .threeFingerHold, left: Gesture = .threeAnchorTipTapLeft, right: Gesture = .threeAnchorTipTapRight
            let initial = try #require(store.config?.resolve())
            #expect(initial.inactiveBindings == [left, right])
            #expect(Set(initial.configuredBindings.keys) == [hold, left, right])
            #expect(Set(initial.bindings.keys) == [hold])
            #expect(initial.warnings == [.threeAnchorTipTapsPaused])
            #expect(try Data(contentsOf: store.fileURL) == old)
            store.setBinding("d", for: .fiveFingerHold) // No implicit deletion while saving another row.
            try store.save()
            if clearHold {
                store.setBinding(nil, for: hold)
                try store.save()
                try store.reload()
                #expect(store.config?.resolve().bindings[left]?.text == "b")
                #expect(store.config?.resolve().bindings[right]?.text == "focus+c")
            } else {
                for tip in [left, right] {
                    store.setBinding(nil, for: tip)
                    try store.save()
                    try store.reload()
                    #expect(store.config?.resolve().bindings[hold]?.text == "a")
                    #expect(store.config?.resolve().configuredBindings[tip] == nil)
                }
            }
            #expect(store.config?.resolve().warnings.isEmpty == true)
            #expect(store.config?.resolve().inactiveBindings.isEmpty == true)
        }
    }

    @Test func failedBackupKeepsTheCorruptFileAndCanBeRetried() throws {
        try withStore { store in
            try store.reload()
            let broken = Data("broken".utf8)
            try broken.write(to: store.fileURL)
            #expect(throws: DecodingError.self) { try store.reload() }
            let backup = store.fileURL.appendingPathExtension("bak")
            try FileManager.default.createDirectory(at: backup, withIntermediateDirectories: false)
            #expect(throws: (any Error).self) { try store.save() }
            #expect(try Data(contentsOf: store.fileURL) == broken)
            try FileManager.default.removeItem(at: backup)
            try store.save()
            #expect(try Data(contentsOf: backup) == broken)
            #expect(try JSONDecoder().decode(GestureConfig.self, from: Data(contentsOf: store.fileURL)) == .default)
        }
    }

    @Test func repairAlsoRestoresUnknownFieldsFromTheLastValidFile() throws {
        try withStore { store in
            let old = Data(#"{"gestures":{},"newerOption":"keep","tuning":{"newerThreshold":7},"excludedBundleIDs":["z.app","a.app"]}"#.utf8)
            try old.write(to: store.fileURL)
            try store.reload()
            let broken = Data("{".utf8)
            try broken.write(to: store.fileURL)
            #expect(throws: DecodingError.self) { try store.reload() }
            store.setBinding("cmd+t", for: .fourFingerTap)
            try store.save()
            let data = try Data(contentsOf: store.fileURL)
            let json = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
            #expect(json["newerOption"] as? String == "keep")
            #expect(json["tuning"] as? [String: Int] == ["newerThreshold": 7])
            #expect(json["excludedBundleIDs"] as? [String] == ["z.app", "a.app"])
            #expect(try JSONDecoder().decode(GestureConfig.self, from: data).gestures["fourFingerTap"] == "cmd+t")
            #expect(try Data(contentsOf: store.fileURL.appendingPathExtension("bak")) == broken)
        }
    }
}

extension ConfigStoreTests {
    @Test func editorUsesCommittedBindingsAndConflictsFromBothDirections() throws {
        try withStore { store in
            let imported = GestureConfig(gestures: ["threeFingerHold": "cmd+h", "threeAnchorTipTapLeft": "cmd+l"])
            try JSONEncoder().encode(imported).write(to: store.fileURL)
            var editor = GestureConfigEditor(fileURL: store.fileURL)
            editor.reload()
            #expect(editor.resolved?.inactiveBindings == [.threeAnchorTipTapLeft])
            editor.setAction(.commandClick, for: .threeAnchorTipTapRight)
            #expect(editor.bindingConflict?.gesture == .threeAnchorTipTapRight)
            #expect(editor.errorMessage == nil)
            #expect(editor.resolved?.configuredBindings[.threeAnchorTipTapRight] == nil)
            editor.setAction(nil, for: .threeFingerHold)
            #expect(editor.bindingConflict == nil && editor.resolved?.inactiveBindings == [])
            editor.setAction(.commandClick, for: .threeFingerHold)
            #expect(editor.bindingConflict?.gesture == .threeFingerHold)
            #expect(editor.bindingConflict?.message.contains(Gesture.threeAnchorTipTapLeft.title) == true)
            editor.setAction(try .init(parsing: "focus+cmd+t"), for: .twoAnchorTipTapRight)
            try store.reload()
            #expect(editor.resolved == store.config?.resolve())
            #expect(store.config?.gestures["twoAnchorTipTapRight"] == "focus+cmd+t")
            #expect(editor.errorMessage == nil && editor.bindingConflict == nil)
        }
    }

    @Test func editorKeepsActiveBindingsDuringReloadFailureAndRevertsAConcurrentEdit() throws {
        try withStore { store in
            var editor = GestureConfigEditor(fileURL: store.fileURL)
            editor.reload()
            try store.reload()
            store.setBinding("cmd+d", for: .threeFingerTap)
            try store.save()
            editor.setAction(nil, for: .threeFingerTap)
            #expect(editor.errorMessage != nil && editor.bindingConflict == nil)
            #expect(editor.resolved == store.config?.resolve())
            try Data("{".utf8).write(to: store.fileURL)
            editor.reload()
            #expect(editor.errorMessage != nil && editor.hasUsableConfig)
            #expect(editor.resolved == store.config?.resolve())
            editor.tuning.tapMaxDuration = 0.41
            editor.save()
            try store.reload()
            #expect(store.tuning.tapMaxDuration == 0.41)
            #expect(editor.errorMessage == nil)
        }
    }
}
