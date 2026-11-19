import GestureCore
import Testing
@testable import BetterGestures

struct GestureCatalogTests {
    @Test func previewKeepsItsShapeWhenSensorDimensionsAreMissing() {
        var device = TouchSource.Device(id: 1, familyID: 0, builtIn: false, width: 140, height: 80)
        #expect(device.previewAspectRatio == 1.75)
        device.width = 0
        #expect(device.previewAspectRatio == 1.5)
        device.width = 140
        device.height = 0
        #expect(device.previewAspectRatio == 1.5)
    }

    @Test func handEditedTuningValuesFitTheLabelAndKeepSmallPositiveThresholdsDistinctFromZero() {
        #expect(GestureMeasurement.distance(.greatestFiniteMagnitude).count < 24)
        #expect(GestureMeasurement.ratio(.greatestFiniteMagnitude).count < 24)
        #expect(GestureMeasurement.axisDistances(1e90, width: 140, height: 80).count < 55)
        #expect(GestureMeasurement.distance(1e-100) != GestureMeasurement.distance(0))
        #expect(GestureMeasurement.ratio(1e-100) != GestureMeasurement.ratio(0))
        #expect(GestureMeasurement.duration(1e-100) != GestureMeasurement.duration(0))
    }

    @Test func gesturesAppearOnceAndKeepTheirConfigIdentifiers() {
        let displayed = GestureGroup.allCases.flatMap(\.gestures)
        #expect(displayed.count == Gesture.allCases.count)
        #expect(Set(displayed) == Set(Gesture.allCases))
        for gesture in displayed {
            #expect(Gesture.matching(gesture.kind) == gesture)
            #expect(Gesture(rawValue: gesture.rawValue) == gesture)
        }
        #expect(GestureGroup.tipTap.gestures == [.tipTapLeft, .tipTapRight, .twoAnchorTipTapLeft,
                                                  .twoAnchorTipTapRight, .twoFingerTipTapLeft, .twoFingerTipTapRight])
    }

    @Test func aThresholdRejectionShowsDistinctValuesEvenWhenTheyRoundToTheSameLabel() {
        for (value, limit, unit) in [(0.03023, 0.03, RecognizerTuning.Field.Unit.distance),
                                     (0.3001, 0.3000, .duration), (0.5501, 0.55, .ratio),
                                     (0.03.nextDown, 0.03, .distance)] {
            let (actual, threshold) = GestureMeasurement.comparison(value, limit, as: unit)
            #expect(actual != threshold)
        }
        let (actual, threshold) = GestureMeasurement.comparison(0.03023, 0.03, as: .distance)
        let reason = RejectionReason.tapperMoved(0.03023, limit: 0.03).text
        #expect(reason.contains(actual) && reason.contains(threshold))
    }

    @Test func everyPresetCanBeRecordedAndFoundByItsKeys() throws {
        for group in ShortcutPreset.groups {
            #expect(Set(group.presets.map(\.id)).count == group.presets.count)
            for preset in group.presets {
                let shortcut = try #require(preset.shortcut)
                #expect(ShortcutPreset.matching(shortcut) != nil)
            }
        }
        #expect(ShortcutPreset("Return", "invalid-key-name").shortcut == nil)
    }
}
