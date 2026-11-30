import Foundation

/// Algorithms for fitting user calibration points.
///
/// Ported unchanged from the upstream library: the weighting, half-lives and slope
/// clamps below decide insulin dosing downstream, so they are deliberately preserved
/// rather than tidied.
public enum CalibrationAlgorithm: String, CaseIterable, Codable, Sendable {
    case saneWeightedOLS
    case xdripMedianSlope
    case timeWeightedRobustRegression
    case elasticTimeWeightedInterpolation
    case adaptiveEnsemble

    public var displayName: String {
        switch self {
        case .saneWeightedOLS: return "Weighted OLS"
        case .xdripMedianSlope: return "xDrip Median"
        case .timeWeightedRobustRegression: return "Robust Regression"
        case .elasticTimeWeightedInterpolation: return "Elastic Interpolation"
        case .adaptiveEnsemble: return "Adaptive Ensemble"
        }
    }
}

public struct LinearFit: Equatable, Sendable {
    public let slope: Float
    public let intercept: Float

    public init(slope: Float, intercept: Float) {
        self.slope = slope
        self.intercept = intercept
    }

    public func apply(_ x: Float) -> Float { slope * x + intercept }
}

public final class CalibrationEngine {
    private static let hourMs: Float = 3_600_000

    public init() {}

    /// Correct one reading. Returns `rawValue` unchanged when there is nothing enabled to fit.
    public func calibrate(
        rawValue: Float,
        timestamp: Date,
        points: [CalibrationPoint],
        algorithm: CalibrationAlgorithm = .adaptiveEnsemble
    ) -> Float {
        let enabled = points.filter(\.isEnabled)
        guard !enabled.isEmpty else { return rawValue }

        return computeAlgorithm(
            targetValue: rawValue,
            targetTimestamp: Float(timestamp.timeIntervalSince1970 * 1000),
            points: enabled.map(InternalPoint.init),
            algorithm: algorithm
        )
    }

    /// The straight-line fit currently implied by the points, for display.
    /// Needs at least two enabled points.
    public func currentFit(
        points: [CalibrationPoint],
        algorithm _: CalibrationAlgorithm = .adaptiveEnsemble
    ) -> LinearFit? {
        let enabled = points.filter(\.isEnabled)
        guard enabled.count >= 2 else { return nil }
        let internalPoints = enabled.map(InternalPoint.init)
        return weightedLinearModel(
            points: internalPoints,
            weights: [Float](repeating: 1.0, count: internalPoints.count),
            slopeMin: 0.55,
            slopeMax: 1.45
        )
    }

    // MARK: - Dispatch

    private func computeAlgorithm(
        targetValue: Float,
        targetTimestamp: Float,
        points: [InternalPoint],
        algorithm: CalibrationAlgorithm
    ) -> Float {
        switch algorithm {
        case .saneWeightedOLS:
            return saneWeightedOls(targetValue: targetValue, targetTimestamp: targetTimestamp, points: points)
        case .xdripMedianSlope:
            return xdripMedianSlope(targetValue: targetValue, targetTimestamp: targetTimestamp, points: points)
        case .timeWeightedRobustRegression:
            return timeWeightedRobustRegression(targetValue: targetValue, targetTimestamp: targetTimestamp, points: points)
        case .elasticTimeWeightedInterpolation:
            return elasticTimeWeightedInterpolation(targetValue: targetValue, targetTimestamp: targetTimestamp, points: points)
        case .adaptiveEnsemble:
            return adaptiveEnsemble(targetValue: targetValue, targetTimestamp: targetTimestamp, points: points)
        }
    }

    // MARK: - 1. Recency-weighted OLS

