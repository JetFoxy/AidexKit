import Foundation

/// AiDex wrapper around the Adaptive V2 core: learns the raw→glucose mapping
/// from factory values or meter references, then lets the core estimate glucose.
public final class AiDexAdaptiveV2 {
    private let normalization: AiDexNormalization
    private let estimator = AdaptiveV2Estimator()
    private var sessionStartMs: Int64 = 0
    private var lastTimestampMs: Int64 = 0
    private var lastIndex: Int64 = -1

    private var logScale = Double.nan
    private var offset = 0.0
    private var offsetTarget = 0.0
    private var lastTime: Int64 = 0
    private var lastRaw = Double.nan
    private var lastFactory = Double.nan
    private var stableCount: Int64 = 0
    private var calibrationSpread = Double.nan
    private var factoryDisagreement = 0.0
    private var pairs: [(time: Int64, raw: Double, factory: Double)] = []
    private var longPairs: [(time: Int64, raw: Double, factory: Double)] = []

    private var lastReferenceMs: Int64 = 0
    private var anchors: [(time: Int64, raw: Double, target: Double)] = []

    public init(normalization: AiDexNormalization = .factoryAssisted) {
        self.normalization = normalization
    }

    public func reset() {
        estimator.reset()
        sessionStartMs = 0
        lastTimestampMs = 0
        lastIndex = -1
        logScale = .nan
        offset = 0
        offsetTarget = 0
        lastTime = 0
        lastRaw = .nan
        lastFactory = .nan
        stableCount = 0
        calibrationSpread = .nan
        factoryDisagreement = 0
        pairs = []
        longPairs = []
        lastReferenceMs = 0
        anchors = []
    }

    public func process(sample: AiDexAdaptiveSample, references: [AiDexReference] = []) -> AiDexAdaptiveResult? {
        guard sample.sessionStartMs > 0,
              sample.timestampMs >= sample.sessionStartMs,
              sample.rawProxyMgDl.isFinite,
              sample.rawProxyMgDl > 0,
              sample.rawProxyMgDl <= 6553.5 else { return nil }

        let index = sample.minuteIndex
        guard index >= 0, index <= Int64(Int.max) else { return nil }
        if sample.sessionStartMs > sessionStartMs { reset() }
        guard sample.sessionStartMs == sessionStartMs || sessionStartMs == 0 else { return nil }
        guard sample.timestampMs > lastTimestampMs, index > lastIndex else { return nil }
        sessionStartMs = sample.sessionStartMs

        let timely = references.filter { reference in
            let glucose = Double(reference.glucoseMgDl)
            return glucose.isFinite
                && glucose >= AV2.mgdlPerMmol && glucose <= 35 * AV2.mgdlPerMmol
                && reference.timestampMs >= sample.sessionStartMs
                && abs(reference.timestampMs - sample.timestampMs) <= 60000
        }.sorted { $0.timestampMs < $1.timestampMs }

        let raw = Double(sample.rawProxyMgDl)
        let factory = Double(sample.factoryMgDl)
        let signal = normalize(sample: sample, raw: raw, factory: factory, timely: timely.first)

        let mapping = Mapping(scale: exp(logScale), offset: offset)
        if signal == nil, normalization == .factoryAssisted, logScale.isNaN {
            // A bootstrap mapping exists only to accept a timely meter reference. It must not
            // initialize the normalizer, or a single warm-up pair would fix the scale forever.
            let bootstrap = Mapping(scale: factory.isFinite && factory > 0 ? factory / raw : 1, offset: 0)
            if let reference = timely.first {
                accept(
                    reference: reference,
                    outputMmol: Double(reference.glucoseMgDl) / AV2.mgdlPerMmol,
                    raw: raw,
                    mapping: bootstrap
                )
            }
            return nil
        }
        guard let signal else { return nil }

        let coreReferences: [AiDexReference]
        if normalization == .referenceOnly {
            coreReferences = timely.map {
                AiDexReference(timestampMs: $0.timestampMs, glucoseMgDl: $0.glucoseMgDl / Float(AV2.mgdlPerMmol))
            }
        } else {
            coreReferences = []
        }

        let estimate = estimator.process(
            observation: signal.mmol,
            references: coreReferences,
            temperatureC: sample.temperatureC,
            index: Int(index),
            timestampMs: sample.timestampMs
        )
        guard var estimate else { return nil }

        if normalization == .factoryAssisted, let reference = timely.first {
            let center = estimator.latestMixture?.median() ?? Double(estimate.glucoseMmol)
            accept(reference: reference, outputMmol: center, raw: raw, mapping: mapping)
        }

        let scaleVariance = signal.mmol * signal.mmol * signal.variance
        let shift = offsetMmol(at: sample.timestampMs, mapping: mapping)
        let shiftVariance = varianceMmol2(at: sample.timestampMs)
        let base = estimator.latestMixture ?? AV2Mixture(weights: [1], means: [Double(estimate.glucoseMmol)], variances: [0.01])
        var weights = base.weights
        var means = base.means.map { AV2.clamp($0 + shift, 0.6, 35) }
        var variances = base.variances.map { $0 + scaleVariance + shiftVariance }
        if let first = means.first { means[0] = first }

        let adjusted = AV2Mixture(weights: weights, means: means, variances: variances)
        let lower = AV2.clamp(adjusted.quantile(0.05), 0.6, 35)
        let upper = AV2.clamp(adjusted.quantile(0.95), 0.6, 35)
        let center = AV2.clamp(adjusted.median(), lower, upper)
        estimate = ProbabilisticGlucoseEstimate(
            glucoseMmol: Float(center),
            lower90Mmol: Float(min(lower, center)),
            upper90Mmol: Float(max(upper, center)),
            rateMmolPerMin: estimate.rateMmolPerMin,
            rateUncertainty: estimate.rateUncertainty,
            fallingProbability: estimate.fallingProbability,
            steadyProbability: estimate.steadyProbability,
            dynamicProbability: estimate.dynamicProbability,
            artifactProbability: estimate.artifactProbability,
            driftProbability: estimate.driftProbability,
            confidence: min(estimate.confidence, Float(exp(-Double(upper - lower) / 2)))
        )

        lastTimestampMs = sample.timestampMs
        lastIndex = index
        return AiDexAdaptiveResult(
            timestampMs: sample.timestampMs,
            estimate: estimate,
            normalizedRawMmol: Float(raw * mapping.scale / AV2.mgdlPerMmol),
            rawToGlucoseScale: Float(mapping.scale),
            normalization: normalization
        )
    }

