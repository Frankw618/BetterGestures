import AppKit
import SwiftUI

/// Observe the hosting window even when a SwiftUI pane stays mounted behind other windows.
struct WindowVisibility: NSViewRepresentable {
    let changed: (Bool) -> Void

    func makeNSView(context: Context) -> Reporter { Reporter() }
    func updateNSView(_ view: Reporter, context: Context) { view.changed = changed }

    static func dismantleNSView(_ view: Reporter, coordinator: ()) {
        view.changed = nil
        NotificationCenter.default.removeObserver(view)
    }

    final class Reporter: NSView {
        var changed: ((Bool) -> Void)?
        private var previous: Bool?
        private var scheduled = false

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            let center = NotificationCenter.default
            center.removeObserver(self)
            if let window {
                for name in [NSWindow.didChangeOcclusionStateNotification, NSWindow.didMiniaturizeNotification,
                             NSWindow.didDeminiaturizeNotification] {
                    center.addObserver(self, selector: #selector(scheduleReport(_:)), name: name, object: window)
                }
            }
            scheduleReport()
        }

        @objc private func scheduleReport(_ notification: Notification? = nil) {
            guard !scheduled else { return }
            scheduled = true
            // View attachment can occur during a SwiftUI update. Report the latest state afterwards.
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.scheduled = false
                guard let changed = self.changed else { return }
                let visible = self.window.map { $0.isVisible && !$0.isMiniaturized && $0.occlusionState.contains(.visible) } ?? false
                if self.previous != visible {
                    self.previous = visible
                    changed(visible)
                }
            }
        }
    }
}
