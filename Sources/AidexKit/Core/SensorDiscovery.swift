import CoreBluetooth
import Foundation

/// How a sensor type is found over BLE.
public struct SensorDiscoveryConfig: Equatable, Sendable {
    /// Service UUIDs to scan for. `nil` scans everything, for name-based discovery.
    public let scanServices: [CBUUID]?

    /// True when the sensor puts glucose in its advertisement and needs no GATT
    /// connection (AiDex); false when it requires a connection and vendor
    /// handshake (Anytime, iCan, Libre 2).
    public let usesBroadcast: Bool

    /// Service and notify characteristic to subscribe to purely to keep the app
    /// awake, or `nil` when the sensor cannot serve as a heartbeat source.
    public let heartbeat: (service: CBUUID, notify: CBUUID)?

    public init(scanServices: [CBUUID]?, usesBroadcast: Bool, heartbeat: (service: CBUUID, notify: CBUUID)?) {
        self.scanServices = scanServices
        self.usesBroadcast = usesBroadcast
        self.heartbeat = heartbeat
    }

    public static func == (lhs: SensorDiscoveryConfig, rhs: SensorDiscoveryConfig) -> Bool {
        lhs.scanServices == rhs.scanServices
            && lhs.usesBroadcast == rhs.usesBroadcast
            && lhs.heartbeat?.service == rhs.heartbeat?.service
            && lhs.heartbeat?.notify == rhs.heartbeat?.notify
    }
}

public enum SensorUUID {
    public static let cgmService = CBUUID(string: "0000181F-0000-1000-8000-00805F9B34FB")

    public static let aidexPrimary = CBUUID(string: "0000F000-0000-1000-8000-00805F9B34FB")
    public static let aidexNotify = CBUUID(string: "0000F003-0000-1000-8000-00805F9B34FB")

    public static let anytimePrimary = CBUUID(string: "00001000-1212-efde-1523-785feabcd123")
    public static let anytimeNotify = CBUUID(string: "00001001-1212-efde-1523-785feabcd123")
    public static let anytimeLegacyService = CBUUID(string: "FFF0")
    public static let anytimeLegacyNotify = CBUUID(string: "FFF2")

    public static let libre2Primary = CBUUID(string: "FDE3")
    public static let libre2Write = CBUUID(string: "F001")
    public static let libre2Notify = CBUUID(string: "F002")
}

public extension SensorType {
    var discoveryConfig: SensorDiscoveryConfig {
        switch self {
        case .aidex:
            return SensorDiscoveryConfig(
                scanServices: [SensorUUID.aidexPrimary, SensorUUID.cgmService],
                usesBroadcast: true,
                heartbeat: (service: SensorUUID.aidexPrimary, notify: SensorUUID.aidexNotify)
            )
        case .anytime:
            // Name-based discovery (AnytimeProtocol.isAnytimeDevice): scan without a
            // service filter so a sensor that advertises only its name is still found.
            // The GATT service UUIDs are used after connect, in AnytimeSensorManager.
            return SensorDiscoveryConfig(
                scanServices: nil,
                usesBroadcast: false,
                heartbeat: (service: SensorUUID.anytimePrimary, notify: SensorUUID.anytimeNotify)
            )
        case .ican:
            // iCan shares CGM service 0x181F with AiDex and "P…" names with other
            // sensors, so discovery is name-based (ICanSensorManager.isICanDevice): scan
            // unfiltered and match the vendor prefixes. The GATT service is used after connect.
            return SensorDiscoveryConfig(
                scanServices: nil,
                usesBroadcast: false,
                heartbeat: nil
            )
        case .libre2:
            return SensorDiscoveryConfig(
                scanServices: [SensorUUID.libre2Primary],
                usesBroadcast: false,
                heartbeat: (service: SensorUUID.libre2Primary, notify: SensorUUID.libre2Notify)
            )
        }
    }
}
