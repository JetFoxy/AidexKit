import CommonCrypto
import CoreBluetooth
import Foundation

// MARK: - AiDex BLE Service & Characteristic UUIDs

enum AiDexUUID {
    // MARK: Services

    /// Primary custom service hosting CGM characteristics
    static let primaryService = CBUUID(string: "0000F000-0000-1000-8000-00805F9B34FB")

    /// Standard CGM service (0x181F) - manufacturer embeds custom F00x chars inside this
    static let cgmService = CBUUID(string: "0000181F-0000-1000-8000-00805F9B34FB")

    /// Vendor FF30 service - used for sensor activation/pairing before CGM handshake
    static let vendorService = CBUUID(string: "0000FF30-0000-1000-8000-00805F9B34FB")

    /// All services to discover on an AiDex peripheral
    static let allServices: [CBUUID] = [primaryService, cgmService, vendorService]

    // MARK: Characteristics (under CGM service 0x181F)

    /// F001 - Authentication/Control (Read, Write Request, Notify)
    /// Session challenge/response: read 16-17 bytes, write 16 bytes back
    /// Appears after SMP pairing, not necessarily at initial connect
    static let authControl = CBUUID(string: "0000F001-0000-1000-8000-00805F9B34FB")

    /// F002 - Status/Handshake (Read, Write Command [no response], Notify)
    /// Battery level, sensor state, error/warmup flags
    /// Primary handshake channel: multiple state-dependent opcode families
    static let statusHandshake = CBUUID(string: "0000F002-0000-1000-8000-00805F9B34FB")

    /// F003 - Data Stream (Notify only)
    /// Main glucose data: 5-byte status frames and 17-byte data frames
    static let dataStream = CBUUID(string: "0000F003-0000-1000-8000-00805F9B34FB")

    /// F005 - Auxiliary Control (Read only)
    /// Bonding/keepalive/watchdog - not required for streaming
    static let auxiliaryControl = CBUUID(string: "0000F005-0000-1000-8000-00805F9B34FB")

    // MARK: Standard CGM Characteristics (under CGM service 0x181F)

    /// 2AA7 - CGM Measurement (Notify)
    /// Standard Bluetooth SIG CGM Measurement characteristic.
    /// The sensor may send glucose data here when bonded (standard profile mode).
    static let cgmMeasurement = CBUUID(string: "2AA7")

    /// 2AAC - CGM Specific Ops Control Point (Indicate)
    /// Used to start/stop CGM sessions in standard profile mode.
    static let cgmSpecificOps = CBUUID(string: "2AAC")

    /// 2AA8 - CGM Feature (Read)
    /// Describes sensor capabilities (calibration support, trend info, etc.)
    static let cgmFeature = CBUUID(string: "2AA8")

    /// 2AA9 - CGM Status (Read)
    /// Current sensor status (session running, calibration needed, etc.)
    static let cgmStatus = CBUUID(string: "2AA9")

    /// 2AAA - CGM Session Start Time (Read, Write)
    /// When the CGM session was started
    static let cgmSessionStartTime = CBUUID(string: "2AAA")

    /// 2AAB - CGM Session Run Time (Read)
    /// How long the current session has been running
    static let cgmSessionRunTime = CBUUID(string: "2AAB")

    /// RACP - Record Access Control Point (Indicate)
    /// Used to request stored glucose records.
    static let racp = CBUUID(string: "2A52")

    // MARK: Device Information Service Characteristics

    /// Device Information Service (standard BLE 0x180A)
    static let deviceInfoService = CBUUID(string: "180A")

    /// Manufacturer Name (2A29) — Read
    static let manufacturerName = CBUUID(string: "2A29")

    /// Model Number (2A24) — Read
    static let modelNumber = CBUUID(string: "2A24")

    /// Serial Number (2A25) — Read
    static let serialNumber = CBUUID(string: "2A25")

    /// Software Revision (2A28) — Read
    static let softwareRevision = CBUUID(string: "2A28")

    // MARK: Proprietary Service (1D14D6EE)

    // Purpose unknown — possibly firmware update or factory diagnostics.
    // Not used by JugglucoNG Android, but reading may require encryption,
    // which can trigger CoreBluetooth SMP pairing on macOS.

    /// Proprietary service
    static let proprietaryService = CBUUID(string: "1D14D6EE-FD63-4FA1-BFA4-8F47B42119F0")

    /// Proprietary char 1 — Read + Write (props=10)
    static let proprietaryReadWrite = CBUUID(string: "F7BF3564-FB6D-4E53-88A4-5E37E0326063")

    /// Proprietary char 2 — WriteWithoutResponse + Write (props=12)
    static let proprietaryWrite = CBUUID(string: "984227F3-34FC-4045-A5D0-2C581F81A153")

