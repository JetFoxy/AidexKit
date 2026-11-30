import Combine
import CoreBluetooth
import Foundation
import ObjectiveC.runtime
import os.log

// MARK: - AiDex Connection State Machine

/// Connection states for the AiDex handshake/streaming protocol
enum AiDexConnectionPhase: Equatable, CustomStringConvertible {
    /// Not connected
    case disconnected

    /// CBPeripheral connected, waiting for service discovery
    case discoveringServices

    /// Services found, discovering characteristics
    case discoveringCharacteristics

    /// Enabling notifications on F003, F002 (and optionally F001)
    case enablingNotifications

    /// F002 handshake in progress (state-dependent command sequence)
    case handshaking(step: Int)

    /// F001 challenge/response in progress (post-pairing)
    case authenticating

    /// Streaming glucose data on F003
    case streaming

    /// Error state
    case error(String)

    var description: String {
        switch self {
        case .disconnected: return "Disconnected"
        case .discoveringServices: return "Discovering Services"
        case .discoveringCharacteristics: return "Discovering Characteristics"
        case .enablingNotifications: return "Enabling Notifications"
        case let .handshaking(step): return "Handshake (step \(step))"
        case .authenticating: return "Authenticating"
        case .streaming: return "Streaming"
        case let .error(msg): return "Error: \(msg)"
        }
    }
}

// MARK: - AiDex Sensor Manager

/// Manages the complete lifecycle of an AiDex X (Linx) CGM sensor connection.
///
/// Responsibilities:
/// - Service/characteristic discovery for F001/F002/F003/F005
/// - F002 handshake state machine (multiple opcode families)
/// - F003 data stream parsing (17-byte glucose frames, 5-byte status frames)
/// - Optional F001 challenge/response for post-pairing auth
/// - Reconnection handling with persisted sensor state
///
/// This class does NOT own the CBCentralManager. It receives a connected CBPeripheral
/// from BLEManager and manages the sensor-specific protocol from there.
public final class AiDexSensorManager: NSObject, ObservableObject {
    // MARK: - Published State

    @Published private(set) var phase: AiDexConnectionPhase = .disconnected
    @Published private(set) var batteryLevel: Int?
    @Published private(set) var sensorState: AiDexSensorState = .unknown
    @Published private(set) var framesReceived: Int = 0
    @Published private(set) var dataFramesReceived: Int = 0
    @Published private(set) var statusFramesReceived: Int = 0

    /// Whether the sensor needs activation (GET_START_TIME returned all-zeros).
    @Published private(set) var needsActivation: Bool = false

    // MARK: - Callbacks

    /// Called when a valid glucose reading is parsed from F003.
    public var onGlucoseReading: ((GlucoseSample) -> Void)?

    /// Called when sensor info changes (status, battery, etc.)
    public var onSensorInfo: ((SensorInfo) -> Void)?

    /// Called on connection error or unexpected disconnect
    public var onError: ((String) -> Void)?

    /// Called on pairing-related error (sensor bonded to another device, etc.)
    /// The String parameter contains a user-facing message explaining what to do.
    var onPairingError: ((String) -> Void)?

    /// Per-manager state store, injected by the owning `SensorCGMManager` so this driver
    /// never reaches a shared global that a replaced sensor's manager may have repointed.
    var stateStore: SensorStateStore = InMemorySensorStateStore()

    /// Called when we need BLEManager to disconnect and reconnect to force link encryption.
    /// The peripheral is bonded (pairingState=1) but the link is not encrypted.
    /// CoreBluetooth should auto-encrypt on reconnect using the stored LTK.
    var onNeedEncryptionReconnect: (() -> Void)?

    /// Called when we need BLEManager to do a full nuclear rebond after vendor DELETE_BOND.
    /// The sensor acknowledged DELETE_BOND — now we must remove the macOS SMP bond and
    /// reconnect fresh so the sensor generates new BOND data.
    var onNeedVendorDeleteBondReconnect: (() -> Void)?

    /// Called when history readings have been fetched and need to be stored.
    public var onHistoryReadings: (([GlucoseSample]) -> Void)?

    /// Called to look up a previously persisted sensor's info (for start date preservation).
    /// Returns the existing SensorInfo if the serial has been seen before, nil otherwise.
    var lookupPersistedSensor: ((String) -> SensorInfo?)?

    /// Called to look up how many readings are persisted for a given sensor serial.
    /// Used to detect stale incremental offsets (e.g. stored glucose was cleared but the driver state store was not).
    var lookupPersistedReadingCount: ((String) -> Int)?

    // MARK: - Private Properties

    private let logger = Logger(subsystem: "com.iglucco", category: "AiDexSensor")

    /// The peripheral we're managing (set by `attach(peripheral:)`)
    private weak var peripheral: CBPeripheral?

    /// The central manager (needed for private API pairing on macOS)
    private weak var centralManager: CBCentralManager?

    /// Sensor serial number (from advertisement name or discovery)
    private(set) var sensorSerial: String = ""
    private(set) var advertisedName: String = ""

    /// Model/wear data from the sensor's 0x10 startup reply, when available.
    private(set) var startupInfo: AiDexStartupInfo?

    /// Sensor start date (if known)
    private var sensorStartDate: Date?

    // MARK: Discovered Characteristics

    private var charF001: CBCharacteristic? // Auth/Control
    private var charF002: CBCharacteristic? // Status/Handshake
    private var charF003: CBCharacteristic? // Data Stream
    private var charF005: CBCharacteristic? // Auxiliary Control
    private var charFF31: CBCharacteristic? // Vendor Notify
    private var charFF32: CBCharacteristic? // Vendor Write
    private var char2AA7: CBCharacteristic? // Standard CGM Measurement
    private var char2AAC: CBCharacteristic? // CGM Specific Ops Control Point
    private var char2AA8: CBCharacteristic? // CGM Feature (read)
    private var char2AA9: CBCharacteristic? // CGM Status (read)
    private var char2AAA: CBCharacteristic? // CGM Session Start Time (read+write)
    private var char2AAB: CBCharacteristic? // CGM Session Run Time (read)

    // MARK: Handshake State

    /// Connection generation — incremented on each attach/detach to invalidate stale timers.
    /// All timer callbacks capture the current generation and bail if it has changed.
    var connectionGeneration: Int = 0

    /// Tracks which notifications have been enabled
    private var notificationsEnabled: Set<CBUUID> = []

    /// Number of notification subscriptions we're waiting for
    private var pendingNotificationCount = 0

    /// Whether we've received the first F003 data frame (marks transition to streaming)
    private var hasReceivedFirstDataFrame = false

    /// F002 read value (used as priming read before handshake in some flows)
    private var f002PrimingValue: Data?

    /// Whether we're waiting for the F002 priming read callback (to avoid confusing it with a handshake response)
    private var awaitingPrimingRead = false

    /// Whether F001 challenge has already been sent this handshake cycle (prevents double send)
    private var f001ChallengeSent = false

    // MARK: Vendor-Native Encryption State

    /// PAIR key: 16-byte key received from F001 notification after writing SN-derived secret.
    /// This is the first tier of the vendor-native key exchange.
    private var vendorPairKey: [UInt8]?

    /// Session key: 16-byte key extracted from BOND data decryption.
    /// This key is used for F003 data decryption (instead of/in addition to master key).
    var vendorSessionKey: [UInt8]?

    /// SN-derived IV: 16-byte IV from `AiDexSerialCrypto.deriveIV(sn:)`.
    /// Used with the PAIR key to decrypt BOND data.
    private var vendorSNDerivedIV: [UInt8]?

    /// Whether BOND data has been successfully decrypted this connection.
    private var vendorBondDecrypted = false

    /// Whether we're awaiting F002 reads for BOND data acquisition after PAIR key is received.
    private var awaitingBondRead = false

    /// Whether SMP pairing has been requested/completed for this session
    private var pairingCompleted = false

    /// Whether we've already sent the B0 key formation command this connection
    private var keyFormationSent = false

    /// Whether we've already attempted to trigger SMP bonding this connection
    private var bondingAttempted = false

    /// Whether we've already attempted a disconnect-reconnect to force link encryption.
    /// Only try this once per session — if it doesn't work, proceed without encryption.
    private var encryptionReconnectAttempted = false

    /// Whether we've sent the vendor DELETE_BOND command (plaintext: B4 AF 06) this connection.
    /// This clears the sensor's internal vendor-level bond so it generates fresh BOND data.
    private var vendorDeleteBondSent = false

    /// Whether vendor DELETE_BOND has already been completed for this sensor.
    /// Persisted in the driver state store so we do not loop (DELETE_BOND → reconnect → DELETE_BOND → ...).
    /// Reset when a different sensor serial is seen.
    private var vendorDeleteBondCompleted: Bool {
        get { stateStore.bool(forKey: "aidex_vendor_delete_bond_done_\(sensorSerial)") }
        set { stateStore.setBool(newValue, forKey: "aidex_vendor_delete_bond_done_\(sensorSerial)") }
    }

    /// Count of consecutive F003 decrypt failures (for diagnostics).
    private var vendorF003CRCFailCount = 0

    /// Whether a CCCD write returned insufficientAuthentication, meaning SMP is in progress
    private var cccdAuthFailSeen = false

    /// Whether we need to retry CCCD writes after bonding completes
    private var cccdNeedsRetryAfterBond = false

    /// Time of GATT connection — used to enforce the 8-second bonding window
    private var gattConnectTime: Date?

    /// Watchdog timer: disconnects if handshake hasn't completed within timeout.
    /// Prevents indefinite hang in pre-streaming phases.
    private var handshakeWatchdogItem: DispatchWorkItem?
    private static let handshakeTimeout: TimeInterval = 30.0

    private var noStreamWatchdogItem: DispatchWorkItem?
    private var noStreamRecoveryStage: NoStreamStage = .keepWaiting
    private static let expectedLiveIntervalMs: TimeInterval = 60.0
    private static let expectedLiveGraceMs: TimeInterval = 20.0
    private static let connectedBroadcastRequestWaitMs: TimeInterval = 30.0
    private static let noStreamWatchdogBaseMs: TimeInterval = expectedLiveIntervalMs + expectedLiveGraceMs

    enum NoStreamStage: Int, Comparable {
        case keepWaiting = 0
        case requestConnectedBroadcast = 1
        case requestHistoryRefresh = 2
        case refreshLiveCccds = 3
        case reconnect = 4

        static func < (lhs: NoStreamStage, rhs: NoStreamStage) -> Bool { lhs.rawValue < rhs.rawValue }
    }

    private var gattOpWatchdogItem: DispatchWorkItem?
    private static let gattOpTimeout: TimeInterval = 15.0
    private static let gattOpWatchdogRetries = 2
    private var gattOpWatchdogRetryCount = 0

    private var setupDisconnectCount = 0
    private static let broadcastFallbackThreshold = 3
    private static let broadcastFallbackLiveTimeout: TimeInterval = 90.0
    private var broadcastFallbackActive: Bool = false

    // MARK: Device Information

    /// Standard Device Information Service characteristics (read-only diagnostics)
    private var charManufacturerName: CBCharacteristic?
    private var charModelNumber: CBCharacteristic?
    private var charSerialNumber: CBCharacteristic?
    private var charSoftwareRevision: CBCharacteristic?

    // MARK: Proprietary Service

    /// Proprietary characteristic — Read + Write (may require encryption → trigger SMP)
    private var charProprietaryRW: CBCharacteristic?
    /// Proprietary characteristic — Write
    private var charProprietaryW: CBCharacteristic?

    // MARK: Diagnostics

    /// Number of F002 notifications received during current connection (diagnostic, includes async)
    private var f002NotificationsReceived = 0

    // MARK: Statistics

    private var connectionStartTime: Date?
    private var lastDataFrameTime: Date?
    private var consecutiveErrors = 0

    // MARK: - Public API

    /// Attach to a connected CBPeripheral and begin the AiDex protocol.
    /// Call this after `centralManager.connect()` succeeds.
    func attach(peripheral: CBPeripheral, serial: String, centralManager: CBCentralManager? = nil) {
        dlog("[AIDEX] ===== ATTACH to peripheral: serial=\(serial) =====")
        logger.info("Attaching to AiDex peripheral: \(serial)")

        advertisedName = peripheral.name ?? serial
        let strippedSerial = AiDexSerialCrypto.stripPrefix(serial)

        // If connecting to a different sensor, clear the calibration delta
        if strippedSerial != sensorSerial, !sensorSerial.isEmpty {
            dlog("[AIDEX] Different sensor serial (\(strippedSerial) vs \(sensorSerial)) — clearing calibration delta")
            estimatedCalibrationDelta = 0.0
            hasCalibrationDelta = false
        }

        // Reset state (preserves calibration delta for same sensor — see resetState() comment)
        resetState()

        self.peripheral = peripheral
        self.centralManager = centralManager
        sensorSerial = strippedSerial
        connectionStartTime = Date()
        gattConnectTime = Date()

        peripheral.delegate = self
        phase = .discoveringServices

        // Start service discovery — use nil to discover ALL services
        // (some AiDex services like F000/FF30 may only appear after bonding,
        // but nil discovery catches any unexpected services for diagnostics)
        scheduleGattOpWatchdog(label: "serviceDiscovery")
        peripheral.discoverServices(nil)

        // Handshake watchdog: if we don't reach .streaming within 30s, force disconnect.
        // BLEManager's reconnect logic will retry the connection.
        scheduleHandshakeWatchdog(generation: connectionGeneration)
    }

    /// Detach from the peripheral and clean up
    public func detach() {
        logger.info("Detaching from AiDex peripheral")
        setupDisconnectCount = 0
        broadcastFallbackActive = false

        // Unsubscribe from notifications before detaching
        if let peripheral = peripheral {
            unsubscribeAll(from: peripheral)
        }

        resetState()
    }

    /// Perform the actual bond removal using private CoreBluetooth API.
    /// Can be called without a full attach — only needs the peripheral and central manager.
    #if os(macOS)
        func nuclearUnpair(_ peripheral: CBPeripheral, centralManager: CBCentralManager? = nil) {
            dlog("[AIDEX] ===== NUCLEAR UNPAIR — removing bond via private API =====")
            // Temporarily set centralManager if provided (for unpairPeripheral's pairing agent access)
            let savedCM = self.centralManager
            if let cm = centralManager {
                self.centralManager = cm
            }
            unpairPeripheral(peripheral)
            self.centralManager = savedCM
        }
    #endif

    /// Handle a pairing-related error from BLEManager.
    /// Called when CoreBluetooth reports peerRemovedPairingInformation or similar.
    func handlePairingError(_ message: String) {
        logger.error("Pairing error: \(message)")
        phase = .error("Pairing: \(message)")
        onPairingError?(message)
    }

    /// Attempt to send a DELETE_BOND command to the sensor.
    ///
    /// **Primary path**: Send encrypted DELETE_BOND (opcode 0xF2) via F002, matching
    /// Android's `AidexXController.deleteBond()` which goes through the AES-encrypted
    /// vendor channel (NOT plaintext to FF32). Opcode confirmed by native lib disassembly.
    ///
    /// **Fallback path**: If no session key is available (never completed handshake),
    /// try plaintext `[0x0F, 0x02]` to FF32/charProprietaryW. This is unlikely to work
    /// since Android also uses the encrypted path exclusively for DELETE_BOND, but it's
    /// better than nothing.
    ///
    /// After sending, the caller should:
    /// 1. Disconnect from the peripheral
    /// 2. Direct the user to remove the bond from macOS System Settings > Bluetooth
    /// 3. Clear any locally saved pairing keys/session state
    ///
    /// Returns true if the command was sent (via either path).
    @discardableResult public func attemptSensorUnbind(completion: ((Bool) -> Void)? = nil) -> Bool {
        guard peripheral != nil else {
            dlog("[AIDEX] Cannot unbind: no peripheral")
            return false
        }

        // Primary path: encrypted F002 command (requires session key)
        if vendorSessionKey != nil, vendorSNDerivedIV != nil, charF002 != nil {
            let deleteBondCmd = AiDexCRC16.makeCommand(AiDexF002Opcode.deleteBond)
            dlog("[AIDEX] Sending DELETE_BOND via encrypted F002: plaintext=\(AiDexParser.hexString(deleteBondCmd))")
            sendEncryptedF002Command(deleteBondCmd, label: "DELETE_BOND") { response in
                dlog("[AIDEX] DELETE_BOND response (\(response.count) bytes): \(AiDexParser.hexString(response))")
                if response.count >= 2, response[0] == AiDexF002Opcode.deleteBond {
                    let status = response[1]
                    if status == 0x01 {
                        dlog("[AIDEX] DELETE_BOND: sensor acknowledged — bond cleared on sensor side")
                        AiDexPairKeyVault.clear(self.stateStore, serial: self.sensorSerial)
                        completion?(true)
                    } else {
                        dlog("[AIDEX] DELETE_BOND: sensor responded with status=0x\(String(status, radix: 16))")
                        completion?(false)
                    }
                }
            }
            return true
        }

        // Fallback: plaintext to maintenance characteristic (unlikely to work for DELETE_BOND)
        guard let peripheral = peripheral else { return false }
        let maintenanceChar = charFF32 ?? charProprietaryW
        guard let char = maintenanceChar else {
            dlog("[AIDEX] Cannot unbind: no session key for F002 and no FF32/proprietary write characteristic")
            return false
        }

        let unbindCommand = Data([0x0F, 0x02]) // DELETE_BOND = 0xF02 as u16 LE
        let charName = char == charFF32 ? "FF32" : "ProprietaryW(984227F3)"
        let writeType: CBCharacteristicWriteType = char.properties.contains(.writeWithoutResponse)
            ? .withoutResponse : .withResponse
        peripheral.writeValue(unbindCommand, for: char, type: writeType)
        dlog("[AIDEX] Sent DELETE_BOND PLAINTEXT fallback [0x0F, 0x02] to \(charName) (no session key for F002)")
        completion?(false) // no ACK channel on the maintenance write
        return true
    }

    /// User-initiated unbond: send vendor DELETE_BOND to the sensor.
    ///
    /// Uses encrypted F002 channel when session key is available (matching Android's
    /// `AidexXController.deleteBond()` which sends through the AES-encrypted vendor lib).
    /// Falls back to plaintext maintenance write if no session key exists.
    ///
    /// Returns true if the command was sent.
    @discardableResult public func sendUserDeleteBond(completion: ((Bool) -> Void)? = nil) -> Bool {
        let sent = attemptSensorUnbind { acknowledged in
            completion?(acknowledged)
        }
        if !sent {
            dlog("[AIDEX] sendUserDeleteBond FAILED: no F002 session key and no maintenance write characteristic")
            completion?(false)
        }
        return sent
    }

