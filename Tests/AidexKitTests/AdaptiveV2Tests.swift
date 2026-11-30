@testable import AidexKit
import XCTest

/// Numeric vectors ported from JugglucoNG `AiDexAdaptiveV2Test`.
final class AdaptiveV2Tests: XCTestCase {
    private let session: Int64 = 1_790_000_000_000

    private func sample(
        _ index: Int,
        raw: Float = 100,
        factory: Float = 100,
        start: Int64? = nil
    ) -> AiDexAdaptiveSample {
        let startMs = start ?? session
        return AiDexAdaptiveSample(
            timestampMs: startMs + Int64(index) * 60000,
            sessionStartMs: startMs,
            rawProxyMgDl: raw,
            factoryMgDl: factory,
            temperatureC: 34
        )
    }

    func testExplicitTransportUnitsKeepTheScale() {
        let model = AiDexAdaptiveV2()
        var last: AiDexAdaptiveResult?
        for i in 0 ..< 40 { last = model.process(sample: sample(i, raw: 50, factory: 150)) }

        XCTAssertEqual(last?.rawToGlucoseScale ?? 0, 3, accuracy: 0.00001)
        XCTAssertEqual(last?.estimate.glucoseMmol ?? 0, 150 / 18.0182, accuracy: 0.01)
    }

    func testSingleWarmupPairCannotSetTheScale() {
        let model = AiDexAdaptiveV2()
        XCTAssertNil(model.process(sample: sample(0, raw: 200, factory: 270)))

        var last: AiDexAdaptiveResult?
        for i in 1 ... 40 { last = model.process(sample: sample(i)) }
        XCTAssertEqual(last?.rawToGlucoseScale ?? 0, 1, accuracy: 0.01)
    }

    func testSettledStreamAndRealLow() {
        let model = AiDexAdaptiveV2()
        for i in 0 ..< 180 { _ = model.process(sample: sample(i)) }
        let settled = model.process(sample: sample(180))
        XCTAssertEqual((settled?.estimate.glucoseMmol ?? 0) * 18.0182, 100, accuracy: 5)

        for t in 0 ..< 9 { _ = model.process(sample: sample(181 + t, raw: 50)) }
        let low = model.process(sample: sample(190, raw: 50))
        XCTAssertLessThan((low?.estimate.glucoseMmol ?? 99) * 18.0182, 55)
    }

    func testSharpReversalRaisesArtifactProbabilityAndRecovers() {
        let model = AiDexAdaptiveV2()
        for i in 0 ..< 180 { _ = model.process(sample: sample(i)) }
        _ = model.process(sample: sample(180, raw: 140))
        let recovery = model.process(sample: sample(181))

        XCTAssertEqual((recovery?.estimate.glucoseMmol ?? 0) * 18.0182, 100, accuracy: 6)
        XCTAssertGreaterThan(recovery?.estimate.artifactProbability ?? 0, 0.05)
    }

    func testAlgorithmSelectionFallsBackToStockForUnknownValues() {
        XCTAssertEqual(AiDexAlgorithmSelection.fromStorage(-1), .stock)
        XCTAssertEqual(AiDexAlgorithmSelection.fromStorage(7), .stock)
        XCTAssertEqual(AiDexAlgorithmSelection.fromStorage(8), .adaptiveV2)
        XCTAssertEqual(AiDexAlgorithmSelection.fromStorage(9), .adaptiveV2Calibrated)
    }

    func testFactoryOvershootIsNotAGlucoseExcursion() {
        let baseline = AiDexAdaptiveV2()
        let overshoot = AiDexAdaptiveV2()
        for i in 0 ..< 180 {
            _ = baseline.process(sample: sample(i))
            _ = overshoot.process(sample: sample(i))
        }
        var a: AiDexAdaptiveResult?
        var b: AiDexAdaptiveResult?
        for i in 180 ..< 196 {
            a = baseline.process(sample: sample(i))
            b = overshoot.process(sample: sample(i, factory: i < 185 ? 200 : 100))
        }
        XCTAssertEqual(a?.estimate.glucoseMmol ?? 0, b?.estimate.glucoseMmol ?? -1, accuracy: 0.0001)
    }