    // MARK: Vendor Characteristics (under FF30 service)

    /// FF31 - Vendor Notify
    static let vendorNotify = CBUUID(string: "0000FF31-0000-1000-8000-00805F9B34FB")

    /// FF32 - Vendor Write (write + write without response)
    static let vendorWrite = CBUUID(string: "0000FF32-0000-1000-8000-00805F9B34FB")
}

// MARK: - AiDex BLE Advertisement

enum AiDexAdvertisement {
    /// Known AiDex device name families, including vendors that rebrand the same sensor.
    static let knownNamePrefixes = [
        "AiDex", "Linx", "Lumiflex", "LUMI", "Vista", "Smart", "IndiaX", "VitaTok", "CGM", "F-"
    ]

    /// Check if a peripheral name looks like an AiDex sensor.
    static func isAiDexDevice(name: String?) -> Bool {
        guard let name = name else { return false }
        return knownNamePrefixes.contains { name.localizedCaseInsensitiveContains($0) }
    }

    /// Check if advertised service UUIDs contain AiDex services
    static func isAiDexDevice(serviceUUIDs: [CBUUID]) -> Bool {
        serviceUUIDs.contains(AiDexUUID.primaryService) ||
            serviceUUIDs.contains(AiDexUUID.cgmService)
    }
}

// MARK: - F003 Data Frame Constants

enum AiDexFrame {
    /// Length of a glucose data frame on F003
    static let dataFrameLength = 17

    /// Length of a status/keepalive frame on F003
    static let statusFrameLength = 5

    /// 10-bit glucose mask for packed value extraction
    static let glucoseMask: UInt16 = 0x03FF

    /// Maximum valid glucose reading in mg/dL
    static let maxValidGlucose: UInt16 = 500

    /// Minimum valid glucose reading in mg/dL
    static let minValidGlucose: UInt16 = 20

    /// Sentinel value indicating invalid/no reading (10-bit max = 1023)
    static let sentinelGlucose: UInt16 = 1023
}

// MARK: - F003 Opcodes & Scaling

enum AiDexOpcode {
    // MARK: Live data opcodes (plaintext, Layer A)

    /// Direct mg/dL reading, scaling factor = 1.0
    static let directOpcodes: Set<UInt8> = [0xA1, 0xA4, 0x5B, 0xD7]

    /// Half-scale reading, scaling factor = 0.5
    static let halfScaleOpcodes: Set<UInt8> = [0xD2]

    /// History data opcode (AES-128 ECB encrypted)
    static let historyOpcode: UInt8 = 0xDD

    /// All known live data opcodes (for quick membership check)
    static let allLiveOpcodes: Set<UInt8> = directOpcodes.union(halfScaleOpcodes)

    /// Additional live opcodes observed in HCI logs (handled but not yet scaling-confirmed)
    static let observedOpcodes: Set<UInt8> = [0xA1, 0xA4, 0xA9, 0xAC, 0x5B, 0xD2, 0xD7]

    /// Returns the scaling factor for a given opcode, or nil if unknown
    static func scalingFactor(for opcode: UInt8) -> Float? {
        if directOpcodes.contains(opcode) { return 1.0 }
        if halfScaleOpcodes.contains(opcode) { return 0.5 }
        return nil
    }
}

// MARK: - F002 Handshake Opcodes

enum AiDexHandshake {
    /// Handshake family A (observed in btsnoop_hci-started.log)
    /// Used for clean/idle state connections
    static let familyA: [UInt8] = [0x6F, 0x6E, 0x4B, 0x78, 0x79, 0x7E, 0xBA, 0xBB, 0xB8]

    /// Handshake family B (observed in btsnoop_hci.log.last, bonded long handshake)
    static let familyB: [UInt8] = [0xB0, 0xB1, 0x94, 0xA7, 0xA6, 0xA1]

    /// Handshake family C (observed in btsnoop_hci.log.last, after F001 challenge)
    static let familyC: [UInt8] = [0xC0, 0xC1, 0xC5, 0xD0, 0xD1, 0xE1]

    /// Unbonded short handshake
    static let familyUnbonded: [UInt8] = [0xBE, 0xBF, 0x9A, 0xA9, 0xA8, 0xAF]

    /// Post-pair handshake opcodes
    static let familyPostPair: [UInt8] = [0xFB, 0xCA, 0x96, 0x97, 0xB2]

    /// Pre-pair control burst opcodes
    static let prePairControl: [UInt8] = [0x01, 0x00, 0x25, 0x08]

    /// Official app F002 handshake (from LinX 1.7.25 captures)
    /// Example sequences: AF/AE/8B
    static let familyOfficial: [UInt8] = [0xAF, 0xAE, 0x8B]
}

