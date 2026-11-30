import CoreBluetooth
import Foundation

public enum SensorConnectionState: Equatable, Sendable {
    case bluetoothUnavailable
    case disconnected
    case scanning
    case connecting
    case connected

    public var isConnected: Bool { self == .connected }
}

public protocol SensorTransportDelegate: AnyObject {
    /// A device this transport's driver recognises. Shown during onboarding.
    func transport(_ transport: SensorTransport, didDiscover device: BLEDevice, peripheral: CBPeripheral)
    func transport(_ transport: SensorTransport, didChange state: SensorConnectionState)
    func transport(_ transport: SensorTransport, didFailWith message: String)
}

/// Finds one sensor over BLE and hands the connected peripheral to its driver.
///
/// This replaces the upstream `BLEManager`, which multiplexed eight drivers for an app
/// that shows several sensors at once. Trio runs exactly one CGM, so a transport owns a
/// single driver and everything that made the original large — driver routing, per-type
/// scan arbitration, a shared discovery table — is gone.
///
/// Once `attach` is called the driver owns the peripheral's delegate and all GATT
/// traffic; the transport only watches the connection and brings it back after a drop.
public final class SensorTransport: NSObject {
    private let driver: SensorDriver
    private let config: SensorKitConfig
    private let queue: DispatchQueue

    private var central: CBCentralManager!
    private var activePeripheral: CBPeripheral?
    private var backoff = ReconnectBackoff()
    private var reconnectWorkItem: DispatchWorkItem?
    private var connectWatchdog: DispatchWorkItem?
    private var failedConnectAttempts = 0

    /// The name from the advertisement payload, keyed by peripheral UUID. `CBPeripheral.name` is
    /// a cached GAP name and is not the sensor's advertised identity; keep the real one from
    /// discovery until `didConnect` hands the peripheral to the driver.
    private var advertisedNamesByID: [UUID: String] = [:]

    /// Serial of the sensor to reconnect to unattended, once onboarding has chosen one.
    public private(set) var targetSerial: String?

    /// CoreBluetooth identifier of the paired peripheral, persisted by the CGM manager
    /// so a relaunch can reconnect without scanning.
    public private(set) var pairedPeripheralID: UUID?

    public weak var delegate: SensorTransportDelegate?

    public private(set) var state: SensorConnectionState = .disconnected {
        didSet {
            guard state != oldValue else { return }
            delegate?.transport(self, didChange: state)
        }
    }

    public init(
        driver: SensorDriver,
        config: SensorKitConfig = .default,
        targetSerial: String? = nil,
        pairedPeripheralID: UUID? = nil,
        queue: DispatchQueue = DispatchQueue(label: "AidexKit.transport")
    ) {
        self.driver = driver
        self.config = config
        self.targetSerial = targetSerial
        self.pairedPeripheralID = pairedPeripheralID
        self.queue = queue
        super.init()

        // A restore identifier is what lets iOS relaunch the app into the background
        // when the sensor reappears. Scoped per sensor type so two managers can never
        // inherit each other's restored peripherals.
        central = CBCentralManager(
            delegate: self,
            queue: queue,
            options: BluetoothRestoration.options(
                identifier: "\(config.bundleIdentifier).\(driver.sensorType.rawValue)"
            )
        )
    }

    // MARK: - Control

    public func startScanning() {
        queue.async { [weak self] in
            guard let self else { return }
            guard self.central.state == .poweredOn else {
                self.state = .bluetoothUnavailable
                return
            }
            self.central.stopScan()
            // Scanning without duplicates is enough for discovery; AiDex glucose that
            // arrives in advertisements is read by the driver after it attaches.
            self.central.scanForPeripherals(
                withServices: self.driver.discoveryConfig.scanServices,
                options: [CBCentralManagerScanOptionAllowDuplicatesKey: false]
            )
            self.state = .scanning
            dlog("[\(self.driver.sensorType.rawValue)] scanning", category: "Transport")
        }
    }

    public func stopScanning() {
        queue.async { [weak self] in
            guard let self, self.central.state == .poweredOn else { return }
            self.central.stopScan()
            if self.state == .scanning { self.state = .disconnected }
        }
    }

