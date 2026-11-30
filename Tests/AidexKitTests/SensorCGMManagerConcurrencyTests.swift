@testable import AidexKit
import XCTest

/// The CGM kit had no concurrent test at all, which made a clean Thread Sanitizer run
/// over it meaningless: TSan only reports races it actually observes, and every other
/// test here runs on one thread.
final class SensorCGMManagerConcurrencyTests: XCTestCase {
    private func sample(_ value: Float) -> GlucoseSample {
        GlucoseSample(
            valueMgDl: value,
            rawValue: value,
            rawI1: 0,
            rawI2: 0,
            sensorGlucose: value,
            sensorSerial: "SENSOR-1"
        )
    }

    /// Readings arrive on the transport queue and drive `handle(_:)`, which writes both
    /// `_state` and `lastCommunicationDate`; the UI reads `cgmManagerStatus` and
    /// `snapshot()`, which read those plus `connectionState`. All four share one lock —
    /// the check is that Thread Sanitizer reports no race while both run at once.
    func testConcurrentReadingAndStatusAccessIsSynchronized() {
        let manager = AiDexCGMManager()
        let iterations = 2000

        let writer = DispatchQueue(label: "test.transport", qos: .userInitiated)
        let reader = DispatchQueue(label: "test.ui", qos: .userInitiated)
        let group = DispatchGroup()
        let finished = expectation(description: "concurrent access finished")

        group.enter()
        writer.async {
            for i in 0 ..< iterations {
                manager.driver.onGlucoseReading?(self.sample(Float(100 + i % 50)))
            }
            group.leave()
        }

        group.enter()
        reader.async {
            for _ in 0 ..< iterations {
                _ = manager.cgmManagerStatus
                _ = manager.snapshot()
                _ = manager.rawState
            }
            group.leave()
        }

        group.notify(queue: .main) { finished.fulfill() }
        wait(for: [finished], timeout: 30.0)
    }
}