// MARK: - History Operations

enum AiDexHistoryOp {
    /// GET_HISTORIES operation code
    static let getHistories: UInt16 = 515

    /// GET_HISTORIES_RAW operation code
    static let getHistoriesRaw: UInt16 = 516

    /// GET_CALIBRATION operation code
    static let getCalibration: UInt16 = 519

    /// AUTO_UPDATE_CALIBRATION operation code
    static let autoUpdateCalibration: UInt16 = 65026

    /// GET_BROADCAST_DATA operation code
    static let getBroadcastData: UInt16 = 257

    /// Row size for history records (2 bytes per row)
    static let historyRowSize = 2

    /// Row size for calibration records (8 bytes per row)
    static let calibrationRowSize = 8
}

// MARK: - Broadcast Advertisement Parsing (Company ID 0x0059)

/// Parsed result from an AiDex BLE advertisement's manufacturer data.
struct AiDexBroadcastReading: CustomStringConvertible {
    /// Glucose value in mg/dL (10-bit packed: lo | (carry & 0x03) << 8)
    let glucoseMgDl: Int
    /// Simple 8-bit glucose from byte 5 (fallback for values <= 255)
    let glucoseFallback: Int
    /// Time offset in minutes since sensor start (u32 LE)
    let timeOffsetMinutes: UInt32
    /// Trend value (signed i8)
    let trend: Int8
    /// Device name from advertisement
    let deviceName: String

    var description: String {
        "AiDexBroadcast(glucose=\(glucoseMgDl) mg/dL, fallback=\(glucoseFallback), offset=\(timeOffsetMinutes)min, trend=\(trend))"
    }

    /// The best glucose value to use (packed 10-bit, with fallback to 8-bit)
    var bestGlucose: Int {
        // If packed glucose is in valid range, use it. Otherwise fall back to 8-bit.
        if glucoseMgDl >= AiDexBroadcastParser.minValidGlucose, glucoseMgDl <= AiDexBroadcastParser.maxValidGlucose {
            return glucoseMgDl
        }
        return glucoseFallback
    }

    /// Convert trend byte to GlucoseTrend
    var glucoseTrend: GlucoseTrend {
        switch trend {
        case _ where trend > 2: return .risingQuickly
        case _ where trend > 0: return .rising
        case 0: return .stable
        case _ where trend > -3: return .falling
        default: return .fallingQuickly
        }
    }
}

/// Parses AiDex glucose data from BLE advertisement manufacturer data.
///
/// The AiDex sensor broadcasts glucose in BLE advertisements with
/// company ID 0x0059 (89 decimal). This works WITHOUT any GATT
/// connection or handshake — the sensor continuously advertises
/// current glucose data.
///
/// Byte layout of manufacturer data payload (after company ID):
///   Bytes 0-3: timeOffset in minutes (u32 LE)
///   Byte 4:    trend (i8, signed)
///   Byte 5:    glucose low byte (u8, mg/dL)
///   Byte 6:    glucose carry byte (bits 0-1 are high 2 bits for 10-bit packed glucose)
///   Bytes 7+:  additional data (flags, quality, more glucose triplets)
///
/// Port of AiDexSensor.kt parseBroadcastData() (lines 7054-7069)
/// and AiDexProbe.kt (lines 309-394).
enum AiDexBroadcastParser {
    /// AiDex manufacturer company ID (Bluetooth SIG)
    static let companyID: UInt16 = 0x0059 // 89 decimal

    /// Minimum manufacturer data payload size (after company ID) to extract glucose
    static let minimumPayloadSize = 7 // need at least bytes 0-6

    /// Minimum time between stored broadcast readings (50 seconds, matches Android)
    static let minStoreIntervalSeconds: TimeInterval = 50.0

    /// Minimum valid glucose in mg/dL — 20, matching the vendor app; 30 dropped real lows.
    static let minValidGlucose: Int = 20

    /// Maximum valid glucose in mg/dL
    static let maxValidGlucose: Int = 500

    /// Maximum valid time offset in minutes (30 days, matches Android MAX_OFFSET_DAYS)
    static let maxOffsetMinutes: UInt32 = 30 * 24 * 60

