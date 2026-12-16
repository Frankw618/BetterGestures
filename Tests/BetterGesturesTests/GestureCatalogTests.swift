import GestureCore
import Testing
@testable import BetterGestures

struct GestureCatalogTests {
    @Test func labelsAndGestureFeedbackUseEnglishWithoutABundle() {
        #expect(GestureGroup.allCases.map(\.title) == ["Single tap", "Hold", "Clicks", "TipTap"])
        #expect(Gesture.threeFingerTap.rowTitle == "3 fingers")
        #expect(Gesture.twoAnchorTipTapLeft.title == "TipTap left · 2 resting")
        #expect(Gesture.threeAnchorTipTapRight.subtitle == "With three fingers resting, tap to their right")
        #expect(GestureOutcome.close(.restored).label == "Sent · Original window restored")
        #expect(GestureOutcome.timedOut.label == "Timed out")
        #expect(GestureConfig.Warning.unknownGesture("custom").text == "Unknown gesture: custom")
        #expect(RejectionReason.anchorLifted.text == "resting finger lifted")
        #expect(TrackpadDevice(id: 1, familyID: 0, builtIn: true, width: 0, height: 0).name == "Built-in trackpad")
    }

    @Test func previewKeepsItsShapeWhenSensorDimensionsAreMissing() {
        var device = TrackpadDevice(id: 1, familyID: 0, builtIn: false, width: 140, height: 80)
        #expect(device.previewAspectRatio == 1.75)
        device.width = 0
        #expect(device.previewAspectRatio == 1.5)
        device.width = 140
        device.height = 0
        #expect(device.previewAspectRatio == 1.5)
    }

    @Test func handEditedTuningValuesFitTheLabelAndKeepSmallPositiveThresholdsDistinctFromZero() {
        #expect(GestureMeasurement.distance(.greatestFiniteMagnitude).count < 24)
        #expect(GestureMeasurement.axisDistances(1e90, width: 140, height: 80).count < 55)
        #expect(GestureMeasurement.distance(1e-100) != GestureMeasurement.distance(0))
        #expect(GestureMeasurement.duration(1e-100) != GestureMeasurement.duration(0))
    }

    @Test func gesturesAppearOnceAndKeepTheirConfigIdentifiers() {
        let displayed = GestureGroup.allCases.flatMap(\.gestures)
        #expect(displayed.count == 15)
        #expect(GestureGroup.allCases.map { $0.gestures.count } == [3, 3, 3, 6])
        #expect(displayed.count == Gesture.allCases.count)
        #expect(Set(displayed) == Set(Gesture.allCases))
        for gesture in displayed {
            #expect(Gesture.matching(gesture.kind) == gesture)
            #expect(Gesture(rawValue: gesture.rawValue) == gesture)
            if case .tipTap(_, let right) = gesture.kind {
                #expect(gesture.title.contains(right ? "right" : "left"))
                #expect(gesture.subtitle?.hasSuffix(right ? "right" : "left") == true)
            } else {
                #expect(gesture.subtitle == nil)
                #expect(gesture.title.first == gesture.rowTitle.first)
            }
        }
        #expect(GestureGroup.tipTap.gestures == [.tipTapLeft, .tipTapRight, .twoAnchorTipTapLeft,
                                                  .twoAnchorTipTapRight, .threeAnchorTipTapLeft, .threeAnchorTipTapRight])
    }

    @Test func aThresholdRejectionShowsDistinctValuesEvenWhenTheyRoundToTheSameLabel() {
        for (value, limit, unit) in [(0.03023, 0.03, RecognizerTuning.Field.Unit.distance),
                                     (0.3001, 0.3000, .duration),
                                     (0.03.nextDown, 0.03, .distance)] {
            let (actual, threshold) = GestureMeasurement.comparison(value, limit, as: unit)
            #expect(actual != threshold)
        }
        let (actual, threshold) = GestureMeasurement.comparison(0.03023, 0.03, as: .distance)
        let reason = RejectionReason.tapperMoved(0.03023, limit: 0.03).text
        #expect(reason.contains(actual) && reason.contains(threshold))
    }
}