    private func saneWeightedOls(targetValue: Float, targetTimestamp: Float, points: [InternalPoint]) -> Float {
        let newestTimestamp = points.map(\.timestamp).max() ?? targetTimestamp
        let weights = points.map { point -> Float in
            var weight = temporalWeight(
                pointTimestamp: point.timestamp, targetTimestamp: targetTimestamp,
                pastHalfLifeHours: 18, futureHalfLifeHours: 6
            )
            if point.timestamp == newestTimestamp { weight *= 1.25 }
            return weight
        }

        // [0.65, 1.35] — tighter clamp: day-1 outliers are handled by recency weighting,
        // not by wide guardrails.
        let model = weightedLinearModel(points: points, weights: weights, slopeMin: 0.65, slopeMax: 1.35)
        let fallback = targetValue + weightedOffset(points: points, weights: weights)
        let regression = model?.apply(targetValue) ?? fallback

        guard let nearest = points.min(by: { a, b in
            (abs(a.x - targetValue) + abs(a.timestamp - targetTimestamp) / Self.hourMs) <
                (abs(b.x - targetValue) + abs(b.timestamp - targetTimestamp) / Self.hourMs)
        }) else {
            return regression
        }

        let dx = abs(nearest.x - targetValue)
        let dtHours = abs(nearest.timestamp - targetTimestamp) / Self.hourMs
        let snap = (1 / (1 + dx * 2.5)) * (1 / (1 + dtHours / 8)) * 0.25
        let anchor = targetValue + (nearest.y - nearest.x)
        return regression * (1 - snap) + anchor * snap
    }

    // MARK: - 2. Theil-Sen median slope

    private func xdripMedianSlope(targetValue: Float, targetTimestamp: Float, points: [InternalPoint]) -> Float {
        var workingSet = points.sorted { abs($0.timestamp - targetTimestamp) < abs($1.timestamp - targetTimestamp) }
        if workingSet.count > 12 { workingSet = Array(workingSet.prefix(12)) }
        if workingSet.isEmpty { workingSet = points }

        var slopes: [Float] = []
        for i in 0 ..< workingSet.count {
            for j in (i + 1) ..< workingSet.count {
                let dx = workingSet[j].x - workingSet[i].x
                if abs(dx) <= 1E-9 { continue }
                slopes.append((workingSet[j].y - workingSet[i].y) / dx)
            }
        }

        func offsetFallback() -> Float {
            let weights = workingSet.map {
                temporalWeight(
                    pointTimestamp: $0.timestamp, targetTimestamp: targetTimestamp,
                    pastHalfLifeHours: 18, futureHalfLifeHours: 6
                )
            }
            return targetValue + weightedOffset(points: workingSet, weights: weights)
        }

        guard !slopes.isEmpty else { return offsetFallback() }

        // [0.60, 1.40] — Theil-Sen is robust to outliers, so a wider band than OLS is
        // safe and captures non-linear sensor drift.
        let slope = median(slopes).clamped(to: 0.60 ... 1.40)
        let intercept = median(workingSet.map { $0.y - slope * $0.x })
        let prediction = slope * targetValue + intercept

        return prediction.isFinite ? prediction : offsetFallback()
    }

    // MARK: - 3. Time-weighted robust regression (Huber-style)

    private func timeWeightedRobustRegression(targetValue: Float, targetTimestamp: Float, points: [InternalPoint]) -> Float {
        let baseWeights = points.map {
            temporalWeight(
                pointTimestamp: $0.timestamp, targetTimestamp: targetTimestamp,
                pastHalfLifeHours: 24, futureHalfLifeHours: 8
            )
        }

        var weights = baseWeights
        // [0.60, 1.40] — wider than OLS: Huber iteration reweights outliers, so the
        // slope is allowed to track drift.
        guard var model = weightedLinearModel(points: points, weights: weights, slopeMin: 0.60, slopeMax: 1.40) else {
            return targetValue + weightedOffset(points: points, weights: baseWeights)
        }

        for _ in 0 ..< 4 {
            let residuals = points.map { $0.y - model.apply($0.x) }
            let mad = max(median(residuals.map { abs($0) }), 0.05)
            let scale = max(mad * 1.4826, 0.05)

            weights = zip(baseWeights, residuals).map { baseWeight, residual in
                let ratio = abs(residual / (1.5 * scale))
                let robustWeight: Float = ratio <= 1 ? 1 : 1 / ratio
                return max(baseWeight * robustWeight, 1E-4)
            }

            if let newModel = weightedLinearModel(points: points, weights: weights, slopeMin: 0.60, slopeMax: 1.40) {
                model = newModel
            }
        }

        let regression = model.apply(targetValue)
        let offsetFallback = targetValue + weightedOffset(points: points, weights: weights)

        return regression.isFinite ? regression * 0.85 + offsetFallback * 0.15 : offsetFallback
    }