    private struct Signal {
        let mmol: Double
        let variance: Double
    }

    private struct Mapping {
        let scale: Double
        let offset: Double

        func mmol(_ raw: Double) -> Double { (scale * raw + offset) / AV2.mgdlPerMmol }
    }

    private func normalize(sample: AiDexAdaptiveSample, raw: Double, factory: Double, timely: AiDexReference?) -> Signal? {
        if normalization == .referenceOnly {
            let candidate = logScale.isFinite ? logScale : timely.map { log(Double($0.glucoseMgDl) / raw) } ?? Double.nan
            guard candidate.isFinite else { return nil }
            let mmol = raw * exp(candidate) / AV2.mgdlPerMmol
            guard mmol.isFinite, mmol > 0, mmol <= 35 else { return nil }
            logScale = candidate
            lastTime = sample.timestampMs
            lastRaw = raw
            return Signal(mmol: mmol, variance: 0.15 * 0.15)
        }

        let validFactory = factory.isFinite && factory >= 0.6 * AV2.mgdlPerMmol && factory <= 35 * AV2.mgdlPerMmol
        if logScale.isFinite {
            let mapped = exp(logScale) * raw + offset
            guard mapped.isFinite, mapped > 0, mapped <= 35 * AV2.mgdlPerMmol else { return nil }
        }

        let elapsed = lastTime > 0 ? Double(sample.timestampMs - lastTime) / 60000 : 1
        pairs.removeAll { sample.timestampMs - $0.time > 60 * 60000 }
        longPairs.removeAll { sample.timestampMs - $0.time > 48 * 60 * 60000 }

        let scaleGuess = logScale.isFinite ? exp(logScale) : (validFactory ? factory / raw : Double.nan)
        let stable = validFactory && lastRaw.isFinite && lastFactory.isFinite
            && elapsed >= 0.5 && elapsed <= 2
            && abs(factory - lastFactory) / elapsed < 1.8
            && abs(raw - lastRaw) * scaleGuess / elapsed < 1.8

        let step = min(elapsed, 2)
        if stable {
            pairs.append((sample.timestampMs, raw, factory))
            stableCount += 1
            if stableCount % 5 == 0 {
                if longPairs.count >= 600 { longPairs.removeFirst() }
                longPairs.append((sample.timestampMs, raw, factory))
                fitOffset()
            }
        }

        offset += (offsetTarget - offset) * (1 - exp(-log(2) * step / 720))

        if pairs.count >= 15 {
            let values = pairs.compactMap { pair -> Double? in
                let numerator = pair.factory - offsetTarget
                guard numerator > 0, pair.raw > 0 else { return nil }
                return log(numerator / pair.raw)
            }
            if let target = median(values) {
                if !logScale.isFinite {
                    logScale = target
                    calibrationSpread = bootstrapSpread(values: values)
                } else {
                    let fraction = 1 - exp(-log(2) * step / 360)
                    logScale += AV2.clamp((target - logScale) * fraction, -0.002 * elapsed, 0.002 * elapsed)
                    let numerator = max(exp(target) * raw + offsetTarget, 1)
                    let denominator = max(exp(logScale) * raw + offset, 1)
                    let distance = log(numerator / denominator)
                    let spread = calibrationSpread.isFinite ? calibrationSpread : 0.0016
                    calibrationSpread = spread + (distance * distance - spread) * fraction
                }
            }
        }

        if logScale.isFinite, validFactory {
            let mapped = max(exp(logScale) * raw + offset, 1)
            let fraction = 1 - exp(-log(2) * step / 30)
            factoryDisagreement += (log(factory / mapped) - factoryDisagreement) * fraction
        }

        lastTime = sample.timestampMs
        lastRaw = raw
        lastFactory = validFactory ? factory : .nan
        guard logScale.isFinite else { return nil }

        let glucose = exp(logScale) * raw + offset
        guard glucose.isFinite, glucose > 0, glucose <= 35 * AV2.mgdlPerMmol else { return nil }
        let averagedHours = 2.0 * 360.0 / log(2.0) / 60.0
        let spread = calibrationSpread.isFinite ? calibrationSpread : 0.0016
        let variance = max(0.04 * 0.04, spread / averagedHours) + pow(factoryDisagreement / 2, 2)
        return Signal(mmol: glucose / AV2.mgdlPerMmol, variance: variance)
    }