    /// User-initiated sensor reset via encrypted F002 commands.
    ///
    /// Follows the Android `resetSensor()` sequence confirmed by ARM64 disassembly:
    ///   1. CLEAR_STORAGE (0xF3) — clears stored history data (no payload)
    ///   2. RESET (0xF0) — resets the sensor hardware (no payload)
    ///
    /// Both are sent as encrypted F002 commands (opcode + CRC16, no additional params).
    /// After reset, the sensor will disconnect. The caller should handle reconnection.
    ///
    /// Falls back to plaintext write if no session key is available.
    ///
    /// WARNING: This is a destructive operation — it resets the sensor hardware.
    ///
    /// Returns true if the command was sent.
    @discardableResult public func sendResetSensor() -> Bool {
        // Primary path: encrypted F002 commands (requires session key)
        if vendorSessionKey != nil, vendorSNDerivedIV != nil, charF002 != nil {
            dlog("[AIDEX] ===== RESET SENSOR: sending CLEAR_STORAGE (0xF3) then RESET (0xF0) via encrypted F002 =====")

            // Step 1: CLEAR_STORAGE (0xF3), no payload. Newer firmware rejects this with a
            // non-success status — never follow a rejected clear with a hardware RESET.
            let clearCmd = AiDexCRC16.makeCommand(AiDexF002Opcode.clearStorage)
            sendEncryptedF002Command(clearCmd, label: "CLEAR_STORAGE") { [weak self] response in
                guard let self = self else { return }
                let status = response.count >= 2 ? response[1] : 0xFF
                dlog("[AIDEX] CLEAR_STORAGE response: status=0x\(String(format: "%02X", status))")
                guard status == 0x01 else {
                    dlog("[AIDEX] CLEAR_STORAGE rejected — skipping RESET")
                    return
                }

                // A stale cursor would make the next session skip all history backfill.
                self.stateStore.setInteger(0, forKey: "aidex_last_history_offset_\(self.sensorSerial)")

                // Vendor-quiet window: the sensor needs time to commit the clear before RESET.
                DispatchQueue.main.asyncAfter(deadline: .now() + 12) { [weak self] in
                    guard let self = self else { return }
                    let resetCmd = AiDexCRC16.makeCommand(AiDexF002Opcode.reset)
                    self.sendEncryptedF002Command(resetCmd, label: "RESET") { response in
                        let resetStatus = response.count >= 2 ? response[1] : 0xFF
                        dlog("[AIDEX] RESET response: status=0x\(String(format: "%02X", resetStatus))")
                        dlog("[AIDEX] Sensor should disconnect shortly after reset")
                    }
                }
            }
            return true
        }

        // Fallback: plaintext write (unlikely to work — our sensor has no FF32)
        guard let peripheral = peripheral else {
            dlog("[AIDEX] Cannot reset sensor: no peripheral")
            return false
        }
        guard let maintenanceChar = charFF32 ?? charProprietaryW else {
            dlog("[AIDEX] Cannot reset sensor: no session key for F002 and no FF32/proprietary write characteristic")
            return false
        }

        let resetCommand = Data([0x0F, 0x00]) // RESET = 0xF00 as u16 LE
        let charName = maintenanceChar == charFF32 ? "FF32" : "ProprietaryW(984227F3)"
        let writeType: CBCharacteristicWriteType = maintenanceChar.properties.contains(.writeWithoutResponse)
            ? .withoutResponse : .withResponse
        peripheral.writeValue(resetCommand, for: maintenanceChar, type: writeType)
        dlog("[AIDEX] Sent RESET command [0x0F, 0x00] to \(charName) (plaintext fallback — no session key)")
        return true
    }

    /// Activate a new (not-yet-started) sensor by sending SET_NEW_SENSOR with the current datetime.
    ///
    /// Sends encrypted F002 command with opcode 0x20 + 9-byte datetime payload + CRC16.
    /// Format confirmed by ARM64 disassembly of `AidexXController::newSensor()` at 0x5a020:
    ///   [year_lo, year_hi, month, day, hour, minute, second, timezone, dstOffset]
    ///
    /// On success, the sensor begins its ~7-minute warmup period. The response handler
    /// re-queries GET_START_TIME to confirm activation and then proceeds with history fetch.
    func sendStartNewSensor() {
        guard vendorSessionKey != nil else {
            dlog("[AIDEX] Cannot send SET_NEW_SENSOR: no session key")
            return
        }

        let now = Date()
        let calendar = Calendar.current
        let year = UInt16(calendar.component(.year, from: now))
        let month = UInt8(calendar.component(.month, from: now))
        let day = UInt8(calendar.component(.day, from: now))
        let hour = UInt8(calendar.component(.hour, from: now))
        let minute = UInt8(calendar.component(.minute, from: now))
        let second = UInt8(calendar.component(.second, from: now))
        // Timezone in 15-minute increments (signed)
        let tzSeconds = TimeZone.current.secondsFromGMT(for: now)
        let tzQuarters = Int8(tzSeconds / (15 * 60))
        // DST offset in 15-minute increments
        let dstSeconds = TimeZone.current.daylightSavingTimeOffset(for: now)
        let dstQuarters = UInt8(Int(dstSeconds) / (15 * 60))

        dlog(
            "[AIDEX] ===== START NEW SENSOR: \(year)-\(String(format: "%02d", month))-\(String(format: "%02d", day)) " +
                "\(String(format: "%02d", hour)):\(String(format: "%02d", minute)):\(String(format: "%02d", second)) " +
                "tz=\(tzQuarters)q dst=\(dstQuarters)q ====="
        )

        let yearLo = UInt8(year & 0xFF)
        let yearHi = UInt8(year >> 8)
        let params: [UInt8] = [yearLo, yearHi, month, day, hour, minute, second, UInt8(bitPattern: tzQuarters), dstQuarters]
        let cmd = AiDexCRC16.makeCommand(AiDexF002Opcode.setNewSensor, params)
        sendEncryptedF002Command(cmd, label: "SET_NEW_SENSOR") { [weak self] response in
            self?.handleSetNewSensorResponse(response)
        }
    }

    /// Handle SET_NEW_SENSOR (0x20) response.
    private func handleSetNewSensorResponse(_ data: Data) {
        let status = data.count >= 2 ? data[1] : 0xFF
        let success = status == 0x01
        if success {
            dlog("[AIDEX] ===== SET_NEW_SENSOR SUCCESS — sensor activated! =====")
            needsActivation = false
            // DO NOT reset newSensorAttempted — keeps it true to prevent double activation
            // if GET_START_TIME is re-queried and returns stale offset=0.

            // Set start date to NOW — the sensor was just activated.
            // The 2AAA characteristic may not be updated yet (it returned zeros before activation),
            // so we use the known activation time rather than re-querying.
            let now = Date()
            sensorStartDate = now
            sensorActivationDate = now

            // Start 7-minute warmup period — sensor electrodes need to stabilize.
            // During warmup, readings are noisy (electrode settling) or zero (sensor initializing).
            warmupEndTime = now.addingTimeInterval(7 * 60)
            dlog("[AIDEX] Warmup period started (7 min), ends at \(warmupEndTime!)")

            // Reset history offsets — new sensor means history starts from scratch.
            // The persisted cursor must go too, or the next reconnect skips all backfill.
            stateStore.setInteger(0, forKey: "aidex_last_history_offset_\(sensorSerial)")

            historyBriefStart = nil
            historyRawStart = nil
            historyNewest = nil
            historyBriefFetchStart = nil
            briefHistoryEntries = []
            rawHistoryEntries = []
            historyBriefFetchComplete = false
            historyRawFetchComplete = false

            // Go directly to history range fetch — do NOT re-query GET_START_TIME,
            // which would return stale data and potentially trigger a second activation attempt.
            sendGetHistoryRange()
        } else {
            let resCode = String(format: "0x%02X", status)
            dlog("[AIDEX] SET_NEW_SENSOR FAILED (resCode=\(resCode)) — proceeding with data flow anyway")
            // Don't retry — the opcode and format are confirmed by disassembly.
            // If it fails, it's likely a sensor-side issue (already activated, hardware error, etc.)
            sendGetHistoryRange()
        }
    }

    // MARK: - Private: State Reset

    private func resetState() {
        connectionGeneration += 1
        dlog("[AIDEX] resetState: generation now \(connectionGeneration)")
        cancelHandshakeWatchdog()
        cancelNoStreamWatchdog()
        cancelGattOpWatchdog()
        noStreamRecoveryStage = .keepWaiting
        gattOpWatchdogRetryCount = 0
        historyDownloadActive = false
        phase = .disconnected
        peripheral = nil
        charF001 = nil
        charF002 = nil
        charF003 = nil
        charF005 = nil
        charFF31 = nil
        charFF32 = nil
        char2AA7 = nil
        char2AAC = nil
        char2AA8 = nil
        char2AA9 = nil
        char2AAA = nil
        char2AAB = nil
        charManufacturerName = nil
        charModelNumber = nil
        charSerialNumber = nil
        charSoftwareRevision = nil
        charProprietaryRW = nil
        charProprietaryW = nil
        notificationsEnabled = []
        pendingNotificationCount = 0
        hasReceivedFirstDataFrame = false
        f002PrimingValue = nil
        awaitingPrimingRead = false
        f001ChallengeSent = false
        vendorPairKey = nil
        vendorSessionKey = nil
        vendorSNDerivedIV = nil
        vendorBondDecrypted = false
        awaitingBondRead = false
        vendorDeleteBondSent = false
        vendorF003CRCFailCount = 0
        keyFormationSent = false
        pairingCompleted = false
        bondingAttempted = false
        cccdAuthFailSeen = false
        cccdNeedsRetryAfterBond = false
        gattConnectTime = nil
        batteryLevel = nil
        sensorState = .unknown
        framesReceived = 0
        dataFramesReceived = 0
        statusFramesReceived = 0
        connectionStartTime = nil
        lastDataFrameTime = nil
        consecutiveErrors = 0
        f002NotificationsReceived = 0
        f002CommandQueue = []
        f002CommandInFlight = false
        sensorActivationDate = nil
        sensorCurrentOffset = nil
        newSensorAttempted = false
        warmupEndTime = nil
        needsActivation = false
        historyBriefStart = nil
        historyRawStart = nil
        historyNewest = nil
        historyBriefFetchStart = nil
        briefHistoryEntries = []
        rawHistoryEntries = []
        historyBriefFetchComplete = false
        historyRawFetchComplete = false
        calibrationRecords = []
        calibrationRangeStart = 0
        calibrationNewestIndex = 0
        calibrationDownloading = false
        encryptionReconnectAttempted = false
        // Note: estimatedCalibrationDelta and hasCalibrationDelta are NOT reset
        // on reconnect — the calibration delta from a previous connection is still
        // valid for the same sensor and should be preserved until new history data
        // provides an updated estimate.
    }

    // MARK: - Private: Notification Management

    private func enableRequiredNotifications() {
        guard let peripheral = peripheral else { return }
        phase = .enablingNotifications
        pendingNotificationCount = 0

        scheduleGattOpWatchdog(label: "cccdWrites")

        // Enable notifications in the order Android uses:
        // F001 first (auth/control) — handshake starts from F001 CCCD write callback in Android
        // Then F002 (handshake/status)
        // Then F003 (data stream)
        // Then optional 2AA7/FF31

        if let f001 = charF001, f001.properties.contains(.notify), !f001.isNotifying {
            peripheral.setNotifyValue(true, for: f001)
            pendingNotificationCount += 1
            dlog("[AIDEX] Enabling F001 notifications (1st)")
        }

        if let f002 = charF002, !f002.isNotifying {
            peripheral.setNotifyValue(true, for: f002)
            pendingNotificationCount += 1
            dlog("[AIDEX] Enabling F002 notifications (2nd)")
        }

        if let f003 = charF003, !f003.isNotifying {
            peripheral.setNotifyValue(true, for: f003)
            pendingNotificationCount += 1
            dlog("[AIDEX] Enabling F003 notifications (3rd)")
        }

        // 2AA7 Standard CGM Measurement — enable if discovered.
        if let cgm = char2AA7, !cgm.isNotifying {
            peripheral.setNotifyValue(true, for: cgm)
            pendingNotificationCount += 1
            dlog("[AIDEX] Enabling 2AA7 (CGM Measurement) notifications")
        }

        // FF31 vendor notify — enable if discovered (activation channel)
        if let ff31 = charFF31, !ff31.isNotifying {
            peripheral.setNotifyValue(true, for: ff31)
            pendingNotificationCount += 1
            dlog("[AIDEX] Enabling FF31 vendor notifications")
        }

        if pendingNotificationCount == 0 {
            if notificationsEnabled.isEmpty {
                // No characteristics were found to enable — this is an error
                dlog("[AIDEX] ERROR: No notification characteristics found!")
                logger.error("No notification characteristics found!")
                phase = .error("No notification characteristics available")
                onError?("No notification characteristics available")
            } else {
                // All notifications are already enabled (post-bonding retry case).
                // Proceed directly to handshake.
                dlog("[AIDEX] All notifications already enabled — proceeding to handshake")
                beginHandshake()
            }
        } else {
            dlog("[AIDEX] Waiting for \(pendingNotificationCount) notification subscriptions...")
        }
    }

    private func unsubscribeAll(from peripheral: CBPeripheral) {
        for char in [charF003, charF002, charF001, char2AA7, charFF31] {
            if let char = char, char.isNotifying {
                peripheral.setNotifyValue(false, for: char)
            }
        }
    }

    // MARK: - Private: Standard CGM Characteristic Reads

    /// Read standard BLE CGM characteristics (2AA8 Feature, 2AA9 Status,
    /// 2AAA Session Start Time, 2AAB Session Run Time) for diagnostic info.
    /// These reads are non-blocking — results are logged when they arrive
    /// in didUpdateValueFor.
    private func readStandardCGMCharacteristics() {
        guard let peripheral = peripheral else { return }

        let reads: [(CBCharacteristic?, String)] = [
            (char2AA8, "2AA8 CGM Feature"),
            (char2AA9, "2AA9 CGM Status"),
            (char2AAA, "2AAA CGM Session Start Time"),
            (char2AAB, "2AAB CGM Session Run Time"),
            (charF005, "F005 Auxiliary")
        ]

        for (char, name) in reads {
            if let char = char, char.properties.contains(.read) {
                peripheral.readValue(for: char)
                dlog("[AIDEX] Reading \(name)...")
            }
        }
    }

    /// Parse and log a standard CGM characteristic read result
    private func handleStandardCGMRead(uuid: CBUUID, data: Data) {
        let hex = AiDexParser.hexString(data)

        switch uuid {
        case AiDexUUID.cgmFeature:
            // 2AA8: CGM Feature — 3 octets of feature flags + 1 octet type/sample location
            dlog("[AIDEX-CGM] Feature (2AA8, \(data.count) bytes): \(hex)")
            if data.count >= 3 {
                let featureLow = UInt16(data[0]) | (UInt16(data[1]) << 8)
                let featureHigh = data.count >= 3 ? data[2] : 0
                dlog(
                    "[AIDEX-CGM]   Features: calibration=\(featureLow & 0x01 != 0), trend=\(featureLow & 0x8000 != 0), quality=\(featureHigh & 0x01 != 0)"
                )
            }

        case AiDexUUID.cgmStatus:
            // 2AA9: CGM Status — 2 octets time offset + 3 octets status
            dlog("[AIDEX-CGM] Status (2AA9, \(data.count) bytes): \(hex)")
            if data.count >= 5 {
                let timeOffset = UInt16(data[0]) | (UInt16(data[1]) << 8)
                let status = data[2]
                let calTemp = data[3]
                let warning = data[4]
                dlog(
                    "[AIDEX-CGM]   TimeOffset=\(timeOffset)min, status=0x\(String(format: "%02X", status)), calTemp=0x\(String(format: "%02X", calTemp)), warning=0x\(String(format: "%02X", warning))"
                )
            }

        case AiDexUUID.cgmSessionStartTime:
            // 2AAA: Session Start Time — Date Time (7 bytes) + TimeZone + DST offset
            dlog("[AIDEX-CGM] Session Start Time (2AAA, \(data.count) bytes): \(hex)")
            if data.count >= 7 {
                let year = UInt16(data[0]) | (UInt16(data[1]) << 8)
                let month = data[2]
                let day = data[3]
                let hour = data[4]
                let minute = data[5]
                let second = data[6]
                dlog(
                    "[AIDEX-CGM]   Start: \(year)-\(String(format: "%02d", month))-\(String(format: "%02d", day)) \(String(format: "%02d", hour)):\(String(format: "%02d", minute)):\(String(format: "%02d", second))"
                )

                // Parse timezone offset and construct the actual Date
                var calendar = Calendar(identifier: .gregorian)
                var tzOffsetSeconds = 0
                if data.count >= 9 {
                    let tz = Int8(bitPattern: data[7])
                    let dst = data[8]
                    tzOffsetSeconds = Int(tz) * 15 * 60 // tz is in 15-min increments
                    if dst == 4 { tzOffsetSeconds += 3600 } // DST=4 means +1h daylight
                    dlog("[AIDEX-CGM]   TZ offset=\(Int(tz) * 15)min (\(tzOffsetSeconds)s), DST=\(dst)")
                }
                calendar.timeZone = TimeZone(secondsFromGMT: tzOffsetSeconds) ?? .current

                var components = DateComponents()
                components.year = Int(year)
                components.month = Int(month)
                components.day = Int(day)
                components.hour = Int(hour)
                components.minute = Int(minute)
                components.second = Int(second)

                if let startDate = calendar.date(from: components) {
                    dlog("[AIDEX-CGM]   Parsed sensorStartDate = \(startDate) (was: \(sensorStartDate?.description ?? "nil"))")
                    sensorStartDate = startDate

                    // Calculate how long the sensor has been running
                    let elapsed = Date().timeIntervalSince(startDate)
                    let daysElapsed = elapsed / 86400
                    let daysRemaining = 15.0 - daysElapsed
                    dlog(
                        "[AIDEX-CGM]   Sensor age: \(String(format: "%.1f", daysElapsed)) days, remaining: \(String(format: "%.1f", daysRemaining)) days"
                    )
                } else {
                    dlog("[AIDEX-CGM]   WARNING: Could not parse Date from components")
                }
            }

        case AiDexUUID.cgmSessionRunTime:
            // 2AAB: Session Run Time — u16 in minutes
            dlog("[AIDEX-CGM] Session Run Time (2AAB, \(data.count) bytes): \(hex)")
            if data.count >= 2 {
                let minutes = UInt16(data[0]) | (UInt16(data[1]) << 8)
                let hours = minutes / 60
                let days = hours / 24
                dlog("[AIDEX-CGM]   Run time: \(minutes) min = \(hours)h = ~\(days) days")
            }

        case AiDexUUID.auxiliaryControl:
            dlog("[AIDEX-CGM] F005 Auxiliary (\(data.count) bytes): \(hex)")

        default:
            dlog("[AIDEX-CGM] Unknown read \(uuid) (\(data.count) bytes): \(hex)")
        }
    }

    /// Parse and log a Device Information Service characteristic read result
    private func handleDeviceInfoRead(uuid: CBUUID, data: Data) {
        let stringValue = String(data: data, encoding: .utf8) ?? AiDexParser.hexString(data)

        switch uuid {
        case AiDexUUID.manufacturerName:
            dlog("[AIDEX-DIS] Manufacturer Name: \(stringValue)")
        case AiDexUUID.modelNumber:
            dlog("[AIDEX-DIS] Model Number: \(stringValue)")
        case AiDexUUID.serialNumber:
            dlog("[AIDEX-DIS] Serial Number: \(stringValue)")
        case AiDexUUID.softwareRevision:
            dlog("[AIDEX-DIS] Software Revision: \(stringValue)")
        default:
            dlog("[AIDEX-DIS] Unknown DIS \(uuid): \(stringValue)")
        }
    }

