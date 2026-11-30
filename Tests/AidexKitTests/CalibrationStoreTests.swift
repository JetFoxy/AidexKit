@testable import AidexKit
import XCTest

final class CalibrationStoreTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_750_000_000)

    private func point(
        sensor: Float,
        reference: Float,
        minutesAgo: Double = 10,
        sensorId: String = "SENSOR-A"
    ) -> CalibrationPoint {
        CalibrationPoint(
            timestamp: now.addingTimeInterval(-minutesAgo * 60),
            sensorId: sensorId,
            referenceGlucoseMgDl: reference,
            sensorValueAtTime: sensor,
            rawValueAtTime: sensor
        )
    }

    func testPointsAreScopedToTheirSensor() {
        let store = CalibrationStore(persistence: InMemoryCalibrationPersistence())
        store.add(point(sensor: 100, reference: 120, sensorId: "SENSOR-A"))
        store.add(point(sensor: 100, reference: 180, sensorId: "SENSOR-B"))

        XCTAssertEqual(store.points(forSensor: "SENSOR-A").count, 1)
        XCTAssertEqual(store.points(forSensor: "SENSOR-A").first?.referenceGlucoseMgDl, 120)
        XCTAssertEqual(store.points(forSensor: "SENSOR-B").count, 1)
    }

    func testPointsForSensorAreReturnedOldestFirst() {
        let store = CalibrationStore(persistence: InMemoryCalibrationPersistence())
        store.add(point(sensor: 100, reference: 120, minutesAgo: 10))
        store.add(point(sensor: 110, reference: 130, minutesAgo: 300))
        store.add(point(sensor: 120, reference: 140, minutesAgo: 120))

        let timestamps = store.points(forSensor: "SENSOR-A").map(\.timestamp)
        XCTAssertEqual(timestamps, timestamps.sorted())
    }

    func testAddingAPointNotifiesTheDriver() {
        let store = CalibrationStore(persistence: InMemoryCalibrationPersistence())
        var notified: CalibrationPoint?
        store.onPointAdded = { notified = $0 }

        store.add(point(sensor: 100, reference: 120))

        XCTAssertEqual(notified?.referenceGlucoseMgDl, 120)
    }

    func testDisablingAPointKeepsItButDropsItFromTheFit() {
        let store = CalibrationStore(persistence: InMemoryCalibrationPersistence())
        let first = point(sensor: 100, reference: 120, minutesAgo: 30)
        store.add(first)
        store.add(point(sensor: 200, reference: 220, minutesAgo: 60))
        XCTAssertNotNil(store.currentFit(forSensor: "SENSOR-A"))

        store.setEnabled(false, forPoint: first.id)

        XCTAssertEqual(store.points(forSensor: "SENSOR-A").count, 2, "the record should survive")
        XCTAssertNil(store.currentFit(forSensor: "SENSOR-A"), "one enabled point cannot determine a fit")
    }

    func testRemovingASensorLeavesOtherSensorsAlone() {
        let store = CalibrationStore(persistence: InMemoryCalibrationPersistence())
        store.add(point(sensor: 100, reference: 120, sensorId: "SENSOR-A"))
        store.add(point(sensor: 100, reference: 180, sensorId: "SENSOR-B"))

        store.removeAll(forSensor: "SENSOR-A")

        XCTAssertTrue(store.points(forSensor: "SENSOR-A").isEmpty)
        XCTAssertEqual(store.points(forSensor: "SENSOR-B").count, 1)
    }

    func testPointsSurviveAcrossStoreInstances() {
        let persistence = InMemoryCalibrationPersistence()
        let first = CalibrationStore(persistence: persistence)
        first.add(point(sensor: 100, reference: 120))
        first.add(point(sensor: 200, reference: 220))

        let second = CalibrationStore(persistence: persistence)

        XCTAssertEqual(second.points(forSensor: "SENSOR-A").count, 2)
    }

    func testCalibrateLeavesAReadingAloneWhenTheSensorHasNoPoints() {
        let store = CalibrationStore(persistence: InMemoryCalibrationPersistence())
        store.add(point(sensor: 100, reference: 200, sensorId: "SOME-OTHER-SENSOR"))

        let sample = GlucoseSample(
            valueMgDl: 130, rawValue: 130, rawI1: 0, rawI2: 0,
            sensorGlucose: 130, sensorSerial: "SENSOR-A"
        )

        XCTAssertEqual(store.calibrate(sample, at: now), 130)
    }

    func testCalibrateAppliesThePointsOfTheMatchingSensor() {
        let store = CalibrationStore(persistence: InMemoryCalibrationPersistence())
        store.add(point(sensor: 90, reference: 110, minutesAgo: 20))
        store.add(point(sensor: 140, reference: 160, minutesAgo: 90))
        store.add(point(sensor: 200, reference: 220, minutesAgo: 300))

        let sample = GlucoseSample(
            valueMgDl: 120, rawValue: 120, rawI1: 0, rawI2: 0,
            sensorGlucose: 120, sensorSerial: "SENSOR-A"
        )

        XCTAssertEqual(store.calibrate(sample, at: now), 140, accuracy: 0.05)
    }

    func testCalibrationPointRoundTripsThroughCodable() throws {
        let original = point(sensor: 123.5, reference: 141.25)
        let data = try JSONEncoder().encode([original])
        let decoded = try JSONDecoder().decode([CalibrationPoint].self, from: data)

        XCTAssertEqual(decoded.count, 1)
        XCTAssertEqual(decoded.first, original)
    }
}

