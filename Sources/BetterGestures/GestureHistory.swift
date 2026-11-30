struct GestureHistory {
    typealias Recognition = (id: UInt64, gesture: Gesture)

    private(set) var entries: [TouchPipeline.Event] = []
    private(set) var lastRecognized: Recognition?
    private var clearedThrough: UInt64 = 0

    mutating func record(_ event: TouchPipeline.Event) {
        guard event.id > clearedThrough else { return }
        if event.recognized, event.id > (lastRecognized?.id ?? 0) {
            lastRecognized = (event.id, event.gesture)
        }
        if let index = entries.firstIndex(where: { $0.id == event.id }) {
            if entries[index].outcome == .pending { entries[index] = event }
        } else {
            let index = entries.firstIndex { $0.id < event.id } ?? entries.endIndex
            guard index < 80 else { return }
            entries.insert(event, at: index)
            if entries.count > 80 { entries.removeLast() }
        }
    }

    mutating func clear(through id: UInt64) {
        clearedThrough = max(clearedThrough, id)
        entries.removeAll(keepingCapacity: true)
    }
}
