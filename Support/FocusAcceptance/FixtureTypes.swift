import GestureCore

// GestureOutcome.swift extends this type for haptic feedback. The acceptance harness starts
// at ShortcutSender.capture, so it does not need to initialize a real touch listener/pipeline.
enum TouchPipeline {
    struct Event {
        var action: GestureAction?
        var gesture: Gesture
        var outcome: GestureOutcome
    }
}
