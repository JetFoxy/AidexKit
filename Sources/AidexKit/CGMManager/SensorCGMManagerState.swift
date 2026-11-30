import Foundation
import LoopKit

/// Everything a sensor manager must survive an app relaunch with.
///
/// Serialised into LoopKit's `rawState`, so every value has to be property-list
/// compatible. That is also why driver state and calibration points live here rather
/// than in app defaults: they are then owned by the manager, and deleting the manager
/// deletes them, so a replacement sensor cannot inherit the previous one's calibration
/// or resume index.
public struct SensorCGMManagerState: Equatable {
    public var sensorSerial: String?
    public var pairedPeripheralID: UUID?
    public var sensorStartDate: Date?
    /// Whether `sensorStartDate` came from the sensor rather than a `Date()` placeholder the
    /// driver had to guess. Kept separately so the UI can say "Unknown" instead of showing a
    /// pairing time as if it were the sensor's start.
    public var sensorStartDateVerified: Bool
    /// The end date a driver reported, when it knows the sensor's own lifetime (Anytime by
    /// family). `nil` falls back to the sensor type's default.
    public var sensorExpectedEndDate: Date?

    public var calibrationPoints: [CalibrationPoint]
    public var calibrationAlgorithm: CalibrationAlgorithm

    /// Opaque per-sensor driver state: protocol variant, backfill high-water mark,
    /// algorithm context, bonding flag.
    public var driverState: [String: Data]

    public var uploadReadings: Bool
    public var latestReadingDate: Date?
    public var latestGlucoseMgDl: Double?

    public init(
        sensorSerial: String? = nil,
        pairedPeripheralID: UUID? = nil,
        sensorStartDate: Date? = nil,
        sensorStartDateVerified: Bool = false,
        sensorExpectedEndDate: Date? = nil,
        calibrationPoints: [CalibrationPoint] = [],
        calibrationAlgorithm: CalibrationAlgorithm = .adaptiveEnsemble,
        driverState: [String: Data] = [:],
        uploadReadings: Bool = true,
        latestReadingDate: Date? = nil,
        latestGlucoseMgDl: Double? = nil
    ) {
        self.sensorSerial = sensorSerial
        self.pairedPeripheralID = pairedPeripheralID
        self.sensorStartDate = sensorStartDate
        self.sensorStartDateVerified = sensorStartDateVerified
        self.sensorExpectedEndDate = sensorExpectedEndDate
        self.calibrationPoints = calibrationPoints
        self.calibrationAlgorithm = calibrationAlgorithm
        self.driverState = driverState
        self.uploadReadings = uploadReadings
        self.latestReadingDate = latestReadingDate
        self.latestGlucoseMgDl = latestGlucoseMgDl
    }
}

extension SensorCGMManagerState: RawRepresentable {
    public typealias RawValue = [String: Any]

    private enum Key {
        static let serial = "sensorSerial"
        static let peripheral = "pairedPeripheralID"
        static let startDate = "sensorStartDate"
        static let startDateVerified = "sensorStartDateVerified"
        static let expectedEndDate = "sensorExpectedEndDate"
        static let calibrationPoints = "calibrationPoints"
        static let algorithm = "calibrationAlgorithm"
        static let driverState = "driverState"
        static let upload = "uploadReadings"
        static let latestDate = "latestReadingDate"
        static let latestGlucose = "latestGlucoseMgDl"
    }

    public init?(rawValue: RawValue) {
        sensorSerial = rawValue[Key.serial] as? String
        pairedPeripheralID = (rawValue[Key.peripheral] as? String).flatMap(UUID.init(uuidString:))
        sensorStartDate = rawValue[Key.startDate] as? Date
        sensorStartDateVerified = rawValue[Key.startDateVerified] as? Bool ?? (sensorStartDate != nil)
        sensorExpectedEndDate = rawValue[Key.expectedEndDate] as? Date

        // Points are stored as JSON rather than as a dictionary tree: CalibrationPoint is
        // already Codable, and a decode failure must not take the whole manager with it.
        if let data = rawValue[Key.calibrationPoints] as? Data,
           let decoded = try? JSONDecoder().decode([CalibrationPoint].self, from: data)
        {
            calibrationPoints = decoded
        } else {
            calibrationPoints = []
        }

        calibrationAlgorithm = (rawValue[Key.algorithm] as? String)
            .flatMap(CalibrationAlgorithm.init(rawValue:)) ?? .adaptiveEnsemble
        driverState = rawValue[Key.driverState] as? [String: Data] ?? [:]
        uploadReadings = rawValue[Key.upload] as? Bool ?? true
        latestReadingDate = rawValue[Key.latestDate] as? Date
        latestGlucoseMgDl = rawValue[Key.latestGlucose] as? Double
    }

    public var rawValue: RawValue {
        var raw: RawValue = [
            Key.algorithm: calibrationAlgorithm.rawValue,
            Key.driverState: driverState,
            Key.upload: uploadReadings
        ]
        raw[Key.serial] = sensorSerial
        raw[Key.peripheral] = pairedPeripheralID?.uuidString
        raw[Key.startDate] = sensorStartDate
        raw[Key.startDateVerified] = sensorStartDateVerified
        raw[Key.expectedEndDate] = sensorExpectedEndDate
        raw[Key.calibrationPoints] = try? JSONEncoder().encode(calibrationPoints)
        raw[Key.latestDate] = latestReadingDate
        raw[Key.latestGlucose] = latestGlucoseMgDl
        return raw
    }
}
