import Foundation

/// Four-mode interacting multiple model estimator, ported from JugglucoNG.
final class AdaptiveV2Estimator {
    private(set) var initialized = false
    private var modes = (0 ..< AV2Modes.count).map { _ in AV2Gaussian() }
    private var mixed = (0 ..< AV2Modes.count).map { _ in AV2Gaussian() }
    private var modeProbability = AV2Modes.initialProbabilities
    private var predictedMode = [Double](repeating: 0, count: AV2Modes.count)

    private var lastIndex = -1
    private var lastTimestampMs: Int64 = 0
    private var lastReferenceTimestampMs: Int64 = 0
    private var lastInnovation = 0.0
    private var lastMeasurementVariance = 0.0
    private var biasPrior = 0.0
    private var logSensitivityPrior = 0.0
    private var factorySensitivity: Float = 1

    private var reversalEvidence = 0.0
    private var episodeDistrust = 0.0
    private var surpriseVariance = 0.0
    private var gapVariance = 0.0
    private var observationBeforeLast = Double.nan
    private var lastObservation = Double.nan
    private var measurementVariance = 0.030
    private var lastTemperature = Double.nan
    private var referenceShift = 0.0

    private(set) var latestMixture: AV2Mixture?

    func configure(sensitivity: Float) {
        let value = sensitivity.isFinite ? AV2.clamp(sensitivity, 0.5, 3.5) : 1
        if abs(value - factorySensitivity) > 1E-6 {
            factorySensitivity = value
            reset()
        }
    }

    func reset() {
        initialized = false
        modes = (0 ..< AV2Modes.count).map { _ in AV2Gaussian() }
        mixed = (0 ..< AV2Modes.count).map { _ in AV2Gaussian() }
        modeProbability = AV2Modes.initialProbabilities
        predictedMode = [Double](repeating: 0, count: AV2Modes.count)
        lastIndex = -1
        lastTimestampMs = 0
        lastReferenceTimestampMs = 0
        lastInnovation = 0
        lastMeasurementVariance = 0
        biasPrior = 0
        logSensitivityPrior = 0
        reversalEvidence = 0
        episodeDistrust = 0
        surpriseVariance = 0
        gapVariance = 0
        observationBeforeLast = .nan
        lastObservation = .nan
        measurementVariance = 0.030
        lastTemperature = .nan
        referenceShift = 0
        latestMixture = nil
    }

    func process(
        observation: Double,
        references: [AiDexReference],
        temperatureC: Float,
        index: Int,
        timestampMs: Int64
    ) -> ProbabilisticGlucoseEstimate? {
        guard observation.isFinite, observation > 0 else { return nil }

        let temperature = Double(temperatureC)
        if !initialized || index <= lastIndex {
            initialize(observation: observation, index: index, timestampMs: timestampMs)
            apply(references: references, timestampMs: timestampMs)
            advanceTelemetry(temperature: temperature)
            return combine()
        }

        let byTime = timestampMs > lastTimestampMs && lastTimestampMs > 0
            ? Double(timestampMs - lastTimestampMs) / 60000 : Double.nan
        let byIndex = Double(index - lastIndex)
        var elapsed = byTime.isFinite && byTime > 0 ? byTime : byIndex
        if !elapsed.isFinite || elapsed >= 180 {
            initialize(observation: observation, index: index, timestampMs: timestampMs)
            apply(references: references, timestampMs: timestampMs)
            advanceTelemetry(temperature: temperature)
            return combine()
        }
        elapsed = max(elapsed, 0.25)

        gapVariance = max(gapVariance * 0.93, max(elapsed - 1, 0) * 0.004)

        var remaining = elapsed
        while remaining > 1E-6 {
            let step = min(remaining, 1.0)
            mix(step: step, temperature: temperature)
            predict(step: step)
            remaining -= step
        }

        let warmup = index >= 120 ? 1.0 : 1 + 3 * (1 - Double(index) / 120)
        let observationVariance = measurementVariance * noiseInflation(temperature: temperature) * warmup

        episodeDistrust = reversalEvidence * 0.55
        detectReversal(observation: observation)
        updateChemical(observation: observation, variance: observationVariance, temperature: temperature)

        surpriseVariance = max(surpriseVariance * 0.35, max(lastInnovation * lastInnovation - lastMeasurementVariance, 0))
        apply(references: references, timestampMs: timestampMs)
        normalizeModeProbabilities()
        let result = combine()

        adaptNoise(artifactProbability: Double(result.artifactProbability), temperature: temperature)
        advanceTelemetry(temperature: temperature)
        lastIndex = index
        lastTimestampMs = timestampMs
        return result
    }

