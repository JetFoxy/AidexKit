import Foundation

/// Filters merged history rows before they become glucose samples.
enum AiDexHistoryPolicy {
    /// 1023 is the 10-bit "no reading" sentinel, not a glucose value.
    static func isUsableReading(calibratedMgDl: Float, briefMgDl: Float) -> Bool {
        isValue(calibratedMgDl) || isValue(briefMgDl)
    }

    private static func isValue(_ value: Float) -> Bool {
        value.isFinite && value > 0 && value < Float(AiDexFrame.sentinelGlucose)
    }
}