    /// Parse manufacturer data payload (bytes AFTER the 2-byte company ID).
    ///
    /// CoreBluetooth already strips the company ID from `CBAdvertisementDataManufacturerDataKey`.
    /// Actually, CoreBluetooth includes the company ID as the first 2 bytes of the Data.
    /// So we need to strip them ourselves.
    ///
    /// - Parameters:
    ///   - rawManufacturerData: The raw manufacturer data from CoreBluetooth (includes 2-byte company ID prefix)
    ///   - deviceName: Device name from advertisement
    /// - Returns: Parsed broadcast reading, or nil if data is invalid
    static func parse(rawManufacturerData: Data, deviceName: String) -> AiDexBroadcastReading? {
        // CoreBluetooth manufacturer data format: [companyID_lo, companyID_hi, payload...]
        guard rawManufacturerData.count >= 2 else { return nil }

        let companyIDFromData = UInt16(rawManufacturerData[0]) | (UInt16(rawManufacturerData[1]) << 8)
        guard companyIDFromData == companyID else { return nil }

        // Strip company ID to get payload
        let payload = rawManufacturerData.dropFirst(2)
        return parsePayload(Data(payload), deviceName: deviceName)
    }

    /// Parse the payload bytes (after company ID is stripped).
    ///
    /// - Parameters:
    ///   - payload: Manufacturer data payload (without company ID)
    ///   - deviceName: Device name from advertisement
    /// - Returns: Parsed broadcast reading, or nil if invalid
    static func parsePayload(_ payload: Data, deviceName: String) -> AiDexBroadcastReading? {
        guard payload.count >= minimumPayloadSize else {
            dlog("[BCAST-PARSE] payload too short: \(payload.count) < \(minimumPayloadSize)")
            return nil
        }

        // Filter out Bubble Mini devices: data[1] == 0x1A is Bubble Mini
        // (from AiDexProbe.kt line 334-336)
        if (payload[1] & 0xFF) == 0x1A {
            dlog("[BCAST-PARSE] Bubble Mini filter: payload[1]=0x1A, skipping")
            return nil
        }

        // Bytes 0-3: timeOffset in minutes (u32 LE)
        let timeOffsetMinutes = UInt32(payload[0]) |
            (UInt32(payload[1]) << 8) |
            (UInt32(payload[2]) << 16) |
            (UInt32(payload[3]) << 24)

        // Validate offset
        guard timeOffsetMinutes > 0, timeOffsetMinutes <= maxOffsetMinutes else {
            dlog("[BCAST-PARSE] offset out of range: \(timeOffsetMinutes) (max \(maxOffsetMinutes))")
            return nil
        }

        // Byte 4: trend (signed i8)
        let trend = Int8(bitPattern: payload[4])

        // Bytes 5-6: packed glucose (10-bit)
        // Port of decodePackedGlucoseMgDl(): lo | ((carry & 0x03) << 8)
        let glucoseLo = Int(payload[5] & 0xFF)
        let glucoseCarry = Int(payload[6] & 0xFF)
        let packedGlucose = glucoseLo | ((glucoseCarry & 0x03) << 8)

        // Simple 8-bit fallback
        let fallbackGlucose = glucoseLo

        // Validate glucose range
        let bestGlucose = (packedGlucose >= minValidGlucose && packedGlucose <= maxValidGlucose)
            ? packedGlucose : fallbackGlucose
        guard bestGlucose >= minValidGlucose, bestGlucose <= maxValidGlucose else {
            dlog("[BCAST-PARSE] glucose out of range: packed=\(packedGlucose), fallback=\(fallbackGlucose)")
            return nil
        }

        return AiDexBroadcastReading(
            glucoseMgDl: packedGlucose,
            glucoseFallback: fallbackGlucose,
            timeOffsetMinutes: timeOffsetMinutes,
            trend: trend,
            deviceName: deviceName
        )
    }
}

// MARK: - CRC-8/MAXIM (Dallas/Dow CRC)

