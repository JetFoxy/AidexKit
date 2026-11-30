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

    public init(selection: AiDexAlgorithmSelection) {
        self.selection = selection
        if selection.isAdaptive { model = AiDexAdaptiveV2() }
    }

    public func select(_ newSelection: AiDexAlgorithmSelection) {
        guard newSelection != selection else { return }
        selection = newSelection
        model = newSelection.isAdaptive ? AiDexAdaptiveV2() : nil
    }

    public func setReferences(_ newReferences: [AiDexReference]) {
        references = newReferences
    }

    public func glucoseMgDl(for sample: GlucoseSample, sessionStart: Date?) -> Float {
        guard selection.isAdaptive, let model, let sessionStart else { return sample.valueMgDl }
        let startMs = Int64(sessionStart.timeIntervalSince1970 * 1000)
        let timestampMs = Int64((sample.timestamp ?? Date()).timeIntervalSince1970 * 1000)
        guard timestampMs > 0, startMs > 0 else { return sample.valueMgDl }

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
        return result.estimate.glucoseMmol * Float(AV2.mgdlPerMmol)
    }
}