    /// Pair with a discovered device and stay with it from now on.
    public func connect(to peripheral: CBPeripheral, serial: String) {
        queue.async { [weak self] in
            guard let self else { return }
            guard self.state != .connecting, self.state != .connected else { return }
            self.targetSerial = serial
            self.pairedPeripheralID = peripheral.identifier
            self.central.stopScan()
            self.activePeripheral = peripheral
            self.state = .connecting
            self.central.connect(peripheral, options: nil)
            self.armConnectWatchdog()
            dlog("[\(self.driver.sensorType.rawValue)] connecting to \(serial)", category: "Transport")
        }
    }

    /// Drop the connection and forget the sensor. Used when the CGM manager is deleted.
    public func disconnect() {
        queue.async { [weak self] in
            guard let self else { return }
            self.cancelPendingReconnect()
            self.cancelConnectWatchdog()
            self.failedConnectAttempts = 0
            self.driver.detach()
            if let peripheral = self.activePeripheral {
                self.central.cancelPeripheralConnection(peripheral)
            }
            self.activePeripheral = nil
            self.targetSerial = nil
            self.pairedPeripheralID = nil
            self.advertisedNamesByID.removeAll()
            self.state = .disconnected
        }
    }

    // MARK: - Reconnection

    private func shouldDeferReconnect() -> Bool {
        driver.shouldSkipReconnect(lastCompleteFrameAt: driver.lastCompleteFrameAt, now: Date())
    }

    private func reconnectToPairedSensor() {
        guard let identifier = pairedPeripheralID, let serial = targetSerial else {
            startScanning()
            return
        }
        // Single-flight: never issue a second connect while one is pending or up — a duplicate
        // didConnect re-runs `driver.attach`, tearing down the link mid-handshake.
        guard state != .connecting, state != .connected else { return }

        if shouldDeferReconnect() {
            scheduleReconnect(cleanTeardown: true)
            return
        }

        // A peripheral iOS still remembers can be reconnected without scanning, which
        // is both faster and cheaper on battery.
        if let known = central.retrievePeripherals(withIdentifiers: [identifier]).first {
            activePeripheral = known
            state = .connecting
            central.connect(known, options: nil)
            armConnectWatchdog()
            dlog("[\(driver.sensorType.rawValue)] reconnecting to known peripheral \(serial)", category: "Transport")
        } else {
            startScanning()
        }
    }

    private func scheduleReconnect(cleanTeardown: Bool = false) {
        cancelPendingReconnect()
        // A sensor with a transmit window asks for a specific idle so the reconnect lands on its
        // next transmission instead of on a blind backoff.
        let delay = cleanTeardown ? driver.cleanDisconnectReconnectDelay() ?? backoff.nextDelay() : backoff.nextDelay()
        let work = DispatchWorkItem { [weak self] in self?.reconnectToPairedSensor() }
        reconnectWorkItem = work
        queue.asyncAfter(deadline: .now() + delay, execute: work)
        dlog("[\(driver.sensorType.rawValue)] reconnect in \(Int(delay))s", category: "Transport")
    }

    private func cancelPendingReconnect() {
        reconnectWorkItem?.cancel()
        reconnectWorkItem = nil
    }

    /// A `connect()` on a peripheral that has gone silent (post-timeout blackout) can hang
    /// forever with no `didConnect`/`didFailToConnect`, stranding us in `.connecting`. Re-issue
    /// periodically; after two failures switch to scanning, which re-discovers by name instead
    /// of relying on a possibly-stale handle.
    private func armConnectWatchdog() {
        connectWatchdog?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.state == .connecting else { return }
            self.failedConnectAttempts += 1
            dlog(
                "[\(self.driver.sensorType.rawValue)] connect watchdog #\(self.failedConnectAttempts) — retrying",
                category: "Transport"
            )
            if let peripheral = self.activePeripheral {
                self.central.cancelPeripheralConnection(peripheral)
            }
            self.state = .disconnected
            if self.failedConnectAttempts >= 2 {
                self.startScanning()
            } else {
                self.queue.asyncAfter(deadline: .now() + 2) { [weak self] in
                    self?.reconnectToPairedSensor()
                }
            }
        }
        connectWatchdog = work
        queue.asyncAfter(deadline: .now() + 25, execute: work)
    }

    private func cancelConnectWatchdog() {
        connectWatchdog?.cancel()
        connectWatchdog = nil
    }
}

