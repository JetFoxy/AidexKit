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