    func testSettledCalibrationHasNarrowBand() {
        let model = AiDexAdaptiveV2()
        for i in 0 ..< 180 { _ = model.process(sample: sample(i)) }
        var last: AiDexAdaptiveResult?
        for i in 180 ..< 601 { last = model.process(sample: sample(i)) }
        let width = (last?.estimate.upper90Mmol ?? 0) - (last?.estimate.lower90Mmol ?? 0)
        XCTAssertLessThan(width, 1.2)
    }

    func testReferenceOnlyWaitsForATimelyReference() {
        let model = AiDexAdaptiveV2(normalization: .referenceOnly)
        XCTAssertNil(model.process(sample: sample(0, raw: 40, factory: 400)))

        let result = model.process(
            sample: sample(1, raw: 40, factory: 400),
            references: [AiDexReference(timestampMs: session + 60000, glucoseMgDl: 120)]
        )
        XCTAssertEqual(result?.rawToGlucoseScale ?? 0, 3, accuracy: 0.001)
        XCTAssertEqual(result?.estimate.glucoseMmol ?? 0, 120 / 18.0182, accuracy: 0.02)
    }

    func testGapWidensTheInterval() {
        let normal = AiDexAdaptiveV2()
        let withGap = AiDexAdaptiveV2()
        for i in 0 ..< 180 {
            _ = normal.process(sample: sample(i))
            _ = withGap.process(sample: sample(i))
        }
        let a = normal.process(sample: sample(180))
        let b = withGap.process(sample: sample(210))
        let widthA = (a?.estimate.upper90Mmol ?? 0) - (a?.estimate.lower90Mmol ?? 0)
        let widthB = (b?.estimate.upper90Mmol ?? 0) - (b?.estimate.lower90Mmol ?? 0)
        XCTAssertGreaterThan(widthB, widthA)
    }

    func testSustainedDriftLearnsTheNewScale() {
        let model = AiDexAdaptiveV2()
        for i in 0 ..< 180 { _ = model.process(sample: sample(i)) }
        let spike = model.process(sample: sample(180, factory: 200))
        XCTAssertEqual(spike?.rawToGlucoseScale ?? -1, 1, accuracy: 0.00001)

        var last: AiDexAdaptiveResult?
        for i in 181 ..< 1601 { last = model.process(sample: sample(i, factory: 120)) }
        let scale = last?.rawToGlucoseScale ?? 0
        XCTAssertGreaterThan(scale, 1.17)
        XCTAssertLessThan(scale, 1.21)
    }

    func testSnapshotContinuesExactly() throws {
        func input(_ i: Int) -> AiDexAdaptiveSample {
            sample(
                i,
                raw: 105 + 15 * Float(sin(Double(i) / 60)),
                factory: i < 180 ? 105 : 150
            )
        }

        let a = AiDexAdaptiveV2()
        for i in 0 ... 600 {
            var references: [AiDexReference] = []
            if i == 300 { references.append(AiDexReference(timestampMs: session + 300 * 60000, glucoseMgDl: 155)) }
            if i == 500 { references.append(AiDexReference(timestampMs: session + 500 * 60000, glucoseMgDl: 145)) }
            _ = a.process(sample: input(i), references: references)
        }
        let checkpoint = try XCTUnwrap(a.snapshot())

        let b = AiDexAdaptiveV2()
        XCTAssertTrue(b.restore(checkpoint))

        for i in 601 ... 1600 {
            let references: [AiDexReference] = i == 900
                ? [AiDexReference(timestampMs: session + 900 * 60000, glucoseMgDl: 160)] : []
            XCTAssertEqual(
                a.process(sample: input(i), references: references),
                b.process(sample: input(i), references: references)
            )
        }
    }

