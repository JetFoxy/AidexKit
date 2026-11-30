import CoreBluetooth
import Foundation

/// One vendor's BLE protocol.
///
/// A driver owns discovery matching, the handshake, and decoding for a single sensor
/// family. The transport finds a peripheral and hands it over through `attach`.
///
/// Unlike the upstream library there is no driver registry: Trio runs exactly one CGM
/// at a time, and each CGM manager owns its driver directly.
public protocol SensorDriver: AnyObject {
    var sensorType: SensorType { get }

    /// Whether an advertising device belongs to this driver. Implemented per driver
    /// rather than centrally, since the name patterns are vendor trivia.
    func matches(name: String?, advertisedServices: [CBUUID]) -> Bool

    func attach(
        peripheral: CBPeripheral,
        serial: String,
        centralManager: CBCentralManager,
        advertisedLocalName: String?
    )
    func detach()

    var onGlucoseReading: ((GlucoseSample) -> Void)? { get set }
    /// A batch of historical readings, backfilled or streamed. Routed through the same path as
    /// live readings: for these sensors the "live" push is often unavailable and history is the
    /// only source of data, so an unsubscribed history closure silently drops every reading.
    var onHistoryReadings: (([GlucoseSample]) -> Void)? { get set }
    var onSensorInfo: ((SensorInfo) -> Void)? { get set }
    var onError: ((String) -> Void)? { get set }

    var supportsManualCalibration: Bool { get }
    var supportsHardwareReset: Bool { get }
    var needsInitialCalibration: Bool { get }
    var calibrationProvider: CalibrationProvider? { get }

    var batteryMillivolts: Int { get }
    var batteryPercent: Int { get }
    var sensorRemainingHours: Int { get }
    var sensorAgeHours: Int { get }
    var firmwareVersion: String { get }
    var hardwareVersion: String { get }
    var vendorModel: String { get }

    /// Rated sensor life in days when the driver knows a per-model value (Anytime families,
    /// iCan profiles), or `0` to use the sensor type's default.
    var sensorLifetimeDays: Int { get }

    /// Seconds the transport should stay disconnected after a *clean* teardown before
    /// reconnecting, or `nil` for its normal backoff.
    ///
    /// Sensors with a short transmit window transmit on a fixed cadence rather than
    /// continuously. For those, reconnecting on a fixed backoff can resonate with the tick and
    /// land every attempt in the sensor's gap — connected through each transmission, sequence
    /// advancing, no readings. iCan uses this to idle just-in-time and straddle its tick.
    func cleanDisconnectReconnectDelay() -> TimeInterval?

    var lastCompleteFrameAt: Date? { get }

    func shouldSkipReconnect(lastCompleteFrameAt: Date?, now: Date) -> Bool
}

public extension SensorDriver {
    var discoveryConfig: SensorDiscoveryConfig { sensorType.discoveryConfig }

    var supportsManualCalibration: Bool { false }
    var supportsHardwareReset: Bool { false }
    var needsInitialCalibration: Bool { false }
    var calibrationProvider: CalibrationProvider? { self as? CalibrationProvider }

    var batteryMillivolts: Int { 0 }
    var batteryPercent: Int { -1 }
    var sensorRemainingHours: Int { -1 }
    var sensorAgeHours: Int { -1 }
    var firmwareVersion: String { "" }
    var hardwareVersion: String { "" }
    var vendorModel: String { "" }
    var sensorLifetimeDays: Int { 0 }

    func cleanDisconnectReconnectDelay() -> TimeInterval? { nil }

    var lastCompleteFrameAt: Date? { nil }

    func shouldSkipReconnect(lastCompleteFrameAt _: Date?, now _: Date) -> Bool { false }
}

/// What the settings UI shows about the attached sensor.
public struct SensorSnapshot: Sendable {
    public let sensorInfo: SensorInfo?
    public let connectionStatus: String
    public let detailedStatus: String
    public let batteryMillivolts: Int
    public let batteryPercent: Int
    public let sensorRemainingHours: Int
    public let sensorAgeHours: Int
    public let firmwareVersion: String
    public let hardwareVersion: String
    public let vendorModel: String
    public let supportsManualCalibration: Bool
    public let supportsHardwareReset: Bool

    public init(
        sensorInfo: SensorInfo?,
        connectionStatus: String,
        detailedStatus: String = "",
        batteryMillivolts: Int = 0,
        batteryPercent: Int = -1,
        sensorRemainingHours: Int = -1,
        sensorAgeHours: Int = -1,
        firmwareVersion: String = "",
        hardwareVersion: String = "",
        vendorModel: String = "",
        supportsManualCalibration: Bool = false,
        supportsHardwareReset: Bool = false
    ) {
        self.sensorInfo = sensorInfo
        self.connectionStatus = connectionStatus
        self.detailedStatus = detailedStatus
        self.batteryMillivolts = batteryMillivolts
        self.batteryPercent = batteryPercent
        self.sensorRemainingHours = sensorRemainingHours
        self.sensorAgeHours = sensorAgeHours
        self.firmwareVersion = firmwareVersion
        self.hardwareVersion = hardwareVersion
        self.vendorModel = vendorModel
        self.supportsManualCalibration = supportsManualCalibration
        self.supportsHardwareReset = supportsHardwareReset
    }
}
