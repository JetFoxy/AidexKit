import CoreBluetooth
import Foundation
import HealthKit
import LoopKit

/// Shared LoopKit plumbing for the sensors this kit drives.
///
/// Subclasses supply a driver and an identity; everything below — transport, calibration,
/// persistence, delivery into LoopKit — is common. Trio runs one CGM at a time, so a
/// manager owns exactly one driver and one transport.
open class SensorCGMManager: CGMManager {
    // MARK: - Subclass hooks

    /// Built once per manager. Subclasses return their vendor driver, bound to this
    /// manager's state store so a replaced sensor's driver cannot write into the
    /// replacement's state.
    open func makeDriver(store _: SensorStateStore) -> SensorDriver {
        fatalError("SensorCGMManager subclasses must override makeDriver(store:)")
    }

    open class var sensorType: SensorType {
        fatalError("SensorCGMManager subclasses must override sensorType")
    }

    /// Required by LoopKit's `Pluggable`. Each sensor gets its own identifier, which is
    /// what Trio stores to know which manager to rebuild on launch.
    open class var pluginIdentifier: String {
        fatalError("SensorCGMManager subclasses must override pluginIdentifier")
    }

    open var localizedTitle: String { Self.sensorType.displayName }

    public var pluginIdentifier: String { Self.pluginIdentifier }
    public var inSignalLoss: Bool { false }
    public var isInoperable: Bool { false }

    // MARK: - State

    private let lock = NSLock()
    private var _state: SensorCGMManagerState

    public private(set) var state: SensorCGMManagerState {
        get { lock.lock()
            defer { lock.unlock() }
            return _state }
        set { lock.lock()
            _state = newValue
            lock.unlock() }
    }

    public private(set) var driver: SensorDriver!
    public private(set) var transport: SensorTransport!
    public private(set) var calibrationStore: CalibrationStore!

    private let stateStore = InMemorySensorStateStore()

    /// Bounds how far calibration may move a value before it reaches the loop.
    public var calibrationGuard = CalibrationGuard()

    /// Written from the transport queue (`transport(_:didChange:)`, `handle(_ sample:)`)
    /// and read from the UI (`cgmManagerStatus`, `snapshot`, `hasValidSensorSession`).
    /// `Date?` is wider than a machine word, so an unlocked read/write across the two
    /// queues can tear. Both fields share `lock`.
    public private(set) var lastCommunicationDate: Date? {
        get { lock.lock()
            defer { lock.unlock() }
            return _lastCommunicationDate }
        set { lock.lock()
            _lastCommunicationDate = newValue
            lock.unlock() }
    }

    private var _lastCommunicationDate: Date?

    private var connectionState: SensorConnectionState {
        get { lock.lock()
            defer { lock.unlock() }
            return _connectionState }
        set { lock.lock()
            _connectionState = newValue
            lock.unlock() }
    }

    private var _connectionState: SensorConnectionState = .disconnected

    /// Notified when anything the settings UI shows changes.
    ///
    /// Multicast with weak subscribers: the settings view model is rebuilt whenever the
    /// onboarding/settings coordinator replaces its hosting controller, and a plain stored
    /// closure meant each rebuild silently unsubscribed the previous one — a later rebuild
    /// (or any other listener) must not be able to mute the others.
    private let stateChangeObservers = WeakObserverList<() -> Void>()

    public func addStateChangeObserver(_ observer: AnyObject, _ block: @escaping () -> Void) {
        stateChangeObservers.add(observer, block)
    }

    /// Set by the onboarding screen while it is showing a device list.
    private let deviceObservers = WeakObserverList<(BLEDevice, CBPeripheral) -> Void>()

    public func addDeviceDiscoveryObserver(
        _ observer: AnyObject,
        _ block: @escaping (BLEDevice, CBPeripheral) -> Void
    ) {
        deviceObservers.add(observer, block)
    }

    // MARK: - CGMManager

    public weak var cgmManagerDelegate: CGMManagerDelegate? {
        get { delegate.delegate }
        set { delegate.delegate = newValue }
    }

    public var delegateQueue: DispatchQueue! {
        get { delegate.queue }
        set { delegate.queue = newValue }
    }

    private let delegate = WeakSynchronizedDelegate<CGMManagerDelegate>()

    /// Both sensors stream over BLE, which is what lets Trio use the CGM to drive its
    /// loop cycle instead of waking on a timer.
    public var providesBLEHeartbeat: Bool { true }