    func testCheckpointWithWrongVersionIsRejected() throws {
        let model = AiDexAdaptiveV2()
        for i in 0 ..< 180 { _ = model.process(sample: sample(i)) }
        var checkpoint = try XCTUnwrap(model.snapshot())

        // Version is the second 32-bit big-endian word; patch it and repair the CRC.
        let start = checkpoint.startIndex
        checkpoint[start + 7] = 3
        let body = checkpoint.dropLast(8)
        let crc = AV2CRC32.checksum(body)
        var repaired = Data(body)
        repaired.append(UInt8(truncatingIfNeeded: crc >> 56))
        repaired.append(UInt8(truncatingIfNeeded: crc >> 48))
        repaired.append(UInt8(truncatingIfNeeded: crc >> 40))
        repaired.append(UInt8(truncatingIfNeeded: crc >> 32))
        repaired.append(UInt8(truncatingIfNeeded: crc >> 24))
        repaired.append(UInt8(truncatingIfNeeded: crc >> 16))
        repaired.append(UInt8(truncatingIfNeeded: crc >> 8))
        repaired.append(UInt8(truncatingIfNeeded: crc))

        let fresh = AiDexAdaptiveV2()
        XCTAssertFalse(fresh.restore(repaired))
    }

    func testAdaptiveOutputStaysInsideTheSensorEnvelope() {
        XCTAssertEqual(AiDexAlgorithmController.plausibleMgDl(0), 20)
        XCTAssertEqual(AiDexAlgorithmController.plausibleMgDl(1000), 500)
        XCTAssertEqual(AiDexAlgorithmController.plausibleMgDl(100), 100)
    }

    func testCalibratedModeReactsToMeterReferences() {
        let sessionStart = Date(timeIntervalSince1970: 1_790_000_000)
        let plain = AiDexAlgorithmController(selection: .adaptiveV2, store: InMemorySensorStateStore())
        let calibrated = AiDexAlgorithmController(selection: .adaptiveV2Calibrated, store: InMemorySensorStateStore())

        func reading(_ controller: AiDexAlgorithmController, _ minute: Int) -> Float {
            let timestamp = sessionStart.addingTimeInterval(Double(minute) * 60)
            return controller.glucoseMgDl(
                for: GlucoseSample(
                    timestamp: timestamp,
                    valueMgDl: 100,
                    rawValue: 100,
                    rawI1: 10,
                    rawI2: 10,
                    sensorGlucose: 100,
                    sensorSerial: "AIDEXTEST01"
                ),
                sessionStart: sessionStart
            )
        }

        for minute in 0 ..< 180 {
            _ = reading(plain, minute)
            _ = reading(calibrated, minute)
        }
        calibrated.setReferences([
            AiDexReference(
                timestampMs: Int64(sessionStart.addingTimeInterval(150 * 60).timeIntervalSince1970 * 1000),
                glucoseMgDl: 140
            )
        ])

        XCTAssertGreaterThan(abs(reading(plain, 181) - reading(calibrated, 181)), 0.01)
    }

    func testSampleJournalSurvivesReloadAndRejectsCorruption() {
        let store = InMemorySensorStateStore()
        let entry = AiDexSampleJournal.Entry(
            timestampMs: session,
            sessionStartMs: session,
            factoryMgDl: 100,
            rawMgDl: 100,
            temperatureC: 34
        )

        var journal = AiDexSampleJournal(store: store)
        journal.append(entry)
        XCTAssertEqual(AiDexSampleJournal(store: store).entries, [entry])

        guard let data = store.data(forKey: "aidex_sample_journal_v1") else {
            return XCTFail("journal payload missing")
        }
        var corrupt = data
        corrupt[corrupt.count / 2] ^= 1
        store.setData(corrupt, forKey: "aidex_sample_journal_v1")
        XCTAssertTrue(AiDexSampleJournal(store: store).entries.isEmpty)
    }
}
