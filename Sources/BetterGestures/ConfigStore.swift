import Foundation
import GestureCore

struct ConfigStore {
    static let defaultFileURL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent(".config/better-gestures/config.json")

    struct Conflict: LocalizedError, Equatable {
        let field: String
        var errorDescription: String? {
            String(localized: "Dosyada da değiştirilen alan korundu: \(field). Değişikliği yeniden uygulayabilirsiniz.")
        }
    }

    enum BindingConflict: LocalizedError, Equatable {
        case removeHoldFirst, removeTipTapsFirst

        var errorDescription: String? {
            switch self {
            case .removeHoldFirst: String(localized: "Önce üç parmakla basılı tutma atamasını kaldırın.")
            case .removeTipTapsFirst: String(localized: "Önce üç sabit parmaklı TipTap atamalarını kaldırın.")
            }
        }

        /// The rejected save leaves the store at the coordinated disk revision, which can
        /// include an assignment the editor had not seen when recording the shortcut.
        func inlineMessage(for saved: GestureConfig?, title: (Gesture) -> String) -> String {
            guard self == .removeTipTapsFirst, let bindings = saved?.resolve().configuredBindings else { return localizedDescription }
            let titles = [Gesture.threeAnchorTipTapLeft, .threeAnchorTipTapRight].filter { bindings[$0] != nil }.map(title)
            guard !titles.isEmpty else { return localizedDescription }
            return localizedDescription + "\n" + ListFormatter.localizedString(byJoining: titles)
        }
    }

    let fileURL: URL
    /// A cold start has no active gestures until a file has been decoded or created.
    private(set) var config: GestureConfig?
    private struct Snapshot {
        let config: GestureConfig
        let bytes: Data
    }
    private var lastValid: Snapshot?
    private var failedReloadData: Data?

    init(fileURL: URL = Self.defaultFileURL) {
        self.fileURL = fileURL
    }

    mutating func setBinding(_ text: String?, for gesture: Gesture) {
        config?.gestures[gesture.rawValue] = text
    }

    var tuning: RecognizerTuning {
        get { config?.tuning ?? RecognizerTuning() }
        set { config?.tuning = newValue }
    }

    mutating func reload() throws {
        do {
            try load(Data(contentsOf: fileURL))
            return
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            // Recheck under coordination before creating the initial file.
        }
        try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Self.withCoordinatedFile(fileURL) { url in
            let data: Data
            do {
                data = try Data(contentsOf: url)
            } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
                let initial = try Self.encoded(.default)
                try initial.write(to: url, options: .atomic)
                accept(.default, bytes: initial)
                return
            }
            try load(data)
        }
    }

    private mutating func load(_ data: Data) throws {
        do {
            accept(try JSONDecoder().decode(GestureConfig.self, from: data), bytes: data)
        } catch {
            // Back up exactly the bytes that failed this explicit reload, before replacing them.
            failedReloadData = data
            throw error
        }
    }

    mutating func save() throws {
        guard let local = config, let previous = lastValid else { return }
        do {
            try Self.withCoordinatedFile(fileURL) { url in
                let bytes = try Data(contentsOf: url)
                if bytes == failedReloadData {
                    let replacement = try Self.merge(local: local, baseline: previous.config, disk: previous.config, bytes: previous.bytes)
                    let repaired = try JSONDecoder().decode(GestureConfig.self, from: replacement)
                    try bytes.write(to: url.appendingPathExtension("bak"), options: .atomic)
                    try replacement.write(to: url, options: .atomic)
                    accept(repaired, bytes: replacement)
                    return
                }
                let disk = try JSONDecoder().decode(GestureConfig.self, from: bytes)
                if local == previous.config {
                    accept(disk, bytes: bytes)
                    return
                }
                // On a conflict or write failure the UI returns to the valid version already on disk.
                accept(disk, bytes: bytes)
                let merged = try Self.merge(local: local, baseline: previous.config, disk: disk, bytes: bytes)
                let updated = try JSONDecoder().decode(GestureConfig.self, from: merged)
                if updated != disk {
                    try merged.write(to: url, options: .atomic)
                    accept(updated, bytes: merged)
                }
            }
        } catch {
            config = lastValid?.config
            throw error
        }
    }

    private mutating func accept(_ value: GestureConfig, bytes: Data) {
        config = value
        lastValid = Snapshot(config: value, bytes: bytes)
        failedReloadData = nil
    }

    /// Apply only fields edited in the app to the actual JSON, preserving sparse tuning and unknown keys.
    private static func merge(local: GestureConfig, baseline: GestureConfig, disk: GestureConfig, bytes: Data) throws -> Data {
        let object = try JSONSerialization.jsonObject(with: bytes)
        guard var json = object as? [String: Any] else { throw CocoaError(.propertyListReadCorrupt) }
        var gestures = disk.gestures
        let changed = Set(local.gestures.keys).union(baseline.gestures.keys).filter { local.gestures[$0] != baseline.gestures[$0] }
        for name in changed.sorted() {
            guard disk.gestures[name] == baseline.gestures[name] || disk.gestures[name] == local.gestures[name] else {
                throw Conflict(field: "gestures." + name)
            }
            gestures[name] = local.gestures[name]
        }
        // Check the combined assignments inside file coordination. Two editors can each
        // start with a valid file and introduce a conflict by editing different rows.
        // Leave existing external conflicts visible and clearable, including either of two paused rows.
        let inactive = GestureConfig(gestures: gestures).resolve().inactiveBindings
        if !inactive.isEmpty {
            if changed.contains(Gesture.threeFingerHold.rawValue) { throw BindingConflict.removeTipTapsFirst }
            if inactive.contains(where: { changed.contains($0.rawValue) }) { throw BindingConflict.removeHoldFirst }
        }
        json["gestures"] = gestures
        var tuning = json["tuning"] as? [String: Any] ?? [:]
        // Prune retired keys on the next settings edit, preserving unrelated fields.
        for key in ["swipeMinDistance", "swipeMaxOffAxisRatio", "swipeMinFingerAgreement", "doubleTapWindow", "tipTapPairWindow"] {
            tuning.removeValue(forKey: key)
        }
        for field in RecognizerTuning.Field.allCases {
            let before = baseline.tuning[keyPath: field.keyPath]
            let edit = local.tuning[keyPath: field.keyPath]
            guard edit != before else { continue }
            let saved = disk.tuning[keyPath: field.keyPath]
            guard saved == before || saved == edit else { throw Conflict(field: "tuning." + field.rawValue) }
            tuning[field.rawValue] = edit
        }
        if json["tuning"] != nil || !tuning.isEmpty { json["tuning"] = tuning }
        var result = try JSONSerialization.data(withJSONObject: json, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        result.append(0x0A)
        return result
    }

    private static func encoded(_ config: GestureConfig) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        var data = try encoder.encode(config)
        data.append(0x0A)
        return data
    }

    /// Serialize cooperating editors and other BetterGestures processes across the read/merge/atomic write.
    private static func withCoordinatedFile(_ url: URL, _ work: (URL) throws -> Void) throws {
        var coordinationError: NSError?
        var operationError: (any Error)?
        NSFileCoordinator().coordinate(writingItemAt: url, options: [], error: &coordinationError) { location in
            do { try work(location) } catch { operationError = error }
        }
        if let coordinationError { throw coordinationError }
        if let operationError { throw operationError }
    }
}