    // MARK: - Private: F002 Handshake State Machine

    /// Begin the F002 handshake by sending commands from the selected plan sequentially.
    ///
    /// Plan selection (matches Android AiDexSensor.kt startHandshake()):
    /// 1. If bonded (pairingState=1 or isLinkEncrypted=true) → bonded plan (22 steps)
    /// 2. If NOT bonded and unbonded plan hasn't failed → unbonded plan (6 steps)
    /// 3. If bonded plan has also failed → legacy plan (12 steps, 1200ms delays)
    ///
    /// Before sending handshake commands:
    /// - Do a priming F002 read (Android does this; may prime sensor's state machine)
    /// - Send F001 challenge
    /// - Then send F002 commands sequentially
    ///
    /// Port of AiDexSensor.kt startHandshake() — vendor-native path only.
    ///
    /// Follows the exact Android PAIR/BOND sequence:
    ///   1. F001 write (SN-derived challenge)
    ///   2. F001 notification (PAIR key)
    ///   3. 3x F002 read (BOND data)
    ///   4. BOND decrypt → session key
    ///   5. Post-BOND config write (encrypted 10 C1 F3)
    ///   6. F003 notifications with valid glucose data
    private func beginHandshake() {
        guard let peripheral = peripheral else {
            dlog("[AIDEX] ERROR: Cannot begin handshake: missing peripheral")
            logger.error("Cannot begin handshake: missing peripheral")
            phase = .error("Missing peripheral")
            return
        }

        f002NotificationsReceived = 0

        // Log encryption state at handshake entry — critical for debugging F002 failures
        let isBonded = isPeripheralBonded(peripheral)
        let isEncrypted = isLinkEncrypted(peripheral)
        dlog("[AIDEX] Encryption state at handshake entry: bonded=\(isBonded), encrypted=\(isEncrypted)")

        dlog("[AIDEX] ===== VENDOR-NATIVE HANDSHAKE: F001 challenge → PAIR key → BOND reads → session key =====")

        f001ChallengeSent = false
        phase = .handshaking(step: 0)

        let savedKey = AiDexPairKeyVault.load(stateStore, serial: sensorSerial)
        let observed = Set(
            (stateStore.string(forKey: "aidex_observed_key_requirements") ?? "")
                .split(separator: ",")
                .map(String.init)
        )
        guard AiDexSetupKeyGate.mayConnect(
            serial: sensorSerial,
            advertisedName: advertisedName,
            observedRequirements: observed,
            store: stateStore,
            hasSavedPairKey: savedKey != nil
        ) else {
            let message = "This sensor requires provisioning keys that are not available"
            phase = .error(message)
            onError?(message)
            dlog("[AIDEX] Key gate blocked handshake: \(message)")
            return
        }

        let action = AiDexRuntimePolicy.startAction(
            hasSavedKey: savedKey != nil,
            bonded: isBonded
        )

        switch (action, savedKey) {
        case let (.useSavedKey, key?):
            // An unbonded phone can still read F002 with the saved PAIR key. Skipping F001
            // avoids asking a sensor whose single bond slot is held elsewhere to re-pair.
            vendorPairKey = key
            let material = AiDexPairingMaterialRegistry.shared.find(serial: sensorSerial, store: stateStore)
            vendorSNDerivedIV = material?.iv ?? AiDexSerialCrypto.deriveIV(sn: AiDexSerialCrypto.stripPrefix(sensorSerial))
            f001ChallengeSent = true
            dlog("[AIDEX] Reusing saved PAIR key; reading BOND over F002 without F001")
            triggerBondDataRead()
        default:
            sendF001Challenge()
        }
    }

    /// Send the F001 challenge to initiate vendor-native key exchange.
    ///
    /// After F001 write, the flow is notification-driven:
    ///   F001 write → F001 notify (PAIR key) → triggerBondDataRead() →
    ///   F002 read (BOND data) → session key → sendPostBondConfig() → F003 streaming
    private func sendF001Challenge() {
        // Guard: prevent double-sending
        guard !f001ChallengeSent else {
            dlog("[AIDEX] sendF001Challenge: already sent this handshake cycle — skipping duplicate")
            return
        }
        f001ChallengeSent = true

        guard let peripheral = peripheral, let f001 = charF001 else {
            dlog("[AIDEX] No F001 characteristic — cannot perform vendor key exchange")
            phase = .error("Missing F001 characteristic")
            onError?("Missing F001 characteristic for vendor key exchange")
            return
        }

        phase = .handshaking(step: 0)

        // Derive the F001 challenge from the sensor serial number.
        // The vendor library (`AidexXController::setSn()` at 0x59b04) computes:
        //   secret = MD5(snToBytes(sn).map { $0 * 13 + 61 })
        let bareSN = AiDexSerialCrypto.stripPrefix(sensorSerial)
        guard !bareSN.isEmpty else {
            dlog("[AIDEX] ERROR: Cannot derive F001 challenge — sensor serial is empty")
            phase = .error("Empty sensor serial")
            onError?("Cannot derive F001 challenge: empty serial")
            return
        }

        let material = AiDexPairingMaterialRegistry.shared.find(serial: sensorSerial, store: stateStore)
        let snSecret = material?.secret ?? AiDexSerialCrypto.deriveSecret(sn: bareSN)
        let challengeData = Data(snSecret)
        // Provisioned material overrides the serial-derived IV on firmware that needs it.
        vendorSNDerivedIV = material?.iv ?? AiDexSerialCrypto.deriveIV(sn: bareSN)
        dlog("[AIDEX] F001 challenge derived from SN '\(bareSN)': \(AiDexParser.hexString(challengeData))")
        dlog("[AIDEX] SN-derived IV cached: \(AiDexParser.hexString(Data(vendorSNDerivedIV!)))")

        // IMPORTANT: F001 props=24 (0x18) = Write(0x08) + Notify(0x10).
        // F001 does NOT have WriteWithoutResponse(0x04) bit.
        // Use .withResponse to match F001's actual properties and get write confirmation.
        peripheral.writeValue(challengeData, for: f001, type: .withResponse)
        dlog("[AIDEX] F001 challenge written: \(AiDexParser.hexString(challengeData)) (writeType=withResponse)")
        dlog("[AIDEX] Waiting for F001 notification (PAIR key)...")
    }

    /// Transition to waiting for F003/2AA7 data after vendor key exchange completes.
    ///
    /// Called after:
    ///   - sendPostBondConfig() completes (vendor PAIR/BOND succeeded)
    ///   - handleF001Notification() in authenticating phase
    ///
    /// Reads standard CGM characteristics and starts periodic status logging.
    private func startWaitingForData() {
        phase = .authenticating
        let gen = connectionGeneration

        dlog(
            "[AIDEX] ===== WAITING FOR F003/2AA7 DATA (vendorBond=\(vendorBondDecrypted), sessionKey=\(vendorSessionKey != nil)) ====="
        )

        // POST-HANDSHAKE F002 READ BURST: Schedule 3 reads at 200ms intervals
        // to capture any buffered F002 response data the sensor may have queued.
        if let f002 = charF002, f002.properties.contains(.read) {
            for i in 0 ..< 3 {
                DispatchQueue.main.asyncAfter(deadline: .now() + Double(i) * 0.2) { [weak self] in
                    guard let self = self, self.connectionGeneration == gen else { return }
                    guard let peripheral = self.peripheral, let f002 = self.charF002 else { return }
                    peripheral.readValue(for: f002)
                    dlog("[AIDEX] Post-handshake F002 read burst \(i + 1)/3")
                }
            }
        }

        // Now that handshake is done, read standard CGM characteristics
        // (deferred from notification-enable phase to avoid GATT queue contention)
        readStandardCGMCharacteristics()
        readDeviceInformation()

        // Periodic status log every 60 seconds (so user knows we're still connected)
        schedulePeriodicStatusLog(generation: gen, interval: 60.0)
    }

    /// Attempt to trigger SMP bonding by accessing characteristics that require encryption.
    ///
    /// CoreBluetooth doesn't have `createBond()`. SMP pairing is triggered automatically when
    /// reading/writing a characteristic that requires authentication/encryption — CoreBluetooth
    /// receives ATT error 5 (insufficientAuthentication) or 15 (insufficientEncryption)
    /// and auto-initiates the SMP pairing procedure.
    ///
    /// Strategy order:
    /// 1. Read the proprietary characteristic F7BF3564 — most likely to require encryption
    /// 2. Send B0 key formation command to F002 (Android's startBondingSequence approach)
    /// 3. Write to 2AAC (CGM Specific Ops) — may require auth
    ///
    /// If ANY of these return an auth error, CoreBluetooth will trigger SMP pairing.
    /// The bonding result will be detected in didUpdateNotificationStateFor (CCCD retry)
    /// or didUpdateValueFor/didWriteValueFor (auth error → auto-retry success).
    private func attemptSMPBonding() {
        guard let peripheral = peripheral else { return }
        bondingAttempted = true

        // Check timing — must be within 8 seconds of GATT connection
        if let connectTime = gattConnectTime {
            let elapsed = Date().timeIntervalSince(connectTime)
            dlog("[AIDEX] SMP bonding attempt at \(String(format: "%.1f", elapsed))s after GATT connect (8s window)")
            if elapsed > 15 {
                dlog("[AIDEX] WARNING: Well past 8s bonding window — sensor may reject")
            }
        }

        // Strategy 1: Read the proprietary characteristic F7BF3564
        // This characteristic has read+write properties. If it requires encryption
        // at the GATT server level (which we can't see from properties alone),
        // reading it will fail with ATT auth error → trigger SMP pairing.
        if let propChar = charProprietaryRW, propChar.properties.contains(.read) {
            peripheral.readValue(for: propChar)
            dlog("[AIDEX] SMP: Reading proprietary char F7BF3564 to probe for auth requirement")
        }

        // Strategy 2: Send the first bonded-plan command as the "key formation" command
        // This is what Android's startBondingSequence() does — send the first step of the
        // bonded plan (B0 opcode), then immediately call createBond().
        // On macOS we can't call createBond(), but the B0 command may prime the sensor.
        if let f002 = charF002 {
            let keyCmd = Data([0xB0, 0xC5, 0x80, 0x80]) // B0 = first bonded step (key formation)
            peripheral.writeValue(keyCmd, for: f002, type: .withoutResponse)
            dlog("[AIDEX] SMP: Sent key formation command to F002: \(AiDexParser.hexString(keyCmd))")
        }

        dlog("[AIDEX] SMP bonding trigger attempts sent — waiting for CoreBluetooth to initiate pairing")
    }

    /// Called when CoreBluetooth reports that the peripheral's encryption state changed
    /// (usually after SMP bonding completes). This is our signal to retry CCCD writes
    /// and restart the handshake with the bonded plan (B0/B1/94/A7/A6x5/A1x12).
    func handleBondingCompleted() {
        guard !pairingCompleted else {
            dlog("[AIDEX] handleBondingCompleted: already handled, ignoring duplicate")
            return
        }
        pairingCompleted = true
        dlog("[AIDEX] ===== SMP BONDING COMPLETED! =====")

        // If CCCD writes failed with auth errors, retry them now
        if cccdNeedsRetryAfterBond {
            dlog("[AIDEX] Retrying CCCD writes after bonding...")
            cccdNeedsRetryAfterBond = false
            cccdAuthFailSeen = false

            // Re-enable notifications — they should succeed now that we're bonded
            let gen = connectionGeneration
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                guard let self = self, self.connectionGeneration == gen else { return }
                self.enableRequiredNotifications()
            }
            return
        }

