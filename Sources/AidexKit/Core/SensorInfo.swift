import Foundation

/// Identity and lifecycle of the sensor currently paired.
public struct SensorInfo: Identifiable, Equatable, Sendable {
    public let id: UUID
    public let serial: String
    public let type: SensorType
    public var status: SensorStatus
    public let startDate: Date
    public let expectedEndDate: Date
    public var lastReading: Date?
    public var batteryLevel: Int?

    /// False when `startDate` is a `Date()` fallback rather than a value the sensor
    /// reported. Callers should show "unknown" instead of a misleading day count.
    public let startDateVerified: Bool

    public var isActive: Bool { status.isUsable }

    public var daysRemaining: Int {
        max(0, Calendar.current.dateComponents([.day], from: Date(), to: expectedEndDate).day ?? 0)
    }

    public var hoursRemaining: Int {
        max(0, Calendar.current.dateComponents([.hour], from: Date(), to: expectedEndDate).hour ?? 0)
    }

    public var progress: Float {
        let total = expectedEndDate.timeIntervalSince(startDate)
        guard total > 0 else { return 0 }
        return Float(min(max(Date().timeIntervalSince(startDate) / total, 0), 1))
    }

    public var currentDay: Int {
        (Calendar.current.dateComponents([.day], from: startDate, to: Date()).day ?? 0) + 1
    }

    public var totalDays: Int {
        max(1, (Calendar.current.dateComponents([.day], from: startDate, to: expectedEndDate).day ?? 0) + 1)
    }

    public var daysDisplay: String { "\(currentDay) / \(totalDays)" }

    public init(
        id: UUID = UUID(),
        serial: String,
        type: SensorType,
        status: SensorStatus = .active,
        startDate: Date = Date(),
        expectedEndDate: Date? = nil,
        lastReading: Date? = nil,
        batteryLevel: Int? = nil,
        startDateVerified: Bool = true
    ) {
        self.id = id
        self.serial = serial
        self.type = type
        self.status = status
        self.startDate = startDate
        let fallbackEnd = startDate.addingTimeInterval(86400 * Double(type.maxLifetimeDays))
        self.expectedEndDate = expectedEndDate
            ?? Calendar.current.date(byAdding: .day, value: type.maxLifetimeDays, to: startDate)
            ?? fallbackEnd
        self.lastReading = lastReading
        self.batteryLevel = batteryLevel
        self.startDateVerified = startDateVerified
    }
}

/// A discovered BLE device, before it is identified as a particular sensor.
public struct BLEDevice: Identifiable, Equatable, Sendable {
    public let id: UUID
    public let name: String
    public let rssi: Int
    public let advertisedServiceUUIDs: [String]
    public var sensorType: SensorType?

    public init(
        id: UUID = UUID(),
        name: String,
        rssi: Int,
        advertisedServiceUUIDs: [String] = [],
        sensorType: SensorType? = nil
    ) {
        self.id = id
        self.name = name
        self.rssi = rssi
        self.advertisedServiceUUIDs = advertisedServiceUUIDs
        self.sensorType = sensorType
    }
}
