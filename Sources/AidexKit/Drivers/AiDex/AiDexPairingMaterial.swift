import Foundation

/// Sensor-specific F001 secret and protocol IV supplied outside the legacy
/// serial-derived scheme (AiDex X 1.15.1 `setSn(serial, dynamic, secret, iv)`).
public struct AiDexPairingMaterial: Equatable, Sendable {
    public static let size = 16

    public let secret: [UInt8]
    public let iv: [UInt8]

    public init?(secret: [UInt8], iv: [UInt8]) {
        guard secret.count == Self.size, iv.count == Self.size else { return nil }
        self.secret = secret
        self.iv = iv
    }
}

/// Process-local handoff point, persisted in the manager's `rawState`.
///
/// Material is never logged. Its lifetime is the sensor's, not the connection's.
public final class AiDexPairingMaterialRegistry {
    public static let shared = AiDexPairingMaterialRegistry()

    private let lock = NSLock()
    private var inMemory: [String: AiDexPairingMaterial] = [:]

    private init() {}

    @discardableResult public func install(
        serial: String,
        secret: [UInt8],
        iv: [UInt8],
        store: SensorStateStore? = nil
    ) -> Bool {
        let key = Self.registryKey(serial)
        guard !key.isEmpty, let material = AiDexPairingMaterial(secret: secret, iv: iv) else { return false }
        lock.lock()
        inMemory[key] = material
        lock.unlock()
        if let store {
            store.setString(Self.encode(material), forKey: "aidex_pairing_material_\(key)")
            store.commit()
        }
        return true
    }

    public func find(serial: String, store: SensorStateStore? = nil) -> AiDexPairingMaterial? {
        let key = Self.registryKey(serial)
        guard !key.isEmpty else { return nil }
        lock.lock()
        let cached = inMemory[key]
        lock.unlock()
        if let cached { return cached }
        guard let store, let json = store.string(forKey: "aidex_pairing_material_\(key)"),
              let material = Self.decode(json) else { return nil }
        lock.lock()
        inMemory[key] = material
        lock.unlock()
        return material
    }

    public func remove(serial: String, store: SensorStateStore? = nil) {
        let key = Self.registryKey(serial)
        guard !key.isEmpty else { return }
        lock.lock()
        inMemory.removeValue(forKey: key)
        lock.unlock()
        store?.removeValue(forKey: "aidex_pairing_material_\(key)")
        store?.commit()
    }

    private static func registryKey(_ serial: String) -> String {
        AiDexSerialCrypto.stripPrefix(serial).uppercased()
    }

    private static func encode(_ material: AiDexPairingMaterial) -> String? {
        let payload: [String: Any] = [
            "format": "aidex-pairing-material",
            "version": 1,
            "secret": Data(material.secret).base64EncodedString(),
            "iv": Data(material.iv).base64EncodedString()
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: payload) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    private static func decode(_ json: String) -> AiDexPairingMaterial? {
        guard let data = json.data(using: .utf8),
              let payload = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              payload["format"] as? String == "aidex-pairing-material",
              payload["version"] as? Int == 1,
              let secretText = payload["secret"] as? String,
              let ivText = payload["iv"] as? String,
              let secretData = Data(base64Encoded: secretText),
              let ivData = Data(base64Encoded: ivText) else { return nil }
        return AiDexPairingMaterial(secret: Array(secretData), iv: Array(ivData))
    }
}

/// Setup policy: product labels never change the driver's cryptographic strategy.
public enum AiDexSetupKeyGate {
    private static let fSeriesName = "(?i)(?:^|\\s)(?:AIDEX\\s+)?F\\s*-\\s*[A-Z0-9]{8,14}(?:$|\\s)"

    public static func requiresKeys(advertisedName: String?, observedRequirements: Set<String>) -> Bool {
        guard let advertisedName else { return false }
        let bare = AiDexSerialCrypto.stripPrefix(advertisedName)
        if let regex = try? NSRegularExpression(pattern: fSeriesName),
           regex.firstMatch(in: advertisedName, range: NSRange(advertisedName.startIndex..., in: advertisedName)) != nil
        {
            return true
        }
        return observedRequirements.contains(bare.uppercased())
    }

    public static func hasKeys(
        serial: String,
        registry: AiDexPairingMaterialRegistry = .shared,
        store: SensorStateStore? = nil,
        hasSavedPairKey: Bool
    ) -> Bool {
        hasSavedPairKey
            || registry.find(serial: serial, store: store) != nil
    }

    public static func mayConnect(
        serial: String,
        advertisedName: String?,
        observedRequirements: Set<String>,
        registry: AiDexPairingMaterialRegistry = .shared,
        store: SensorStateStore? = nil,
        hasSavedPairKey: Bool
    ) -> Bool {
        guard requiresKeys(advertisedName: advertisedName, observedRequirements: observedRequirements) else { return true }
        return hasKeys(serial: serial, registry: registry, store: store, hasSavedPairKey: hasSavedPairKey)
    }
}