final class CalibrationConditionsTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_750_000_000)

    func testWarnsWhileTheSensorIsStillWarmingUp() {
        let condition = CalibrationConditions.evaluate(
            sensorStartDate: now.addingTimeInterval(-30 * 60),
            warmupMinutes: 120,
            lastGlucose: nil, previousGlucose: nil, timeDeltaSeconds: nil,
            temperatureC: nil, now: now
        )
        XCTAssertFalse(condition.isOptimal)
        XCTAssertEqual(condition.message?.contains("warming up"), true)
    }

    func testIsOptimalOnceWarmupHasPassed() {
        let condition = CalibrationConditions.evaluate(
            sensorStartDate: now.addingTimeInterval(-3 * 3600),
            warmupMinutes: 120,
            lastGlucose: nil, previousGlucose: nil, timeDeltaSeconds: nil,
            temperatureC: nil, now: now
        )
        XCTAssertEqual(condition, .optimal)
    }

    func testAiDexClearsWarmupFarSoonerThanLongerWarmupSensors() {
        let startedTenMinutesAgo = now.addingTimeInterval(-10 * 60)

        let aidex = CalibrationConditions.evaluate(
            sensorStartDate: startedTenMinutesAgo, warmupMinutes: SensorType.aidex.warmupMinutes,
            lastGlucose: nil, previousGlucose: nil, timeDeltaSeconds: nil, temperatureC: nil, now: now
        )
        let ican = CalibrationConditions.evaluate(
            sensorStartDate: startedTenMinutesAgo, warmupMinutes: 120,
            lastGlucose: nil, previousGlucose: nil, timeDeltaSeconds: nil, temperatureC: nil, now: now
        )

        XCTAssertEqual(aidex, .optimal)
        XCTAssertFalse(ican.isOptimal)
    }

    func testWarnsWhenGlucoseIsMovingQuickly() {
        // 40 mg/dL over 15 minutes, well past the 18 mg/dL threshold.
        let condition = CalibrationConditions.evaluate(
            sensorStartDate: nil, warmupMinutes: 0,
            lastGlucose: 180, previousGlucose: 140, timeDeltaSeconds: 900,
            temperatureC: nil, now: now
        )
        XCTAssertEqual(condition.message?.contains("moving quickly"), true)
    }

    func testAcceptsAGentleGlucoseDrift() {
        // 5 mg/dL over 15 minutes is well inside the threshold.
        let condition = CalibrationConditions.evaluate(
            sensorStartDate: nil, warmupMinutes: 0,
            lastGlucose: 145, previousGlucose: 140, timeDeltaSeconds: 900,
            temperatureC: nil, now: now
        )
        XCTAssertEqual(condition, .optimal)
    }

    func testWarnsOnTemperatureOutsideTheUsableBand() {
        for temperature in [Float(20), Float(45)] {
            let condition = CalibrationConditions.evaluate(
                sensorStartDate: nil, warmupMinutes: 0,
                lastGlucose: nil, previousGlucose: nil, timeDeltaSeconds: nil,
                temperatureC: temperature, now: now
            )
            XCTAssertFalse(condition.isOptimal, "\(temperature)°C should warn")
        }

        let comfortable = CalibrationConditions.evaluate(
            sensorStartDate: nil, warmupMinutes: 0,
            lastGlucose: nil, previousGlucose: nil, timeDeltaSeconds: nil,
            temperatureC: 33, now: now
        )
        XCTAssertEqual(comfortable, .optimal)
    }
}
