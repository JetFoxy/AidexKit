@testable import AidexKit
import XCTest

/// The algorithms are ported verbatim from the upstream library, so these tests pin
/// down behaviour that must survive any future edit — they are the safety net for code
/// that decides insulin dosing.
final class CalibrationEngineTests: XCTestCase {
    private let engine = CalibrationEngine()
    private let now = Date(timeIntervalSince1970: 1_750_000_000)

    private func point(
        sensor: Float,
        reference: Float,
        minutesAgo: Double,
        enabled: Bool = true,
        sensorId: String = "SENSOR-1"
    ) -> CalibrationPoint {
        CalibrationPoint(
            timestamp: now.addingTimeInterval(-minutesAgo * 60),
            sensorId: sensorId,
            referenceGlucoseMgDl: reference,
            sensorValueAtTime: sensor,
            rawValueAtTime: sensor,
            isEnabled: enabled
        )
    }

    // MARK: - No usable points

    func testReturnsRawValueWhenThereAreNoPoints() {
        let result = engine.calibrate(rawValue: 120, timestamp: now, points: [])
        XCTAssertEqual(result, 120)
    }

    func testReturnsRawValueWhenEveryPointIsDisabled() {
        let points = [
            point(sensor: 100, reference: 140, minutesAgo: 30, enabled: false),
            point(sensor: 150, reference: 190, minutesAgo: 60, enabled: false)
        ]
        let result = engine.calibrate(rawValue: 120, timestamp: now, points: points)
        XCTAssertEqual(result, 120)
    }

    // MARK: - Exact behaviour on a constant offset

    /// With every point sitting on `reference = sensor + 20`, the fitted slope is 1 and
    /// the intercept 20, and the nearest-point anchor agrees — so every algorithm must
    /// land exactly on `raw + 20`. This is the one input where the expected output is
    /// derivable in closed form for all five, which makes it the anchor of the suite.
    func testConstantOffsetIsRecoveredExactlyByEveryAlgorithm() {
        let points = [
            point(sensor: 90, reference: 110, minutesAgo: 20),
            point(sensor: 140, reference: 160, minutesAgo: 90),
            point(sensor: 200, reference: 220, minutesAgo: 300)
        ]

        for algorithm in CalibrationAlgorithm.allCases {
            let result = engine.calibrate(rawValue: 120, timestamp: now, points: points, algorithm: algorithm)
            XCTAssertEqual(
                result, 140, accuracy: 0.05,
                "\(algorithm.rawValue) should recover a pure +20 offset"
            )
        }
    }

    func testSinglePointBehavesAsAnOffsetCorrection() {
        // One point cannot determine a slope, so the weighted-offset fallback applies:
        // the sensor read 100 when blood was 130, so 150 becomes 180.
        let points = [point(sensor: 100, reference: 130, minutesAgo: 10)]
        let result = engine.calibrate(rawValue: 150, timestamp: now, points: points, algorithm: .saneWeightedOLS)
        XCTAssertEqual(result, 180, accuracy: 1.0)
    }

    // MARK: - Guardrails

    func testFitSlopeIsClampedAtTheUpperBound() {
        // reference = 3 x sensor is far outside anything physiological; the fit must be
        // pinned to the 1.45 ceiling rather than tripling readings.
        let points = [
            point(sensor: 50, reference: 150, minutesAgo: 30),
            point(sensor: 100, reference: 300, minutesAgo: 60),
            point(sensor: 150, reference: 450, minutesAgo: 90)
        ]
        let fit = engine.currentFit(points: points)
        XCTAssertNotNil(fit)
        XCTAssertEqual(fit?.slope ?? 0, 1.45, accuracy: 0.0001)
    }

    func testFitSlopeIsClampedAtTheLowerBound() {
        // reference = 0.2 x sensor, the mirror case: pinned to the 0.55 floor.
        let points = [
            point(sensor: 100, reference: 20, minutesAgo: 30),
            point(sensor: 200, reference: 40, minutesAgo: 60),
            point(sensor: 300, reference: 60, minutesAgo: 90)
        ]
        let fit = engine.currentFit(points: points)
        XCTAssertEqual(fit?.slope ?? 0, 0.55, accuracy: 0.0001)
    }

    /// The slope clamp bounds the *slope*, not the correction as a whole: the intercept
    /// is fitted freely afterwards, so a pathological point set can still scale a reading
    /// arbitrarily. This test pins that down deliberately rather than asserting a bound
    /// the algorithms do not actually provide.
    ///
    /// With `reference = 3 x sensor`, xdripMedianSlope clamps the slope to 1.40 and then
    /// fits intercept = 160, reproducing 3x exactly at raw = 100. Guarding the magnitude
    /// of a correction belongs at the CGM-manager layer; see PORTING-NOTES.md.
    func testEveryAlgorithmStaysFiniteOnExtremeInput() {
        let points = [
            point(sensor: 50, reference: 150, minutesAgo: 30),
            point(sensor: 100, reference: 300, minutesAgo: 60),
            point(sensor: 150, reference: 450, minutesAgo: 90)
        ]

        for algorithm in CalibrationAlgorithm.allCases {
            let result = engine.calibrate(rawValue: 100, timestamp: now, points: points, algorithm: algorithm)
            XCTAssertTrue(result.isFinite, "\(algorithm.rawValue) produced \(result)")
            XCTAssertGreaterThan(result, 0, "\(algorithm.rawValue) produced a non-physiological value")
        }
    }