/// CRC-8/MAXIM checksum used by the AiDex vendor library (LibChecksum_GetChecksum8Bit).
///
/// Polynomial: 0x31 (x^8 + x^5 + x^4 + 1), reflected I/O.
/// Also known as CRC-8/Dallas, CRC-8/DOW, CRC-8/1-Wire.
///
/// Used to verify BOND data integrity: the 17th byte of the decrypted BOND response
/// must equal CRC-8/MAXIM of the first 16 bytes (the session key).
///
/// Source: extracted from libblecomm-lib.so at address 0x3a34d (256-byte lookup table)
/// and verified against all three BOND exchanges in the HCI trace.
enum AiDexCRC8 {
    /// 256-byte CRC-8/MAXIM lookup table (poly=0x31, reflected)
    static let table: [UInt8] = [
        0x00, 0x5E, 0xBC, 0xE2, 0x61, 0x3F, 0xDD, 0x83, 0xC2, 0x9C, 0x7E, 0x20, 0xA3, 0xFD, 0x1F, 0x41,
        0x9D, 0xC3, 0x21, 0x7F, 0xFC, 0xA2, 0x40, 0x1E, 0x5F, 0x01, 0xE3, 0xBD, 0x3E, 0x60, 0x82, 0xDC,
        0x23, 0x7D, 0x9F, 0xC1, 0x42, 0x1C, 0xFE, 0xA0, 0xE1, 0xBF, 0x5D, 0x03, 0x80, 0xDE, 0x3C, 0x62,
        0xBE, 0xE0, 0x02, 0x5C, 0xDF, 0x81, 0x63, 0x3D, 0x7C, 0x22, 0xC0, 0x9E, 0x1D, 0x43, 0xA1, 0xFF,
        0x46, 0x18, 0xFA, 0xA4, 0x27, 0x79, 0x9B, 0xC5, 0x84, 0xDA, 0x38, 0x66, 0xE5, 0xBB, 0x59, 0x07,
        0xDB, 0x85, 0x67, 0x39, 0xBA, 0xE4, 0x06, 0x58, 0x19, 0x47, 0xA5, 0xFB, 0x78, 0x26, 0xC4, 0x9A,
        0x65, 0x3B, 0xD9, 0x87, 0x04, 0x5A, 0xB8, 0xE6, 0xA7, 0xF9, 0x1B, 0x45, 0xC6, 0x98, 0x7A, 0x24,
        0xF8, 0xA6, 0x44, 0x1A, 0x99, 0xC7, 0x25, 0x7B, 0x3A, 0x64, 0x86, 0xD8, 0x5B, 0x05, 0xE7, 0xB9,
        0x8C, 0xD2, 0x30, 0x6E, 0xED, 0xB3, 0x51, 0x0F, 0x4E, 0x10, 0xF2, 0xAC, 0x2F, 0x71, 0x93, 0xCD,
        0x11, 0x4F, 0xAD, 0xF3, 0x70, 0x2E, 0xCC, 0x92, 0xD3, 0x8D, 0x6F, 0x31, 0xB2, 0xEC, 0x0E, 0x50,
        0xAF, 0xF1, 0x13, 0x4D, 0xCE, 0x90, 0x72, 0x2C, 0x6D, 0x33, 0xD1, 0x8F, 0x0C, 0x52, 0xB0, 0xEE,
        0x32, 0x6C, 0x8E, 0xD0, 0x53, 0x0D, 0xEF, 0xB1, 0xF0, 0xAE, 0x4C, 0x12, 0x91, 0xCF, 0x2D, 0x73,
        0xCA, 0x94, 0x76, 0x28, 0xAB, 0xF5, 0x17, 0x49, 0x08, 0x56, 0xB4, 0xEA, 0x69, 0x37, 0xD5, 0x8B,
        0x57, 0x09, 0xEB, 0xB5, 0x36, 0x68, 0x8A, 0xD4, 0x95, 0xCB, 0x29, 0x77, 0xF4, 0xAA, 0x48, 0x16,
        0xE9, 0xB7, 0x55, 0x0B, 0x88, 0xD6, 0x34, 0x6A, 0x2B, 0x75, 0x97, 0xC9, 0x4A, 0x14, 0xF6, 0xA8,
        0x74, 0x2A, 0xC8, 0x96, 0x15, 0x4B, 0xA9, 0xF7, 0xB6, 0xE8, 0x0A, 0x54, 0xD7, 0x89, 0x6B, 0x35
    ]

    /// Compute CRC-8/MAXIM over the given bytes.
    ///
    /// Algorithm (from libblecomm-lib.so `LibChecksum_GetChecksum8Bit` at 0x8cd50):
    /// ```
    /// accumulator = 0
    /// for each byte in data:
    ///     accumulator = TABLE[byte ^ accumulator]
    /// return accumulator
    /// ```
    static func checksum(_ data: [UInt8]) -> UInt8 {
        var acc: UInt8 = 0
        for byte in data {
            acc = table[Int(byte ^ acc)]
        }
        return acc
    }

    /// Compute CRC-8/MAXIM over Data.
    static func checksum(_ data: Data) -> UInt8 {
        var acc: UInt8 = 0
        for byte in data {
            acc = table[Int(byte ^ acc)]
        }
        return acc
    }
}

// MARK: - CRC-16/CCITT-FALSE

