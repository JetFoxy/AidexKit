import Foundation

/// One finger-stick reference paired with what the sensor was reporting at that moment.
public struct CalibrationPoint: Codable, Identifiable, Equatable, Sendable {
    public let id: UUID
    public let timestamp: Date
    public let sensorId: String
    public let referenceGlucoseMgDl: Float
    public let sensorValueAtTime: Float
    public let rawValueAtTime: Float
    public var isEnabled: Bool

    public init(
        id: UUID = UUID(),
        timestamp: Date,
        sensorId: String,
        referenceGlucoseMgDl: Float,
        sensorValueAtTime: Float,
        rawValueAtTime: Float,
        isEnabled: Bool = true
    ) {
        self.id = id
        self.timestamp = timestamp
        self.sensorId = sensorId
        self.referenceGlucoseMgDl = referenceGlucoseMgDl
        self.sensorValueAtTime = sensorValueAtTime
        self.rawValueAtTime = rawValueAtTime
        self.isEnabled = isEnabled
    }

    /// How far the sensor was from the reference when the point was taken.
    /// Positive means the sensor read low.
    public var offsetMgDl: Float { referenceGlucoseMgDl - sensorValueAtTime }
}

/// Where a calibration takes effect.
public enum CalibrationKind: Sendable {
    /// The reference is written to the sensor, which recalibrates internally (AiDex).
    case hardware
    /// The app applies a correction to what the sensor reports (Anytime).
    case software
}

/// Adopted by a driver so a finger-stick can be submitted uniformly, whichever
/// calibration model the sensor uses.
public protocol CalibrationProvider: AnyObject {
    var calibrationKind: CalibrationKind { get }

    /// Submit a finger-stick reading in mg/dL. Returns true if accepted or queued.
    @discardableResult func submitFingerCalibration(mgDl: Int) -> Bool

    /// Called once a point has been stored, so a software-calibrating driver can
    /// update its own state.
    func onCalibrationPointAdded(_ point: CalibrationPoint)
}

public extension CalibrationProvider {
    func onCalibrationPointAdded(_: CalibrationPoint) {}
}

/// Adopted by a CGM manager whose driver accepts a QR-derived factory constant (K/R), as
/// opposed to a per-reading finger-stick correction. Optional and orthogonal to
/// `CalibrationProvider` — Anytime's factory QR adjusts the linear-fallback math for
/// CT2.5/CT3-family/CT5 sensors; it does not submit a reference reading to the sensor the
/// way `CalibrationProvider.submitFingerCalibration` does.
public protocol FactoryQRCalibratable: AnyObject {
    /// e.g. "K=0.32 R=48.0 · 15d", or `nil` if still on defaults.
    var factoryCalibrationSummary: String? { get }

    @discardableResult func submitFactoryQR(_ raw: String) -> Result<String, FactoryQRError>
}

public enum FactoryQRError: LocalizedError, Equatable {
    /// The string does not match any known QR/manual-code format.
    case notRecognized
    /// It parsed, but as a GS1/UDI product label, not a calibration code.
    case notFactoryCalibration

    public var errorDescription: String? {
        switch self {
        case .notRecognized:
            return "That does not look like an Anytime calibration code."
        case .notFactoryCalibration:
            return "This looks like a product/UDI label, not the calibration QR."
        }
    }
}