    /// Readings are the sensor's own; Trio may keep them indefinitely.
    public var managedDataInterval: TimeInterval? { nil }

    public var shouldSyncToRemoteService: Bool {
        get { state.uploadReadings }
        set {
            mutateState { $0.uploadReadings = newValue }
        }
    }

    public var glucoseDisplay: GlucoseDisplayable? { nil }

    public var cgmManagerStatus: CGMManagerStatus {
        CGMManagerStatus(
            hasValidSensorSession: hasValidSensorSession,
            lastCommunicationDate: lastCommunicationDate,
            device: device
        )
    }

    public var isOnboarded: Bool { state.sensorSerial != nil }

    public var device: HKDevice? {
        HKDevice(
            name: Self.sensorType.displayName,
            manufacturer: Self.sensorType.manufacturer,
            model: driver?.vendorModel.isEmpty == false ? driver.vendorModel : Self.sensorType.displayName,
            hardwareVersion: driver?.hardwareVersion,
            firmwareVersion: driver?.firmwareVersion,
            softwareVersion: nil,
            localIdentifier: AiDexHeartbeat.identifier(state.pairedPeripheralID?.uuidString),
            udiDeviceIdentifier: nil
        )
    }

    public var debugDescription: String {
        """
        ## \(String(describing: type(of: self)))
        * sensor: \(state.sensorSerial ?? "none")
        * connection: \(connectionState)
        * lastReading: \(state.latestReadingDate.map(String.init(describing:)) ?? "none")
        * calibrationPoints: \(state.calibrationPoints.count)
        * algorithm: \(state.calibrationAlgorithm.rawValue)
        """
    }

    /// Readings arrive unprompted over BLE, so there is nothing to poll for.
    public func fetchNewDataIfNeeded(_ completion: @escaping (CGMReadingResult) -> Void) {
        completion(.noData)
    }

    public func acknowledgeAlert(alertIdentifier _: Alert.AlertIdentifier) async throws {}

    public func getSoundBaseURL() -> URL? { nil }
    public func getSounds() -> [Alert.Sound] { [] }

    // MARK: - Lifecycle

    public required init() {
        _state = SensorCGMManagerState()
        finishInit()
    }

    public required init?(rawState: RawStateValue) {
        guard let restored = SensorCGMManagerState(rawValue: rawState) else { return nil }
        _state = restored
        finishInit()
    }

    public var rawState: RawStateValue { state.rawValue }

    private func finishInit() {
        SensorKitLog.configure(subsystem: "org.nightscout.trio.\(Self.sensorType.rawValue)")

        stateStore.restore(from: _state.driverState)

        calibrationStore = CalibrationStore(
            persistence: self,
            algorithm: _state.calibrationAlgorithm
        )

        stateStore.onCommit = { [weak self] in self?.persistDriverState() }
        driver = makeDriver(store: stateStore)
        driver.onGlucoseReading = { [weak self] sample in self?.handle(sample) }
        // History goes through the same door as live readings. These drivers emit their data as
        // history whenever the live push is unavailable, so leaving this unsubscribed loses
        // every reading while the driver looks perfectly healthy.
        driver.onHistoryReadings = { [weak self] samples in
            for sample in samples { self?.handle(sample) }
        }
        driver.onSensorInfo = { [weak self] info in self?.handle(info) }
        driver.onError = { [weak self] message in self?.logDeviceCommunication(message, type: .error) }

        // A software-calibrating driver keeps its own correction factor, so it has to
        // hear about points as they are added.
        calibrationStore.onPointAdded = { [weak self] point in
            self?.driver.calibrationProvider?.onCalibrationPointAdded(point)
            self?.persistDriverState()
        }

        transport = SensorTransport(
            driver: driver,
            config: SensorKitConfig(bundleIdentifier: "org.nightscout.trio.AidexKit"),
            targetSerial: _state.sensorSerial,
            pairedPeripheralID: _state.pairedPeripheralID
        )
        transport.delegate = self
    }

    // MARK: - Onboarding

    public func startScanning() { transport.startScanning() }
    public func stopScanning() { transport.stopScanning() }

