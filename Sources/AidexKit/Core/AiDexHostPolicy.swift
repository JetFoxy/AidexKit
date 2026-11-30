import Foundation

/// Decisions that depend on the host rather than the sensor protocol.
enum AiDexF002Policy {
    /// F002 responses carrying data have a CRC-16 trailer; command ACKs do not.
    private static let dataOpcodes: Set<UInt8> = [0x21, 0x22, 0x23, 0x24, 0x26, 0x27]

    static func canDispatch(_ data: Data) -> Bool {
        guard data.count >= 2 else { return false }
        guard dataOpcodes.contains(data[0]) else { return true }
        return AiDexCRC16.validateResponse(data)
    }
}

/// HealthKit's device identifier is used for heartbeats and must be a BLE UUID,
/// never a sensor serial number.
enum AiDexHeartbeat {
    static func identifier(_ value: String?) -> String? {
        value.flatMap(UUID.init(uuidString:))?.uuidString
    }
}