    private func initialize(observation: Double, index: Int, timestampMs: Int64) {
        let start = AV2.clamp(observation - biasPrior, 0.6, 35)
        measurementVariance = 0.030
        reversalEvidence = 0
        episodeDistrust = 0
        surpriseVariance = 0
        gapVariance = 0
        observationBeforeLast = .nan
        lastObservation = .nan
        referenceShift = 0

        for m in 0 ..< AV2Modes.count {
            var g = AV2Gaussian()
            g.x[AV2.level] = start
            g.x[AV2.lagged] = start
            g.x[AV2.logSensitivity] = logSensitivityPrior
            g.x[AV2.bias] = biasPrior
            g.p[0] = 0.55
            g.p[AV2.lagged * AV2.n + AV2.lagged] = 0.55
            g.p[AV2.level * AV2.n + AV2.lagged] = 0.495
            g.p[AV2.lagged * AV2.n + AV2.level] = 0.495
            g.p[2 * AV2.n + 2] = 0.02
            g.p[3 * AV2.n + 3] = 0.004
            g.p[4 * AV2.n + 4] = 0.0006
            g.p[5 * AV2.n + 5] = 0.06
            g.p[6 * AV2.n + 6] = 0.02
            g.symmetrize()
            modes[m] = g
        }

        modeProbability = AV2Modes.initialProbabilities
        initialized = true
        lastIndex = index
        lastTimestampMs = timestampMs
        lastInnovation = 0
        lastMeasurementVariance = measurementVariance
        _ = combine()
    }

    private func mix(step: Double, temperature _: Double) {
        predictedMode = [Double](repeating: 0, count: AV2Modes.count)
        var weights = [Double](repeating: 0, count: AV2Modes.count * AV2Modes.count)
        let artifactPrior = 0.0
        let boost = AV2.clamp(reversalEvidence, 0, 1)
        for from in 0 ..< AV2Modes.count {
            let row = AV2Modes.transitionRow(from: from, dt: step, artifactPrior: artifactPrior, boost: boost)
            for to in 0 ..< AV2Modes.count {
                let weight = modeProbability[from] * row[to]
                weights[from * AV2Modes.count + to] = weight
                predictedMode[to] += weight
            }
        }

        for to in 0 ..< AV2Modes.count {
            let total = max(predictedMode[to], 1E-4)
            var result = AV2Gaussian()
            for from in 0 ..< AV2Modes.count {
                let weight = weights[from * AV2Modes.count + to] / total
                guard weight > 0 else { continue }
                for i in 0 ..< AV2.n { result.x[i] += weight * modes[from].x[i] }
                for r in 0 ..< AV2.n {
                    for c in 0 ..< AV2.n {
                        let delta = (modes[from].x[r] - result.x[r]) * (modes[from].x[c] - result.x[c])
                        result.p[r * AV2.n + c] += weight * (modes[from].p[r * AV2.n + c] + delta)
                    }
                }
            }
            result.symmetrize()
            mixed[to] = result
        }
    }

    private func predict(step: Double) {
        let f = AV2Modes.transitionMatrix(dt: step)
        var u = [Double](repeating: 0, count: AV2.n)
        u[AV2.bias] = (1 - f[AV2.bias * AV2.n + AV2.bias]) * biasPrior
        u[AV2.logSensitivity] = (1 - f[AV2.logSensitivity * AV2.n + AV2.logSensitivity]) * logSensitivityPrior
        for m in 0 ..< AV2Modes.count {
            var g = mixed[m]
            g.predict(
                f: f,
                q: AV2Modes.processNoise[m],
                glucoseBlock: AV2Modes.glucoseBlock(mode: m, dt: step),
                u: u
            )
            modes[m] = g
        }
    }

    private func noiseInflation(temperature: Double) -> Double {
        guard temperature.isFinite else { return 1 }
        if temperature >= 28, temperature <= 40 { return 1 }
        if temperature >= 10, temperature <= 42 { return 1 / 0.60 }
        return 1 / 0.20
    }

    private func detectReversal(observation: Double) {
        let excursion = lastObservation - observationBeforeLast
        let net = observation - observationBeforeLast
        let returned = observationBeforeLast.isFinite && lastObservation.isFinite
            && abs(excursion) > 0.6 && abs(net) < 0.4 * abs(excursion)
        if returned {
            let strength = AV2.clamp((abs(excursion) - 0.6) / (2.5 - 0.6), 0, 1)
            for m in 0 ..< AV2Modes.count {
                modes[m].x[AV2.velocity] *= 0.15
                modes[m].x[AV2.acceleration] *= 0.15
                modes[m].p[2 * AV2.n + 2] *= 6
                modes[m].p[3 * AV2.n + 3] *= 6
                modes[m].p[0] *= 12
                modes[m].symmetrize()
            }
            reversalEvidence = max(reversalEvidence, strength)
        } else {
            reversalEvidence *= 0.55
        }
        observationBeforeLast = lastObservation
        lastObservation = observation
    }

