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
}