    /// Pair from the serial, which sensors identified by code carry on their label.
    public func pair(with peripheral: CBPeripheral, serial: String) {
        mutateState { state in
            // State is keyed by serial (calibration by sensorId, driver cursors by serial), so a
            // different sensor reads its own keys and cannot inherit the previous one's. Clearing
            // it here instead threw away a sensor's history cursor whenever the user removed and
            // re-added a sensor — the CT4 then walked its whole history from id 0 on every pairing.
            state.sensorSerial = serial
            state.pairedPeripheralID = peripheral.identifier
        }
        stateStore.restore(from: state.driverState)
        transport.connect(to: peripheral, serial: serial)
    }

    // MARK: - Calibration

    public var supportsManualCalibration: Bool { driver.supportsManualCalibration }
    public var calibrationKind: CalibrationKind? { driver.calibrationProvider?.calibrationKind }

    /// How long this sensor's readings stay unreliable after it starts. A subclass whose
    /// sensor family changes the answer overrides it; the default is the sensor type's.
    open var warmupMinutes: Int { Self.sensorType.warmupMinutes }

    /// When warm-up ends, or `nil` once it has, or while the start date is unknown.
    public var warmupEndDate: Date? {
        guard let start = state.sensorStartDate else { return nil }
        let end = start.addingTimeInterval(TimeInterval(warmupMinutes * 60))
        return end > Date() ? end : nil
    }

    /// Whether now is a sensible moment to calibrate.
    public func calibrationConditions() -> CalibrationConditions {
        CalibrationConditions.evaluate(
            sensorStartDate: state.sensorStartDate,
            warmupMinutes: warmupMinutes,
            lastGlucose: state.latestGlucoseMgDl.map(Float.init),
            previousGlucose: nil,
            timeDeltaSeconds: nil,
            temperatureC: nil
        )
    }

    public enum CalibrationError: LocalizedError {
        case noRecentReading
        case outOfRange
        case rejectedBySensor(String)
        case timestampInFuture
        case noSensorPaired

        public var errorDescription: String? {
            switch self {
            case .noRecentReading:
                return "No sensor reading yet to calibrate against."
            case .outOfRange:
                return "Enter a blood glucose value between 40 and 400 mg/dL."
            case let .rejectedBySensor(reason):
                return reason
            case .timestampInFuture:
                return "The calibration time cannot be in the future."
            case .noSensorPaired:
                return "Pair a sensor before adding calibration points."
            }
        }
    }

    /// Submit a finger-stick.
    ///
    /// For a hardware-calibrating sensor the value goes to the sensor, which recalibrates
    /// itself; the point is recorded for display only and no software correction is
    /// applied on top, or the two would compound.
    @discardableResult public func submitCalibration(mgDl: Int) -> Result<Void, CalibrationError> {
        guard (40 ... 400).contains(mgDl) else { return .failure(.outOfRange) }
        guard let sensorGlucose = state.latestGlucoseMgDl, let serial = state.sensorSerial else {
            return .failure(.noRecentReading)
        }

        if let provider = driver.calibrationProvider {
            guard provider.submitFingerCalibration(mgDl: mgDl) else {
                return .failure(.rejectedBySensor("The sensor did not accept the calibration."))
            }
        }

        let point = CalibrationPoint(
            timestamp: Date(),
            sensorId: serial,
            referenceGlucoseMgDl: Float(mgDl),
            sensorValueAtTime: Float(sensorGlucose),
            rawValueAtTime: Float(sensorGlucose)
        )
        calibrationStore.add(point)
        notifyStateChanged()
        return .success(())
    }

    /// Record a finger-stick after the fact, with the sensor value and time the user
    /// supplies. Nothing is sent to the sensor: for a software-calibrating sensor the
    /// point joins the fit, and for a hardware one it is history only, exactly as points
    /// from `submitCalibration` are.
    @discardableResult public func addManualCalibrationPoint(
        referenceMgDl: Int,
        sensorValueMgDl: Int,
        at timestamp: Date,
        now: Date = Date()
    ) -> Result<Void, CalibrationError> {
        guard (40 ... 400).contains(referenceMgDl), (40 ... 400).contains(sensorValueMgDl) else {
            return .failure(.outOfRange)
        }
        guard timestamp <= now else { return .failure(.timestampInFuture) }
        guard let serial = state.sensorSerial else { return .failure(.noSensorPaired) }

        calibrationStore.add(CalibrationPoint(
            timestamp: timestamp,
            sensorId: serial,
            referenceGlucoseMgDl: Float(referenceMgDl),
            sensorValueAtTime: Float(sensorValueMgDl),
            rawValueAtTime: Float(sensorValueMgDl)
        ))
        notifyStateChanged()
        return .success(())
    }

