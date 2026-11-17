struct GestureHistory {
    private(set) var entries: [TouchPipeline.Event] = []
    private(set) var lastRecognized: TouchPipeline.Event?
    private var clearedThrough: UInt64 = 0

    mutating func record(_ event: TouchPipeline.Event) {
        guard event.id > clearedThrough else { return }
        if event.recognized, event.id > (lastRecognized?.id ?? 0) ||
            (event.id == lastRecognized?.id && lastRecognized?.outcome == .pending) {
            lastRecognized = event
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