    func testSlopeClampDoesNotBoundTheOverallCorrection() {
        // Documented consequence of the above: the fitted slope is pinned to 1.40, yet
        // the prediction still lands on the unclamped 3x value because the intercept
        // absorbs the rest.
        let points = [
            point(sensor: 50, reference: 150, minutesAgo: 30),
            point(sensor: 100, reference: 300, minutesAgo: 60),
            point(sensor: 150, reference: 450, minutesAgo: 90)
        ]

        let result = engine.calibrate(rawValue: 100, timestamp: now, points: points, algorithm: .xdripMedianSlope)

        XCTAssertEqual(result, 300, accuracy: 0.01)
        XCTAssertEqual(engine.currentFit(points: points)?.slope ?? 0, 1.45, accuracy: 0.0001)
    }

    // MARK: - Fit

    func testCurrentFitNeedsTwoEnabledPoints() {
        XCTAssertNil(engine.currentFit(points: []))
        XCTAssertNil(engine.currentFit(points: [point(sensor: 100, reference: 120, minutesAgo: 10)]))

        let oneEnabled = [
            point(sensor: 100, reference: 120, minutesAgo: 10),
            point(sensor: 150, reference: 170, minutesAgo: 20, enabled: false)
        ]
        XCTAssertNil(engine.currentFit(points: oneEnabled))
    }

    func testCurrentFitRecoversSlopeAndInterceptWithinTheClamp() throws {
        // reference = 1.2 x sensor + 5, comfortably inside [0.55, 1.45].
        let points = [
            point(sensor: 100, reference: 125, minutesAgo: 30),
            point(sensor: 200, reference: 245, minutesAgo: 60),
            point(sensor: 300, reference: 365, minutesAgo: 90)
        ]
        let fit = try XCTUnwrap(engine.currentFit(points: points))
        XCTAssertEqual(fit.slope, 1.2, accuracy: 0.001)
        XCTAssertEqual(fit.intercept, 5.0, accuracy: 0.05)
    }

    func testFitAppliesAsASimpleLine() {
        let fit = LinearFit(slope: 1.1, intercept: -4)
        XCTAssertEqual(fit.apply(100), 106, accuracy: 0.0001)
    }

    // MARK: - Enabling and disabling

    func testDisablingAPointChangesTheResult() {
        let disagreeing = point(sensor: 120, reference: 200, minutesAgo: 15)
        let agreeing = [
            point(sensor: 90, reference: 110, minutesAgo: 120),
            point(sensor: 140, reference: 160, minutesAgo: 240)
        ]

        let withPoint = engine.calibrate(rawValue: 120, timestamp: now, points: agreeing + [disagreeing])

        var disabled = disagreeing
        disabled.isEnabled = false
        let withoutPoint = engine.calibrate(rawValue: 120, timestamp: now, points: agreeing + [disabled])

        XCTAssertNotEqual(withPoint, withoutPoint, accuracy: 0.001)
        // Excluding the outlier must fall back to the clean +20 consensus.
        XCTAssertEqual(withoutPoint, 140, accuracy: 0.05)
        // Including it must pull the answer upward, toward its +80 implication.
        XCTAssertGreaterThan(withPoint, withoutPoint)
    }

    // MARK: - Recency

    func testRecentPointsOutweighOlderOnes() {
        // Two stale points say +10; a fresh one says +40. Recency weighting must land
        // the answer above the stale consensus.
        let points = [
            point(sensor: 100, reference: 110, minutesAgo: 60 * 40),
            point(sensor: 150, reference: 160, minutesAgo: 60 * 36),
            point(sensor: 120, reference: 160, minutesAgo: 5)
        ]
        let result = engine.calibrate(rawValue: 120, timestamp: now, points: points, algorithm: .saneWeightedOLS)
        XCTAssertGreaterThan(result, 130, "a fresh point should outweigh points nearly two days old")
        XCTAssertLessThanOrEqual(result, 160)
    }

    // MARK: - Robustness

    func testAllAlgorithmsSurviveDuplicateSensorValues() {
        // Identical x values make the pairwise slope denominator zero; the engine must
        // fall back rather than divide by it.
        let points = [
            point(sensor: 100, reference: 120, minutesAgo: 10),
            point(sensor: 100, reference: 130, minutesAgo: 20),
            point(sensor: 100, reference: 125, minutesAgo: 30)
        ]

        for algorithm in CalibrationAlgorithm.allCases {
            let result = engine.calibrate(rawValue: 100, timestamp: now, points: points, algorithm: algorithm)
            XCTAssertTrue(result.isFinite, "\(algorithm.rawValue) returned \(result) on duplicate x values")
            XCTAssertEqual(result, 125, accuracy: 10, "\(algorithm.rawValue) should sit near the reference cluster")
        }
    }
}