    // MARK: - 4. Elastic time-weighted interpolation

    private func elasticTimeWeightedInterpolation(targetValue: Float, targetTimestamp: Float, points: [InternalPoint]) -> Float {
        let scale = max(median(points.map { abs($0.x - targetValue) }), 0.5)

        let localWeights = points.map { point -> Float in
            let timeWeight = temporalWeight(
                pointTimestamp: point.timestamp, targetTimestamp: targetTimestamp,
                pastHalfLifeHours: 14, futureHalfLifeHours: 5
            )
            let proximity: Float = 1 / (1 + pow(abs(point.x - targetValue) / scale, 2))
            return max(timeWeight * proximity, 1E-4)
        }

        // [0.55, 1.45] — the widest clamp: local proximity dominates here, and the
        // global robust model stabilises the boundary cases.
        let localModel = weightedLinearModel(points: points, weights: localWeights, slopeMin: 0.55, slopeMax: 1.45)
        let localPrediction = localModel?.apply(targetValue)
            ?? (targetValue + weightedOffset(points: points, weights: localWeights))

        let globalPrediction = timeWeightedRobustRegression(
            targetValue: targetValue, targetTimestamp: targetTimestamp, points: points
        )

        let dominance = (localWeights.max() ?? 0) / max(localWeights.reduce(0, +), 1E-6)
        let alpha = (0.35 + 0.55 * dominance).clamped(to: 0.35 ... 0.90)

        var blended = localPrediction * alpha + globalPrediction * (1 - alpha)

        if let nearestByValue = points.min(by: { abs($0.x - targetValue) < abs($1.x - targetValue) }) {
            let dx = abs(nearestByValue.x - targetValue)
            let snap = (1 / (1 + dx * 3)) * 0.20
            let anchor = targetValue + (nearestByValue.y - nearestByValue.x)
            blended = blended * (1 - snap) + anchor * snap
        }

        return blended
    }

    // MARK: - 5. Adaptive ensemble

    private func adaptiveEnsemble(targetValue: Float, targetTimestamp: Float, points: [InternalPoint]) -> Float {
        let pSane = saneWeightedOls(targetValue: targetValue, targetTimestamp: targetTimestamp, points: points)
        let pXdrip = xdripMedianSlope(targetValue: targetValue, targetTimestamp: targetTimestamp, points: points)
        let pRobust = timeWeightedRobustRegression(targetValue: targetValue, targetTimestamp: targetTimestamp, points: points)
        let pElastic = elasticTimeWeightedInterpolation(
            targetValue: targetValue,
            targetTimestamp: targetTimestamp,
            points: points
        )

        let predictions = [pSane, pXdrip, pRobust, pElastic]
        let center = median(predictions)
        let dispersion = max(predictions.map { abs($0 - center) }.reduce(0, +) / Float(predictions.count), 0.01)
        let harmony = (1 / (1 + dispersion)).clamped(to: 0.20 ... 1.00)

        let scale = max(median(points.map { abs($0.x - targetValue) }), 0.5)
        let localWeights = points.map { point -> Float in
            let timeWeight = temporalWeight(
                pointTimestamp: point.timestamp, targetTimestamp: targetTimestamp,
                pastHalfLifeHours: 12, futureHalfLifeHours: 4
            )
            let proximity: Float = 1 / (1 + pow(abs(point.x - targetValue) / scale, 2))
            return max(timeWeight * proximity, 1E-4)
        }
        let localDominance = (localWeights.max() ?? 0) / max(localWeights.reduce(0, +), 1E-6)

        var wSane: Float = 0.20
        var wXdrip: Float = 0.15
        var wRobust: Float = 0.30
        var wElastic: Float = 0.35 + (0.20 * localDominance)

        // Disagreement between the four means no single model is trustworthy, so lean
        // on the two that tolerate outliers.
        if harmony < 0.50 {
            wSane *= 0.85
            wXdrip *= 0.70
            wRobust *= 1.10
            wElastic *= 1.10
        }

        let sumW = wSane + wXdrip + wRobust + wElastic
        var blended = (pSane * wSane + pXdrip * wXdrip + pRobust * wRobust + pElastic * wElastic) / sumW

        if let nearest = points.min(by: { a, b in
            (abs(a.x - targetValue) + abs(a.timestamp - targetTimestamp) / Self.hourMs) <
                (abs(b.x - targetValue) + abs(b.timestamp - targetTimestamp) / Self.hourMs)
        }) {
            let dx = abs(nearest.x - targetValue)
            let dtHours = abs(nearest.timestamp - targetTimestamp) / Self.hourMs
            let snap = (1 / (1 + dx * 2)) * (1 / (1 + dtHours / 6)) * 0.35
            let anchor = targetValue + (nearest.y - nearest.x)
            blended = blended * (1 - snap) + anchor * snap
        }

        return blended
    }

