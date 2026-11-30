import Foundation

/// Whether now is a sensible moment to calibrate.
///
/// Advisory only — the caller decides whether a warning blocks submission. Both
/// sensors reject calibration outright during their own warm-up.
public enum CalibrationConditions: Equatable, Sendable {
    case optimal
    case warning(String)

    public var isOptimal: Bool { self == .optimal }

    public var message: String? {
        if case let .warning(text) = self { return text }
        return nil
    }

    /// - Parameters:
    ///   - warmupMinutes: sensor-specific warm-up, from `SensorType.warmupMinutes`.
    ///   - timeDeltaSeconds: interval between `previousGlucose` and `lastGlucose`.
    public static func evaluate(
        sensorStartDate: Date?,
        warmupMinutes: Int,
        lastGlucose: Float?,
        previousGlucose: Float?,
        timeDeltaSeconds: TimeInterval?,
        temperatureC: Float?,
        now: Date = Date()
    ) -> CalibrationConditions {
        if let startDate = sensorStartDate {
            let elapsedMinutes = now.timeIntervalSince(startDate) / 60.0
            if elapsedMinutes < Double(warmupMinutes) {
                let remaining = Int(ceil(Double(warmupMinutes) - elapsedMinutes))
                return .warning("Sensor is warming up (~\(remaining) min left). Calibration accuracy may be reduced.")
            }
        }

        // Calibrating mid-swing pairs a finger-stick with a sensor value the interstitial
        // lag has not caught up to yet, which bakes the lag into the correction.
        if let current = lastGlucose, let previous = previousGlucose,
           let delta = timeDeltaSeconds, delta > 0
        {
            let ratePer15Min = abs(current - previous) / Float(delta / 900.0)
            if ratePer15Min > rapidChangeThresholdMgDlPer15Min {
                let formatted = String(format: "%.0f", ratePer15Min)
                return .warning("Glucose is moving quickly (\(formatted) mg/dL per 15 min). Wait for it to settle.")
            }
        }

        if let temperature = temperatureC {
            if temperature < 25.0 {
                return .warning("Sensor temperature is low (\(String(format: "%.1f", temperature))°C). Optimal is 25–40°C.")
            }
            if temperature > 40.0 {
                return .warning("Sensor temperature is high (\(String(format: "%.1f", temperature))°C). Optimal is 25–40°C.")
            }
        }

        return .optimal
    }

    /// 18 mg/dL per 15 min — one mmol/L, the threshold the upstream library used.
    static let rapidChangeThresholdMgDlPer15Min: Float = 18.0
}