    public func setCalibrationAlgorithm(_ algorithm: CalibrationAlgorithm) {
        calibrationStore.algorithm = algorithm
        mutateState { $0.calibrationAlgorithm = algorithm }
    }

    public func removeCalibrationPoint(id: UUID) {
        calibrationStore.remove(id: id)
        persistCalibrationPoints()
    }

    public func setCalibrationPoint(id: UUID, enabled: Bool) {
        calibrationStore.setEnabled(enabled, forPoint: id)
        persistCalibrationPoints()
    }

    // MARK: - Readings

    private lazy var algorithmController: AiDexAlgorithmController = {
        let stored = stateStore.integer(forKey: "aidex_algorithm_mode")
        let controller = AiDexAlgorithmController(
            selection: AiDexAlgorithmSelection.fromStorage(stored),
            store: stateStore
        )
        controller.setReferences(state.calibrationPoints.compactMap { point in
            guard point.isEnabled, point.referenceGlucoseMgDl.isFinite else { return nil }
            return AiDexReference(
                timestampMs: Int64(point.timestamp.timeIntervalSince1970 * 1000),
                glucoseMgDl: point.referenceGlucoseMgDl
            )
        })
        return controller
    }()

    public var algorithmSelection: AiDexAlgorithmSelection {
        get { algorithmController.selection }
        set {
            algorithmController.select(newValue)
            stateStore.setInteger(newValue.rawValue, forKey: "aidex_algorithm_mode")
            stateStore.commit()
            syncAdaptiveReferences()
            notifyStateChanged()
        }
    }

    private func syncAdaptiveReferences() {
        let references = state.calibrationPoints.compactMap { point -> AiDexReference? in
            guard point.isEnabled, point.referenceGlucoseMgDl.isFinite else { return nil }
            return AiDexReference(
                timestampMs: Int64(point.timestamp.timeIntervalSince1970 * 1000),
                glucoseMgDl: point.referenceGlucoseMgDl
            )
        }
        algorithmController.setReferences(references)
    }

    private func handle(_ sample: GlucoseSample) {
        let timestamp = sample.timestamp ?? Date()
        lastCommunicationDate = Date()

        let corrected = correctedValue(for: sample, at: timestamp)
        let published = algorithmController.selection.isAdaptive
            ? Double(algorithmController.glucoseMgDl(for: sample, sessionStart: state.sensorStartDate))
            : corrected

        mutateState { state in
            state.latestReadingDate = timestamp
            state.latestGlucoseMgDl = published
        }
        persistDriverState()

        let quantity = LoopQuantity(unit: .milligramsPerDeciliter, doubleValue: published)
        let newSample = NewGlucoseSample(
            date: timestamp,
            quantity: quantity,
            condition: nil,
            trend: sample.rate.map(loopKitTrend(fromRate:)),
            trendRate: sample.rate.map { LoopQuantity(unit: .milligramsPerDeciliterPerMinute, doubleValue: Double($0)) },
            isDisplayOnly: false,
            wasUserEntered: false,
            syncIdentifier: "\(sample.sensorSerial)-\(Int(timestamp.timeIntervalSince1970))",
            device: device
        )

        delegate.notify { delegate in
            delegate?.cgmManager(self, hasNew: .newData([newSample]))
        }
        notifyStateChanged()
    }

    /// Apply the user's calibration, then bound how far it was allowed to move the value.
    ///
    /// A hardware-calibrating sensor has already applied the reference internally, so
    /// applying the software fit on top would double-count it.
    func correctedValue(for sample: GlucoseSample, at timestamp: Date) -> Double {
        guard driver.calibrationProvider?.calibrationKind != .hardware else {
            return Double(sample.valueMgDl)
        }

        let calibrated = Double(calibrationStore.calibrate(sample, at: timestamp))
        let result = calibrationGuard.apply(calibrated: calibrated, raw: Double(sample.valueMgDl))
        if result.wasClamped {
            logDeviceCommunication(
                "Calibration moved \(sample.valueMgDl) mg/dL to \(calibrated); clamped to \(result.value)",
                type: .error
            )
        }
        return result.value
    }

    private func loopKitTrend(fromRate rate: Float) -> LoopKit.GlucoseTrend {
        switch rate {
        case _ where rate > 3.0: return .upUpUp
        case _ where rate > 2.0: return .upUp
        case _ where rate > 1.0: return .up
        case _ where rate > -1.0: return .flat
        case _ where rate > -2.0: return .down
        case _ where rate > -3.0: return .downDown
        default: return .downDownDown
        }
    }

