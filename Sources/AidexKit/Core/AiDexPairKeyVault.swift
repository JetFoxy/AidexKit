import Foundation

/// Stores the stable 16-byte AiDex PAIR credential alongside the CGM manager's state.
///
/// The credential survives an app relaunch and lets an unbonded phone read F002 with
/// the saved key instead of running F001 against a sensor whose single bond slot may
/// still be held by another device. Keys are keyed by the canonical bare serial so
/// advertisement-name prefixes cannot split one sensor into several entries.
enum AiDexPairKeyVault {
    private static let keyPrefix = "aidex_pair_key_v1_"

    static func load(_ store: SensorStateStore, serial: String) -> [UInt8]? {
        guard let hex = store.string(forKey: entryKey(serial)) else { return nil }
        guard let key = bytes(fromHex: hex), key.count == 16 else { return nil }
        return key
    }

    /// Never overwrite a different stored credential automatically.
    @discardableResult static func saveIfAbsent(
        _ store: SensorStateStore,
        serial: String,
        key: [UInt8]
    ) -> Bool {
        guard key.count == 16 else { return false }
        let entry = entryKey(serial)
        if let existing = store.string(forKey: entry), existing != hex(key) { return false }
        store.setString(hex(key), forKey: entry)
        store.commit()
        return true
    }

    /// A key that decrypted a CRC-valid BOND is authoritative and may replace a dead one.
    @discardableResult static func saveValidated(
        _ store: SensorStateStore,
        serial: String,
        key: [UInt8]
    ) -> Bool {
        guard key.count == 16 else { return false }
        store.setString(hex(key), forKey: entryKey(serial))
        store.commit()
        return true
    }

    static func clear(_ store: SensorStateStore, serial: String) {
        store.removeValue(forKey: entryKey(serial))
        store.commit()
    }

    private static func entryKey(_ serial: String) -> String {
        keyPrefix + AiDexSerialCrypto.stripPrefix(serial)
    }

    private static func hex(_ bytes: [UInt8]) -> String {
        bytes.map { String(format: "%02X", $0) }.joined()
    }

    private static func bytes(fromHex hex: String) -> [UInt8]? {
        guard hex.count % 2 == 0 else { return nil }
        var bytes: [UInt8] = []
        bytes.reserveCapacity(hex.count / 2)
        var index = hex.startIndex
        while index < hex.endIndex {
            let next = hex.index(index, offsetBy: 2)
            guard let byte = UInt8(hex[index ..< next], radix: 16) else { return nil }
            bytes.append(byte)
            index = next
        }
        return bytes
    }
}
