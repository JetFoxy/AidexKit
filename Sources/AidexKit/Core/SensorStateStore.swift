import Foundation

/// Per-sensor state a driver needs between connections: a history backfill high-water
/// mark, a bonding flag, a detected protocol variant, a serialised algorithm context.
///
/// The upstream drivers wrote these straight to `UserDefaults.standard` from ~30 call
/// sites. A framework has no business owning the host app's defaults, and in Trio this
/// state belongs with the CGM manager's `rawState`: it then travels with the manager,
/// and deleting the manager deletes it, instead of leaving a previous sensor's state
/// behind to be picked up by the next one.
///
/// `Data` is the primitive; the typed accessors are conveniences over it.
public protocol SensorStateStore: AnyObject {
    func data(forKey key: String) -> Data?
    func setData(_ value: Data?, forKey key: String)
    func removeValue(forKey key: String)

    /// Ask the owner to write the store out now. Values otherwise reach `rawState` only when the
    /// manager next persists for its own reasons (a delivered reading, a calibration point), so a
    /// change made between them — a pull cursor, a bond flag — is lost if the app relaunches
    /// first. The default does nothing.
    func commit()
}

public extension SensorStateStore {
    func commit() {}

    func integer(forKey key: String) -> Int { numeric(forKey: key).map(Int.init) ?? 0 }
    func setInteger(_ value: Int, forKey key: String) { setNumeric(Double(value), forKey: key) }

    func bool(forKey key: String) -> Bool { integer(forKey: key) != 0 }
    func setBool(_ value: Bool, forKey key: String) { setInteger(value ? 1 : 0, forKey: key) }

    func float(forKey key: String) -> Float { numeric(forKey: key).map(Float.init) ?? 0 }
    func setFloat(_ value: Float, forKey key: String) { setNumeric(Double(value), forKey: key) }

    func string(forKey key: String) -> String? {
        data(forKey: key).flatMap { String(data: $0, encoding: .utf8) }
    }

    func setString(_ value: String?, forKey key: String) {
        setData(value?.data(using: .utf8), forKey: key)
    }

    /// Distinguishes "absent" from "stored zero", which `integer(forKey:)` cannot.
    func hasValue(forKey key: String) -> Bool { data(forKey: key) != nil }

    private func numeric(forKey key: String) -> Double? {
        string(forKey: key).flatMap(Double.init)
    }

    private func setNumeric(_ value: Double, forKey key: String) {
        setString(String(value), forKey: key)
    }
}

/// Default store, holding state for the lifetime of the process. A CGM manager swaps in
/// one backed by `rawState`.
public final class InMemorySensorStateStore: SensorStateStore {
    private var values: [String: Data] = [:]
    private let lock = NSLock()

    public init(snapshot: [String: Data] = [:]) {
        values = snapshot
    }

    /// For persisting into a CGM manager's `rawState`. `Data` is property-list
    /// compatible, which is what `rawState` requires.
    /// Called by `commit()`. The CGM manager points this at its own persistence.
    public var onCommit: (() -> Void)?

    public func commit() { onCommit?() }

    public var snapshot: [String: Data] {
        lock.lock()
        defer { lock.unlock() }
        return values
    }

    public func restore(from snapshot: [String: Data]) {
        lock.lock()
        defer { lock.unlock() }
        values = snapshot
    }

    public func data(forKey key: String) -> Data? {
        lock.lock()
        defer { lock.unlock() }
        return values[key]
    }

    public func setData(_ value: Data?, forKey key: String) {
        lock.lock()
        defer { lock.unlock() }
        if let value { values[key] = value } else { values.removeValue(forKey: key) }
    }

    public func removeValue(forKey key: String) {
        setData(nil, forKey: key)
    }
}