        // Bonding succeeded — run the vendor-native PAIR/BOND key exchange.
        dlog("[AIDEX] Delegating to beginHandshake() for vendor PAIR/BOND key exchange")
        beginHandshake()
    }

    /// Read Device Information Service characteristics for diagnostics.
    /// These are standard BLE characteristics that don't require bonding.
    private func readDeviceInformation() {
        guard let peripheral = peripheral else { return }

        let reads: [(CBCharacteristic?, String)] = [
            (charManufacturerName, "Manufacturer Name"),
            (charModelNumber, "Model Number"),
            (charSerialNumber, "Serial Number"),
            (charSoftwareRevision, "Software Revision")
        ]

        for (char, name) in reads {
            if let char = char, char.properties.contains(.read) {
                peripheral.readValue(for: char)
                dlog("[AIDEX] Reading DIS: \(name)...")
            }
        }
    }

    /// Log a periodic status message while waiting for data.
    private func schedulePeriodicStatusLog(generation: Int, interval: TimeInterval) {
        DispatchQueue.main.asyncAfter(deadline: .now() + interval) { [weak self] in
            guard let self = self, self.connectionGeneration == generation else { return }
            guard !self.hasReceivedFirstDataFrame, self.phase != .streaming else { return }

            let elapsed = self.connectionStartTime.map { Int(Date().timeIntervalSince($0)) } ?? 0
            dlog(
                "[AIDEX] STILL WAITING: \(elapsed)s connected, frames=\(self.framesReceived) (data=\(self.dataFramesReceived), status=\(self.statusFramesReceived)), f002Notifs=\(self.f002NotificationsReceived), vendorBond=\(self.vendorBondDecrypted), sessionKey=\(self.vendorSessionKey != nil)"
            )

            // Schedule next status log
            self.schedulePeriodicStatusLog(generation: generation, interval: interval)
        }
    }

    /// Handshake watchdog: force-disconnect if we haven't reached .streaming within the timeout.
    /// This prevents indefinite hang when the sensor is unresponsive during handshake.
    private func scheduleHandshakeWatchdog(generation: Int) {
        handshakeWatchdogItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self = self else { return }
            guard self.connectionGeneration == generation else { return }
            guard self.phase != .streaming, self.phase != .disconnected else { return }

            let elapsed = self.connectionStartTime.map { Int(Date().timeIntervalSince($0)) } ?? 0
            dlog(
                "[AIDEX] WATCHDOG: Handshake did not complete within \(Int(AiDexSensorManager.handshakeTimeout))s (phase=\(self.phase), elapsed=\(elapsed)s) — force-disconnecting"
            )
            self.setupDisconnectCount += 1

            // Disconnect — BLEManager's didDisconnect will schedule a reconnect
            if let peripheral = self.peripheral, let cm = self.centralManager {
                cm.cancelPeripheralConnection(peripheral)
            }
        }
        handshakeWatchdogItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + AiDexSensorManager.handshakeTimeout, execute: work)
    }

    /// Cancel the handshake watchdog (called when streaming starts).
    private func cancelHandshakeWatchdog() {
        handshakeWatchdogItem?.cancel()
        handshakeWatchdogItem = nil
    }

    // MARK: - Private: No-Stream Watchdog

    /// Arms/re-arms the no-stream watchdog with dynamic delay.
    ///
    /// Base delay = EXPECTED_LIVE_INTERVAL_MS + EXPECTED_LIVE_GRACE_MS = 80 s.
    /// Extended to max(base, timeSinceLastReading + EXPECTED_LIVE_GRACE_MS),
    /// matching JugglucoNG's `resolveNoStreamWatchdogDelayMs()`.
    private func scheduleNoStreamWatchdog() {
        noStreamWatchdogItem?.cancel()
        let baseDelay = Self.noStreamWatchdogBaseMs
        let dynamicDelay: TimeInterval
        if let lastTime = lastDataFrameTime {
            // Match JugglucoNG resolveNoStreamWatchdogDelayMs: schedule for a FIXED point
            // (lastReading + interval + grace), clamped to >= base. This caps the delay at
            // base in normal use and never grows it as data goes stale.
            let waitUntil = lastTime.addingTimeInterval(Self.expectedLiveIntervalMs + Self.expectedLiveGraceMs)
            let historyAwareDelay = max(0, waitUntil.timeIntervalSinceNow)
            dynamicDelay = max(baseDelay, historyAwareDelay)
        } else {
            dynamicDelay = baseDelay
        }
        let work = DispatchWorkItem { [weak self] in
            self?.handleNoStreamFired()
        }
        noStreamWatchdogItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + dynamicDelay, execute: work)
    }

    /// Cancels the no-stream watchdog (called in cleanup / disconnect).
    private func cancelNoStreamWatchdog() {
        noStreamWatchdogItem?.cancel()
        noStreamWatchdogItem = nil
        noStreamRecoveryStage = .keepWaiting
    }

    // MARK: - GATT Operation Watchdog

    /// Arms the GATT operation watchdog. Called before each GATT operation that expects a callback
    /// (service discovery, CCCD writes, characteristic reads). On timeout, retries up to
    /// `gattOpWatchdogRetries` times, then force-disconnects.
    private func scheduleGattOpWatchdog(label: String) {
        gattOpWatchdogItem?.cancel()
        let gen = connectionGeneration
        let work = DispatchWorkItem { [weak self] in
            guard let self = self, self.connectionGeneration == gen else { return }
            guard self.phase != .streaming, self.phase != .disconnected else { return }
            if self.gattOpWatchdogRetryCount < Self.gattOpWatchdogRetries {
                self.gattOpWatchdogRetryCount += 1
                dlog(
                    "[AIDEX] GATT-OP-WATCHDOG: \(label) timed out after \(Int(Self.gattOpTimeout))s (retry \(self.gattOpWatchdogRetryCount)/\(Self.gattOpWatchdogRetries))"
                )
                self.peripheral?.discoverServices(nil)
            } else {
                dlog(
                    "[AIDEX] GATT-OP-WATCHDOG: \(label) timed out after \(Self.gattOpWatchdogRetries) retries — force-disconnecting"
                )
                if let peripheral = self.peripheral, let cm = self.centralManager {
                    cm.cancelPeripheralConnection(peripheral)
                }
            }
        }
        gattOpWatchdogItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.gattOpTimeout, execute: work)
    }

    private func cancelGattOpWatchdog() {
        gattOpWatchdogItem?.cancel()
        gattOpWatchdogItem = nil
        gattOpWatchdogRetryCount = 0
    }

    /// Send a dedicated connected broadcast request (0x11 GET_START_TIME) to retrieve
    /// the current glucose via the F002 encrypted channel. The response carries embedded
    /// broadcast data. Does NOT run the activation / history-range chain.
    private func requestConnectedBroadcast() {
        let cmd = AiDexCRC16.makeCommand(AiDexF002Opcode.getStartTime)
        sendEncryptedF002Command(cmd, label: "CONNECTED_BROADCAST") { [weak self] response in
            self?.deliverBroadcastIfPresent(response, bridge: true)
        }
    }

    /// Stage-based no-stream recovery, matching JugglucoNG's `AiDexStreamingPolicy.decideNoStreamRecovery()`.
    ///
    /// Stages (escalating):
    /// 0. KEEP_WAITING — watchdog fires but recent broadcast/history data exists; extend delay.
    /// 1. REQUEST_CONNECTED_BROADCAST — request broadcast glucose via encrypted F002 channel.
    /// 2. REQUEST_HISTORY_REFRESH — bounded history refresh as intermediate fallback.
    /// 3. REFRESH_LIVE_CCCDS — re-subscribe F003 CCCD descriptor.
    /// 4. RECONNECT — force disconnect (BLEManager will reconnect).
    private func handleNoStreamFired() {
        let elapsed = lastDataFrameTime.map { Int(Date().timeIntervalSince($0)) } ?? 0
        dlog("[AIDEX] NO-STREAM: Watchdog fired — stage=\(noStreamRecoveryStage), last reading \(elapsed)s ago")

        // Match JugglucoNG decideNoStreamRecovery: while a history download is in flight,
        // hold at KEEP_WAITING instead of escalating. Escalating here would let stage 2
        // call sendGetHistoryRange() mid-paging and corrupt the history fetch state machine.
        if historyDownloadActive {
            dlog("[AIDEX] NO-STREAM: history download in progress — holding (KEEP_WAITING)")
            scheduleNoStreamWatchdog()
            return
        }

        switch noStreamRecoveryStage {
        case .keepWaiting:
            if broadcastFallbackActive {
                dlog("[AIDEX] NO-STREAM: Broadcast fallback active — requesting connected broadcast")
                requestConnectedBroadcast()
                scheduleNoStreamWatchdog()
                return
            }
            dlog("[AIDEX] NO-STREAM: Stage 0 (KEEP_WAITING) — extending watchdog")
            noStreamRecoveryStage = .requestConnectedBroadcast
            scheduleNoStreamWatchdog()

        case .requestConnectedBroadcast:
            dlog("[AIDEX] NO-STREAM: Stage 1 (REQUEST_CONNECTED_BROADCAST) — sending 0x11 broadcast probe")
            noStreamRecoveryStage = .requestHistoryRefresh
            requestConnectedBroadcast()
            scheduleNoStreamWatchdog()

        case .requestHistoryRefresh:
            dlog("[AIDEX] NO-STREAM: Stage 2 (REQUEST_HISTORY_REFRESH) — requesting bounded history range")
            noStreamRecoveryStage = .refreshLiveCccds
            sendGetHistoryRange()
            scheduleNoStreamWatchdog()

        case .refreshLiveCccds:
            dlog("[AIDEX] NO-STREAM: Stage 3 (REFRESH_LIVE_CCCDS) — re-subscribing F003 CCCD")
            if let f003 = charF003, let peripheral = peripheral,
               let descriptor = f003.descriptors?.first(where: { $0.uuid == CBUUID(string: "2902") })
            {
                peripheral.writeValue(Data([0x01, 0x00]), for: descriptor)
                dlog("[AIDEX] NO-STREAM: re-subscribed F003 CCCD")
            }
            noStreamRecoveryStage = .reconnect
            scheduleNoStreamWatchdog()

        case .reconnect:
            setupDisconnectCount += 1
            if setupDisconnectCount >= Self.broadcastFallbackThreshold {
                dlog(
                    "[AIDEX] NO-STREAM: Stage 4 — threshold reached (\(setupDisconnectCount)/\(Self.broadcastFallbackThreshold)), enabling broadcast fallback mode"
                )
                broadcastFallbackActive = true
                noStreamRecoveryStage = .keepWaiting
                scheduleNoStreamWatchdog()
                return
            }
            dlog(
                "[AIDEX] NO-STREAM: Stage 4 (RECONNECT) — setup disconnects \(setupDisconnectCount)/\(Self.broadcastFallbackThreshold), force-disconnecting"
            )
            if let peripheral = peripheral, let cm = centralManager {
                cm.cancelPeripheralConnection(peripheral)
            }
        }
    }

    // MARK: - Private: Sensor Info Emission

    /// Emit a SensorInfo to register this sensor with the repository.
    /// Called once when transitioning to streaming state.
    ///
    /// Start date priority:
    ///   1. sensorStartDate (from 2AAA CGM Session Start Time characteristic)
    ///   2. sensorActivationDate (from GET_DEVICE_INFO F002 command response)
    ///   3. Persisted start date from a previous session (via lookupPersistedSensor)
    ///   4. Date() as last resort (unverified)
    private func emitSensorInfo() {
        // Try to get persisted start date from previous sessions
        var startDate: Date
        var verified: Bool
        if let known = sensorStartDate {
            startDate = known
            verified = true
            dlog("[AIDEX] emitSensorInfo: using known sensorStartDate (2AAA)=\(known)")
        } else if let activation = sensorActivationDate {
            startDate = activation
            verified = true
            dlog("[AIDEX] emitSensorInfo: using sensorActivationDate (GET_DEVICE_INFO)=\(activation)")
        } else if let persisted = lookupPersistedSensor?(sensorSerial) {
            startDate = persisted.startDate
            verified = persisted.startDateVerified
            sensorStartDate = startDate // Cache for this session
            dlog("[AIDEX] emitSensorInfo: using persisted startDate=\(startDate) for serial=\(sensorSerial)")
        } else {
            startDate = Date()
            verified = false
            sensorStartDate = startDate
            dlog(
                "[AIDEX] emitSensorInfo: no persisted sensor found for serial=\(sensorSerial), using Date() = \(startDate) (UNVERIFIED)"
            )
        }

        // Determine sensor status — use .warmingUp if we're still in the warmup window
        let sensorStatus: SensorStatus
        if let warmupEnd = warmupEndTime, Date() < warmupEnd {
            sensorStatus = .warmingUp
            let remaining = warmupEnd.timeIntervalSinceNow
            dlog("[AIDEX] emitSensorInfo: sensor is warming up (\(Int(remaining))s remaining)")
        } else {
            sensorStatus = .active
        }

        let info = SensorInfo(
            serial: sensorSerial,
            type: .aidex,
            status: sensorStatus,
            startDate: startDate,
            batteryLevel: batteryLevel,
            startDateVerified: verified
        )
        dlog(
            "[AIDEX] Emitting SensorInfo: serial=\(sensorSerial), status=\(sensorStatus), startDate=\(startDate), battery=\(batteryLevel.map { "\($0)%" } ?? "nil")"
        )
        dlog("[AIDEX] onSensorInfo callback is \(onSensorInfo != nil ? "SET" : "NIL")")
        onSensorInfo?(info)
    }

    // MARK: - Private: F003 Data Handling

    private func handleF003Notification(_ data: Data) {
        framesReceived += 1

        dlog("[AIDEX] F003 #\(framesReceived): \(data.count) bytes: \(AiDexParser.hexString(data))")

        if data.count >= 17 {
            // Try AES-128-CFB decryption with vendor session key + SN-derived IV
            dlog("[AIDEX] F003 #\(framesReceived): Attempting vendor decrypt (sessionKey=\(vendorSessionKey != nil))")
            if let result = decryptF003Data(data) {
                deliverGlucoseReading(
                    glucoseMgDl: result.glucoseMgDl,
                    rawI1: result.i1,
                    rawI2: result.i2,
                    offsetMinutes: result.offsetMinutes,
                    source: "vendorKey"
                )
                return
            }

            // Vendor decrypt failed or session key not yet available.
            // Log the encrypted frame for diagnostics — we can't decode without the session key.
            dlog("[AIDEX] F003 #\(framesReceived): Cannot decode without vendor session key. Raw: \(AiDexParser.hexString(data))")
            return
        }

        // Non-17-byte frames: 5-byte status frames and other sizes
        let frameType = AiDexParser.classifyFrame(data)

        switch frameType {
        case .data:
            dlog("[AIDEX] F003: 17-byte frame reached non-17 path unexpectedly")
            handleF003DataFrame(data)
        case .status:
            handleF003StatusFrame(data)
        case .unknown:
            dlog("[AIDEX] F003 unknown frame length \(data.count): \(AiDexParser.hexString(data))")
        }
    }

    /// Deliver a glucose reading from any parse path (Layer A, vendor payload, etc.)
    ///
    /// F003 byte[6] is the factory-CALIBRATED glucose value (matches broadcast & official app).
    /// This is the "auto" value. rawI1/rawI2 are the electrochemical ADC channels extracted
    /// from F003 bytes[8-9] and [10-11] (u16 LE / 100).
    ///
    /// Android's selectVendorRawLane() uses i1 only: rawMgDl = i1 * 10.
    /// We follow the same convention for rawValue (the chart-displayable raw).
    private func deliverGlucoseReading(
        glucoseMgDl: Float,
        rawI1: Float,
        rawI2: Float,
        offsetMinutes: Int,
        source: String
    ) {
        dataFramesReceived += 1

        let wasAlreadyStreaming = hasReceivedFirstDataFrame

        // Emit sensor info on first data frame (even during warmup)
        if !hasReceivedFirstDataFrame {
            hasReceivedFirstDataFrame = true
            phase = .streaming
            cancelHandshakeWatchdog()
            noStreamRecoveryStage = .keepWaiting
            setupDisconnectCount = 0
            broadcastFallbackActive = false
            scheduleNoStreamWatchdog()
            consecutiveErrors = 0
            dlog("[AIDEX] ===== STREAMING STARTED! First glucose: \(glucoseMgDl) mg/dL (source: \(source)) =====")
            emitSensorInfo()
        }

        lastDataFrameTime = Date()
        consecutiveErrors = 0

        // glucose=0 is a sentinel meaning "no valid data" (warmup or dead sensor).
        // Log the raw ADC values (which ARE valid during warmup) but don't deliver
        // auto=0 to chart/alerts — it would show as a spike at 0 and trigger low alerts.
        if glucoseMgDl == 0 {
            let rawValue = rawI1 > 0 ? rawI1 * 10.0 : 0
            let sensorGlucose = rawI1 > 0 ? rawI1 * 18.0182 : 0
            dlog(
                "[AIDEX] glucose=0 (no cal data): rawI1=\(String(format: "%.2f", rawI1)) rawI2=\(String(format: "%.2f", rawI2)) rawValue=\(String(format: "%.1f", rawValue)) sensorGlucose=\(String(format: "%.1f", sensorGlucose)) (source=\(source))"
            )
            return
        }

        // First valid glucose > 0 — warmup is complete
        if warmupEndTime != nil {
            dlog("[AIDEX] ===== WARMUP COMPLETE — first valid glucose: \(glucoseMgDl) mg/dL =====")
            warmupEndTime = nil
            emitSensorInfo() // Re-emit with .active status
        }

        let autoValue = glucoseMgDl

        // Compute rawValue from i1, matching Android's selectVendorRawLane:
        // raw = i1 * 10, capped at 500 mg/dL.
        // If no i1 data, rawValue = 0 (meaning "no raw data for this reading").
        let rawValue: Float
        if rawI1 > 0, rawI1.isFinite {
            rawValue = min(rawI1 * 10.0, 500.0)
        } else {
            rawValue = 0 // No i1 data — mark as unavailable
        }

        // sensorGlucose = pre-calibration glucose estimate for live readings.
        // For live F003 data we don't have the brief (pre-calibration) glucose directly.
        // Use the estimated calibration delta from history if available:
        //   sensorGlucose = autoValue + delta  (delta = brief(i1×18) - raw(calibrated), typically small negative)
        let sensorGlucose: Float
        if hasCalibrationDelta {
            sensorGlucose = autoValue + estimatedCalibrationDelta
        } else {
            sensorGlucose = 0 // No calibration delta available yet
        }

        dlog(
            "[AIDEX] Delivering glucose: auto=\(autoValue) rawValue=\(String(format: "%.1f", rawValue)) i1=\(String(format: "%.2f", rawI1)) i2=\(String(format: "%.2f", rawI2)) sensorGlucose=\(String(format: "%.1f", sensorGlucose)) mg/dL (source=\(source), serial=\(sensorSerial))"
        )

        let timestamp: Date?
        if let start = sensorStartDate {
            timestamp = AiDexReadingGuard.sensorTimestamp(
                startTimeMs: Int64(start.timeIntervalSince1970 * 1000),
                offsetMinutes: offsetMinutes,
                now: Date()
            )
        } else {
            timestamp = nil
        }

        onGlucoseReading?(GlucoseSample(
            timestamp: timestamp,
            valueMgDl: autoValue,
            rawValue: rawValue,
            rawI1: rawI1,
            rawI2: rawI2,
            sensorGlucose: sensorGlucose,
            sensorSerial: sensorSerial
        ))
        if wasAlreadyStreaming { scheduleNoStreamWatchdog() }
    }

    private struct F003DecryptResult {
        let glucoseMgDl: Float
        let i1: Float // ADC channel 1 (u16 LE / 100)
        let i2: Float // ADC channel 2 (u16 LE / 100)
        let offsetMinutes: Int // minutes since sensor start, from bytes[4-5]
    }

    /// Decrypt an F003 data frame using the vendor session key + SN-derived IV.
    ///
    /// Returns the glucose value + i1/i2 raw channels if decryption succeeds, nil otherwise.
    ///
    /// Vendor-decrypted F003 format (17 bytes):
    ///   Byte[0]:    message type (0x01 = instant glucose, 0x04 = status/heartbeat)
    ///   Byte[1-2]:  flags/sub-type
    ///   Byte[3]:    counter/sequence
    ///   Byte[4-5]:  time offset in minutes from sensor start (little-endian)
    ///   Byte[6-7]:  packed glucose (LE, & 0x03FF = 10-bit glucose mg/dL)
    ///   Byte[8-9]:  i1 raw ADC channel (u16 LE / 100)
    ///   Byte[10-11]: i2 raw ADC channel (u16 LE / 100)
    ///   Byte[12-16]: vc, calIndex, CRC etc.
    ///
    /// Verified against HCI trace (sensor <sensor SN>, 3 connections, 18 frames).
    private func decryptF003Data(_ encryptedData: Data) -> F003DecryptResult? {
        guard let sessionKey = vendorSessionKey, let snIV = vendorSNDerivedIV else {
            dlog("[AIDEX-DEC] Cannot decrypt F003: no session key or SN-derived IV")
            return nil
        }

        let iv = Data(snIV)

        // Decrypt full 17 bytes with skip=0 (vendor format has no skip byte)
        guard let decrypted = AiDexCryptoEngine.decryptCFB(
            data: encryptedData,
            iv: iv,
            key: sessionKey
        ) else {
            dlog("[AIDEX-DEC] Vendor session key: AES-CFB decrypt returned nil")
            return nil
        }

        dlog("[AIDEX-DEC] Vendor decrypt (\(decrypted.count) bytes): \(AiDexParser.hexString(decrypted))")

        // Check message type — byte[0]
        let messageType = decrypted[0]
        if messageType == 0x04 {
            // 5-byte status/heartbeat frame (type 0x04) — not glucose data.
            if decrypted.count >= 5 {
                let statusVal = Int8(bitPattern: decrypted[1])
                let subType = decrypted[2]
                dlog(
                    "[AIDEX-DEC] Vendor decrypt: status heartbeat (type=0x04, status=\(statusVal), subType=0x\(String(subType, radix: 16, uppercase: true)), payload=\(AiDexParser.hexString(decrypted.suffix(from: 3))))"
                )
            } else {
                dlog("[AIDEX-DEC] Vendor decrypt: status frame (type=0x04, \(decrypted.count) bytes)")
            }
            return nil
        }

        guard AiDexOpcode.allLiveOpcodes.contains(messageType) else {
            dlog(
                "[AIDEX-DEC] Vendor decrypt: unknown message type 0x\(String(messageType, radix: 16, uppercase: true)), ignoring"
            )
            return nil
        }

        // Type 0x01 = instant glucose reading (17 bytes expected)
        guard decrypted.count == AiDexFrame.dataFrameLength else {
            dlog("[AIDEX-DEC] Vendor decrypt: unexpected length \(decrypted.count), need \(AiDexFrame.dataFrameLength)")
            return nil
        }

        // A bit-corrupted frame must never reach the loop as a valid reading.
        guard AiDexParser.isValidDataFrameCRC(decrypted) else {
            dlog("[AIDEX-DEC] Vendor decrypt: CRC-16 mismatch, dropping frame")
            return nil
        }

        // Extract glucose from bytes[6-7] (packed 10-bit LE, & 0x03FF)
        // Same as AiDexProtocol.parseDataFrame: glucosePacked = u16le([6..7]) & 0x03FF
        let glucosePacked = UInt16(decrypted[6]) | (UInt16(decrypted[7]) << 8)
        let glucose10bit = glucosePacked & AiDexFrame.glucoseMask
        guard AiDexParser.isUsableGlucose(raw: glucose10bit, opcode: messageType) else {
            dlog("[AIDEX-DEC] Vendor decrypt: sentinel or out-of-range glucose \(glucose10bit), dropping")
            return nil
        }
        let glucoseMgDl = AiDexParser.scaledGlucose(raw: glucose10bit, opcode: messageType)

        // Extract i1 from bytes[8-9] (u16 LE / 100)
        let i1Raw = UInt16(decrypted[8]) | (UInt16(decrypted[9]) << 8)
        let i1 = Float(i1Raw) / 100.0

        // Extract i2 from bytes[10-11] (u16 LE / 100)
        let i2Raw = UInt16(decrypted[10]) | (UInt16(decrypted[11]) << 8)
        let i2 = Float(i2Raw) / 100.0

        // Extract time offset from bytes[4-5] (little-endian, minutes)
        let timeOffset = UInt16(decrypted[4]) | (UInt16(decrypted[5]) << 8)

        if glucose10bit == 0 {
            dlog(
                "[AIDEX-DEC] Vendor decrypt: glucose=0 (warmup/no data), i1=\(String(format: "%.2f", i1)) i2=\(String(format: "%.2f", i2)) rawValue=\(String(format: "%.1f", i1 * 10)) sensorGlucose=\(String(format: "%.1f", i1 * 18.0182)) timeOffset=\(timeOffset)min"
            )
        } else {
            dlog(
                "[AIDEX-DEC] >>> VENDOR SESSION KEY GLUCOSE: \(glucoseMgDl) mg/dL, i1=\(String(format: "%.2f", i1)), i2=\(String(format: "%.2f", i2)), timeOffset=\(timeOffset)min <<<"
            )
        }

        return F003DecryptResult(
            glucoseMgDl: glucoseMgDl,
            i1: i1,
            i2: i2,
            offsetMinutes: Int(timeOffset)
        )
    }

    private func handleF003DataFrame(_ data: Data) {
        dataFramesReceived += 1

        guard let frame = AiDexParser.parseDataFrame(data) else {
            logger.warning("Failed to parse F003 data frame: \(AiDexParser.hexString(data))")
            return
        }

        let wasAlreadyStreaming = hasReceivedFirstDataFrame

        // Transition to streaming on first data frame
        if !hasReceivedFirstDataFrame {
            hasReceivedFirstDataFrame = true
            phase = .streaming
            cancelHandshakeWatchdog()
            noStreamRecoveryStage = .keepWaiting
            setupDisconnectCount = 0
            broadcastFallbackActive = false
            scheduleNoStreamWatchdog()
            consecutiveErrors = 0
            logger
                .info(
                    "AiDex streaming started! First glucose: \(frame.glucoseMgDl) mg/dL (opcode: 0x\(String(frame.opcode, radix: 16, uppercase: true)))"
                )

            // Emit SensorInfo so the repository registers this sensor
            emitSensorInfo()
        }

        lastDataFrameTime = Date()

        if frame.isValid {
            consecutiveErrors = 0
            logger
                .info(
                    "Glucose: \(frame.glucoseMgDl) mg/dL (raw: \(frame.rawGlucosePacked), i1: \(frame.i1), i2: \(frame.i2), op: 0x\(String(frame.opcode, radix: 16, uppercase: true)))"
                )

            // Deliver to callback
            // sensorGlucose = 0 here because this legacy path doesn't have calibration delta info.
            // The vendor-native path uses deliverGlucoseReading() which computes sensorGlucose.
            onGlucoseReading?(GlucoseSample(
                valueMgDl: frame.glucoseMgDl,
                rawValue: Float(frame.rawGlucosePacked & AiDexFrame.glucoseMask),
                rawI1: frame.i1,
                rawI2: frame.i2,
                sensorGlucose: 0,
                sensorSerial: sensorSerial
            ))
            if wasAlreadyStreaming { scheduleNoStreamWatchdog() }
        } else {
            consecutiveErrors += 1
            logger.info("Invalid glucose frame (sentinel or out-of-range): raw=\(frame.rawGlucosePacked)")

            if consecutiveErrors > 10 {
                let count = consecutiveErrors
                logger.warning("Too many consecutive invalid frames (\(count))")
            }
        }
    }

    private func handleF003StatusFrame(_ data: Data) {
        statusFramesReceived += 1

        guard let frame = AiDexParser.parseStatusFrame(data) else { return }

        logger.debug("F003 status frame: \(AiDexParser.hexString(data))")

        // Status frames appear between data frames — they confirm the connection is alive
        // If we're in handshake phase and receiving status frames, data should follow
        if case .handshaking = phase {
            if !hasReceivedFirstDataFrame {
                logger.info("Receiving status frames during handshake — data frames should follow")
            }
        }
    }

    // MARK: - Private: F002 Handling

    private func handleF002Notification(_ data: Data) {
        f002NotificationsReceived += 1
        dlog(
            "[AIDEX] F002 notify #\(f002NotificationsReceived) (\(data.count) bytes): \(AiDexParser.hexString(data)) [awaitingPriming=\(awaitingPrimingRead)]"
        )

        // --- Vendor DELETE_BOND Acknowledgment ---
        // If we sent DELETE_BOND (B4 AF 06), the sensor responds with a short notification
        // (typically B4 AE 28 B5, 4 bytes) and then disconnects (status=19).
        // When we see any F002 notification while vendorDeleteBondSent is true, mark
        // the DELETE_BOND as completed and trigger a full reconnect cycle.
        if vendorDeleteBondSent {
            dlog("[AIDEX] ===== VENDOR DELETE_BOND ACKNOWLEDGED: \(AiDexParser.hexString(data)) =====")
            vendorDeleteBondSent = false
            vendorDeleteBondCompleted = true
            dlog("[AIDEX] Vendor DELETE_BOND completed for '\(sensorSerial)'. Triggering nuclear rebond reconnect...")
            dlog("[AIDEX] Sensor should disconnect shortly (status=19). We'll remove SMP bond and reconnect fresh.")
            // Signal BLEManager to do a nuclear rebond (remove SMP bond + reconnect)
            onNeedVendorDeleteBondReconnect?()
            return
        }

        // Check if this is the priming read response (not a handshake step response)
        if awaitingPrimingRead {
            awaitingPrimingRead = false
            f002PrimingValue = data
            dlog("[AIDEX] F002 priming read response received — NOT counting as handshake step")
            // Start handshake immediately since priming is done
            let gen = connectionGeneration
            DispatchQueue.main.async { [weak self] in
                guard let self = self, self.connectionGeneration == gen else { return }
                // Only start if F001 challenge hasn't been sent yet (timeout may have fired)
                if !self.f001ChallengeSent {
                    dlog("[AIDEX] Priming done before timeout — sending F001 challenge now")
                    self.sendF001Challenge()
                }
            }
        }

        // --- Vendor-Native BOND Data Detection ---
        // When we have a PAIR key and SN-derived IV, try to decrypt any 17-byte F002
        // response as BOND data. The vendor library's `startEncryption()` at 0x59dd4:
        //   1. AES-128-CFB decrypt 17 bytes using PAIR key + SN-derived IV
        //   2. Verify CRC-8/MAXIM(decrypted[0..15]) == decrypted[16]
        //   3. decrypted[0..15] = session key
        if data.count == 17, let pairKey = vendorPairKey, let snIV = vendorSNDerivedIV,
           !vendorBondDecrypted
        {
            dlog("[AIDEX] F002: 17-byte response detected — attempting BOND decryption")
            if let sessionKey = AiDexCryptoEngine.decryptBondData(
                bondData: data, pairKey: pairKey, iv: snIV
            ) {
                vendorSessionKey = sessionKey
                vendorBondDecrypted = true
                awaitingBondRead = false
                AiDexPairKeyVault.saveValidated(stateStore, serial: sensorSerial, key: pairKey)
                dlog("[AIDEX] ===== VENDOR BOND DECRYPTED! Session key: \(AiDexParser.hexString(Data(sessionKey))) =====")
                dlog("[AIDEX] Vendor-native key exchange complete. Session key will be used for F003 decryption.")

                // Send the post-BOND config command (A3 14 B9) that Android sends after BOND success.
                // This may be necessary to start F003 data streaming.
                sendPostBondConfig()
            } else {
                dlog("[AIDEX] F002: BOND decryption failed (CRC mismatch or decrypt error) — may not be BOND data")
            }
        }

        // --- Post-BOND Command Response Dispatch ---
        // Once we have a session key, F002 notifications may be responses to commands
        // we sent (GET_DEVICE_INFO, GET_START_TIME, history pages, etc.),
        // or unsolicited push notifications (AUTO_UPDATE_CALIBRATION, etc.).
        if vendorBondDecrypted {
            if dispatchF002Response(data) {
                return
            }
        }
    }

    // MARK: - Private: F001 Handling

    private func handleF001Notification(_ data: Data) {
        dlog("[AIDEX] F001 notify (\(data.count) bytes): \(AiDexParser.hexString(data))")

        // --- Vendor-Native PAIR Key Extraction ---
        // If we wrote an SN-derived secret to F001 (vendorSNDerivedIV is set),
        // the F001 notification response is the 16-byte PAIR key.
        // HCI trace shows: F001 write → F001 notify (16 bytes) = PAIR key.
        if data.count == 16, vendorSNDerivedIV != nil, vendorPairKey == nil {
            vendorPairKey = Array(data)
            dlog("[AIDEX] ===== VENDOR PAIR KEY RECEIVED: \(AiDexParser.hexString(data)) =====")

            // Now trigger BOND data acquisition: read F002 multiple times.
            // The vendor library reads F002 3 times after PAIR (getTransInfo, startTime, BOND).
            // One of these reads will return 17 bytes = encrypted BOND data.
            triggerBondDataRead()
        }

        // If we're in authenticating phase, this is the challenge response
        if case .authenticating = phase {
            dlog("[AIDEX] F001 auth response received — proceeding to wait for F003 data")
            startWaitingForData()
        }
    }

    /// Trigger F002 reads to acquire BOND data after PAIR key is received.
    ///
    /// The vendor native library issues 3 F002 reads after PAIR:
    /// - `getTransInfo()` — reads sensor metadata
    /// - `startTime()` — reads sensor start time
    /// - Third read — returns 17-byte encrypted BOND data
    ///
    /// We issue 3 reads at 100ms intervals. The `handleF002Notification()` method
    /// will detect 17-byte responses and attempt BOND decryption.
    private func triggerBondDataRead() {
        guard let peripheral = peripheral, let f002 = charF002 else {
            dlog("[AIDEX] Cannot trigger BOND read: missing peripheral or F002")
            return
        }
        guard f002.properties.contains(.read) else {
            dlog("[AIDEX] Cannot trigger BOND read: F002 does not support read")
            return
        }

        awaitingBondRead = true
        let gen = connectionGeneration
        dlog("[AIDEX] Triggering 3 F002 reads for BOND data acquisition...")

        for i in 0 ..< 3 {
            DispatchQueue.main.asyncAfter(deadline: .now() + Double(i) * 0.15) { [weak self] in
                guard let self = self, self.connectionGeneration == gen else { return }
                guard let peripheral = self.peripheral, let f002 = self.charF002 else { return }
                // Stop reading if BOND already decrypted
                guard !self.vendorBondDecrypted else { return }
                peripheral.readValue(for: f002)
                dlog("[AIDEX] BOND F002 read \(i + 1)/3")
            }
        }
    }

    /// Send the post-BOND config command to F002.
    ///
    /// The plaintext command is `10 C1 F3` (constant across all connections, verified by
    /// decrypting 3 different connection's post-BOND writes from the Android HCI trace).
    /// This must be encrypted with the session key + SN-derived IV before sending.
    ///
    /// This command may configure the sensor to start F003 data streaming.
    /// It's the last command before the sensor begins sending encrypted glucose data.
    private func sendPostBondConfig() {
        guard let peripheral = peripheral, let f002 = charF002 else {
            dlog("[AIDEX] Cannot send post-BOND config: no peripheral or F002")
            return
        }

        // Plaintext: 10 C1 F3 (verified constant across 3 connections of sensor <sensor SN>)
        let plaintext = Data([0x10, 0xC1, 0xF3])

        // Encrypt with session key + SN-derived IV
        guard let sessionKey = vendorSessionKey, let snIV = vendorSNDerivedIV else {
            dlog("[AIDEX] Post-BOND config: FAILED — no session key (encryption required)")
            return
        }
        guard let configCmd = AiDexCryptoEngine.encryptCFB(
            data: plaintext,
            iv: Data(snIV),
            key: sessionKey
        ) else {
            dlog("[AIDEX] Post-BOND config: FAILED — CFB encryption failed")
            return
        }
        dlog(
            "[AIDEX] Post-BOND config encrypted: plaintext=\(AiDexParser.hexString(plaintext)) → ciphertext=\(AiDexParser.hexString(configCmd))"
        )

        let writeType: CBCharacteristicWriteType = f002.properties.contains(.write) ? .withResponse : .withoutResponse
        peripheral.writeValue(configCmd, for: f002, type: writeType)
        dlog(
            "[AIDEX] ===== POST-BOND CONFIG SENT: \(AiDexParser.hexString(configCmd)) (writeType=\(writeType == .withResponse ? "withResponse" : "withoutResponse")) ====="
        )
        dlog("[AIDEX] Vendor key exchange complete. Waiting for F003 glucose data with session key decryption...")

        // Transition to data-waiting state
        startWaitingForData()

        // After POST_BOND_CONFIG succeeds, proceed with the post-bond command sequence.
        // This mirrors the Android HCI trace connection sequence:
        //   POST_BOND_CONFIG → GET_DEVICE_INFO → SET_CONFIG_35 → SET_CONFIG_34 →
        //   GET_START_TIME → GET_HISTORY_RANGE → [GET_HISTORIES / GET_HISTORIES_RAW pages]
        sendPostBondCommandSequence()
    }

    // MARK: - Private: F002 Encrypted Command Infrastructure

    /// Queue of pending F002 commands awaiting responses.
    /// Each entry is (plaintext: Data, label: String, handler: (Data) -> Void).
    private var f002CommandQueue: [(plaintext: Data, label: String, handler: ((Data) -> Void)?, timeoutItem: DispatchWorkItem?)] =
        []

    /// Whether we're currently waiting for an F002 command response.
    private var f002CommandInFlight = false

    /// Timeout for F002 command responses (seconds).
    private static let f002CommandTimeout: TimeInterval = 10.0
    static let historyPageTimeout: TimeInterval = 25.0

    /// Send an encrypted F002 command and register a response handler.
    ///
    /// All F002 commands post-BOND are encrypted with session key + SN-derived IV
    /// using AES-128-CFB. The plaintext includes the CRC-16/CCITT-FALSE trailer.
    ///
    /// - Parameters:
    ///   - plaintext: Complete command bytes including CRC-16 trailer (from `AiDexCRC16.makeCommand`)
    ///   - label: Human-readable label for logging (e.g., "GET_DEVICE_INFO")
    ///   - handler: Optional callback invoked with the decrypted response payload
    /// - Returns: true if the command was sent, false if encryption is unavailable
    @discardableResult func sendEncryptedF002Command(
        _ plaintext: Data,
        label: String,
        timeout: TimeInterval = f002CommandTimeout,
        handler: ((Data) -> Void)? = nil
    ) -> Bool {
        guard let peripheral = peripheral, let f002 = charF002 else {
            dlog("[AIDEX] Cannot send \(label): no peripheral or F002")
            return false
        }

        // Require session key — never send commands as plaintext
        guard let sessionKey = vendorSessionKey, let snIV = vendorSNDerivedIV else {
            dlog("[AIDEX] Cannot send \(label): no session key (encryption required)")
            return false
        }

        guard let encrypted = AiDexCryptoEngine.encryptCFB(
            data: plaintext,
            iv: Data(snIV),
            key: sessionKey
        ) else {
            dlog("[AIDEX] Cannot send \(label): CFB encryption failed")
            return false
        }

        dlog(
            "[AIDEX] F002 \(label): plaintext=\(AiDexParser.hexString(plaintext)) → ciphertext=\(AiDexParser.hexString(encrypted))"
        )

        let writeType: CBCharacteristicWriteType = f002.properties.contains(.write) ? .withResponse : .withoutResponse
        peripheral.writeValue(encrypted, for: f002, type: writeType)
        dlog(
            "[AIDEX] F002 \(label) SENT (\(encrypted.count) bytes, writeType=\(writeType == .withResponse ? "withResponse" : "withoutResponse"))"
        )

        // Register response handler with timeout
        if let handler = handler {
            let gen = connectionGeneration
            let timeoutItem = DispatchWorkItem { [weak self] in
                guard let self = self, self.connectionGeneration == gen else { return }
                // Find and remove the timed-out entry
                if let idx = self.f002CommandQueue.firstIndex(where: { $0.plaintext[0] == plaintext[0] && $0.label == label }) {
                    let entry = self.f002CommandQueue.remove(at: idx)
                    self.f002CommandInFlight = !self.f002CommandQueue.isEmpty
                    dlog("[AIDEX] F002 \(entry.label) TIMED OUT after \(Int(timeout))s")
                    // Deliver a synthetic empty response so the handler knows it failed
                    // (handlers check data.count and status byte)
                    entry.handler?(Data())
                }
            }
            f002CommandQueue.append((plaintext: plaintext, label: label, handler: handler, timeoutItem: timeoutItem))
            f002CommandInFlight = true
            DispatchQueue.main.asyncAfter(deadline: .now() + timeout, execute: timeoutItem)
        }

        return true
    }

    /// Decrypt an F002 response notification and dispatch to the registered handler.
    ///
    /// Called from `handleF002Notification` for command responses (echo_opcode + 0x01 + payload + CRC).
    /// Returns true if the response was consumed by a queued command handler.
    private func dispatchF002Response(_ encryptedData: Data) -> Bool {
        // Decrypt the response
        let decrypted: Data
        if let sessionKey = vendorSessionKey, let snIV = vendorSNDerivedIV {
            if let dec = AiDexCryptoEngine.decryptCFB(
                data: encryptedData,
                iv: Data(snIV),
                key: sessionKey
            ) {
                decrypted = dec
            } else {
                dlog("[AIDEX] F002 response decrypt failed (\(encryptedData.count) bytes)")
                return false
            }
        } else {
            dlog("[AIDEX] F002 response: no session key for decryption")
            decrypted = encryptedData
        }

        dlog("[AIDEX] F002 response decrypted (\(decrypted.count) bytes): \(AiDexParser.hexString(decrypted))")

        // Data responses must have a valid CRC-16 trailer; ACK-only responses do not.
        guard AiDexF002Policy.canDispatch(decrypted) else {
            dlog("[AIDEX] F002 data response CRC-16 INVALID — dropping")
            return false
        }

        // Try to match to queued command by echo opcode
        if !f002CommandQueue.isEmpty, decrypted.count >= 2 {
            let echoOpcode = decrypted[0]
            let statusByte = decrypted[1] // Should be 0x01 for success

            // Find matching command in queue
            if let idx = f002CommandQueue.firstIndex(where: { $0.plaintext[0] == echoOpcode }) {
                let entry = f002CommandQueue.remove(at: idx)
                entry.timeoutItem?.cancel()
                f002CommandInFlight = !f002CommandQueue.isEmpty

                if statusByte == 0x01 {
                    dlog("[AIDEX] F002 \(entry.label) response: SUCCESS (\(decrypted.count) bytes)")
                } else {
                    dlog(
                        "[AIDEX] F002 \(entry.label) response: status=0x\(String(statusByte, radix: 16)) (\(decrypted.count) bytes)"
                    )
                }

                // Strip echo opcode + status byte, pass payload to handler
                entry.handler?(decrypted)
                return true
            }
        }

        // --- Unsolicited Push Notifications ---
        // AUTO_UPDATE_CALIBRATION: sensor pushes calibration data without a request.
        // The wire opcode is unknown (not captured in HCI traces), so we try to detect
        // it by checking if the decrypted data looks like a calibration payload:
        // valid CRC, size >= 12 (opcode + status + startIndex_u16 + at least 1x8-byte record),
        // and the echoOpcode doesn't match any known command we'd send.
        if decrypted.count >= 12, AiDexCRC16.validateResponse(decrypted) {
            let echoOpcode = decrypted[0]
            let knownCommandOpcodes: Set<UInt8> = [
                AiDexF002Opcode.postBondConfig, AiDexF002Opcode.getStartTime,
                AiDexF002Opcode.setNewSensor, AiDexF002Opcode.getDeviceInfo,
                AiDexF002Opcode.getHistoryRange, AiDexF002Opcode.getHistoriesRaw,
                AiDexF002Opcode.getHistories, AiDexF002Opcode.setCalibration,
                AiDexF002Opcode.getCalibrationRange, AiDexF002Opcode.getCalibration,
                AiDexF002Opcode.setConfig34, AiDexF002Opcode.setConfig35,
                AiDexF002Opcode.reset, AiDexF002Opcode.shelfMode,
                AiDexF002Opcode.deleteBond, AiDexF002Opcode.clearStorage
            ]
            if !knownCommandOpcodes.contains(echoOpcode) {
                // Could be AUTO_UPDATE_CALIBRATION — try to parse as calibration data
                dlog("[AIDEX] Unsolicited F002 push (opcode=0x\(String(echoOpcode, radix: 16))): attempting calibration parse")
                handleAutoUpdateCalibration(decrypted)
                return true
            }
        }

        return false
    }

    // MARK: - F002 Response Parsers

    /// Sensor activation date parsed from GET_DEVICE_INFO response.
    var sensorActivationDate: Date?

    /// Sensor start time offset (minutes) from GET_START_TIME response.
    var sensorCurrentOffset: UInt16?

    /// Guard: only attempt auto-activation once per connection cycle (matching Android vendorNewSensorAttempted).
    var newSensorAttempted: Bool = false

    /// End of warmup period after sensor activation. During warmup (typically 7 minutes,
    /// matching JugglucoNG's WARMUP_DURATION_MS = 7 * 60_000).
    /// Glucose readings are noisy/zero and should not be delivered to the UI.
    var warmupEndTime: Date?

    /// History range from GET_HISTORY_RANGE response.
    var historyBriefStart: UInt16?
    var historyRawStart: UInt16?
    var historyNewest: UInt16?
    /// Brief (0x24) fetch start computed by computeHistoryFetchPlan; stored so handleHistoriesRawResponse can start the brief fetch.
    var historyBriefFetchStart: UInt16?

    /// Stored brief and raw history entries.
    /// Brief (0x24 GET_HISTORIES): 5-byte entries with raw ADC data (i1/i2/vc).
    ///   The wire format is NOT the same as the Android Kotlin parser sees — the Android native
    ///   library (`libblecomm-lib.so`) converts 5-byte wire entries to 2-byte glucose+flags before
    ///   passing to Kotlin. Our iOS code parses the wire format directly.
    ///   sensorGlucose = i1 * 10, matching Android's selectVendorRawLane().
    /// Raw (0x23 GET_HISTORIES_RAW): 2-byte entries, 10-bit packed mg/dL — factory-calibrated glucose
    var briefHistoryEntries: [(offset: UInt16, sensorGlucoseMgDl: Float, rawI1: Float, rawI2: Float)] = []
    var rawHistoryEntries: [(offset: UInt16, calibratedGlucoseMgDl: Float)] = []

    /// Pagination state for full history fetch.
    var historyBriefFetchComplete: Bool = false
    var historyRawFetchComplete: Bool = false
    var historyPageRetryCount: Int = 0
    /// True while a full history download (range → raw pages → brief pages → route) is in flight.
    /// Used by the no-stream watchdog to hold at KEEP_WAITING instead of escalating mid-paging.
    var historyDownloadActive: Bool = false

    /// Estimated factory calibration delta (brief - raw) from recent history data.
    /// Applied to live F003 readings to estimate a calibrated value.
    /// Computed from the most recent history entries where both brief and raw exist.
    var estimatedCalibrationDelta: Float = 0.0
    /// Whether we have a valid calibration delta from history data.
    var hasCalibrationDelta: Bool = false

    // MARK: Calibration State (Hardware)

    /// Calibration records received from the sensor hardware.
    var calibrationRecords: [AiDexCalibrationRecord] = []
    /// Start index of sensor's calibration record range.
    var calibrationRangeStart: UInt16 = 0
    /// Newest index of sensor's calibration record range.
    var calibrationNewestIndex: UInt16 = 0
    /// Whether we're currently downloading calibration records.
    var calibrationDownloading: Bool = false

    /// Callback for calibration records received from the sensor.
    /// Called when calibration records are parsed (from GET_CALIBRATION or AUTO_UPDATE_CALIBRATION).
    public var onCalibrationRecords: (([AiDexCalibrationRecord], String) -> Void)?

    /// Callback for calibration result (success/failure) from SET_CALIBRATION.
    /// Parameter: true if sensor accepted, false if rejected or timed out.
    public var onCalibrationResult: ((Bool, String) -> Void)?

    /// Parse GET_DEVICE_INFO (0x21) response.
    ///
    /// Format: `[0x21, 0x01, year_u16LE, month, day, hour, minute, second, b9, b10, CRC16_u16LE]`
    /// Total: 13 bytes
    func handleStartupInfoResponse(_ data: Data) {
        guard let info = AiDexParser.parseStartupDeviceInfo(frame: data) else {
            dlog("[AIDEX] STARTUP_DEVICE_INFO: unparseable response")
            return
        }
        startupInfo = info
        stateStore.setInteger(info.wearDays, forKey: "aidex_remembered_wear_days_\(AiDexSerialCrypto.stripPrefix(sensorSerial))")
        stateStore.setString(info.modelName, forKey: "aidex_model_name_\(AiDexSerialCrypto.stripPrefix(sensorSerial))")
        stateStore.commit()
        dlog(
            "[AIDEX] STARTUP_DEVICE_INFO: model=\(info.modelName) fw=\(info.firmwareVersion) hw=\(info.hardwareVersion) wearDays=\(info.wearDays)"
        )
    }

    func handleDeviceInfoResponse(_ data: Data) {
        guard data.count >= 11 else {
            dlog("[AIDEX] GET_DEVICE_INFO response too short: \(data.count) bytes")
            return
        }

        let year = UInt16(data[2]) | (UInt16(data[3]) << 8)
        let month = data[4]
        let day = data[5]
        let hour = data[6]
        let minute = data[7]
        let second = data[8]

        dlog(
            "[AIDEX] GET_DEVICE_INFO: activation date = \(year)-\(String(format: "%02d", month))-\(String(format: "%02d", day)) \(String(format: "%02d", hour)):\(String(format: "%02d", minute)):\(String(format: "%02d", second))"
        )

        // Construct activation Date
        var components = DateComponents()
        components.year = Int(year)
        components.month = Int(month)
        components.day = Int(day)
        components.hour = Int(hour)
        components.minute = Int(minute)
        components.second = Int(second)
        components.timeZone = TimeZone.current // Sensor uses local time
        if let date = Calendar.current.date(from: components) {
            sensorActivationDate = date
            sensorStartDate = date // Also update sensorStartDate for emitSensorInfo
            dlog("[AIDEX] Sensor activation date: \(date)")

            // If we're already streaming (F003 data arrived before GET_DEVICE_INFO completed),
            // re-emit sensor info with the correct verified activation date.
            // This upserts the existing sensor record with the real start date.
            if hasReceivedFirstDataFrame {
                dlog("[AIDEX] Already streaming — re-emitting SensorInfo with verified activation date")
                let info = SensorInfo(
                    serial: sensorSerial,
                    type: .aidex,
                    status: .active,
                    startDate: date,
                    batteryLevel: batteryLevel,
                    startDateVerified: true
                )
                onSensorInfo?(info)
            }
        }

        if data.count >= 11 {
            dlog("[AIDEX] GET_DEVICE_INFO extra bytes: b9=0x\(String(data[9], radix: 16)), b10=0x\(String(data[10], radix: 16))")
        }
    }

    /// Parse a 0x11 response for embedded broadcast glucose and deliver it as a
    /// supplementary reading. Returns true if a valid reading was delivered.
    /// Has NO side effects on hasReceivedFirstDataFrame, activation, or the history chain.
    /// - Parameter bridge: when true (no-stream recovery / broadcast-fallback path), allow
    ///   delivering a connected-0x11 sample as a temporary bridge even after live F003 has been
    ///   seen — but only while live data is stale, so a healthy live stream is never overridden by
    ///   an older broadcast sample. Mirrors JugglucoNG treating connected 0x11 as a live-stall bridge.
    @discardableResult private func deliverBroadcastIfPresent(_ data: Data, bridge: Bool = false) -> Bool {
        dlog("[AIDEX] BROADCAST-PROBE: 0x11 full payload: \(AiDexParser.hexString(data))")
        guard let sample = AiDexParser.parseConnectedBroadcast(data) else { return false }
        if hasReceivedFirstDataFrame {
            let stale = lastDataFrameTime.map { Date().timeIntervalSince($0) >= Self.noStreamWatchdogBaseMs } ?? true
            guard bridge, stale else {
                dlog("[AIDEX] BROADCAST: ignoring (live F003 active, bridge=\(bridge), stale=\(stale))")
                return false
            }
        }
        let g = Float(sample.glucoseMgDl)
        dlog(
            "[AIDEX] BROADCAST \(bridge ? "bridge" : "fallback") glucose: \(sample.glucoseMgDl) mg/dL (offset \(sample.offsetMin)min, trend \(sample.trend))"
        )
        onGlucoseReading?(GlucoseSample(
            valueMgDl: g,
            rawValue: g,
            rawI1: 0,
            rawI2: 0,
            sensorGlucose: 0,
            sensorSerial: sensorSerial
        ))
        return true
    }

    /// Parse GET_START_TIME (0x11) response.
    ///
    /// Wire format: `[0x11, 0x01, currentOffset_u16LE, ...remaining bytes..., CRC16_u16LE]`
    /// Total: 14 bytes. currentOffset = minutes since sensor start.
    ///
    /// NOTE: The Android native lib (`libblecomm-lib.so`) repackages this wire response into an
    /// AidexXDatetimeEntity before passing it to Kotlin. On the wire, bytes[2-3] are a u16 offset,
    /// NOT a year field. The Android Kotlin code that parses [year_lo, year_hi, ...] operates on
    /// already-repacked data, not the raw wire format.
    ///
    /// Detection of unactivated sensor: offset == 0 AND sensorActivationDate is invalid (year < 2020).
    ///
    /// Returns true if sensor is activated, false if needs activation.
    @discardableResult func handleStartTimeResponse(_ data: Data) -> Bool {
        deliverBroadcastIfPresent(data)

        guard data.count >= 4 else {
            dlog("[AIDEX] GET_START_TIME response too short: \(data.count) bytes")
            return true // Don't attempt activation on parse failure
        }

        let currentOffset = UInt16(data[2]) | (UInt16(data[3]) << 8)
        sensorCurrentOffset = currentOffset

        let hours = currentOffset / 60
        let mins = currentOffset % 60
        dlog("[AIDEX] GET_START_TIME: currentOffset = \(currentOffset) minutes (\(hours)h \(mins)m)")

        // Log remaining bytes for analysis
        if data.count > 4 {
            let remaining = data[4 ..< min(data.count, data.count - 2)] // Exclude CRC16
            dlog("[AIDEX] GET_START_TIME: remaining bytes: \(AiDexParser.hexString(Data(remaining)))")
        }

        // Detect unactivated sensor: offset == 0 AND activation date is invalid.
        // GET_DEVICE_INFO (which runs before this) sets sensorActivationDate.
        // If it parsed year=0, the Calendar produces a garbage date (year -1 or similar).
        if currentOffset == 0 {
            let activationDateValid: Bool
            if let actDate = sensorActivationDate {
                let year = Calendar.current.component(.year, from: actDate)
                activationDateValid = year >= 2020 && year <= 2040
            } else {
                activationDateValid = false
            }

            if !activationDateValid {
                dlog("[AIDEX] GET_START_TIME: offset=0 with no valid activation date — sensor NOT activated")
                needsActivation = true
                return false
            } else {
                dlog("[AIDEX] GET_START_TIME: offset=0 but activation date is valid — sensor just started (warmup?)")
            }
        }

        needsActivation = false

        // Calculate sensor start time from activation date
        if let activationDate = sensorActivationDate {
            let elapsed = TimeInterval(currentOffset) * 60.0
            let now = Date()
            let expectedNow = activationDate.addingTimeInterval(elapsed)
            let drift = now.timeIntervalSince(expectedNow)
            dlog(
                "[AIDEX] Sensor start: \(activationDate), elapsed: \(currentOffset)min, clock drift: \(String(format: "%.1f", drift))s"
            )
        }

        return true
    }

    // MARK: - Private: FF31 Vendor Handling

    private func handleFF31Notification(_ data: Data) {
        logger.debug("FF31 vendor notify: \(AiDexParser.hexString(data))")
        // Vendor notifications during activation — log for now
    }

    // MARK: - Private: 2AA7 Standard CGM Measurement Handling

    /// Handle standard Bluetooth CGM Measurement notifications (0x2AA7).
    /// If the sensor sends glucose data via the standard profile (when bonded),
    /// this bypasses the entire F002/F003 custom protocol.
    private func handle2AA7Notification(_ data: Data) {
        dlog("[AIDEX] 2AA7 CGM Measurement (\(data.count) bytes): \(AiDexParser.hexString(data))")

        // Standard CGM Measurement format (Bluetooth SIG):
        //   byte[0]: Size (total size of this record)
        //   byte[1]: Flags
        //   bytes[2..3]: Glucose Concentration (SFLOAT - IEEE 11073)
        //   bytes[4..5]: Time Offset (uint16, minutes from session start)
        //   ... optional fields based on flags
        guard data.count >= 4 else {
            dlog("[AIDEX] 2AA7: Too short for standard CGM format (\(data.count) < 4)")
            return
        }

        let flags = data[1]
        // Parse SFLOAT (IEEE 11073 16-bit float): 4-bit exponent + 12-bit mantissa
        let rawSfloat = UInt16(data[2]) | (UInt16(data[3]) << 8)
        let mantissa = Int16(rawSfloat & 0x0FFF)
        let exponent = Int8(Int16(rawSfloat >> 12) | (rawSfloat & 0x0800 != 0 ? Int16(bitPattern: 0xFFF0) : 0))

        // Special SFLOAT values
        if rawSfloat == 0x07FF || rawSfloat == 0x0800 || rawSfloat == 0x07FE {
            dlog("[AIDEX] 2AA7: Special SFLOAT value (NaN/NRes/+Inf): 0x\(String(rawSfloat, radix: 16, uppercase: true))")
            return
        }

        // Actual value = mantissa * 10^exponent (unit: mg/dL per CGM spec)
        let glucoseMgDl = Float(mantissa) * powf(10.0, Float(exponent))
        dlog(
            "[AIDEX] 2AA7: glucose = \(glucoseMgDl) mg/dL (mantissa=\(mantissa), exp=\(exponent), flags=0x\(String(flags, radix: 16)))"
        )

        if glucoseMgDl >= 20.0, glucoseMgDl <= 600.0 {
            // Valid glucose — deliver it
            dataFramesReceived += 1

            let wasAlreadyStreaming = hasReceivedFirstDataFrame

            if !hasReceivedFirstDataFrame {
                hasReceivedFirstDataFrame = true
                phase = .streaming
                cancelHandshakeWatchdog()
                noStreamRecoveryStage = .keepWaiting
                setupDisconnectCount = 0
                broadcastFallbackActive = false
                scheduleNoStreamWatchdog()
                consecutiveErrors = 0
                dlog("[AIDEX] ===== 2AA7 STREAMING STARTED! First glucose: \(glucoseMgDl) mg/dL =====")
                emitSensorInfo()
            }

            lastDataFrameTime = Date()
            onGlucoseReading?(GlucoseSample(
                valueMgDl: glucoseMgDl,
                rawValue: glucoseMgDl,
                rawI1: 0,
                rawI2: 0,
                sensorGlucose: 0,
                sensorSerial: sensorSerial
            ))
            if wasAlreadyStreaming { scheduleNoStreamWatchdog() }
        } else {
            dlog("[AIDEX] 2AA7: glucose \(glucoseMgDl) mg/dL out of valid range (20-600)")
        }
    }
}