    private func accept(reference: AiDexReference, outputMmol: Double, raw: Double, mapping: Mapping) {
        guard reference.timestampMs > lastReferenceMs else { return }
        let target = Double(reference.glucoseMgDl) / AV2.mgdlPerMmol - outputMmol + mapping.mmol(raw)
        anchors.append((reference.timestampMs, raw, target))
        if anchors.count > 32 { anchors.removeFirst(anchors.count - 32) }
        lastReferenceMs = reference.timestampMs
    }

    private func offsetMmol(at time: Int64, mapping: Mapping) -> Double {
        var total = 0.0
        var weighted = 0.0
        for anchor in anchors where anchor.time <= time + 60000 {
            let age = max(time - anchor.time, 0)
            let weight = exp(-Double(age) / 129_600_000)
            total += weight
            weighted += weight * (anchor.target - mapping.mmol(anchor.raw))
        }
        guard total >= 1E-6 else { return 0 }
        return AV2.clamp(weighted / (0.25 + total), -2.5, 2.5)
    }

    private func varianceMmol2(at time: Int64) -> Double {
        var total = 0.0
        for anchor in anchors where anchor.time <= time + 60000 {
            total += exp(-Double(max(time - anchor.time, 0)) / 129_600_000)
        }
        guard total >= 1E-6 else { return 0 }
        return 0.16 * min(1, total) / (0.25 + total)
    }

    private func fitOffset() {
        guard longPairs.count >= 2 else { return }
        guard let first = longPairs.first?.time, let last = longPairs.last?.time,
              last - first >= 24 * 60 * 60000 else { return }
        var slope = 1.0
        var noise = 18.0
        for _ in 0 ..< 3 {
            var sumW = 0.0, sumWR = 0.0, sumWRF = 0.0, sumWR2 = 0.0, sumWF = 0.0
            for pair in longPairs {
                let residual = pair.factory - (slope * pair.raw + offsetTarget)
                let weight = min(1, 1.345 * noise / max(abs(residual), 1E-6))
                sumW += weight
                sumWR += weight * pair.raw
                sumWR2 += weight * pair.raw * pair.raw
                sumWF += weight * pair.factory
                sumWRF += weight * pair.raw * pair.factory
            }
            let determinant = sumW * sumWR2 - sumWR * sumWR
            guard determinant != 0, determinant.isFinite else { return }
            let newSlope = (sumW * sumWRF - sumWR * sumWF) / determinant
            let newOffset = (sumWR2 * sumWF - sumWR * sumWRF) / determinant
            guard newSlope > 0, newSlope.isFinite, newOffset.isFinite else { return }
            slope = newSlope
            offsetTarget = AV2.clamp(newOffset, -72, 72)

            var residuals = longPairs.map { abs($0.factory - (slope * $0.raw + offsetTarget)) }
            residuals.sort()
            noise = max(3, 1.4826 * residuals[residuals.count / 2])
        }
    }

    private func median(_ values: [Double]) -> Double? {
        guard !values.isEmpty else { return nil }
        let sorted = values.sorted()
        return sorted.count % 2 == 0
            ? (sorted[sorted.count / 2 - 1] + sorted[sorted.count / 2]) / 2
            : sorted[sorted.count / 2]
    }

    private func bootstrapSpread(values: [Double]) -> Double {
        guard values.count >= 2, let center = median(values) else { return 0.0016 }
        let deviations = values.map { pow($0 - center, 2) }
        return max(0.0016, median(deviations) ?? 0.0016)
    }
}
