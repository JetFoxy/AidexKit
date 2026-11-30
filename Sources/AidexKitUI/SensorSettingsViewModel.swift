import AidexKit
import Combine
import CoreBluetooth
import Foundation
import HealthKit
import LoopKit
import LoopKitUI

/// Drives both the pairing and the settings screens for AiDex.
@MainActor public final class SensorSettingsViewModel: ObservableObject {
    @Published public private(set) var snapshot: SensorSnapshot?
    @Published public private(set) var discovered: [BLEDevice] = []
    @Published public private(set) var calibrationPoints: [CalibrationPoint] = []
    @Published public private(set) var currentFit: LinearFit?
    @Published public var calibrationAlgorithm: CalibrationAlgorithm {
        didSet { manager.setCalibrationAlgorithm(calibrationAlgorithm) }
    }

    @Published public var errorMessage: String?
    @Published public var successMessage: String?

    public let manager: SensorCGMManager
    private let displayGlucosePreference: DisplayGlucosePreference?
    private var peripherals: [UUID: CBPeripheral] = [:]

    public var sensorType: SensorType { type(of: manager).sensorType }
    public var supportsManualCalibration: Bool { manager.supportsManualCalibration }

    public var warmupEndDate: Date? { manager.warmupEndDate }

    public var displayGlucoseUnit: LoopUnit { displayGlucosePreference?.unit ?? Self.mgDl }
    private static let mgDl: LoopUnit = .milligramsPerDeciliter

    public var displayGlucoseUnitLabel: String {
        displayGlucoseUnit == Self.mgDl ? "mg/dL" : "mmol/L"
    }

    public func mgDl(fromDisplay value: Double) -> Int {
        let quantity = LoopQuantity(unit: displayGlucoseUnit, doubleValue: value)
        return Int(quantity.doubleValue(for: Self.mgDl).rounded())
    }

    public func displayString(fromMgDl mgDl: Double) -> String {
        if let preference = displayGlucosePreference {
            return preference.format(
                LoopQuantity(unit: Self.mgDl, doubleValue: mgDl),
                includeUnit: false
            )
        }
        return String(format: "%.0f", mgDl)
    }

    public var calibrationKind: CalibrationKind? { manager.calibrationKind }

    public init(manager: SensorCGMManager, displayGlucosePreference: DisplayGlucosePreference? = nil) {
        self.manager = manager
        self.displayGlucosePreference = displayGlucosePreference
        calibrationAlgorithm = manager.state.calibrationAlgorithm
        refresh()

        manager.addStateChangeObserver(self) { [weak self] in
            Task { @MainActor in self?.refresh() }
        }
        manager.addDeviceDiscoveryObserver(self) { [weak self] device, peripheral in
            Task { @MainActor in self?.add(device, peripheral) }
        }
    }

    public func refresh() {
        snapshot = manager.snapshot()
        let serial = manager.state.sensorSerial ?? ""
        calibrationPoints = manager.calibrationStore.points(forSensor: serial).reversed()
        currentFit = manager.calibrationStore.currentFit(forSensor: serial)
    }

    // MARK: - Pairing

    public func startScanning() {
        discovered = []
        peripherals = [:]
        manager.startScanning()
    }

    public func stopScanning() { manager.stopScanning() }

    private func add(_ device: BLEDevice, _ peripheral: CBPeripheral) {
        peripherals[device.id] = peripheral
        guard !discovered.contains(where: { $0.id == device.id }) else { return }
        discovered.append(device)
        discovered.sort { $0.rssi > $1.rssi }
    }

    public func pair(with device: BLEDevice) {
        guard let peripheral = peripherals[device.id] else { return }
        manager.pair(with: peripheral, serial: AiDexSerialCrypto.stripPrefix(device.name))
    }

    // MARK: - Calibration

    public var calibrationConditionMessage: String? {
        manager.calibrationConditions().message
    }

    public func submitCalibration(mgDl: Int) {
        errorMessage = nil
        successMessage = nil

        switch manager.submitCalibration(mgDl: mgDl) {
        case .success:
            successMessage = calibrationKind == .hardware
                ? "Sent to the sensor. It will recalibrate itself."
                : "Calibration applied."
            refresh()
        case let .failure(error):
            errorMessage = error.errorDescription
        }
    }

    public func removePoint(_ point: CalibrationPoint) {
        manager.removeCalibrationPoint(id: point.id)
        refresh()
    }

    public func togglePoint(_ point: CalibrationPoint) {
        manager.setCalibrationPoint(id: point.id, enabled: !point.isEnabled)
        refresh()
    }

    public var currentSensorDisplayText: String? {
        manager.state.latestGlucoseMgDl.map { displayString(fromMgDl: $0) }
    }

    public func parseDisplayValue(_ text: String) -> Double? {
        GlucoseEntry.parse(text)
    }

    @discardableResult public func addManualPoint(referenceDisplay: Double, sensorDisplay: Double, at date: Date) -> Bool {
        errorMessage = nil
        successMessage = nil

        switch manager.addManualCalibrationPoint(
            referenceMgDl: mgDl(fromDisplay: referenceDisplay),
            sensorValueMgDl: mgDl(fromDisplay: sensorDisplay),
            at: date
        ) {
        case .success:
            refresh()
            return true
        case let .failure(error):
            errorMessage = error.errorDescription
            return false
        }
    }

    public func deleteSensor() {
        manager.deleteManager()
    }

    public func resetSensor() {
        (manager.driver as? AiDexSensorManager)?.sendResetSensor()
    }

    public func unpairSensor() {
        (manager.driver as? AiDexSensorManager)?.sendUserDeleteBond()
    }
}
