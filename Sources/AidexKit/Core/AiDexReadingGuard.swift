import Foundation

/// Rejects sensor-reported timestamps that cannot describe a current reading.
///
/// A live F003 frame carries minutes since sensor start, not an absolute date.
/// Deriving the date is safe only when the start time is known and the offset
/// lands at or before "now" (with a small clock-skew allowance).
enum AiDexReadingGuard {
    private static let futureTolerance: TimeInterval = 10 * 60

    static func sensorTimestamp(startTimeMs: Int64, offsetMinutes: Int, now: Date) -> Date? {
        guard startTimeMs > 0, offsetMinutes >= 0 else { return nil }

        let start = Date(timeIntervalSince1970: TimeInterval(startTimeMs) / 1000)
        let date = start.addingTimeInterval(TimeInterval(offsetMinutes) * 60)
        guard date.timeIntervalSince1970.isFinite,
              date <= now.addingTimeInterval(futureTolerance) else { return nil }
        return date
    }

    static func isAcceptable(_ date: Date, now: Date) -> Bool {
        date.timeIntervalSince1970.isFinite && date > Date(timeIntervalSince1970: 0)
            && date <= now.addingTimeInterval(futureTolerance)
    }
}
