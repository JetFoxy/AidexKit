@testable import AidexKit
import XCTest

final class ReconnectBackoffTests: XCTestCase {
    func testDelaysDoubleUntilTheyReachTheCeiling() {
        var backoff = ReconnectBackoff(initialDelay: 2, maximumDelay: 60, multiplier: 2)

        XCTAssertEqual(backoff.nextDelay(), 2, accuracy: 0.001)
        XCTAssertEqual(backoff.nextDelay(), 4, accuracy: 0.001)
        XCTAssertEqual(backoff.nextDelay(), 8, accuracy: 0.001)
        XCTAssertEqual(backoff.nextDelay(), 16, accuracy: 0.001)
        XCTAssertEqual(backoff.nextDelay(), 32, accuracy: 0.001)
        XCTAssertEqual(backoff.nextDelay(), 60, accuracy: 0.001)
        XCTAssertEqual(backoff.nextDelay(), 60, accuracy: 0.001)
    }

    func testCeilingStaysUnderTheSensorReadingCadence() {
        // Both sensors report every 5 minutes. A reconnect delay at or above that would
        // cost readings outright, so the ceiling must stay comfortably below it.
        var backoff = ReconnectBackoff()
        for _ in 0 ..< 20 { _ = backoff.nextDelay() }
        XCTAssertLessThan(backoff.nextDelay(), 300)
    }

    func testResetReturnsToPromptRetries() {
        var backoff = ReconnectBackoff(initialDelay: 2, maximumDelay: 60, multiplier: 2)
        for _ in 0 ..< 5 { _ = backoff.nextDelay() }

        backoff.reset()

        XCTAssertEqual(backoff.nextDelay(), 2, accuracy: 0.001)
    }
}

final class SensorDiscoveryTests: XCTestCase {
    func testAiDexIsDiscoveredByBroadcast() {
        let config = SensorType.aidex.discoveryConfig
        XCTAssertTrue(config.usesBroadcast, "AiDex puts glucose in its advertisement")
        XCTAssertEqual(config.scanServices?.contains(SensorUUID.aidexPrimary), true)
        XCTAssertNotNil(config.heartbeat)
    }

    func testWarmupAndLifetimeMatchTheHardware() {
        XCTAssertEqual(SensorType.aidex.warmupMinutes, 7)
        XCTAssertEqual(SensorType.aidex.maxLifetimeDays, 15)
    }

    func testAiDexNeedsNoQRCode() {
        XCTAssertFalse(SensorType.aidex.requiresQR)
    }
}

final class CalibrationGuardTests: XCTestCase {
    private let guardrail = CalibrationGuard()

    func testAModestCorrectionPassesThroughUntouched() {
        let result = guardrail.apply(calibrated: 132, raw: 120)
        XCTAssertEqual(result.value, 132, accuracy: 0.001)
        XCTAssertFalse(result.wasClamped)
    }

    func testATriplingCorrectionIsClampedToTheDeviationLimit() {
        // The case PORTING-NOTES.md documents: the engine can legitimately return 3x.
        let result = guardrail.apply(calibrated: 300, raw: 100)
        XCTAssertEqual(result.value, 140, accuracy: 0.001)
        XCTAssertTrue(result.wasClamped)
    }

    func testAnImplausiblyLowCorrectionIsClampedBothWays() {
        let result = guardrail.apply(calibrated: 10, raw: 100)
        XCTAssertEqual(result.value, 60, accuracy: 0.001, "60 is the -40% bound, above the 40 floor")
        XCTAssertTrue(result.wasClamped)
    }

    func testTheAbsoluteCeilingStillApplies() {
        // Within +40% of a very high raw value, but past what may reach the loop.
        let result = guardrail.apply(calibrated: 550, raw: 450)
        XCTAssertEqual(result.value, 400, accuracy: 0.001)
        XCTAssertTrue(result.wasClamped)
    }

    func testANonFiniteCorrectionFallsBackToTheRawValue() {
        let result = guardrail.apply(calibrated: .nan, raw: 120)
        XCTAssertEqual(result.value, 120, accuracy: 0.001)
        XCTAssertTrue(result.wasClamped)
    }

    func testTheGuardNeverReturnsAValueOutsideThePlausibleRange() {
        for raw in stride(from: 20.0, through: 600.0, by: 20.0) {
            for factor in [0.1, 0.5, 1.0, 2.0, 5.0] {
                let result = guardrail.apply(calibrated: raw * factor, raw: raw)
                XCTAssertTrue(
                    (40 ... 400).contains(result.value),
                    "raw \(raw) x \(factor) produced \(result.value)"
                )
            }
        }
    }
}
