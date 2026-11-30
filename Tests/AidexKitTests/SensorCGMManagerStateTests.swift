@testable import AidexKit
import XCTest

/// `rawState` is the only thing that survives an app relaunch, so a field that fails to
/// round-trip is silently lost state — a re-paired sensor, a forgotten calibration.
final class SensorCGMManagerStateTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_750_000_000)

    private func populatedState() -> SensorCGMManagerState {
        SensorCGMManagerState(
            sensorSerial: "P00000TEST",
            pairedPeripheralID: UUID(uuidString: "6C3F5A1E-0000-4000-8000-1234567890AB"),
            sensorStartDate: now.addingTimeInterval(-3600),
            calibrationPoints: [
                CalibrationPoint(
                    timestamp: now, sensorId: "P00000TEST",
                    referenceGlucoseMgDl: 132, sensorValueAtTime: 120, rawValueAtTime: 120
                )
            ],
            calibrationAlgorithm: .xdripMedianSlope,
            driverState: ["driver_cursor_P00000TEST": Data([0x02])],
            uploadReadings: false,
            latestReadingDate: now,
            latestGlucoseMgDl: 124
        )
    }

    func testEveryFieldSurvivesARoundTrip() throws {
        let original = populatedState()
        let restored = try XCTUnwrap(SensorCGMManagerState(rawValue: original.rawValue))
        XCTAssertEqual(restored, original)
    }

    func testRawValueIsPropertyListCompatible() throws {
        // rawState is persisted as a plist by LoopKit; a value it cannot encode would
        // throw at save time rather than here.
        let raw = populatedState().rawValue
        XCTAssertNoThrow(
            try PropertyListSerialization.data(fromPropertyList: raw, format: .binary, options: 0)
        )
    }

    func testAnEmptyStateRoundTripsToDefaults() throws {
        let restored = try XCTUnwrap(SensorCGMManagerState(rawValue: SensorCGMManagerState().rawValue))
        XCTAssertNil(restored.sensorSerial)
        XCTAssertNil(restored.pairedPeripheralID)
        XCTAssertTrue(restored.calibrationPoints.isEmpty)
        XCTAssertEqual(restored.calibrationAlgorithm, .adaptiveEnsemble)
        XCTAssertTrue(restored.uploadReadings, "uploading should default to on, as it does elsewhere in Trio")
    }

    func testCorruptCalibrationDataDoesNotTakeTheManagerDown() throws {
        // Losing calibration points is recoverable; failing to restore the manager would
        // strand the user with a paired sensor they cannot reach.
        var raw = populatedState().rawValue
        raw["calibrationPoints"] = Data([0xDE, 0xAD, 0xBE, 0xEF])

        let restored = try XCTUnwrap(SensorCGMManagerState(rawValue: raw))
        XCTAssertTrue(restored.calibrationPoints.isEmpty)
        XCTAssertEqual(restored.sensorSerial, "P00000TEST")
    }

    func testAnUnknownAlgorithmFallsBackToTheDefault() throws {
        var raw = populatedState().rawValue
        raw["calibrationAlgorithm"] = "somethingRemovedInALaterVersion"

        let restored = try XCTUnwrap(SensorCGMManagerState(rawValue: raw))
        XCTAssertEqual(restored.calibrationAlgorithm, .adaptiveEnsemble)
    }

    func testAiDexIdentity() {
        XCTAssertEqual(AiDexCGMManager.pluginIdentifier, "AiDexCGMManager")
        XCTAssertEqual(AiDexCGMManager.sensorType, .aidex)
    }
}