    private func updateChemical(observation: Double, variance: Double, temperature _: Double) {
        var logLikelihoods = [Double](repeating: 0, count: AV2Modes.count)
        var representativeInnovation = 0.0
        var representativeVariance = 0.0

        for m in 0 ..< AV2Modes.count {
            var h = [Double](repeating: 0, count: AV2.n)
            let sensitivity = AV2Modes.sensitivity(modes[m].x)
            h[AV2.level] = sensitivity
            h[AV2.logSensitivity] = sensitivity * modes[m].x[AV2.level]
            h[AV2.bias] = 1
            h[AV2.artifact] = 1

            let prediction = sensitivity * modes[m].x[AV2.level] + modes[m].x[AV2.bias] + modes[m].x[AV2.artifact]
            let innovation = observation - prediction
            var priorVariance = variance
            for i in 0 ..< AV2.n {
                for j in 0 ..< AV2.n { priorVariance += h[i] * modes[m].p[i * AV2.n + j] * h[j] }
            }
            priorVariance = max(priorVariance, 1E-8)
            let d2 = innovation * innovation / priorVariance
            let weight = 5 / (4 + d2)
            let distrust = AV2.clamp(max(episodeDistrust, 0), 0, 1)
            let robust = 1 - distrust * (1 - weight)
            let effective = variance / max(robust, 0.30)
            let returnedVariance = modes[m].update(h: h, variance: effective, innovation: innovation)
            AV2Modes.clampStates(&modes[m].x)
            logLikelihoods[m] = log(3.0 / 8.0) - 0.5 * log(priorVariance) - 2.5 * log(1 + d2 / 4)
            representativeInnovation += modeProbability[m] * innovation
            representativeVariance += modeProbability[m] * returnedVariance
        }

        lastInnovation = representativeInnovation
        lastMeasurementVariance = max(representativeVariance, 1E-8)
        updateModeProbabilities(logLikelihoods: logLikelihoods, prior: predictedMode)
    }

    private func updateModeProbabilities(logLikelihoods: [Double], prior: [Double]) {
        let maximum = logLikelihoods.max() ?? 0
        var votes = (0 ..< AV2Modes.count).map { i in
            max(prior[i], 1E-4) * exp(logLikelihoods[i] - maximum)
        }
        let total = votes.reduce(0, +)
        if total <= 0 || !total.isFinite {
            modeProbability = [Double](repeating: 0.25, count: AV2Modes.count)
        } else {
            votes = votes.map { $0 / total }
            modeProbability = votes
        }
    }

    private func normalizeModeProbabilities() {
        var values = modeProbability.map { value in value.isFinite && value >= 0 ? value : 1E-4 }
        values = values.map { max($0, 1E-4) }
        let total = values.reduce(0, +)
        modeProbability = total <= 0 ? [Double](repeating: 0.25, count: AV2Modes.count) : values.map { $0 / total }
    }

