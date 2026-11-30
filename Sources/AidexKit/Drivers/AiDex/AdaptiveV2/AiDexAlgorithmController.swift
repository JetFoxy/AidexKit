import Foundation

/// Host-side adapter between the Adaptive V2 model and the CGM manager.
///
/// STOCK returns the sensor's own factory value untouched. The adaptive modes
/// feed raw, factory and temperature into the model and publish its mg/dL
/// estimate, falling back to the factory value on an unusable minute.
public final class AiDexAlgorithmController {
    public private(set) var selection: AiDexAlgorithmSelection
    private var model: AiDexAdaptiveV2?
    private var references: [AiDexReference] = []
    private var journal: AiDexSampleJournal?
    private var sessionStartMs: Int64 = 0
    private let lock = NSLock()

    public init(selection: AiDexAlgorithmSelection, store: SensorStateStore? = nil) {
        self.selection = selection
        if let store { journal = AiDexSampleJournal(store: store) }
        if selection.isAdaptive { rebuild() }
    }

    /// Adaptive estimates must not widen what the loop can act on beyond the
    /// envelope the sensor driver itself enforces on factory readings.
    public static func plausibleMgDl(_ value: Float) -> Float {
        AV2.clamp(value, 20, 500)
    }

    public func select(_ newSelection: AiDexAlgorithmSelection) {
        lock.lock()
        defer { lock.unlock() }
        guard newSelection != selection else { return }
        selection = newSelection
        if newSelection.isAdaptive { rebuild() } else { model = nil }
    }

    public func setReferences(_ newReferences: [AiDexReference]) {
        lock.lock()
        defer { lock.unlock() }
        references = newReferences
        if selection.usesCalibration { rebuild() }
    }

    public func glucoseMgDl(for sample: GlucoseSample, sessionStart: Date?) -> Float {
        guard selection.isAdaptive else { return sample.valueMgDl }
        guard let sessionStart else { return sample.valueMgDl }
        let startMs = Int64(sessionStart.timeIntervalSince1970 * 1000)
        let timestampMs = Int64((sample.timestamp ?? Date()).timeIntervalSince1970 * 1000)
        guard timestampMs > 0, startMs > 0 else { return sample.valueMgDl }

        lock.lock()
        defer { lock.unlock() }

        if startMs != sessionStartMs {
            sessionStartMs = startMs
            rebuild()
        }

        journal?.append(
            AiDexSampleJournal.Entry(
                timestampMs: timestampMs,
                sessionStartMs: startMs,
                factoryMgDl: sample.valueMgDl,
                rawMgDl: sample.rawValue,
                temperatureC: sample.rawI2
            )
        )

        guard let model else { return sample.valueMgDl }
        let input = AiDexAdaptiveSample(
            timestampMs: timestampMs,
            sessionStartMs: startMs,
            rawProxyMgDl: sample.rawValue > 0 ? sample.rawValue : .nan,
            factoryMgDl: sample.valueMgDl,
            temperatureC: sample.rawI2
        )
        let usedReferences = selection.usesCalibration ? references : []
        let result = model.process(sample: input, references: usedReferences)
        guard let result, result.estimate.isUsable else { return sample.valueMgDl }
        return Self.plausibleMgDl(result.estimate.glucoseMmol * Float(AV2.mgdlPerMmol))
    }

    private func rebuild() {
        let fresh = AiDexAdaptiveV2()
        guard sessionStartMs > 0, let journal else {
            model = fresh
            return
        }
        let replayReferences = selection.usesCalibration ? references : []
        for entry in journal.entries(from: sessionStartMs) {
            let input = AiDexAdaptiveSample(
                timestampMs: entry.timestampMs,
                sessionStartMs: entry.sessionStartMs,
                rawProxyMgDl: entry.rawMgDl > 0 ? entry.rawMgDl : .nan,
                factoryMgDl: entry.factoryMgDl,
                temperatureC: entry.temperatureC
            )
            _ = fresh.process(sample: input, references: replayReferences)
        }
        model = fresh
    }
}
