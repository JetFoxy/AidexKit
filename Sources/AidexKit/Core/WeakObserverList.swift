import Foundation

/// A small multicast delegate: many weak subscribers, no strong cycle.
///
/// A CGM manager outlives the SwiftUI screens that observe it, and those screens are
/// rebuilt every time the coordinator replaces its hosting controller. A single stored
/// closure per event meant each rebuild unsubscribed the previous screen, so a discovery
/// could land on a dead view model and the list stayed empty. Holding weak subscribers
/// instead lets every live screen see the event, and lets dead ones fall away on their own.
public final class WeakObserverList<Callback> {
    private struct Entry {
        weak var observer: AnyObject?
        let callback: Callback
    }

    private var entries: [Entry] = []
    private let lock = NSLock()

    public init() {}

    /// Number of live (non-nil) observers.
    public var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return entries.count { $0.observer != nil }
    }

    /// Register `observer` and its `callback`. Re-registering the same observer replaces its
    /// callback rather than adding a duplicate.
    public func add(_ observer: AnyObject, _ callback: Callback) {
        lock.lock()
        defer { lock.unlock() }
        entries.removeAll { $0.observer == nil || $0.observer === observer }
        entries.append(Entry(observer: observer, callback: callback))
    }

    public func remove(_ observer: AnyObject) {
        lock.lock()
        defer { lock.unlock() }
        entries.removeAll { $0.observer == nil || $0.observer === observer }
    }

    /// Invoke every live callback. Dead observers are pruned first, so the list does not
    /// grow without bound over the app's lifetime.
    public func notify(_ invoke: (Callback) -> Void) {
        lock.lock()
        entries.removeAll { $0.observer == nil }
        let callbacks = entries.map(\.callback)
        lock.unlock()
        callbacks.forEach(invoke)
    }
}

public extension WeakObserverList where Callback == () -> Void {
    /// Void-callback convenience, so callers write `notify()` rather than `notify { $0() }`.
    func notify() {
        notify { $0() }
    }
}
