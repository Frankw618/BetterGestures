import Foundation
import GestureCore

struct ConfigStore {
    static let defaultFileURL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent(".config/better-gestures/config.json")

    let fileURL: URL
    /// A cold start has no active gestures until a file has been decoded or created.
    var config: GestureConfig?
    private var backupBeforeSave = false

    init(fileURL: URL = Self.defaultFileURL) {
        self.fileURL = fileURL
    }

    mutating func reload() throws {
        do {
            let data: Data
            do {
                data = try Data(contentsOf: fileURL)
            } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
                try write(.default)
                config = .default
                backupBeforeSave = false
                return
            }
            config = try JSONDecoder().decode(GestureConfig.self, from: data)
            backupBeforeSave = false
        } catch {
            // Keep any config that was successfully loaded earlier in this process.
            backupBeforeSave = true
            throw error
        }
    }

    mutating func save() throws {
        guard let config else { return }
        if backupBeforeSave {
            let backup = fileURL.appendingPathExtension("bak")
            try Data(contentsOf: fileURL).write(to: backup, options: .atomic)
            backupBeforeSave = false
        }
        try write(config)
    }

    private func write(_ config: GestureConfig) throws {
        try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        var data = try encoder.encode(config)
        data.append(0x0A)
        try data.write(to: fileURL, options: .atomic)
    }
}