    // MARK: - Maths

    private func median(_ values: [Float]) -> Float {
        guard !values.isEmpty else { return 0 }
        let sorted = values.sorted()
        let mid = sorted.count / 2
        if sorted.count % 2 == 0 {
            return (sorted[mid - 1] + sorted[mid]) / 2
        }
        return sorted[mid]
    }

    private func temporalWeight(
        pointTimestamp: Float,
        targetTimestamp: Float,
        pastHalfLifeHours: Float,
        futureHalfLifeHours: Float
    ) -> Float {
        let deltaHours = (targetTimestamp - pointTimestamp) / Self.hourMs
        let ageHours = abs(deltaHours)
        let halfLife = deltaHours >= 0 ? pastHalfLifeHours : futureHalfLifeHours
        return pow(0.5, ageHours / max(halfLife, 0.1))
    }

    private func weightedOffset(points: [InternalPoint], weights: [Float]) -> Float {
        var sumW: Float = 0
        var sumOffset: Float = 0
        for index in points.indices {
            let weight = max(weights[index], 0)
            sumW += weight
            sumOffset += (points[index].y - points[index].x) * weight
        }
        if sumW > 1E-9 {
            return sumOffset / sumW
        }
        return points.map { $0.y - $0.x }.reduce(0, +) / Float(points.count)
    }

    private func weightedLinearModel(
        points: [InternalPoint],
        weights: [Float],
        slopeMin: Float,
        slopeMax: Float
    ) -> LinearFit? {
        guard points.count == weights.count, !points.isEmpty else { return nil }

        var sumW: Float = 0
        var sumWX: Float = 0
        var sumWY: Float = 0
        var sumWXY: Float = 0
        var sumWX2: Float = 0

        for index in points.indices {
            let weight = max(weights[index], 0)
            let x = points[index].x
            let y = points[index].y
            sumW += weight
            sumWX += weight * x
            sumWY += weight * y
            sumWXY += weight * x * y
            sumWX2 += weight * x * x
        }

        guard sumW > 1E-9 else { return nil }
        let denominator = sumW * sumWX2 - sumWX * sumWX
        guard abs(denominator) > 1E-9 else { return nil }

        let slope = ((sumW * sumWXY - sumWX * sumWY) / denominator).clamped(to: slopeMin ... slopeMax)
        let intercept = (sumWY - slope * sumWX) / sumW
        return LinearFit(slope: slope, intercept: intercept)
    }
}

// MARK: - Internal

private struct InternalPoint {
    let x: Float
    let y: Float
    let timestamp: Float

    init(_ point: CalibrationPoint) {
        x = point.sensorValueAtTime
        y = point.referenceGlucoseMgDl
        timestamp = Float(point.timestamp.timeIntervalSince1970 * 1000)
    }
}

extension Float {
    func clamped(to range: ClosedRange<Float>) -> Float {
        max(range.lowerBound, min(range.upperBound, self))
    }
}