    private func handle(_ info: SensorInfo) {
        // The advertisement name can carry a model/family prefix while the driver emits
        // the bare serial. Compare canonical identities so a reconnect is not mistaken
        // for a replacement sensor (which would wipe calibration history).
        let storedSerial = state.sensorSerial.map { AiDexSerialCrypto.stripPrefix($0) }
        let receivedSerial = AiDexSerialCrypto.stripPrefix(info.serial)
        let isNewSensor = storedSerial != nil && receivedSerial != storedSerial

        // Keep what the driver reported — its status, its verified flag and its own end date are
        // the only first-hand knowledge of the sensor; the manager used to recompute a status
        // from its own state and drop all of it. Everything the driver does not know (warm-up
        // taken from `warmupEndDate`, an expired session) is layered on top in `snapshot()`.
        lastDriverInfo = info

        mutateState { state in
            if info.startDateVerified {
                if state.sensorStartDate != info.startDate { state.sensorStartDate = info.startDate }
            } else if state.sensorStartDate == nil || isNewSensor {
                state.sensorStartDate = info.startDate
            }
            state.sensorStartDateVerified = info.startDateVerified
            if isNewSensor || receivedSerial != storedSerial {
                state.sensorExpectedEndDate = info.expectedEndDate
            } else if info.expectedEndDate > state.sensorExpectedEndDate ?? .distantPast {
                state.sensorExpectedEndDate = info.expectedEndDate
            }
        }

        if isNewSensor {
            // A replaced sensor starts clean: the previous sensor's corrections do not
            // describe this one.
            calibrationStore.removeAll()
            persistCalibrationPoints()
            delegate.notify { delegate in
                delegate?.cgmManager(self, hasNew: [
                    PersistedCgmEvent(
                        date: Date(),
                        type: .sensorStart,
                        deviceIdentifier: info.serial,
                        expectedLifetime: TimeInterval(self.lifetimeDays * 86400),
                        warmupPeriod: TimeInterval(self.warmupMinutes * 60)
                    )
                ])
            }
        }

        notifyStateChanged()
    }

    /// The last `SensorInfo` a driver emitted, held so `snapshot()` can report what the sensor
    /// itself said rather than only what the manager can infer.
    private var lastDriverInfo: SensorInfo?

    /// The sensor's own expected end, from the driver when it has one, else the type default.
    private var expectedEndDate: Date {
        state.sensorExpectedEndDate
            ?? (state.sensorStartDate ?? Date())
            .addingTimeInterval(TimeInterval(lifetimeDays * 86400))
    }

    /// Rated lifetime, taken from the driver when it knows a per-model value.
    private var lifetimeDays: Int {
        driver.sensorLifetimeDays > 0 ? driver.sensorLifetimeDays : Self.sensorType.maxLifetimeDays
    }

    private var hasValidSensorSession: Bool {
        guard state.sensorSerial != nil else { return false }
        guard let start = state.sensorStartDate else { return connectionState.isConnected }
        let age = Date().timeIntervalSince(start)
        return age < TimeInterval(lifetimeDays * 86400)
    }

    /// What the settings screen renders.
    public func snapshot() -> SensorSnapshot {
        SensorSnapshot(
            sensorInfo: state.sensorSerial.map { serial in
                SensorInfo(
                    serial: serial,
                    type: Self.sensorType,
                    status: resolvedStatus,
                    startDate: state.sensorStartDate ?? Date(),
                    expectedEndDate: expectedEndDate,
                    lastReading: state.latestReadingDate,
                    batteryLevel: driver.batteryPercent >= 0 ? driver.batteryPercent : nil,
                    startDateVerified: state.sensorStartDateVerified
                )
            },
            connectionStatus: String(describing: connectionState),
            batteryMillivolts: driver.batteryMillivolts,
            batteryPercent: driver.batteryPercent,
            sensorRemainingHours: driver.sensorRemainingHours,
            sensorAgeHours: driver.sensorAgeHours,
            firmwareVersion: driver.firmwareVersion,
            hardwareVersion: driver.hardwareVersion,
            vendorModel: driver.vendorModel,
            supportsManualCalibration: driver.supportsManualCalibration,
            supportsHardwareReset: driver.supportsHardwareReset
        )
    }

