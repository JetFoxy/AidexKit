import Foundation

/// Input to the Adaptive V2 estimator. All internal arithmetic is mmol/L;
/// the `MgDl` fields are the units used at the transport boundary.
public struct AiDexAdaptiveSample: Equatable, Sendable {
    public let timestampMs: Int64
    public let sessionStartMs: Int64
    /// Raw lane, normally `i1 * 10`. Not a factory-calibrated glucose value.
    public let rawProxyMgDl: Float
    public let factoryMgDl: Float
    public let temperatureC: Float

    public init(
        timestampMs: Int64,
        sessionStartMs: Int64,
        rawProxyMgDl: Float,
        factoryMgDl: Float = .nan,
        temperatureC: Float = .nan
    ) {
        self.timestampMs = timestampMs
        self.sessionStartMs = sessionStartMs
        self.rawProxyMgDl = rawProxyMgDl
        self.factoryMgDl = factoryMgDl
        self.temperatureC = temperatureC
    }

    public var minuteIndex: Int64 { (timestampMs - sessionStartMs) / 60000 }
}

public struct AiDexReference: Equatable, Sendable {
    public let timestampMs: Int64
    public let glucoseMgDl: Float

    public init(timestampMs: Int64, glucoseMgDl: Float) {
        self.timestampMs = timestampMs
        self.glucoseMgDl = glucoseMgDl
    }
}

public struct ProbabilisticGlucoseEstimate: Equatable, Sendable {
    public let glucoseMmol: Float
    public let lower90Mmol: Float
    public let upper90Mmol: Float
    public let rateMmolPerMin: Float
    public let rateUncertainty: Float
    public let fallingProbability: Float
    public let steadyProbability: Float
    public let dynamicProbability: Float
    public let artifactProbability: Float
    public let driftProbability: Float
    public let confidence: Float

    public var isUsable: Bool {
        glucoseMmol.isFinite && glucoseMmol >= 0.6 && glucoseMmol <= 35
    }

    public init(
        glucoseMmol: Float,
        lower90Mmol: Float,
        upper90Mmol: Float,
        rateMmolPerMin: Float,
        rateUncertainty: Float,
        fallingProbability: Float,
        steadyProbability: Float,
        dynamicProbability: Float,
        artifactProbability: Float,
        driftProbability: Float,
        confidence: Float
    ) {
        self.glucoseMmol = glucoseMmol
        self.lower90Mmol = lower90Mmol
        self.upper90Mmol = upper90Mmol
        self.rateMmolPerMin = rateMmolPerMin
        self.rateUncertainty = rateUncertainty
        self.fallingProbability = fallingProbability
        self.steadyProbability = steadyProbability
        self.dynamicProbability = dynamicProbability
        self.artifactProbability = artifactProbability
        self.driftProbability = driftProbability
        self.confidence = confidence
    }
}

public struct AiDexAdaptiveResult: Equatable, Sendable {
    public let timestampMs: Int64
    public let estimate: ProbabilisticGlucoseEstimate
    public let normalizedRawMmol: Float
    public let rawToGlucoseScale: Float
    public let normalization: AiDexNormalization

    public init(
        timestampMs: Int64,
        estimate: ProbabilisticGlucoseEstimate,
        normalizedRawMmol: Float,
        rawToGlucoseScale: Float,
        normalization: AiDexNormalization
    ) {
        self.timestampMs = timestampMs
        self.estimate = estimate
        self.normalizedRawMmol = normalizedRawMmol
        self.rawToGlucoseScale = rawToGlucoseScale
        self.normalization = normalization
    }
}

public enum AiDexNormalization: String, Sendable {
    case factoryAssisted
    case referenceOnly
}

public enum AiDexAlgorithmSelection: Int, Hashable, Sendable {
    case stock = 0
    case adaptiveV2 = 8
    case adaptiveV2Calibrated = 9

    public var isAdaptive: Bool { self != .stock }
    public var usesCalibration: Bool { self == .adaptiveV2Calibrated }

    public static func fromStorage(_ value: Int) -> AiDexAlgorithmSelection {
        AiDexAlgorithmSelection(rawValue: value) ?? .stock
    }
}
