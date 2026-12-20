import ApplicationServices
import WindowFocusKit

extension WindowFocus {
    /// Existing focus takes the fast path, including a key nonactivating panel. Activation is
    /// only an attempt; its success never replaces a fresh proof of the exact target surface.
    static func ensure(isCurrent: () -> Bool, initiallyDifferent: Bool = false, readFocus: () -> WindowFocusResult,
                       activate: () -> Bool, beforeRetry: (WindowFocusResult) -> Bool = { _ in true },
                       wait: () -> Void) -> Bool {
        var attemptedActivation = false
        while isCurrent() {
            let result = initiallyDifferent && !attemptedActivation ? .different : readFocus()
            switch result {
            case .matched: return isCurrent()
            case .targetUnavailable, .unavailable(.timedOut),
                 .unavailable(.axError(AXError.apiDisabled.rawValue)): return false
            case .different, .unavailable: break
            }
            guard isCurrent() else { return false }
            if attemptedActivation {
                guard beforeRetry(result) else { return false }
                wait()
            } else {
                guard activate() else { return false }
                attemptedActivation = true
            }
        }
        return false
    }
}