// MARK: - CBCentralManagerDelegate

extension SensorTransport: CBCentralManagerDelegate {
    public func centralManagerDidUpdateState(_ central: CBCentralManager) {
        switch central.state {
        case .poweredOn:
            if targetSerial != nil {
                reconnectToPairedSensor()
            } else {
                state = .disconnected
            }
        default:
            state = .bluetoothUnavailable
        }
    }

    public func centralManager(_: CBCentralManager, willRestoreState state: [String: Any]) {
        // iOS relaunched us in the background and is handing back what we were using.
        guard let peripherals = state[CBCentralManagerRestoredStatePeripheralsKey] as? [CBPeripheral] else { return }
        if let restored = peripherals.first(where: { $0.identifier == pairedPeripheralID }) ?? peripherals.first {
            activePeripheral = restored
            dlog("[\(driver.sensorType.rawValue)] restored peripheral \(restored.identifier)", category: "Transport")
        }
    }

    public func centralManager(
        _: CBCentralManager,
        didDiscover peripheral: CBPeripheral,
        advertisementData: [String: Any],
        rssi RSSI: NSNumber
    ) {
        let localName = advertisementData[CBAdvertisementDataLocalNameKey] as? String ?? peripheral.name
        let services = advertisementData[CBAdvertisementDataServiceUUIDsKey] as? [CBUUID] ?? []

        // Bench diagnostics: log every device seen, so a sensor that fails `matches`
        // can be identified from the file log instead of guessed at.
        dlog(
            "[\(driver.sensorType.rawValue)] saw \(localName ?? "nil") services=\(services.map(\.uuidString))",
            category: "Transport"
        )

        guard driver.matches(name: localName, advertisedServices: services) else { return }
        dlog(
            "[\(driver.sensorType.rawValue)] matched \(localName ?? "nil") services=\(services.map(\.uuidString))",
            category: "Transport"
        )

        let device = BLEDevice(
            id: peripheral.identifier,
            name: localName ?? "Unknown",
            rssi: RSSI.intValue,
            advertisedServiceUUIDs: services.map(\.uuidString),
            sensorType: driver.sensorType
        )
        if let localName { advertisedNamesByID[peripheral.identifier] = localName }
        delegate?.transport(self, didDiscover: device, peripheral: peripheral)

        // Unattended reconnect: the sensor we are already paired with just reappeared.
        if let serial = targetSerial, state == .scanning, !shouldDeferReconnect(),
           peripheral.identifier == pairedPeripheralID || localName?.contains(serial) == true
        {
            connect(to: peripheral, serial: serial)
        }
    }

    public func centralManager(_: CBCentralManager, didConnect peripheral: CBPeripheral) {
        cancelConnectWatchdog()
        failedConnectAttempts = 0
        backoff.reset()
        state = .connected
        driver.attach(
            peripheral: peripheral,
            serial: targetSerial ?? "",
            centralManager: central,
            advertisedLocalName: advertisedNamesByID[peripheral.identifier]
        )
    }

    public func centralManager(_: CBCentralManager, didFailToConnect _: CBPeripheral, error: Error?) {
        cancelConnectWatchdog()
        dlog("[\(driver.sensorType.rawValue)] connect failed: \(error?.localizedDescription ?? "unknown")", category: "Transport")
        delegate?.transport(self, didFailWith: error?.localizedDescription ?? "Could not connect to the sensor")
        state = .disconnected
        scheduleReconnect()
    }

    public func centralManager(_: CBCentralManager, didDisconnectPeripheral _: CBPeripheral, error: Error?) {
        cancelConnectWatchdog()
        let wasClean = error == nil
        dlog("[\(driver.sensorType.rawValue)] disconnected: \(error?.localizedDescription ?? "clean")", category: "Transport")
        driver.detach()
        state = .disconnected
        // A sensor we are still paired with is expected to come back; anything else was
        // a deliberate teardown and must not resurrect itself.
        if targetSerial != nil { scheduleReconnect(cleanTeardown: wasClean) }
    }
}