    private func apply(references: [AiDexReference], timestampMs: Int64) {
        guard !references.isEmpty else { return }
        let pending = references.filter { reference in
            let mmol = Double(reference.glucoseMgDl) / AV2.mgdlPerMmol
            return mmol.isFinite && mmol >= 1 && mmol <= 35
                && reference.timestampMs > lastReferenceTimestampMs
                && reference.timestampMs >= timestampMs - 60000
                && reference.timestampMs <= timestampMs + 60000
        }.sorted { $0.timestampMs < $1.timestampMs }

        for reference in pending {
            let mmol = Double(reference.glucoseMgDl) / AV2.mgdlPerMmol
            var likelihoods = [Double](repeating: 0, count: AV2Modes.count)
            for m in 0 ..< AV2Modes.count {
                let levelBefore = mixtureLevel()
                let sensitivity = AV2Modes.sensitivity(modes[m].x)
                let biasDirection = [-1.0 / sensitivity, 0, 0, 0, 0, 1, 0]
                modes[m].raiseVariance(along: biasDirection, floor: 1.0)
                let logSensitivityDirection = [-modes[m].x[AV2.level], 0, 0, 0, 1, 0, 0]
                modes[m].raiseVariance(along: logSensitivityDirection, floor: 0.015)

                var h = [Double](repeating: 0, count: AV2.n)
                h[AV2.level] = 1
                let innovation = mmol - modes[m].x[AV2.level]
                var priorVariance = 0.16 + modes[m].p[0]
                priorVariance = max(priorVariance, 1E-8)
                let d2 = innovation * innovation / priorVariance
                likelihoods[m] = log(3.0 / 8.0) - 0.5 * log(priorVariance) - 2.5 * log(1 + d2 / 4)
                let weight = 5 / (4 + d2)
                _ = modes[m].update(h: h, variance: 0.16 / max(weight, 0.30), innovation: innovation)

                let beforeClamp = sensitivity * modes[m].x[AV2.level] + modes[m].x[AV2.bias] + modes[m].x[AV2.artifact]
                AV2Modes.clampStates(&modes[m].x)
                let afterClamp = AV2Modes.sensitivity(modes[m].x) * modes[m].x[AV2.level]
                    + modes[m].x[AV2.bias] + modes[m].x[AV2.artifact]
                if afterClamp != beforeClamp {
                    let correction = (beforeClamp - afterClamp) / AV2Modes.sensitivity(modes[m].x)
                    modes[m].x[AV2.level] += correction
                    modes[m].x[AV2.lagged] += correction
                    AV2Modes.clampStates(&modes[m].x)
                }
                referenceShift += mixtureLevel() - levelBefore
            }
            updateModeProbabilities(logLikelihoods: likelihoods, prior: modeProbability)
            lastReferenceTimestampMs = reference.timestampMs
        }

        var bias = 0.0
        var logSensitivity = 0.0
        for m in 0 ..< AV2Modes.count {
            bias += modeProbability[m] * modes[m].x[AV2.bias]
            logSensitivity += modeProbability[m] * modes[m].x[AV2.logSensitivity]
        }
        biasPrior += 0.9 * (bias - biasPrior)
        logSensitivityPrior += 0.9 * (logSensitivity - logSensitivityPrior)
    }

    private func mixtureLevel() -> Double {
        var total = 0.0
        var sum = 0.0
        for m in 0 ..< AV2Modes.count {
            let weight = max(modeProbability[m], 0)
            total += weight
            sum += weight * modes[m].x[AV2.level]
        }
        return total > 0 ? sum / total : modes[AV2Modes.steady].x[AV2.level]
    }

    private func adaptNoise(artifactProbability: Double, temperature _: Double) {
        guard artifactProbability.isFinite, lastInnovation.isFinite, lastMeasurementVariance.isFinite else { return }
        let suppression = AV2.clamp(1 - artifactProbability, 0, 1)
        guard suppression >= 0.45 else { return }
        let residual = lastInnovation * lastInnovation - lastMeasurementVariance
        let target = AV2.clamp(measurementVariance + residual, 0.004, 1.6)
        let rate = 0.012 * suppression
        measurementVariance = AV2.clamp(measurementVariance + rate * (target - measurementVariance), 0.004, 1.6)
    }

    private func advanceTelemetry(temperature: Double) {
        if temperature.isFinite { lastTemperature = temperature }
    }

    private func combine() -> ProbabilisticGlucoseEstimate {
        var weights = [Double](repeating: 0, count: AV2Modes.count)
        var means = [Double](repeating: 0, count: AV2Modes.count)
        var variances = [Double](repeating: 0, count: AV2Modes.count)
        var rateMeans = [Double](repeating: 0, count: AV2Modes.count)
        var rateVariances = [Double](repeating: 0, count: AV2Modes.count)

        for m in 0 ..< AV2Modes.count {
            weights[m] = modeProbability[m]
            means[m] = modes[m].x[AV2.level]
            let widening = 0.45 * surpriseVariance + gapVariance
            variances[m] = max(modes[m].p[0] + modes[m].x[2] * modes[m].x[2] * 12 + widening, 1E-8)
            rateMeans[m] = modes[m].x[AV2.velocity]
            rateVariances[m] = max(modes[m].p[2 * AV2.n + 2], 1E-8)
        }

        let mixture = AV2Mixture(weights: weights, means: means, variances: variances)
        let rateMixture = AV2Mixture(weights: weights, means: rateMeans, variances: rateVariances)
        latestMixture = mixture

        let lower = AV2.clamp(mixture.quantile(0.05), 0.6, 35)
        let upper = AV2.clamp(mixture.quantile(0.95), 0.6, 35)
        let center = AV2.clamp(mixture.median(), lower, upper)
        let absorbed = zip(modeProbability, modes).reduce(0) { $0 + $1.0 * abs($1.1.x[AV2.artifact]) }
        let artifact = AV2.clamp(max(reversalEvidence, absorbed / 1.2), 0, 1)
        let width = max(upper - lower, 0)
        let confidence = AV2.clamp(1 / (1 + width / 2.2), 0, 1)

        return ProbabilisticGlucoseEstimate(
            glucoseMmol: Float(center),
            lower90Mmol: Float(lower),
            upper90Mmol: Float(upper),
            rateMmolPerMin: Float(rateMixture.mean()),
            rateUncertainty: Float(rateMixture.standardDeviation()),
            fallingProbability: Float(rateMixture.cdf(0)),
            steadyProbability: Float(modeProbability[AV2Modes.steady]),
            dynamicProbability: Float(modeProbability[AV2Modes.dynamic]),
            artifactProbability: Float(artifact),
            driftProbability: Float(modeProbability[AV2Modes.drift]),
            confidence: Float(confidence)
        )
    }