// MARK: - CBPeripheralDelegate

extension AiDexSensorManager: CBPeripheralDelegate {
    public func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        cancelGattOpWatchdog()
        if let error = error {
            dlog("[AIDEX] ERROR: Service discovery failed: \(error.localizedDescription)")
            logger.error("Service discovery failed: \(error.localizedDescription)")
            phase = .error("Service discovery failed: \(error.localizedDescription)")
            onError?("Service discovery failed")
            return
        }

        guard let services = peripheral.services, !services.isEmpty else {
            dlog("[AIDEX] ERROR: No services found on AiDex peripheral")
            logger.error("No services found on AiDex peripheral")
            phase = .error("No services found")
            onError?("No services found")
            return
        }

        phase = .discoveringCharacteristics

        // Log discovered services
        dlog("[AIDEX] Discovered \(services.count) services:")
        for service in services {
            dlog("[AIDEX]   Service: \(service.uuid)")
        }

        // Discover characteristics for all found services
        for service in services {
            peripheral.discoverCharacteristics(nil, for: service)
        }
    }

    public func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        cancelGattOpWatchdog()
        if let error = error {
            dlog("[AIDEX] ERROR: Characteristic discovery failed for \(service.uuid): \(error.localizedDescription)")
            logger.error("Characteristic discovery failed for \(service.uuid): \(error.localizedDescription)")
            return
        }

        guard let characteristics = service.characteristics else { return }

        dlog("[AIDEX] Discovered \(characteristics.count) characteristics for service \(service.uuid):")

        // Map discovered characteristics to our slots
        for char in characteristics {
            switch char.uuid {
            case AiDexUUID.authControl:
                charF001 = char
                dlog("[AIDEX]   F001 (Auth/Control): props=\(char.properties.rawValue)")
            case AiDexUUID.statusHandshake:
                charF002 = char
                dlog("[AIDEX]   F002 (Status/Handshake): props=\(char.properties.rawValue)")
            case AiDexUUID.dataStream:
                charF003 = char
                dlog("[AIDEX]   F003 (Data Stream): props=\(char.properties.rawValue)")
            case AiDexUUID.auxiliaryControl:
                charF005 = char
                dlog("[AIDEX]   F005 (Auxiliary): props=\(char.properties.rawValue)")
            case AiDexUUID.vendorNotify:
                charFF31 = char
                dlog("[AIDEX]   FF31 (Vendor Notify): props=\(char.properties.rawValue)")
            case AiDexUUID.vendorWrite:
                charFF32 = char
                dlog("[AIDEX]   FF32 (Vendor Write): props=\(char.properties.rawValue)")
            case AiDexUUID.cgmMeasurement:
                char2AA7 = char
                dlog("[AIDEX]   2AA7 (CGM Measurement): props=\(char.properties.rawValue)")
            case AiDexUUID.cgmSpecificOps:
                char2AAC = char
                dlog("[AIDEX]   2AAC (CGM Specific Ops): props=\(char.properties.rawValue)")
            case AiDexUUID.cgmFeature:
                char2AA8 = char
                dlog("[AIDEX]   2AA8 (CGM Feature): props=\(char.properties.rawValue)")
            case AiDexUUID.cgmStatus:
                char2AA9 = char
                dlog("[AIDEX]   2AA9 (CGM Status): props=\(char.properties.rawValue)")
            case AiDexUUID.cgmSessionStartTime:
                char2AAA = char
                dlog("[AIDEX]   2AAA (CGM Session Start Time): props=\(char.properties.rawValue)")
            case AiDexUUID.cgmSessionRunTime:
                char2AAB = char
                dlog("[AIDEX]   2AAB (CGM Session Run Time): props=\(char.properties.rawValue)")
            default:
                // Check for Device Information Service and proprietary characteristics
                switch char.uuid {
                case AiDexUUID.manufacturerName:
                    charManufacturerName = char
                    dlog("[AIDEX]   ManufacturerName (2A29): props=\(char.properties.rawValue)")
                case AiDexUUID.modelNumber:
                    charModelNumber = char
                    dlog("[AIDEX]   ModelNumber (2A24): props=\(char.properties.rawValue)")
                case AiDexUUID.serialNumber:
                    charSerialNumber = char
                    dlog("[AIDEX]   SerialNumber (2A25): props=\(char.properties.rawValue)")
                case AiDexUUID.softwareRevision:
                    charSoftwareRevision = char
                    dlog("[AIDEX]   SoftwareRevision (2A28): props=\(char.properties.rawValue)")
                case AiDexUUID.proprietaryReadWrite:
                    charProprietaryRW = char
                    dlog("[AIDEX]   Proprietary R/W (F7BF3564): props=\(char.properties.rawValue)")
                case AiDexUUID.proprietaryWrite:
                    charProprietaryW = char
                    dlog("[AIDEX]   Proprietary W (984227F3): props=\(char.properties.rawValue)")
                default:
                    dlog("[AIDEX]   Other: \(char.uuid) props=\(char.properties.rawValue)")
                }
            }
        }

        // Check if we have the minimum required characteristics (F003 for data)
        if charF003 != nil {
            // Check if all services have been enumerated
            let allDiscovered = peripheral.services?.allSatisfy { service in
                service.characteristics != nil
            } ?? false

            if allDiscovered {
                dlog(
                    "[AIDEX] Characteristic discovery complete. F001=\(charF001 != nil), F002=\(charF002 != nil), F003=\(charF003 != nil), F005=\(charF005 != nil), FF31=\(charFF31 != nil), FF32=\(charFF32 != nil)"
                )
                enableRequiredNotifications()
            }
        }
    }

    public func peripheral(_: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic, error: Error?) {
        if let error = error {
            let nsError = error as NSError
            dlog(
                "[AIDEX] ERROR: Failed to enable notifications for \(characteristic.uuid): \(error.localizedDescription) (domain=\(nsError.domain), code=\(nsError.code))"
            )
            logger.error("Failed to enable notifications for \(characteristic.uuid): \(error.localizedDescription)")

            // Check for insufficientAuthentication (CBATTError code 5) or insufficientEncryption (code 15)
            // This means the sensor requires SMP bonding before CCCD writes succeed.
            // CoreBluetooth should auto-trigger SMP pairing when this happens.
            if nsError.domain == CBATTError.errorDomain {
                let attCode = nsError.code
                if attCode == CBATTError.insufficientAuthentication.rawValue ||
                    attCode == CBATTError.insufficientEncryption.rawValue
                {
                    dlog(
                        "[AIDEX] CCCD write for \(characteristic.uuid) returned auth/encryption error (code=\(attCode)) — SMP bonding should be in progress"
                    )
                    cccdAuthFailSeen = true
                    cccdNeedsRetryAfterBond = true
                    // Don't decrement pending count — we'll retry after bonding
                    return
                }
            }

            pendingNotificationCount = max(0, pendingNotificationCount - 1)
            return
        }

        if characteristic.isNotifying {
            notificationsEnabled.insert(characteristic.uuid)
            dlog("[AIDEX] Notifications enabled for \(characteristic.uuid) (pending=\(pendingNotificationCount - 1))")

            // BONDING DETECTION: If we previously saw CCCD auth failures but this one
            // succeeded, it means CoreBluetooth completed SMP pairing and auto-retried.
            // Trigger the bonding completion handler.
            if cccdAuthFailSeen, !pairingCompleted {
                dlog("[AIDEX] CCCD write succeeded after previous auth fail — SMP bonding completed!")
                handleBondingCompleted()
                return
            }
        }

        pendingNotificationCount = max(0, pendingNotificationCount - 1)

        // When all required notifications are enabled, begin handshake
        if pendingNotificationCount == 0, phase == .enablingNotifications {
            cancelGattOpWatchdog()
            dlog("[AIDEX] All notifications enabled — beginning F002 handshake")

            // Log timing relative to GATT connect for the 8s bonding window
            if let connectTime = gattConnectTime {
                let elapsed = Date().timeIntervalSince(connectTime)
                dlog("[AIDEX] Time since GATT connect: \(String(format: "%.1f", elapsed))s (8s bonding window)")
            }

            // If CCCD writes returned auth errors, CoreBluetooth is already doing SMP.
            // Wait for the auto-retry to succeed before starting handshake.
            if cccdAuthFailSeen {
                dlog(
                    "[AIDEX] CCCD auth fail was seen — SMP bonding likely in progress, waiting for bond to complete before handshake"
                )
                return
            }

            // CCCDs succeeded without auth errors.
            // COLLABORATOR'S STRATEGY: Within 8s of GATT connect, send the B0 key
            // formation command and immediately try to trigger SMP bonding.
            // Only after bonding completes (or times out), run the full handshake.
            if !keyFormationSent {
                sendKeyFormationAndBond()
            } else {
                // Key formation already sent (shouldn't happen on first connect, but handle it)
                beginHandshake()
            }
        }
    }

    /// Collaborator's bonding strategy: send ONLY the B0 key formation command,
    /// then immediately try to trigger SMP bonding. Nothing else before bonding.
    ///
    /// Quote: "Within ~8 seconds of connecting, send the key formation command
    /// and immediately request bonding. If you don't send it within 8s — disconnect.
    /// If you send another command without bonding — disconnect."
    ///
    /// Flow:
    /// 1. If FULLY bonded (pairingState=1 AND isLinkEncrypted=true): skip to handshake
    /// 2. If STALE bond (pairingState=1 BUT encrypted=false): clear bond, then re-pair
    /// 3. If NOT bonded: send B0, then pair
    ///
    /// On Android, startHandshake() checks bondState:
    /// - BOND_BONDED → skip to handshake directly (link is encrypted)
    /// - BOND_NONE → createBond() (which triggers full SMP + encryption)
    /// The key difference: Android's "bonded" always implies encryption.
    /// On macOS, pairingState=1 can exist WITHOUT encryption (stale/cached bond).
    private func sendKeyFormationAndBond() {
        guard let peripheral = peripheral, let f002 = charF002 else {
            dlog("[AIDEX] Cannot send key formation: no peripheral or F002")
            beginHandshake()
            return
        }

        keyFormationSent = true

        // Check timing
        let elapsed = gattConnectTime.map { Date().timeIntervalSince($0) } ?? 0
        dlog(
            "[AIDEX] ===== KEY FORMATION + BONDING STRATEGY (elapsed=\(String(format: "%.1f", elapsed))s since GATT connect) ====="
        )

        if elapsed > 8.0 {
            dlog("[AIDEX] WARNING: Already past 8s window — sensor may reject key formation command")
        }

        let bonded = isPeripheralBonded(peripheral)
        let encrypted = isLinkEncrypted(peripheral)

        // Case 1: FULLY bonded + encrypted — genuine bond
        if bonded, encrypted {
            dlog("[AIDEX] ===== FULLY BONDED + ENCRYPTED (pairingState=1, encrypted=true) =====")

            // If vendor DELETE_BOND hasn't been done for this sensor yet, the sensor
            // may still hold stale internal BOND data from a previous pairing session
            // (e.g. from Android). Send vendor DELETE_BOND (B4 AF 06) to clear it.
            // After the sensor acknowledges, it will disconnect — then we reconnect
            // and the normal PAIR/BOND flow will produce fresh BOND data.
            if !vendorDeleteBondCompleted {
                dlog("[AIDEX] Vendor DELETE_BOND not yet completed for '\(sensorSerial)' — sending DELETE_BOND command")
                sendVendorDeleteBond()
                return
            }

            dlog(
                "[AIDEX] Vendor DELETE_BOND already completed — going directly to vendor PAIR/BOND handshake (elapsed=\(String(format: "%.1f", elapsed))s)"
            )
            bondingAttempted = true
            pairingCompleted = true
            beginHandshake()
            return
        }

        // Case 2: BONDED but NOT encrypted — LTK exists in System Keychain but isn't
        // active on this connection. This is the most common case on macOS: pairPeer: stored
        // the LTK but the current link wasn't encrypted during the SMP exchange.
        // On reconnect, CoreBluetooth will automatically apply the stored LTK.
        if bonded, !encrypted {
            dlog("[AIDEX] ===== BONDED BUT NOT ENCRYPTED (pairingState=1, encrypted=false) =====")
            if !encryptionReconnectAttempted {
                dlog("[AIDEX] LTK likely stored in System Keychain — triggering disconnect+reconnect to activate encryption")
                encryptionReconnectAttempted = true
                onNeedEncryptionReconnect?()
                return
            } else {
                dlog("[AIDEX] Already tried encryption reconnect — proceeding with handshake without link encryption")
                // Fall through to sendB0AndPair() as last resort
            }
        }

        // Case 3: NOT bonded — first-time pairing
        dlog("[AIDEX] ===== NOT BONDED (pairingState=0, encrypted=false) =====")
        sendB0AndPair()
    }

    /// Send the vendor DELETE_BOND command to F002.
    ///
    /// Wire format: `[0xF2, CRC16_lo, CRC16_hi]` = `[0xF2, 0xAD, 0x2E]`
    /// CRC-16/CCITT-FALSE(0xF2) = 0x2EAD, stored little-endian.
    ///
    /// NOTE: The opcode was corrected from 0xB4 to 0xF2 based on reverse-engineering
    /// `AidexXController::DeleteBond()` in `libblecomm-lib.so` (ARM64 at 0x53abc).
    ///
    /// Flow:
    /// 1. Write encrypted `F2 AD 2E` to F002
    /// 2. Sensor responds with F002 notification (4 bytes)
    /// 3. Sensor disconnects (status=19, GATT_CONN_TERMINATE_PEER_USER)
    /// 4. Remove OS-level SMP bond
    /// 5. Reconnect → sensor generates fresh BOND data
    ///
    /// The command clears the sensor's internal vendor-level bond state so that
    /// subsequent F002 reads return fresh BOND data instead of stale cached data.
    private func sendVendorDeleteBond() {
        guard let peripheral = peripheral, let f002 = charF002 else {
            dlog("[AIDEX] Cannot send vendor DELETE_BOND: no peripheral or F002")
            return
        }

        vendorDeleteBondSent = true
        let deleteBondPlaintext = AiDexCRC16.makeCommand(AiDexF002Opcode.deleteBond) // [0xF2, 0xAD, 0x2E]

        // Encrypt with session key + SN-derived IV (same as all F002 commands post-BOND)
        let deleteBondCmd: Data
        if let sessionKey = vendorSessionKey, let snIV = vendorSNDerivedIV {
            if let encrypted = AiDexCryptoEngine.encryptCFB(
                data: deleteBondPlaintext,
                iv: Data(snIV),
                key: sessionKey
            ) {
                deleteBondCmd = encrypted
                dlog(
                    "[AIDEX] DELETE_BOND encrypted: plaintext=\(AiDexParser.hexString(deleteBondPlaintext)) → ciphertext=\(AiDexParser.hexString(encrypted))"
                )
            } else {
                dlog("[AIDEX] DELETE_BOND: CFB encrypt failed, sending plaintext as fallback")
                deleteBondCmd = deleteBondPlaintext
            }
        } else {
            dlog("[AIDEX] DELETE_BOND: no session key, sending plaintext as fallback")
            deleteBondCmd = deleteBondPlaintext
        }

        // Use .withResponse if available (more reliable), otherwise .withoutResponse
        let writeType: CBCharacteristicWriteType = f002.properties.contains(.write) ? .withResponse : .withoutResponse
        peripheral.writeValue(deleteBondCmd, for: f002, type: writeType)
        dlog(
            "[AIDEX] ===== VENDOR DELETE_BOND SENT: \(AiDexParser.hexString(deleteBondCmd)) (writeType=\(writeType == .withResponse ? "withResponse" : "withoutResponse")) ====="
        )
        dlog("[AIDEX] Waiting for sensor acknowledgment (expect F2 response) then disconnect (status=19)...")

        // Safety timeout: if the sensor doesn't disconnect within 5 seconds after DELETE_BOND,
        // mark it as completed anyway and proceed with the normal handshake.
        let gen = connectionGeneration
        DispatchQueue.main.asyncAfter(deadline: .now() + 5.0) { [weak self] in
            guard let self = self, self.connectionGeneration == gen else { return }
            guard self.vendorDeleteBondSent else { return } // Already handled
            dlog(
                "[AIDEX] Vendor DELETE_BOND timeout (5s) — sensor didn't disconnect. Marking completed and proceeding with handshake."
            )
            self.vendorDeleteBondCompleted = true
            self.vendorDeleteBondSent = false
            self.beginHandshake()
        }
    }

    /// Send the B0 key formation command and immediately trigger SMP bonding.
    /// This is the collaborator's prescribed flow:
    /// 1. Send B0 (the ONE command the sensor accepts before bonding)
    /// 2. Immediately call pairPeer
    /// 3. Poll for bond activation
    private func sendB0AndPair() {
        guard let peripheral = peripheral, let f002 = charF002 else {
            dlog("[AIDEX] Cannot send B0: no peripheral or F002")
            beginHandshake()
            return
        }

        let elapsed = gattConnectTime.map { Date().timeIntervalSince($0) } ?? 0

        // Step 1: Send B0 key formation command
        // This is the "one command for key formation" the collaborator mentioned.
        // The sensor accepts this ONE command before bonding, then requires bonding
        // to complete before any more commands.
        let keyCmd = Data([0xB0, 0xC5, 0x80, 0x80]) // B0 = key formation
        peripheral.writeValue(keyCmd, for: f002, type: .withoutResponse)
        dlog(
            "[AIDEX] Sent B0 key formation command: \(AiDexParser.hexString(keyCmd)) (elapsed=\(String(format: "%.1f", elapsed))s)"
        )

        // Step 2: Immediately trigger SMP bonding
        bondingAttempted = true
        dlog("[AIDEX] Immediately requesting SMP bonding after B0...")

        #if os(macOS)
            attemptPrivateAPIPairing()
        #endif

        // Also try indirect triggers as fallback
        if let propChar = charProprietaryRW, propChar.properties.contains(.read) {
            peripheral.readValue(for: propChar)
            dlog("[AIDEX] SMP: Reading proprietary char F7BF3564 to trigger bonding")
        }

        // FAST POLLING: Check pairingState every 0.5s.
        // In testing, pairPeer takes ~2s to activate the bond (pairingState 0 → 1).
        // We need to start the handshake ASAP after bonding, within the 8s window.
        // Total polling time: 6s (12 checks at 0.5s intervals).
        // When bonded, proceed immediately to bonded handshake on the SAME connection
        // (Android never disconnects during bonding).
        // If not bonded after 6s, fall back to bonded handshake plan directly.
        dlog("[AIDEX] Polling pairingState every 0.5s (up to 6s) for bond activation...")
        let gen = connectionGeneration
        startBondingPoll(generation: gen, attempt: 0, maxAttempts: 12)
    }

    /// Poll pairingState every 0.5s after pairPeer was called.
    /// When pairingState transitions to 1, immediately start the bonded handshake.
    /// This replaces the old 10s one-shot timer that was always too late.
    private func startBondingPoll(generation: Int, attempt: Int, maxAttempts: Int) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            guard let self = self, self.connectionGeneration == generation else { return }
            guard !self.hasReceivedFirstDataFrame else { return }
            guard !self.pairingCompleted else {
                dlog("[AIDEX] Bond poll: pairingCompleted already true — handshake should be running")
                return
            }

            guard let peripheral = self.peripheral else { return }

            // Check if bonding has activated
            if self.isPeripheralBonded(peripheral) {
                let elapsed = self.gattConnectTime.map { Date().timeIntervalSince($0) } ?? 0
                let encrypted = self.isLinkEncrypted(peripheral)
                dlog(
                    "[AIDEX] ===== BOND ACTIVATED (poll attempt \(attempt + 1)/\(maxAttempts), elapsed=\(String(format: "%.1f", elapsed))s, encrypted=\(encrypted)) ====="
                )

                // On Android, createBond() encrypts the SAME connection (SMP Phase 2 runs
                // in-band). On macOS, pairPeer: stores the LTK in the System Keychain but
                // does NOT activate link encryption on the current connection. A disconnect
                // + reconnect is required so CoreBluetooth applies the stored LTK.
                //
                // Evidence: System Keychain has a valid BluetoothLE entry for this sensor
                // (created today), but isLinkEncrypted stays false on the original connection.
                // The sensor requires link-level encryption before accepting F002 writes.
                if encrypted {
                    dlog("[AIDEX] Link IS encrypted — proceeding with bonded handshake on same connection")
                    self.handleBondingCompleted()
                } else if !self.encryptionReconnectAttempted {
                    // LTK is stored but link isn't encrypted. Disconnect and reconnect
                    // so CoreBluetooth activates the stored LTK on the new connection.
                    dlog(
                        "[AIDEX] Link NOT encrypted — triggering encryption reconnect (LTK stored in keychain, needs reconnect to activate)"
                    )
                    self.encryptionReconnectAttempted = true
                    self.onNeedEncryptionReconnect?()
                } else {
                    // Already tried encryption reconnect — proceed without encryption
                    dlog("[AIDEX] Link NOT encrypted after reconnect — proceeding anyway (app-level AES may suffice)")
                    self.handleBondingCompleted()
                }
                return
            }

            let nextAttempt = attempt + 1
            if nextAttempt < maxAttempts {
                // Keep polling
                if nextAttempt % 4 == 0 {
                    let elapsed = self.gattConnectTime.map { Date().timeIntervalSince($0) } ?? 0
                    dlog(
                        "[AIDEX] Bond poll \(nextAttempt)/\(maxAttempts): still pairingState=0 (elapsed=\(String(format: "%.1f", elapsed))s)"
                    )
                }
                self.startBondingPoll(generation: generation, attempt: nextAttempt, maxAttempts: maxAttempts)
            } else {
                // Polling exhausted — fall back to bonded handshake (NOT unbonded, since B0 was sent)
                let elapsed = self.gattConnectTime.map { Date().timeIntervalSince($0) } ?? 0
                dlog(
                    "[AIDEX] Bond poll exhausted (\(maxAttempts) attempts, \(String(format: "%.1f", elapsed))s) — bonding did not activate"
                )
                dlog("[AIDEX] Falling back to bonded handshake plan")
                self.handleBondingCompleted()
            }
        }
    }

    // MARK: - Private API Pairing (macOS only, DEBUG builds)

    /// Remove a stale bond using private CBPairingAgent API.
    /// Called when pairingState=1 but isLinkEncrypted=false (cached keys that don't work).
    /// After clearing, a fresh pairPeer: call can establish a new bond with valid keys.
    #if os(macOS)
        private func unpairPeripheral(_ peripheral: CBPeripheral) {
            guard let cm = centralManager else {
                dlog("[AIDEX-PAIR] Cannot unpair: no central manager")
                return
            }

            var agent: AnyObject?
            let sharedSel = NSSelectorFromString("sharedPairingAgent")
            if cm.responds(to: sharedSel) {
                agent = cm.perform(sharedSel)?.takeUnretainedValue()
            }

            guard let agent = agent else {
                dlog("[AIDEX-PAIR] Cannot unpair: no pairing agent")
                return
            }

            // Try unpairPeer: selector
            let unpairSel = NSSelectorFromString("unpairPeer:")
            if agent.responds(to: unpairSel) {
                dlog("[AIDEX-PAIR] Calling unpairPeer: to clear stale bond")
                agent.perform(unpairSel, with: peripheral)
                dlog("[AIDEX-PAIR] Called unpairPeer:")
            } else {
                dlog("[AIDEX-PAIR] CBPairingAgent does NOT respond to unpairPeer:")
            }

            // Also try removeBondForPeer: as alternative
            let removeBondSel = NSSelectorFromString("removeBondForPeer:")
            if agent.responds(to: removeBondSel) {
                dlog("[AIDEX-PAIR] Calling removeBondForPeer: to clear stale bond")
                agent.perform(removeBondSel, with: peripheral)
                dlog("[AIDEX-PAIR] Called removeBondForPeer:")
            }

            // Log state after unpair
            let pState = isPeripheralBonded(peripheral)
            let enc = isLinkEncrypted(peripheral)
            dlog("[AIDEX-PAIR] After unpair: bonded=\(pState), encrypted=\(enc)")
        }
    #endif

    /// Attempt SMP bonding using private CoreBluetooth APIs.
    ///
    /// macOS has no public `createBond()` API. CoreBluetooth only triggers SMP pairing
    /// when an ATT operation returns error 5 (insufficientAuthentication) or error 15
    /// (insufficientEncryption). The AiDex sensor doesn't return these errors, so we
    /// can't trigger pairing through the normal path.
    ///
    /// This method uses the undocumented `CBCentralManager` selector
    /// `_pairPeripheral:withOptions:` (or similar) to force SMP pairing.
    ///
    /// **WARNING**: Uses private APIs — will cause App Store rejection.
    /// Only enabled in DEBUG builds for development/testing.
    #if os(macOS)
        private func attemptPrivateAPIPairing() {
            guard let peripheral = peripheral else {
                dlog("[AIDEX-PAIR] Cannot pair: no peripheral")
                return
            }

            dlog("[AIDEX-PAIR] ===== ATTEMPTING PRIVATE API PAIRING =====")

            // Step 0: Read diagnostic state from the peripheral
            logPeripheralPairingState(peripheral)

            // Step 1: Get the SHARED pairing agent from CBManager (CBCentralManager's superclass).
            // Previously we used alloc/init which creates a disconnected agent with no XPC link
            // to bluetoothd — pairPeer: silently failed. The sharedPairingAgent is properly
            // connected to the system's Bluetooth daemon.
            var agent: AnyObject?

            if let cm = centralManager {
                let sharedSel = NSSelectorFromString("sharedPairingAgent")
                if cm.responds(to: sharedSel) {
                    agent = cm.perform(sharedSel)?.takeUnretainedValue()
                    dlog("[AIDEX-PAIR] Got sharedPairingAgent from CBCentralManager")
                } else {
                    dlog("[AIDEX-PAIR] CBCentralManager does NOT respond to sharedPairingAgent")
                }
            }

            // Fallback: try initWithParentManager: (creates agent properly linked to our CM)
            if agent == nil, let cm = centralManager {
                if let agentClass = NSClassFromString("CBPairingAgent") as? NSObject.Type {
                    let initSel = NSSelectorFromString("initWithParentManager:")
                    let allocSel = NSSelectorFromString("alloc")
                    if let allocated = agentClass.perform(allocSel)?.takeUnretainedValue() {
                        if allocated.responds(to: initSel) {
                            agent = allocated.perform(initSel, with: cm)?.takeUnretainedValue()
                            dlog("[AIDEX-PAIR] Created CBPairingAgent via initWithParentManager:")
                        } else {
                            dlog("[AIDEX-PAIR] CBPairingAgent does NOT respond to initWithParentManager:")
                        }
                    }
                }
            }

            if let agent = agent {
                // Check current pairing state using properly-typed function call.
                // IMPORTANT: perform(_:with:) returns Unmanaged<AnyObject>? which crashes
                // when used with methods that return BOOL/int primitives. Use
                // class_getMethodImplementation + unsafeBitCast to make properly-typed calls.
                let agentClass: AnyClass = type(of: agent) as! AnyClass
                let isPairedSel = NSSelectorFromString("isPeerPaired:")

                // Helper closure to check isPeerPaired:
                let checkIsPaired: () -> Bool = {
                    if agent.responds(to: isPairedSel),
                       let imp = class_getMethodImplementation(agentClass, isPairedSel)
                    {
                        typealias IsPairedFn = @convention(c) (AnyObject, Selector, AnyObject) -> Bool
                        let fn = unsafeBitCast(imp, to: IsPairedFn.self)
                        return fn(agent, isPairedSel, peripheral)
                    }
                    return false
                }

                let isPaired = checkIsPaired()
                dlog("[AIDEX-PAIR] isPeerPaired: \(isPaired)")

                // THE FIX: If isPeerPaired: returns true (stale cache from previous sessions),
                // pairPeer: will skip the actual SMP key exchange entirely — it returns instantly
                // without performing the real SMP handshake. The sensor requires link-level
                // encryption (isLinkEncrypted=true) before accepting F002 handshake writes.
                //
                // By calling unpairPeer: first, we clear the stale cache so that pairPeer:
                // will actually perform the full SMP exchange.
                if isPaired {
                    dlog("[AIDEX-PAIR] *** CLEARING STALE PAIRING CACHE ***")
                    dlog("[AIDEX-PAIR] isPeerPaired=true but pairingState/encrypted suggest no real bond")
                    dlog("[AIDEX-PAIR] Calling unpairPeer: to force fresh SMP exchange")

                    let unpairSel = NSSelectorFromString("unpairPeer:")
                    if agent.responds(to: unpairSel) {
                        agent.perform(unpairSel, with: peripheral)
                        dlog("[AIDEX-PAIR] Called unpairPeer: on pairing agent")
                    } else {
                        dlog("[AIDEX-PAIR] Agent does NOT respond to unpairPeer:")
                    }

                    let removeBondSel = NSSelectorFromString("removeBondForPeer:")
                    if agent.responds(to: removeBondSel) {
                        agent.perform(removeBondSel, with: peripheral)
                        dlog("[AIDEX-PAIR] Called removeBondForPeer: on pairing agent")
                    }

                    let isPairedAfter = checkIsPaired()
                    dlog("[AIDEX-PAIR] isPeerPaired after unpair: \(isPairedAfter)")
                }

                // Delay 200ms after unpair for bluetoothd to process the cache clearing,
                // then call pairPeer:useMITM:false for real SMP exchange.
                // If isPeerPaired was already false, skip the delay and pair immediately.
                let pairDelay: TimeInterval = isPaired ? 0.2 : 0.0
                dlog("[AIDEX-PAIR] Will call pairPeer: in \(pairDelay)s")

                DispatchQueue.main.asyncAfter(deadline: .now() + pairDelay) { [weak self] in
                    guard let self = self, let peripheral = self.peripheral else { return }

                    // Re-check isPeerPaired after the delay
                    let isPairedNow = checkIsPaired()
                    dlog("[AIDEX-PAIR] isPeerPaired before pairPeer: \(isPairedNow)")

                    // pairPeer:useMITM: — Just Works pairing without MITM protection
                    // useMITM is a BOOL — cannot use perform(_:with:with:) which passes object pointers.
                    let pairMITMSel = NSSelectorFromString("pairPeer:useMITM:")
                    if agent.responds(to: pairMITMSel),
                       let imp = class_getMethodImplementation(agentClass, pairMITMSel)
                    {
                        typealias PairMITMFn = @convention(c) (AnyObject, Selector, AnyObject, Bool) -> Void
                        let fn = unsafeBitCast(imp, to: PairMITMFn.self)
                        dlog("[AIDEX-PAIR] Calling pairPeer:useMITM:false (Just Works)")
                        fn(agent, pairMITMSel, peripheral, false)
                        dlog("[AIDEX-PAIR] Called pairPeer:useMITM:false")
                    } else {
                        dlog("[AIDEX-PAIR] CBPairingAgent does NOT respond to pairPeer:useMITM:")

                        // Fallback: plain pairPeer:
                        let pairSel = NSSelectorFromString("pairPeer:")
                        if agent.responds(to: pairSel) {
                            dlog("[AIDEX-PAIR] Fallback: Calling pairPeer:")
                            agent.perform(pairSel, with: peripheral)
                            dlog("[AIDEX-PAIR] Called pairPeer:")
                        }
                    }

                    // Log state 1s after pairPeer to see if SMP actually happened
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
                        guard let self = self, let p = self.peripheral else { return }
                        let isPairedFinal = checkIsPaired()
                        let enc = self.isLinkEncrypted(p)
                        dlog("[AIDEX-PAIR] --- 1s after pairPeer: isPeerPaired=\(isPairedFinal), encrypted=\(enc) ---")
                        self.logPeripheralPairingState(p)
                    }
                }
            } else {
                dlog("[AIDEX-PAIR] WARNING: Could not obtain CBPairingAgent (neither shared nor initWithParentManager)")
            }

            // Step 2: Try startSecurityRequest on CBCentralManager
            // This should send an SMP Security Request over the link, which may trigger
            // the sensor to initiate pairing from its side.
            if let cm = centralManager {
                let secReqSel = NSSelectorFromString("startSecurityRequest")
                if cm.responds(to: secReqSel) {
                    dlog("[AIDEX-PAIR] Calling startSecurityRequest on CBCentralManager")
                    cm.perform(secReqSel)
                    dlog("[AIDEX-PAIR] Called startSecurityRequest")
                } else {
                    dlog("[AIDEX-PAIR] CBCentralManager does NOT respond to startSecurityRequest")
                }
            }

            // Log final state after all attempts
            DispatchQueue.main.asyncAfter(deadline: .now() + 3.0) { [weak self] in
                guard let self = self, let p = self.peripheral else { return }
                dlog("[AIDEX-PAIR] --- State 3s after pairing attempts ---")
                self.logPeripheralPairingState(p)
            }
        }
    #endif

    /// Check if the peripheral is already SMP-bonded by reading `pairingState` (private API).
    /// Returns true if pairingState == 1 (paired) or isLinkEncrypted == true.
    /// Uses class_getMethodImplementation to safely call BOOL/int-returning methods.
    private func isPeripheralBonded(_ peripheral: CBPeripheral) -> Bool {
        let peripheralClass: AnyClass = type(of: peripheral)

        // Check pairingState (from CBPeer) — returns NSInteger (0=unpaired, 1=paired)
        let pairStateSel = NSSelectorFromString("pairingState")
        if peripheral.responds(to: pairStateSel),
           let imp = class_getMethodImplementation(peripheralClass, pairStateSel)
        {
            typealias PairingStateFn = @convention(c) (AnyObject, Selector) -> Int
            let fn = unsafeBitCast(imp, to: PairingStateFn.self)
            let state = fn(peripheral, pairStateSel)
            if state == 1 { return true }
        }

        // Fallback: check isLinkEncrypted (from CBPeer) — returns BOOL
        let encSel = NSSelectorFromString("isLinkEncrypted")
        if peripheral.responds(to: encSel),
           let imp = class_getMethodImplementation(peripheralClass, encSel)
        {
            typealias IsEncryptedFn = @convention(c) (AnyObject, Selector) -> Bool
            let fn = unsafeBitCast(imp, to: IsEncryptedFn.self)
            let encrypted = fn(peripheral, encSel)
            if encrypted { return true }
        }

        return false
    }

    /// Check if the BLE link is encrypted (separate from bonded check).
    /// Returns true only if isLinkEncrypted is true (not just pairingState).
    private func isLinkEncrypted(_ peripheral: CBPeripheral) -> Bool {
        let peripheralClass: AnyClass = type(of: peripheral)
        let encSel = NSSelectorFromString("isLinkEncrypted")
        if peripheral.responds(to: encSel),
           let imp = class_getMethodImplementation(peripheralClass, encSel)
        {
            typealias IsEncryptedFn = @convention(c) (AnyObject, Selector) -> Bool
            let fn = unsafeBitCast(imp, to: IsEncryptedFn.self)
            return fn(peripheral, encSel)
        }
        return false
    }

    #if os(macOS)
        /// Log pairing/encryption state from CBPeripheral's private properties.
        /// Uses class_getMethodImplementation + unsafeBitCast for methods returning primitives,
        /// because perform(_:) wraps primitive returns as Unmanaged<AnyObject>? which crashes
        /// if you try to use the value (e.g., BOOL 1 becomes pointer 0x1 → segfault on deref).
        private func logPeripheralPairingState(_ peripheral: CBPeripheral) {
            let peripheralClass: AnyClass = type(of: peripheral)

            // pairingState (from CBPeer) — returns NSInteger
            let pairStateSel = NSSelectorFromString("pairingState")
            if peripheral.responds(to: pairStateSel),
               let imp = class_getMethodImplementation(peripheralClass, pairStateSel)
            {
                typealias PairingStateFn = @convention(c) (AnyObject, Selector) -> Int
                let fn = unsafeBitCast(imp, to: PairingStateFn.self)
                let state = fn(peripheral, pairStateSel)
                dlog("[AIDEX-PAIR] peripheral.pairingState = \(state)")
            }

            // isLinkEncrypted (from CBPeer) — returns BOOL
            let encSel = NSSelectorFromString("isLinkEncrypted")
            if peripheral.responds(to: encSel),
               let imp = class_getMethodImplementation(peripheralClass, encSel)
            {
                typealias IsEncryptedFn = @convention(c) (AnyObject, Selector) -> Bool
                let fn = unsafeBitCast(imp, to: IsEncryptedFn.self)
                let encrypted = fn(peripheral, encSel)
                dlog("[AIDEX-PAIR] peripheral.isLinkEncrypted = \(encrypted)")
            }

            // BDAddress (from CBPeripheral) — returns an object (NSData or nil)
            let bdAddrSel = NSSelectorFromString("BDAddress")
            if peripheral.responds(to: bdAddrSel) {
                if let addr = peripheral.perform(bdAddrSel)?.takeUnretainedValue() {
                    if let addrData = addr as? Data {
                        dlog(
                            "[AIDEX-PAIR] peripheral.BDAddress = \(addrData.map { String(format: "%02X", $0) }.joined(separator: ":"))"
                        )
                    } else {
                        dlog("[AIDEX-PAIR] peripheral.BDAddress = \(type(of: addr))")
                    }
                } else {
                    dlog("[AIDEX-PAIR] peripheral.BDAddress = nil")
                }
            }
        }
    #endif

    public func peripheral(_: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        if let error = error {
            let nsError = error as NSError
            dlog(
                "[AIDEX] ERROR reading \(characteristic.uuid): \(error.localizedDescription) (domain=\(nsError.domain), code=\(nsError.code))"
            )
            logger.error("Error reading \(characteristic.uuid): \(error.localizedDescription)")

            // Check for auth/encryption errors — this means SMP bonding is needed.
            // CoreBluetooth should auto-trigger SMP pairing when it sees these errors.
            if nsError.domain == CBATTError.errorDomain {
                let attCode = nsError.code
                if attCode == CBATTError.insufficientAuthentication.rawValue ||
                    attCode == CBATTError.insufficientEncryption.rawValue
                {
                    dlog(
                        "[AIDEX] Read of \(characteristic.uuid) returned auth error (code=\(attCode)) — SMP pairing should trigger automatically"
                    )
                    if !cccdAuthFailSeen {
                        cccdAuthFailSeen = true
                        dlog("[AIDEX] Setting cccdAuthFailSeen=true — will detect bonding via subsequent successful operations")
                    }
                }
            }
            return
        }

        guard let data = characteristic.value, !data.isEmpty else {
            dlog("[AIDEX] Empty value for \(characteristic.uuid)")
            return
        }

        // Handle reads vs notifications based on current phase
        switch characteristic.uuid {
        case AiDexUUID.statusHandshake:
            // F002 reads and notifications both go through handleF002Notification
            handleF002Notification(data)

        case AiDexUUID.authControl:
            // F001 responses always go through handleF001Notification
            handleF001Notification(data)

        case AiDexUUID.dataStream:
            handleF003Notification(data)

        case AiDexUUID.vendorNotify:
            handleFF31Notification(data)

        case AiDexUUID.cgmMeasurement:
            handle2AA7Notification(data)

        case AiDexUUID.cgmSpecificOps:
            dlog("[AIDEX] 2AAC indication (\(data.count) bytes): \(AiDexParser.hexString(data))")

        case AiDexUUID.auxiliaryControl,
             AiDexUUID.cgmFeature,
             AiDexUUID.cgmSessionRunTime,
             AiDexUUID.cgmSessionStartTime,
             AiDexUUID.cgmStatus:
            handleStandardCGMRead(uuid: characteristic.uuid, data: data)

        case AiDexUUID.manufacturerName,
             AiDexUUID.modelNumber,
             AiDexUUID.serialNumber,
             AiDexUUID.softwareRevision:
            handleDeviceInfoRead(uuid: characteristic.uuid, data: data)

        case AiDexUUID.proprietaryReadWrite,
             AiDexUUID.proprietaryWrite:
            // Proprietary characteristic read succeeded — log it.
            // If this succeeds after we expected an auth error, the characteristic
            // is not encrypted and can't be used to trigger SMP.
            dlog(
                "[AIDEX] Proprietary char \(characteristic.uuid) read succeeded (\(data.count) bytes): \(AiDexParser.hexString(data))"
            )
            dlog("[AIDEX] NOTE: Proprietary char does NOT require encryption — cannot use to trigger SMP bonding")

        default:
            dlog("[AIDEX] Value update for \(characteristic.uuid) (\(data.count) bytes): \(AiDexParser.hexString(data))")
        }
    }

    public func peripheral(_: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic, error: Error?) {
        if let error = error {
            let nsError = error as NSError
            dlog(
                "[AIDEX] ERROR: Write to \(characteristic.uuid) failed: \(error.localizedDescription) (domain=\(nsError.domain), code=\(nsError.code))"
            )
            logger.error("Write to \(characteristic.uuid) failed: \(error.localizedDescription)")

            // Check for auth/encryption errors on ANY write — this means SMP is needed
            if nsError.domain == CBATTError.errorDomain {
                let attCode = nsError.code
                if attCode == CBATTError.insufficientAuthentication.rawValue ||
                    attCode == CBATTError.insufficientEncryption.rawValue
                {
                    dlog(
                        "[AIDEX] Write to \(characteristic.uuid) returned auth error (code=\(attCode)) — SMP pairing should trigger"
                    )
                    if !cccdAuthFailSeen {
                        cccdAuthFailSeen = true
                    }
                }
            }
        } else {
            dlog("[AIDEX] Write to \(characteristic.uuid) succeeded")
            // Note: write success does NOT indicate bonding. The sensor may accept
            // writes on unencrypted characteristics even when not bonded.
            // Bonding is only confirmed via CCCD auth-fail→success transition
            // or via read auth-fail→success on encrypted characteristics.
        }
    }

    public func peripheral(_: CBPeripheral, didReadRSSI RSSI: NSNumber, error: Error?) {
        if error == nil {
            logger.debug("RSSI: \(RSSI.intValue)")
        }
    }
}

