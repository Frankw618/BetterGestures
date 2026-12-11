import Foundation
import GestureCore

/// Both Settings and its isolated window use the same edits and disk-conflict handling.
/// Keep a rejected row's message separate from file-level errors and imported warnings.
struct GestureConfigEditor {
    private var store: ConfigStore
    private(set) var resolved: GestureConfig.Resolved?
    private(set) var bindingConflict: (gesture: Gesture, message: String)?
    private(set) var errorMessage: String?

    init(fileURL: URL = ConfigStore.defaultFileURL) {
        store = ConfigStore(fileURL: fileURL)
    }

    var fileURL: URL { store.fileURL }
    var hasUsableConfig: Bool { store.config != nil }
    var excludedBundleIDs: Set<String> { store.config?.excludedBundleIDs ?? [] }
    var tuning: RecognizerTuning {
        get { store.tuning }
        set { store.tuning = newValue }
    }

    mutating func setAction(_ action: GestureAction?, for gesture: Gesture) {
        guard hasUsableConfig else { return }
        store.setBinding(action?.text, for: gesture)
        save(editing: gesture)
    }

    mutating func save(editing gesture: Gesture? = nil) {
        guard hasUsableConfig else { return }
        bindingConflict = nil
        do {
            try store.save()
            errorMessage = nil
        } catch let conflict as ConfigStore.BindingConflict {
            if let gesture {
                bindingConflict = (gesture, conflict.inlineMessage(for: store.config, title: \.title))
                errorMessage = nil
            } else {
                errorMessage = conflict.localizedDescription
            }
        } catch {
            errorMessage = String(localized: "Config yazılamadı: \(Self.detail(error))")
        }
        // On a conflict the coordinated disk revision may differ from both the
        // attempted edit and the previous UI. Publish what the store actually kept.
        resolved = store.config?.resolve()
    }

    mutating func reload() {
        bindingConflict = nil
        do {
            try store.reload()
            errorMessage = nil
        } catch {
            errorMessage = String(localized: "Config okunamadı: \(Self.detail(error))")
        }
        resolved = store.config?.resolve()
    }

    private static func detail(_ error: any Error) -> String {
        if case DecodingError.dataCorrupted(let context) = error, !context.codingPath.isEmpty {
            let path = context.codingPath.map(\.stringValue).joined(separator: ".")
            return "\(path) · \(error.localizedDescription)"
        }
        return error.localizedDescription
    }
}