/// CRC-16/CCITT-FALSE checksum used as a 2-byte trailer on all F002 commands and responses.
///
/// Parameters: polynomial=0x1021, initial=0xFFFF, refIn=false, refOut=false, xorOut=0x0000.
/// The CRC is stored as little-endian u16 (low byte first) in wire format.
///
/// Verified against ALL observed F002 commands and responses in the HCI trace:
/// - `10 C1 F3` (POST_BOND_CONFIG): CRC-16(0x10) = 0xF3C1 → LE [C1, F3]
/// - `11 E0 E3` (GET_START_TIME): CRC-16(0x11) = 0xE3E0 → LE [E0, E3]
/// - `21 B3 D5` (GET_DEVICE_INFO): CRC-16(0x21) = 0xD5B3 → LE [B3, D5]
/// - `F2 AD 2E` (DELETE_BOND): CRC-16(0xF2) = 0x2EAD → LE [AD, 2E]
enum AiDexCRC16 {
    /// Compute CRC-16/CCITT-FALSE over the given data.
    ///
    /// Algorithm:
    /// ```
    /// crc = 0xFFFF
    /// for each byte:
    ///     crc ^= UInt16(byte) << 8
    ///     for 0..<8:
    ///         if crc & 0x8000 != 0:
    ///             crc = (crc << 1) ^ 0x1021
    ///         else:
    ///             crc = crc << 1
    /// return crc
    /// ```
    static func checksum(_ data: [UInt8]) -> UInt16 {
        var crc: UInt16 = 0xFFFF
        for byte in data {
            crc ^= UInt16(byte) << 8
            for _ in 0 ..< 8 {
                if crc & 0x8000 != 0 {
                    crc = (crc << 1) ^ 0x1021
                } else {
                    crc = crc << 1
                }
            }
        }
        return crc
    }

    /// Compute CRC-16/CCITT-FALSE over Data.
    static func checksum(_ data: Data) -> UInt16 {
        checksum(Array(data))
    }

    /// Build a complete F002 command with CRC-16 trailer.
    ///
    /// Wire format: `[opcode, ...params..., CRC16_lo, CRC16_hi]`
    ///
    /// Examples:
    /// - `makeCommand(0x11)` → `[0x11, 0xE0, 0xE3]` (GET_START_TIME, no params)
    /// - `makeCommand(0x24, 0x10, 0x3C)` → `[0x24, 0x10, 0x3C, CRC_lo, CRC_hi]` (GET_HISTORIES, offset=0x3C10)
    static func makeCommand(_ opcode: UInt8, _ params: UInt8...) -> Data {
        makeCommand(opcode, params)
    }

    /// Build a complete F002 command from opcode + parameter array + CRC-16 trailer.
    static func makeCommand(_ opcode: UInt8, _ params: [UInt8]) -> Data {
        var payload = [opcode] + params
        let crc = checksum(payload)
        payload.append(UInt8(crc & 0xFF)) // CRC low byte
        payload.append(UInt8((crc >> 8) & 0xFF)) // CRC high byte
        return Data(payload)
    }

    /// Build a complete F002 command from opcode + u16 LE parameter + CRC-16 trailer.
    ///
    /// Wire format: `[opcode, param_lo, param_hi, CRC16_lo, CRC16_hi]` (5 bytes)
    ///
    /// Used for GET_HISTORIES (0x24) and GET_HISTORIES_RAW (0x23) with a u16 offset parameter.
    static func makeCommandWithU16(_ opcode: UInt8, param: UInt16) -> Data {
        let paramLo = UInt8(param & 0xFF)
        let paramHi = UInt8((param >> 8) & 0xFF)
        return makeCommand(opcode, paramLo, paramHi)
    }

    /// Validate CRC-16 trailer on an F002 response.
    ///
    /// Returns true if the last 2 bytes are a valid CRC-16/CCITT-FALSE of all preceding bytes.
    static func validateResponse(_ data: Data) -> Bool {
        guard data.count >= 3 else { return false } // At minimum: 1 byte payload + 2 byte CRC
        let payload = Array(data.dropLast(2))
        let expectedCRC = checksum(payload)
        let actualCRC = UInt16(data[data.count - 2]) | (UInt16(data[data.count - 1]) << 8)
        return expectedCRC == actualCRC
    }
}

// MARK: - F002 Wire Opcodes

/// Wire opcodes for F002 commands, as observed in the Android HCI trace.
///
/// These are the actual bytes written to F002 (before encryption).
/// NOT the same as the Android Java operation codes (AidexXOperation).
///
/// Mapping from Android Java ops to wire opcodes:
/// - GET_DEVICE_INFO (0x0100) → wire 0x21
/// - GET_START_TIME (0x0201) → wire 0x11
/// - GET_HISTORY_RANGE (0x0202) → wire 0x22
/// - GET_HISTORIES (0x0203) → wire 0x24
/// - GET_HISTORIES_RAW (0x0204) → wire 0x23
/// - GET_CALIBRATION_RANGE (0x0206) → wire 0x26
/// - RESET (0x0F00) → wire 0xF0
/// - SHELF_MODE (0x0F01) → wire 0xF1
/// - DELETE_BOND (0x0F02) → wire 0xF2
/// - CLEAR_STORAGE (0x0F03) → wire 0xF3
///
/// NOTE: The 0xF0-0xF3 maintenance opcodes were confirmed by reverse-engineering
/// `AidexXController` in `libblecomm-lib.so` (ARM64 disassembly at 0x53a54-0x53af0).
/// Previously DELETE_BOND was incorrectly mapped to 0xB4 — the correct wire opcode is 0xF2.
enum AiDexF002Opcode {
    /// Post-BOND configuration (always sent after session key extraction)
    static let postBondConfig: UInt8 = 0x10