// MARK: - SensorDriver

extension AiDexSensorManager: SensorDriver {
    public var sensorType: SensorType { .aidex }
    public var supportsManualCalibration: Bool { true }

    public var vendorModel: String {
        if let model = startupInfo?.modelName, !model.isEmpty { return model }
        let bare = AiDexSerialCrypto.stripPrefix(sensorSerial)
        return stateStore.string(forKey: "aidex_model_name_\(bare)") ?? ""
    }

    public var sensorLifetimeDays: Int {
        let bare = AiDexSerialCrypto.stripPrefix(sensorSerial)
        let sensorDays = startupInfo?.wearDays ?? stateStore.integer(forKey: "aidex_remembered_wear_days_\(bare)")
        return AiDexWearProfile.resolve(
            sensorDays: sensorDays,
            modelDays: AiDexWearProfile.ratedDays(modelName: vendorModel)
        ) ?? 0
    }

    /// Upstream this lived in a shared matching table that reached back into the
    /// drivers; here each driver owns its own name patterns.
    ///
    /// 0x181F is the generic CGM service and is claimed by several vendors, so a device
    /// advertising it counts as AiDex only when its name does not belong to another
    /// family — Sinocare's iCan advertises the same service.
    public func matches(name: String?, advertisedServices: [CBUUID]) -> Bool {
        if AiDexAdvertisement.isAiDexDevice(name: name) { return true }
        if advertisedServices.contains(AiDexUUID.primaryService) { return true }

        let upper = (name ?? "").uppercased()
        let belongsToAnotherVendor = upper.hasPrefix("ICN-") || upper.hasPrefix("ICAN-")
            || upper.hasPrefix("ICGM-") || upper.hasPrefix("SINOCARE")
        return advertisedServices.contains(AiDexUUID.cgmService) && !belongsToAnotherVendor
    }

    public func attach(
        peripheral: CBPeripheral,
        serial: String,
        centralManager: CBCentralManager,
        advertisedLocalName _: String?
    ) {
        attach(peripheral: peripheral, serial: serial, centralManager: centralManager)
    }
}
