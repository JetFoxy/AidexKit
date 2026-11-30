@testable import AidexKit
import XCTest

final class ManualCalibrationPointTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_750_000_000)

    private func aidexManager(serial: String? = "AIDEXTEST01") throws -> AiDexCGMManager {
        try XCTUnwrap(AiDexCGMManager(rawState: SensorCGMManagerState(sensorSerial: serial).rawValue))
    }

    func testOffsetIsReferenceMinusSensor() {
        let point = CalibrationPoint(
            timestamp: now, sensorId: "S", referenceGlucoseMgDl: 132, sensorValueAtTime: 120, rawValueAtTime: 120
        )
        XCTAssertEqual(point.offsetMgDl, 12)
    }

    func testAddsTheStatedPointForTheCurrentSensor() throws {
        let manager = try aidexManager()
        let when = now.addingTimeInterval(-1800)

        let result = manager.addManualCalibrationPoint(
            referenceMgDl: 132, sensorValueMgDl: 120, at: when, now: now
        )

        guard case .success = result else { return XCTFail("expected success, got \(result)") }
        let point = try XCTUnwrap(manager.calibrationStore.points(forSensor: "AIDEXTEST01").first)
        XCTAssertEqual(point.referenceGlucoseMgDl, 132)
        XCTAssertEqual(point.sensorValueAtTime, 120)
        XCTAssertEqual(point.rawValueAtTime, 120)
        XCTAssertEqual(point.timestamp, when)
        XCTAssertTrue(point.isEnabled)
    }

    func testHardwareSensorIsNotSentTheReference() throws {
        // AiDex is not connected, so `submitFingerCalibration` would return false. A manual
        // point must succeed regardless: it is a record, not a command to the sensor.
        let manager = try aidexManager()
        let result = manager.addManualCalibrationPoint(
            referenceMgDl: 132, sensorValueMgDl: 120, at: now, now: now
        )
        guard case .success = result else { return XCTFail("expected success, got \(result)") }
    }

    func testRejectsValuesOutsidePhysiologicalRange() throws {
        let manager = try aidexManager()
        for (reference, sensor) in [(39, 100), (401, 100), (100, 39), (100, 401)] {
            guard case .failure(.outOfRange) = manager.addManualCalibrationPoint(
                referenceMgDl: reference, sensorValueMgDl: sensor, at: now, now: now
            ) else { return XCTFail("\(reference)/\(sensor) should be out of range") }
        }
        XCTAssertTrue(manager.calibrationStore.points.isEmpty)
    }

    func testRejectsATimestampInTheFuture() throws {
        let manager = try aidexManager()
        guard case .failure(.timestampInFuture) = manager.addManualCalibrationPoint(
            referenceMgDl: 120, sensorValueMgDl: 110, at: now.addingTimeInterval(60), now: now
        ) else { return XCTFail("expected timestampInFuture") }
        XCTAssertTrue(manager.calibrationStore.points.isEmpty)
    }

    func testRejectsWhenNoSensorIsPaired() throws {
        let manager = try aidexManager(serial: nil)
        guard case .failure(.noSensorPaired) = manager.addManualCalibrationPoint(
            referenceMgDl: 120, sensorValueMgDl: 110, at: now, now: now
        ) else { return XCTFail("expected noSensorPaired") }
    }
}
