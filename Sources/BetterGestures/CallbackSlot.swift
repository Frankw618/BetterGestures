import os

/// Snapshot a replaceable handler under the lock and invoke it after unlocking.
/// With a bare optional function as the lock state, Swift can write a new
/// reabstraction thunk back through the inout parameter on every read.
/// Copying an immutable entry keeps the original call chain at constant depth.
struct CallbackSlot<Handler: Sendable>: Sendable {
    private struct Entry: Sendable {
        let handler: Handler
    }

    private let storage = OSAllocatedUnfairLock<Entry?>(initialState: nil)

    var current: Handler? { storage.withLock { $0 }?.handler }

    func set(_ handler: Handler) {
        storage.withLock { $0 = Entry(handler: handler) }
    }
}