    /// Get sensor start time and current offset
    static let getStartTime: UInt8 = 0x11

    /// Start new sensor (set activation datetime)
    /// Confirmed by ARM64 disassembly of `AidexXController::newSensor()` at 0x5a020:
    ///   sendCommand(opcode=0x20, data=buffer, length=9, flag=false)
    /// Java operation ID 0x0200 → wire opcode 0x20.
    /// Payload: [year_lo, year_hi, month, day, hour, minute, second, tz_quarters, dst_quarters]
    static let setNewSensor: UInt8 = 0x20

    /// Get device info (activation date, firmware, model)
    static let getDeviceInfo: UInt8 = 0x21

    /// Get history range (briefStart, rawStart, newest offset)
    static let getHistoryRange: UInt8 = 0x22

    /// Get raw history page (2-byte entries: raw_glucose + flags)
    static let getHistoriesRaw: UInt8 = 0x23

    /// Get brief/calibrated history page (2-byte entries: sensor_glucose + flags, 10-bit packed)
    static let getHistories: UInt8 = 0x24

    /// Set calibration (send blood glucose reference to sensor)
    /// Inferred from JNI: calibration(int glucoseMgDl, int timeOffsetMinutes)
    /// Wire: [0x25, glucose_lo, glucose_hi, offset_lo, offset_hi, CRC16_lo, CRC16_hi]
    static let setCalibration: UInt8 = 0x25

    /// Get calibration range (start index, newest index)
    static let getCalibrationRange: UInt8 = 0x26

    /// Get calibration record by index
    /// Wire: [0x27, index_lo, index_hi, CRC16_lo, CRC16_hi]
    static let getCalibration: UInt8 = 0x27

    /// Set config 0x34 (purpose unknown, param=0x01)
    static let setConfig34: UInt8 = 0x34

    /// Set config 0x35 (purpose unknown, param=0x01)
    static let setConfig35: UInt8 = 0x35

    /// Vendor DELETE_BOND (clears sensor's internal bond state)
    /// Confirmed via native lib disassembly: `AidexXController::DeleteBond()` at 0x53abc
    /// sends (0xFF, 0xF2, 0xFF, null, 0) to `BleController::send()`.
    static let deleteBond: UInt8 = 0xF2

    /// Vendor RESET (resets sensor)
    /// Native lib: `AidexXController::reset()` at 0x53a54 sends (0xFF, 0xF0, 0xFF).
    static let reset: UInt8 = 0xF0

    /// Vendor SHELF_MODE (puts sensor into shelf/shipping mode)
    /// Native lib: `AidexXController::shelfMode()` at 0x53a88 sends (0xFF, 0xF1, 0xFF).
    static let shelfMode: UInt8 = 0xF1

    /// Vendor CLEAR_STORAGE (clears sensor's stored history data)
    /// Native lib: `AidexXController::ClearStorage()` at 0x53af0 sends (0xFF, 0xF3, 0xFF).
    static let clearStorage: UInt8 = 0xF3
}

// MARK: - Serial Number Crypto Derivation

/// Derives the AES-128 secret and IV from the sensor serial number.
///
/// The vendor native library (`AidexXController::setSn()` at 0x59b04) derives both
/// the F001 authentication challenge ("secret") and the AES-CFB IV from the sensor's
/// serial number using:
///
/// 1. `ByteUtils::snToBytes()` — converts each ASCII char to a numeric value
/// 2. Two linear transforms applied to the numeric values
/// 3. MD5 digest of each transformed buffer
///
/// **Transform A** (for secret):  `buf[i] = snByte[i] * 13 + 61`  (×0x0D + 0x3D)
/// **Transform B** (for IV):      `buf[i] = snByte[i] * 17 + 19`  (×0x11 + 0x13)
///
/// The secret is written to F001 as the authentication challenge.
/// The IV is used with the PAIR key to AES-CFB decrypt the BOND data.
///
/// **Verified** with sensor `<sensor SN>`:
/// - Secret = `<derived secret>` (matches F001 write in HCI trace)
/// - IV = `<derived IV>`
///
/// Source: reverse-engineered from `libblecomm-lib.so` ARM64 disassembly
public enum AiDexSerialCrypto {
    /// Convert a serial number character to its numeric value.
    ///
    /// Port of `ByteUtils::snToBytes()` at 0x81cac:
    /// - `'0'-'9'` → 0-9  (subtract 0x30)
    /// - `'A'-'Z'` → 10-35 (subtract 0x37)
    /// - `'a'-'z'` → 10-35 (subtract 0x57)
    static func charToNumeric(_ c: Character) -> UInt8 {
        guard let ascii = c.asciiValue else { return 0 }
        if ascii >= 0x30, ascii <= 0x39 { return ascii - 0x30 } // '0'-'9'
        if ascii >= 0x41, ascii <= 0x5A { return ascii - 0x37 } // 'A'-'Z'
        if ascii >= 0x61, ascii <= 0x7A { return ascii - 0x57 } // 'a'-'z'
        return 0
    }