    func checkpoint() -> AV2EstimatorSnapshot {
        var snapshot = AV2EstimatorSnapshot()
        snapshot.factorySensitivity = factorySensitivity
        snapshot.initialized = initialized
        snapshot.lastIndex = Int32(lastIndex)
        snapshot.lastTimestampMs = lastTimestampMs
        snapshot.lastReferenceTimestampMs = lastReferenceTimestampMs
        snapshot.lastInnovation = lastInnovation
        snapshot.lastMeasurementVariance = lastMeasurementVariance
        snapshot.biasPrior = biasPrior
        snapshot.logSensitivityPrior = logSensitivityPrior
        snapshot.modeProbability = modeProbability
        snapshot.modes = modes.map { ($0.x, $0.p) }
        snapshot.lastTemperature = lastTemperature
        snapshot.measurementVariance = measurementVariance
        snapshot.reversalEvidence = reversalEvidence
        snapshot.episodeDistrust = episodeDistrust
        snapshot.surpriseVariance = surpriseVariance
        snapshot.gapVariance = gapVariance
        snapshot.observationBeforeLast = observationBeforeLast
        snapshot.lastObservation = lastObservation
        return snapshot
    }

    @discardableResult func restore(_ snapshot: AV2EstimatorSnapshot) -> Bool {
        guard abs(snapshot.factorySensitivity - factorySensitivity) <= 1E-4 else { return false }
        guard snapshot.modes.count == AV2Modes.count else { return false }
        if snapshot.initialized {
            guard snapshot.lastIndex >= 0 else { return false }
            guard snapshot.modeProbability.count == AV2Modes.count,
                  snapshot.modeProbability.allSatisfy({ $0.isFinite && $0 >= 0 && $0 <= 1 }),
                  abs(snapshot.modeProbability.reduce(0, +) - 1) <= 1E-3 else { return false }
            for mode in snapshot.modes {
                guard mode.x.count == AV2.n, mode.p.count == AV2.n * AV2.n,
                      mode.x.allSatisfy(\.isFinite), mode.p.allSatisfy(\.isFinite) else { return false }
            }
        }
        guard snapshot.measurementVariance.isFinite,
              snapshot.measurementVariance >= 0.004, snapshot.measurementVariance <= 1.6 else { return false }

        initialized = snapshot.initialized
        lastIndex = Int(snapshot.lastIndex)
        lastTimestampMs = snapshot.lastTimestampMs
        lastReferenceTimestampMs = snapshot.lastReferenceTimestampMs
        lastInnovation = snapshot.lastInnovation
        lastMeasurementVariance = snapshot.lastMeasurementVariance
        biasPrior = snapshot.biasPrior
        logSensitivityPrior = snapshot.logSensitivityPrior
        modeProbability = snapshot.modeProbability
        modes = snapshot.modes.map { x, p in
            var g = AV2Gaussian()
            g.x = x
            g.p = p
            g.symmetrize()
            return g
        }
        lastTemperature = snapshot.lastTemperature
        measurementVariance = snapshot.measurementVariance
        reversalEvidence = snapshot.reversalEvidence
        episodeDistrust = snapshot.episodeDistrust
        surpriseVariance = snapshot.surpriseVariance
        gapVariance = snapshot.gapVariance
        observationBeforeLast = snapshot.observationBeforeLast
        lastObservation = snapshot.lastObservation
        mixed = (0 ..< AV2Modes.count).map { _ in AV2Gaussian() }
        // The mixture is rebuilt on the next process() call; combine() returns the
        // public estimate, not the internal mixture.
        latestMixture = nil
        return true
    }
}
