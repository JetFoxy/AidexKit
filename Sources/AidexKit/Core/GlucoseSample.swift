import Foundation

/// One reading crossing the driver → CGM manager boundary.
///
/// Named fields rather than a positional tuple: `rawI1`, `rawI2` and `sensorGlucose`
/// are all `Float` and were trivially swappable in the upstream library.
public struct GlucoseSample: Sendable, Equatable {
    /// Sensor-reported event time. `nil` for a live reading whose timestamp the
    /// caller derives on receipt.
    public let timestamp: Date?
    public let valueMgDl: Float
    public let rawValue: Float
    public let rawI1: Float
    public let rawI2: Float
    public let sensorGlucose: Float
    /// mg/dL per minute; `nil` when the sensor does not report a rate.
    public let rate: Float?
    public let sensorSerial: String

    public init(
        timestamp: Date? = nil,
        valueMgDl: Float,
        rawValue: Float,
        rawI1: Float,
        rawI2: Float,
        sensorGlucose: Float,
        rate: Float? = nil,
        sensorSerial: String
    ) {
        self.timestamp = timestamp
        self.valueMgDl = valueMgDl
        self.rawValue = rawValue
        self.rawI1 = rawI1
        self.rawI2 = rawI2
        self.sensorGlucose = sensorGlucose
        self.rate = rate
        self.sensorSerial = sensorSerial
    }
}

public enum GlucoseTrend: Int, CaseIterable, Codable, Sendable {
    case notDetermined = 0
    case fallingQuickly = 1
    case falling = 2
    case stable = 3
    case rising = 4
    case risingQuickly = 5

    public var symbol: String {
        switch self {
        case .notDetermined,
             .stable: return "→"
        case .fallingQuickly: return "↓↓"
        case .falling: return "↓"
        case .rising: return "↑"
        case .risingQuickly: return "↑↑"
        }
    }

    public var sfSymbol: String {
        switch self {
        case .notDetermined,
             .stable: return "arrow.right"
        case .fallingQuickly: return "arrow.down"
        case .falling: return "arrow.down.right"
        case .rising: return "arrow.up.right"
        case .risingQuickly: return "arrow.up"
        }
    }

    /// Derive a trend from a rate of change in mg/dL per minute.
    public static func from(rate: Float) -> GlucoseTrend {
        switch rate {
        case _ where rate > 2.0: return .risingQuickly
        case _ where rate > 0.5: return .rising
        case _ where rate > -0.5: return .stable
        case _ where rate > -2.0: return .falling
        default: return .fallingQuickly
        }
    }
}