    /// Convert serial number string to numeric byte array.
    ///
    /// The SN should be WITHOUT the "X-" prefix (e.g., "<sensor SN>" not "X-<sensor SN>").
    static func snToBytes(_ sn: String) -> [UInt8] {
        sn.map { charToNumeric($0) }
    }

    /// Derive the 16-byte secret (F001 challenge) from the serial number.
    ///
    /// Algorithm: `MD5(snToBytes(sn).map { $0 * 13 + 61 })`
    ///
    /// This is written to F001 to authenticate with the sensor.
    static func deriveSecret(sn: String) -> [UInt8] {
        let snBytes = snToBytes(sn)
        let transformed = snBytes.map { UInt8(truncatingIfNeeded: Int($0) * 13 + 61) }
        return md5(transformed)
    }

    /// Derive the 16-byte IV from the serial number.
    ///
    /// Algorithm: `MD5(snToBytes(sn).map { $0 * 17 + 19 })`
    ///
    /// This IV is used with the PAIR key to AES-CFB decrypt the BOND data.
    static func deriveIV(sn: String) -> [UInt8] {
        let snBytes = snToBytes(sn)
        let transformed = snBytes.map { UInt8(truncatingIfNeeded: Int($0) * 17 + 19) }
        return md5(transformed)
    }

    /// Strip the advertisement-name prefix from an AiDex serial number.
    ///
    /// The vendor library uses the bare serial (e.g., "<sensor SN>") for crypto derivation,
    /// but the BLE advertisement name can be:
    ///   - "AiDEX X-<sensor SN>"  (full name with model prefix)
    ///   - "X-<sensor SN>"        (short prefix)
    ///   - "<sensor SN>"          (already bare)
    ///
    /// We strip everything up to and including the last "-" if it looks like a prefix.
    /// AiDex serials are 10 alphanumeric characters (e.g., "<sensor SN>", "<sensor SN>").
    public static func stripPrefix(_ serial: String) -> String {
        let trimmed = serial.trimmingCharacters(in: .whitespacesAndNewlines)
        // Every known advertisement prefix ends with a dash; what follows is the bare
        // 10-character serial. Taking the last dash covers "AiDEX X-…", "Lumiflex X-…",
        // "F-…", "VitaTok-…" without hardcoding each rebrand.
        if let dash = trimmed.lastIndex(of: "-") {
            let bare = trimmed[trimmed.index(after: dash)...]
            if bare.count >= 8, bare.count <= 14, bare.allSatisfy({ $0.isLetter || $0.isNumber }) {
                return String(bare)
            }
        }
        return trimmed
    }

    /// Compute MD5 hash of a byte array (returns 16 bytes).
    private static func md5(_ data: [UInt8]) -> [UInt8] {
        var digest = [UInt8](repeating: 0, count: Int(CC_MD5_DIGEST_LENGTH))
        data.withUnsafeBytes { ptr in
            _ = CC_MD5(ptr.baseAddress, CC_LONG(data.count), &digest)
        }
        return digest
    }
}

// MARK: - Sensor State

/// AiDex sensor operational states derived from F002 status notifications
enum AiDexSensorState: UInt8, CustomStringConvertible {
    case unknown = 0
    case warmingUp = 1
    case active = 2
    case expiring = 3
    case expired = 4
    case error = 5
    case shutdown = 6

    var description: String {
        switch self {
        case .unknown: return "Unknown"
        case .warmingUp: return "Warming Up"
        case .active: return "Active"
        case .expiring: return "Expiring"
        case .expired: return "Expired"
        case .error: return "Error"
        case .shutdown: return "Shutdown"
        }
    }

    /// Convert to the app-wide SensorStatus type
    var sensorStatus: SensorStatus {
        switch self {
        case .unknown: return .unknown
        case .warmingUp: return .warmingUp
        case .active: return .active
        case .expiring: return .expiringSoon
        case .expired: return .expired
        case .error,
             .shutdown: return .error
        }
    }
}
