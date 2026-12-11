import Foundation
import GestureCore
import Testing
import os
@testable import BetterGestures

struct StationaryTipTapPipelineTests {
    private enum Input { case still, movedAndParked, changedIDs, external, nativeDragOff, rightButton, rightAlreadyDown, claimedClick, missingSize, clickDuringTap }
    private func run(_ input: Input, dragOptimization: Bool = true) throws -> ([GestureAction], Int) {
        let now = OSAllocatedUnfairLock(initialState: 10.0)
        let actions = OSAllocatedUnfairLock(initialState: [GestureAction]())
        let releases = OSAllocatedUnfairLock(initialState: 0)
        let pipeline = TouchPipeline(captureAction: { action, _, _ in
            actions.withLock { $0.append(action) }
            return { .sent }
        }, hardwareButtonDown: { _ in true }, uptime: { now.withLock { $0 } })
        let left = try GestureAction(parsing: "f6"), right = try GestureAction(parsing: "f7")
        var settings = TouchPipeline.Settings(enabled: true, bindings: [.threeAnchorTipTapLeft:left, .threeAnchorTipTapRight:right,
                  .twoAnchorTipTapLeft:try .init(parsing:"f8"), .fourFingerTap:try .init(parsing:"f9")],
                  optimizeThreeFingerDrag: dragOptimization, nativeThreeFingerDragEnabled: input != .nativeDragOff)
        settings.tuning.tipTapAnchorMinHold = 0.10
        if input == .claimedClick { settings.bindings[.threeFingerClick] = try .init(parsing:"f10") }
        pipeline.apply(settings)
        if input != .missingSize { pipeline.setDragSurfaces([1: CGSize(width:156,height:96)]) }
        pipeline.setDragReleaseHandler { _ in releases.withLock { $0 += 1 } }
        var frame = 0
        var dx = 0.0
        var ids = [1,2,3]
        let press = TrackpadPress(device:1,button:input == .rightButton ? .right : .left,id:8,generation:0,
                                  downUptime:10.471,eventUptime:10.471)
        func feed(_ side: Double? = nil) {
            frame += 1
            let t = 10 + Double(frame)*0.008
            now.withLock { $0 = t }
            let anchors = zip(ids,[0.40,0.50,0.60]).map { TouchPoint(id:$0.0, phase:.touching, x:$0.1+dx, y:0.53) }
            let fourth = side.map { [TouchPoint(id:4,phase:.touching,x:$0,y:0.55,pressure:0)] } ?? []
            pipeline.handle(.init(timestamp:t+1000,frameID:frame,deviceID:1,builtIn:input != .external,touches:anchors+fourth))
        }
        for _ in 0..<58 { feed() }
        now.withLock { $0 = 10.472 }
        let priorRight = TrackpadPress(device: 1, button: .right, id: 7, generation: 0)
        if input == .rightAlreadyDown { _ = pipeline.handlePress(priorRight, .down) }
        #expect(pipeline.handlePress(press, .down) == (input == .claimedClick))
        // Releasing the other button cannot retroactively qualify this left down.
        if input == .rightAlreadyDown { _ = pipeline.handlePress(priorRight, .up) }
        if input == .movedAndParked { dx = 0.025 }
        if input == .changedIDs { ids = [1,2,9] }
        for _ in 0..<35 { feed() }
        if input == .clickDuringTap {
            let other = TrackpadPress(device:1,button:.right,id:9,generation:0)
            feed(0.25); _ = pipeline.handlePress(other,.down); _ = pipeline.handlePress(other,.up); feed()
        } else {
            for side in [0.24,0.76,0.24] {
                for _ in 0..<7 { feed(side) }
                for _ in 0..<5 { feed() }
            }
        }
        _ = pipeline.handlePress(press,.up)
        return (actions.withLock { $0 }, releases.withLock { $0 })
    }

    @Test(arguments: [true,false]) func aStationaryNativePressCanRepeatAndAlternate(optimization: Bool) throws {
        let (actions,releases) = try run(.still, dragOptimization:optimization)
        #expect(actions.map(\.text) == ["f6","f7","f6"])
        #expect(releases == 0)
    }

    @Test func actualMovementReplacementsAndOtherOwnersKeepTheirExistingPolicies() throws {
        for scenario in [Input.movedAndParked,.changedIDs,.external,.nativeDragOff,.rightButton,.rightAlreadyDown,.missingSize,.clickDuringTap] {
            let (actions,releases) = try run(scenario)
            #expect(actions.isEmpty, "Unexpected action for \(scenario)")
            #expect(releases == 0)
        }
        #expect(try run(.claimedClick).0.map(\.text) == ["f10"])
    }
}
