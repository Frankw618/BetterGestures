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
            other.tuning.doubleTapWindow = 0.4
            try other.save()
            let bytes = try Data(contentsOf: store.fileURL)
            store.tuning.tapMaxDuration = 0.7
            store.tuning.doubleTapWindow = 0.35
            #expect(throws: ConfigStore.Conflict(field: "tuning.doubleTapWindow")) { try store.save() }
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
        let input = #"{"gestures":{},"tuning":{"holdDuration":3,"doubleTapWindow":30,"tapMaxMovement":2}}"#
        let custom = try JSONDecoder().decode(GestureConfig.self, from: Data(input.utf8))
        #expect(custom.tuning.holdDuration == 3)
        #expect(custom.tuning.doubleTapWindow == 30)
        #expect(custom.tuning.tapMaxMovement == 2)
        for (field, value) in [("tapMaxDuration", "-1"), ("doubleTapWindow", "1e20")] {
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
