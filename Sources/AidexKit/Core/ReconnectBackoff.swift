import Foundation

/// Delay before the next reconnect attempt.
///
/// A CGM disconnects constantly — the wearer walks out of range, rolls onto the sensor,
/// the sensor sleeps between readings. Retrying in a tight loop drains the battery on
/// both ends, so attempts back off, but the ceiling stays well under the sensor's
/// 5-minute reading cadence: a missed reconnect must never cost a reading.
public struct ReconnectBackoff: Equatable, Sendable {
    public let initialDelay: TimeInterval
    public let maximumDelay: TimeInterval
    public let multiplier: Double

    private(set) var attempt: Int = 0

    public init(initialDelay: TimeInterval = 2, maximumDelay: TimeInterval = 60, multiplier: Double = 2) {
        self.initialDelay = initialDelay
        self.maximumDelay = maximumDelay
        self.multiplier = multiplier
    }

    /// Delay for the next attempt, advancing the sequence.
    public mutating func nextDelay() -> TimeInterval {
        let delay = min(initialDelay * pow(multiplier, Double(attempt)), maximumDelay)
        attempt += 1
        return delay
    }

    /// Call once a connection succeeds, so the next disconnect retries promptly.
    public mutating func reset() {
        attempt = 0
    }
}