    /// One status, with the manager's own knowledge layered over the driver's:
    /// an expired session outranks everything; the manager's warm-up (from the start date and
    /// the family's warm-up length) outranks the driver's; otherwise the driver's own status is
    /// used, so a driver that knows it is `.warmingUp` keeps saying so.
    private var resolvedStatus: SensorStatus {
        if !hasValidSensorSession { return .expired }
        if warmupEndDate != nil { return .warmingUp }
        if let driverStatus = lastDriverInfo?.status, driverStatus != .unknown, driverStatus != .warmingUp {
            return driverStatus
        }
        return .active
    }

    // MARK: - Deletion

    public func delete() async {
        if let aidex = driver as? AiDexSensorManager {
            let acknowledged = await withCheckedContinuation { continuation in
                let gate = OnceGate()
                aidex.sendUserDeleteBond { confirmed in
                    guard gate.claim() else { return }
                    continuation.resume(returning: confirmed)
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + 3) {
                    guard gate.claim() else { return }
                    continuation.resume(returning: false)
                }
            }
            if !acknowledged {
                // The sensor-side bond is still live; the saved key must survive so the user
                // can re-add the same sensor without losing its credential.
                dlog("AiDex DELETE_BOND not acknowledged; keeping stored PAIR key")
            }
        }
        transport.disconnect()
        await delegate.delegate?.cgmManagerWantsDeletion(self)
    }

    private final class OnceGate {
        private let lock = NSLock()
        private var used = false

        func claim() -> Bool {
            lock.lock()
            defer { lock.unlock() }
            guard !used else { return false }
            used = true
            return true
        }
    }

    public func deleteManager() {
        Task { [weak self] in
            guard let self else { return }
            await self.delete()
        }
    }

    // MARK: - Persistence

    private func mutateState(_ change: (inout SensorCGMManagerState) -> Void) {
        lock.lock()
        change(&_state)
        lock.unlock()
        notifyDelegateOfStateChange()
    }

    private func persistDriverState() {
        mutateState { $0.driverState = stateStore.snapshot }
    }

    private func persistCalibrationPoints() {
        mutateState { $0.calibrationPoints = calibrationStore.points }
        syncAdaptiveReferences()
        notifyStateChanged()
    }

    private func notifyDelegateOfStateChange() {
        delegate.notify { delegate in
            delegate?.cgmManagerDidUpdateState(self)
        }
    }

    private func notifyStateChanged() {
        stateChangeObservers.notify()
    }

    func logDeviceCommunication(_ message: String, type: DeviceLogEntryType) {
        dlog(message, category: Self.sensorType.rawValue)
        delegate.notify { delegate in
            delegate?.deviceManager(
                self,
                logEventForDeviceIdentifier: self.state.sensorSerial,
                type: type,
                message: message,
                completion: nil
            )
        }
    }
}

// MARK: - CalibrationPointPersistence

extension SensorCGMManager: CalibrationPointPersistence {
    public func loadCalibrationPoints() -> [CalibrationPoint] {
        state.calibrationPoints
    }

    public func saveCalibrationPoints(_ points: [CalibrationPoint]) {
        mutateState { $0.calibrationPoints = points }
        syncAdaptiveReferences()
    }
}

// MARK: - SensorTransportDelegate

extension SensorCGMManager: SensorTransportDelegate {
    public func transport(_: SensorTransport, didDiscover device: BLEDevice, peripheral: CBPeripheral) {
        dlog("discovered \(device.name) for onboarding (\(deviceObservers.count) observer(s))", category: "Sensor")
        deviceObservers.notify { $0(device, peripheral) }
    }

    public func transport(_: SensorTransport, didChange state: SensorConnectionState) {
        connectionState = state
        if state.isConnected { lastCommunicationDate = Date() }
        delegate.notify { delegate in
            delegate?.cgmManager(self, didUpdate: self.cgmManagerStatus)
        }
        notifyStateChanged()
    }

    public func transport(_: SensorTransport, didFailWith message: String) {
        logDeviceCommunication(message, type: .error)
    }
}

extension HKUnit {
    /// LoopKit keeps its own `milligramsPerDeciliter` helper internal, so the kit
    /// defines the units it hands to `NewGlucoseSample` itself.
    static let milligramsPerDeciliterTrio = HKUnit.gramUnit(with: .milli)
        .unitDivided(by: HKUnit.literUnit(with: .deci))

    static let milligramsPerDeciliterPerMinuteTrio = milligramsPerDeciliterTrio
        .unitDivided(by: .minute())
}
