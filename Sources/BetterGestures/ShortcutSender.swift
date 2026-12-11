import Foundation
import GestureCore

/// Capture and invalidation always belong to one routing session.
struct ShortcutSender: Sendable {
    typealias Prepared = @Sendable () -> GestureOutcome
    typealias Capture = @Sendable (GestureAction, ActionContext, DispatchTime) -> Prepared

    let prepare: Capture
    let invalidate: @Sendable () -> Void

    init(prepare: @escaping Capture, invalidate: @escaping @Sendable () -> Void) {
        self.prepare = prepare
        self.invalidate = invalidate
    }

    init(router: ShortcutRouter) {
        self.init(prepare: router.capture, invalidate: router.coordinator.discardInvalidatedContinuations)
    }

    static let production = Self(router: ShortcutRouter(coordinator: CloseWindowCoordinator()))

    // Direct acceptance callers exercise the same production router.
    static func capture(_ action: GestureAction, context: ActionContext, until deadline: DispatchTime) -> Prepared {
        production.prepare(action, context, deadline)
    }
}
