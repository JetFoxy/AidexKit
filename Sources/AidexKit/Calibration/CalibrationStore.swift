import Foundation

/// Persistence for calibration points, supplied by the host.
///
/// The upstream library reached for `UserDefaults.standard` from ~80 call sites and
/// SwiftData for the points themselves. Neither fits here: a LoopKit CGM manager
/// already has durable storage in its `rawState`, which survives app reinstalls and
/// travels with the manager when it is removed and re-added.
public protocol CalibrationPointPersistence: AnyObject {
    func loadCalibrationPoints() -> [CalibrationPoint]
    func saveCalibrationPoints(_ points: [CalibrationPoint])
}

/// In-memory persistence, for tests and for a manager that has not been onboarded yet.
public final class InMemoryCalibrationPersistence: CalibrationPointPersistence {
    private var points: [CalibrationPoint]

    public init(points: [CalibrationPoint] = []) {
        self.points = points
    }

    public func loadCalibrationPoints() -> [CalibrationPoint] { points }
    public func saveCalibrationPoints(_ points: [CalibrationPoint]) { self.points = points }
}

/// The user's calibration points for one sensor, and the corrected values they imply.
///
/// Points are scoped by sensor serial: a new sensor must not inherit the previous
/// sensor's corrections.
public final class CalibrationStore {
    private let persistence: CalibrationPointPersistence
    private let engine = CalibrationEngine()

    /// Fired after a point is added, so a software-calibrating driver can react.
    public var onPointAdded: ((CalibrationPoint) -> Void)?

    public private(set) var points: [CalibrationPoint] {
        didSet { persistence.saveCalibrationPoints(points) }
    }

    public var algorithm: CalibrationAlgorithm

    public init(
        persistence: CalibrationPointPersistence,
        algorithm: CalibrationAlgorithm = .adaptiveEnsemble
    ) {
        self.persistence = persistence
        self.algorithm = algorithm
        points = persistence.loadCalibrationPoints()
    }

    // MARK: - Query

    public func points(forSensor sensorId: String) -> [CalibrationPoint] {
        points.filter { $0.sensorId == sensorId }.sorted { $0.timestamp < $1.timestamp }
    }

    /// The straight-line fit currently in effect for a sensor, for display. Needs two
    /// enabled points.
    public func currentFit(forSensor sensorId: String) -> LinearFit? {
        engine.currentFit(points: points(forSensor: sensorId), algorithm: algorithm)
    }

    // MARK: - Correction

    /// Apply the user's calibration to one reading. Returns the value unchanged when
    /// the sensor has no enabled points.
    public func calibrate(_ sample: GlucoseSample, at timestamp: Date) -> Float {
        engine.calibrate(
            rawValue: sample.valueMgDl,
            timestamp: timestamp,
            points: points(forSensor: sample.sensorSerial),
            algorithm: algorithm
        )
    }

    // MARK: - Mutation

    public func add(_ point: CalibrationPoint) {
        points.append(point)
        onPointAdded?(point)
    }

    public func remove(id: UUID) {
        points.removeAll { $0.id == id }
    }

    /// Exclude a point from the fit without discarding it, so a suspect finger-stick
    /// can be reversed without losing the record.
    public func setEnabled(_ isEnabled: Bool, forPoint id: UUID) {
        guard let index = points.firstIndex(where: { $0.id == id }) else { return }
        points[index].isEnabled = isEnabled
    }

    /// Drop every point for a sensor. Call when a new sensor is inserted — corrections
    /// from the previous one do not carry over.
    public func removeAll(forSensor sensorId: String) {
        points.removeAll { $0.sensorId == sensorId }
    }

    public func removeAll() {
        points.removeAll()
    }
}
