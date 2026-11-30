import Foundation

/// Bounds how far user calibration is allowed to move a reading.
///
/// The ported algorithms clamp the fitted *slope*, but the intercept is fitted freely
/// afterwards, so the correction as a whole is unbounded — points at
/// `reference = 3 x sensor` still triple a reading (see PORTING-NOTES.md). Upstream that
/// fed a display; here it feeds a closed loop, so the magnitude is capped at the point
/// where calibrated values enter Trio.
///
/// The guard never rejects a reading: an uncalibrated value is far better than none. It
/// clamps, and says so.
public struct CalibrationGuard: Sendable {
    /// Largest fraction by which calibration may move a reading, either way.
    public let maximumRelativeDeviation: Double
    /// Absolute floor and ceiling for a value handed to the loop.
    public let plausibleRange: ClosedRange<Double>

    public init(
        maximumRelativeDeviation: Double = 0.40,
        plausibleRange: ClosedRange<Double> = 40 ... 400
    ) {
        self.maximumRelativeDeviation = maximumRelativeDeviation
        self.plausibleRange = plausibleRange
    }

    public struct Result: Equatable, Sendable {
        public let value: Double
        public let wasClamped: Bool
    }

    /// - Parameters:
    ///   - calibrated: what the calibration engine produced.
    ///   - raw: what the sensor itself reported, the anchor for the deviation limit.
    public func apply(calibrated: Double, raw: Double) -> Result {
        guard calibrated.isFinite, raw > 0 else {
            let fallback = min(max(raw, plausibleRange.lowerBound), plausibleRange.upperBound)
            return Result(value: fallback, wasClamped: true)
        }

        let lowerByDeviation = raw * (1 - maximumRelativeDeviation)
        let upperByDeviation = raw * (1 + maximumRelativeDeviation)

        var bounded = min(max(calibrated, lowerByDeviation), upperByDeviation)
        bounded = min(max(bounded, plausibleRange.lowerBound), plausibleRange.upperBound)

        let wasClamped = abs(bounded - calibrated) > 0.0001
        return Result(value: bounded, wasClamped: wasClamped)
    }
}
