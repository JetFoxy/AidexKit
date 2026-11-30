import CommonCrypto
import Foundation
import os.log

// MARK: - Parsed Glucose Reading

/// Result of parsing a 17-byte F003 data frame (Layer A wire format)
struct AiDexGlucoseFrame {
    /// Opcode byte (byte[0]) — determines scaling and frame type
    let opcode: UInt8

    /// Calibrated glucose in mg/dL (after opcode scaling)
    let glucoseMgDl: Float

    /// Raw 10-bit glucose value before scaling
    let rawGlucosePacked: UInt16

    /// Raw channel 1 value (i1 = u16le([8..9]) / 100)
    let i1: Float

    /// Raw channel 2 value (i2 = u16le([10..11]) / 100)
    let i2: Float

    /// CRC-16 from frame tail (u16le([15..16]))
    let crc16: UInt16

    /// Whether this is a valid glucose reading (not sentinel, in range)
    let isValid: Bool
}

/// Result of parsing a 5-byte F003 status/keepalive frame
struct AiDexStatusFrame {
    /// First byte — likely an opcode or status indicator
    let header: UInt8
}

/// A parsed history record from GET_HISTORIES response
struct AiDexHistoryRecord {
    /// Time offset in minutes from sensor start
    public let timeOffsetMinutes: UInt16

    /// Glucose value in mg/dL (10-bit, 0–1023)
    let glucoseMgDl: UInt16

    /// Status bit from byte[1] & 0x04
    let statusBit: Bool

    /// Whether this is the sentinel (1023 = no reading)
    let isSentinel: Bool
}

/// A parsed calibration record from GET_CALIBRATION response
public struct AiDexCalibrationRecord {
    /// Record index
    public let index: Int

    /// Time offset in minutes from sensor start
    public let timeOffsetMinutes: UInt16

    /// Reference glucose in mg/dL
    public let referenceGlucoseMgDl: UInt16

    /// Calibration factor (u16 / 100)
    public let calibrationFactor: Float

    /// Calibration offset (s16 / 100)
    public let calibrationOffset: Float
}

// MARK: - History Fetch Plan

struct AiDexHistoryFetchPlan {
    /// Starting offset for GET_HISTORIES_RAW (0x23) — based on rawStart from the range response.
    let rawFetchStart: UInt16
    /// Starting offset for GET_HISTORIES (0x24) — based on briefStart from the range response.
    let briefFetchStart: UInt16
    /// True when restarting from a stored offset rather than the sensor's history start.
    let isIncremental: Bool
}

/// Decision for how to handle a history-page (0x23 / 0x24) response, given whether
/// the response was empty (timed out) and how many retries have been spent.
/// Mirrors the intent of JugglucoNG native's history-page watchdog (AiDexBleManager.kt:747),
/// adding a single retry before graceful finalization.
enum AiDexHistoryPageOutcome: Equatable {
    case parse
    case retry
    case finalize

    static func decide(responseEmpty: Bool, retryCount: Int, maxRetries: Int) -> AiDexHistoryPageOutcome {
        if !responseEmpty { return .parse }
        if retryCount < maxRetries { return .retry }
        return .finalize
    }
}

// MARK: - Frame Parser

enum AiDexParser {
    private static let logger = Logger(subsystem: "com.iglucco", category: "AiDexParser")

    // MARK: - F003 Frame Classification

    /// Classify an F003 notification by length
    enum FrameType {
        case data // 17 bytes — glucose data
        case status // 5 bytes — status/keepalive
        case unknown // other lengths
    }

    static func classifyFrame(_ data: Data) -> FrameType {
        switch data.count {
        case AiDexFrame.dataFrameLength:
            return .data
        case AiDexFrame.statusFrameLength:
            return .status
        default:
            return .unknown
        }
    }

    // MARK: - 17-Byte Data Frame Parsing (Layer A)

    /// Parse a 17-byte F003 data frame into a glucose reading.
    ///
    /// Layer A wire format:
    /// - byte[0]: opcode/status/scale flag
    /// - bytes[6..7]: glucosePacked (u16 LE), glucose = glucosePacked & 0x03FF
    /// - bytes[8..9]: i1 raw channel (u16 LE / 100)
    /// - bytes[10..11]: i2 raw channel (u16 LE / 100)
    /// - bytes[15..16]: CRC-16 (u16 LE)
    ///
    /// Example: 01 00 02 00 2B 00 3F 84 4F 03 86 0B 43 02 00 7D CE
    ///   glucose = 0x843F & 0x03FF = 63 mg/dL
    ///   i1 = 0x034F / 100 = 8.47
    ///   i2 = 0x0B86 / 100 = 29.50
    ///   crc16 = 0xCE7D
    /// Applies the vendor opcode scale to a raw 10-bit glucose value.
    static func scaledGlucose(raw: UInt16, opcode: UInt8) -> Float {
        Float(raw) * (AiDexOpcode.scalingFactor(for: opcode) ?? 1.0)
    }

    /// The 1023 sentinel is not a reading; the range check applies to the scaled value.
    static func isUsableGlucose(raw: UInt16, opcode: UInt8) -> Bool {
        guard raw != AiDexFrame.sentinelGlucose else { return false }
        let value = scaledGlucose(raw: raw, opcode: opcode)
        return value >= Float(AiDexFrame.minValidGlucose) && value <= Float(AiDexFrame.maxValidGlucose)
    }

    /// Validates a decrypted 17-byte F003 frame's CRC-16 trailer.
    static func isValidDataFrameCRC(_ data: Data) -> Bool {
        guard data.count == AiDexFrame.dataFrameLength else { return false }
        let crc16 = UInt16(data[15]) | (UInt16(data[16]) << 8)
        return crc16 == AiDexCRC16.checksum(data.prefix(15))
    }

    static func parseDataFrame(_ data: Data) -> AiDexGlucoseFrame? {
        guard data.count == AiDexFrame.dataFrameLength else {
            logger.warning("Data frame wrong length: \(data.count), expected \(AiDexFrame.dataFrameLength)")
            return nil
        }

        let opcode = data[0]

        // Extract packed glucose: u16le(bytes[6], bytes[7])
        let glucosePacked = UInt16(data[6]) | (UInt16(data[7]) << 8)
        let rawGlucose = glucosePacked & AiDexFrame.glucoseMask

        // Extract raw channels
        let i1Raw = UInt16(data[8]) | (UInt16(data[9]) << 8)
        let i2Raw = UInt16(data[10]) | (UInt16(data[11]) << 8)
        let i1 = Float(i1Raw) / 100.0
        let i2 = Float(i2Raw) / 100.0

        // Extract CRC from tail and validate
        let crc16 = UInt16(data[15]) | (UInt16(data[16]) << 8)
        let computedCRC = AiDexCRC16.checksum(data.prefix(15))
        guard crc16 == computedCRC else { return nil }

        // Scale before validating: a half-scale 0xD2 frame carrying 600 is a valid 300 mg/dL.
        let glucoseMgDl = scaledGlucose(raw: rawGlucose, opcode: opcode)
        if AiDexOpcode.scalingFactor(for: opcode) == nil {
            logger
                .info(
                    "Unknown opcode 0x\(String(opcode, radix: 16, uppercase: true)) in data frame, using raw glucose \(rawGlucose)"
                )
        }

        let isValid = isUsableGlucose(raw: rawGlucose, opcode: opcode)

        return AiDexGlucoseFrame(
            opcode: opcode,
            glucoseMgDl: glucoseMgDl,
            rawGlucosePacked: glucosePacked,
            i1: i1,
            i2: i2,
            crc16: crc16,
            isValid: isValid
        )
    }

    // MARK: - Vendor Instant Payload Parsing (14-byte format)

    /// Parse glucose from the vendor 14-byte instant payload format.
    ///
    /// Port of AiDexSensor.kt parseVendorInstantPayload() (lines 7685-7766)
    /// and decodePackedGlucoseMgDl() (lines 7557-7562).
    ///
    /// The vendor format is a 14-byte payload:
    ///   [status, calTemp, trend, offsetHi, offsetLo, glucoseLo, glucoseCarry,
    ///    i1Lo, i1Hi, i2Lo, i2Hi, vc, calIndex, ...]
    ///
    /// Glucose extraction:
    ///   glucose = (byte[5] & 0xFF) | ((byte[6] & 0x03) << 8)  — 10-bit value in mg/dL
    ///
    /// For 17-byte F003 frames, tries a sliding 14-byte window at offsets 0, 1, 2, 3.
    ///
    /// Returns nil if no valid glucose is found.
    static func parseVendorPayload(_ data: Data) -> (glucoseMgDl: Float, offset: Int)? {
        // Need at least 7 bytes for glucose extraction (offset + 7 for the 10-bit pair)
        guard data.count >= 7 else { return nil }

        // For 17-byte frames, try sliding window offsets
        let maxOffset = max(0, min(data.count - 7, 3))

        for offset in 0 ... maxOffset {
            let glucoseLo = data[data.startIndex + offset + 5]
            let glucoseCarry = data[data.startIndex + offset + 6]

            // 10-bit glucose: low byte | (carry & 0x03) << 8
            let glucose = UInt16(glucoseLo) | (UInt16(glucoseCarry & 0x03) << 8)

            // Validate range
            if glucose >= AiDexFrame.minValidGlucose, glucose <= AiDexFrame.maxValidGlucose,
               glucose != AiDexFrame.sentinelGlucose
            {
                dlog(
                    "[AIDEX-PARSE] vendorPayload: glucose=\(glucose) mg/dL at offset=\(offset) (lo=0x\(String(format: "%02X", glucoseLo)), carry=0x\(String(format: "%02X", glucoseCarry)))"
                )
                return (glucoseMgDl: Float(glucose), offset: offset)
            }

            // Also try single-byte fallback: byte[5] alone
            let singleByte = Float(glucoseLo)
            if offset == 0, singleByte >= Float(AiDexFrame.minValidGlucose), singleByte <= Float(AiDexFrame.maxValidGlucose) {
                dlog("[AIDEX-PARSE] vendorPayload: single-byte glucose=\(singleByte) mg/dL at offset=\(offset)")
                return (glucoseMgDl: singleByte, offset: offset)
            }
        }

        return nil
    }

    // MARK: - 5-Byte Status Frame Parsing

    /// Parse a 5-byte F003 status/keepalive frame.
    /// These appear between 17-byte data frames.
    /// Exact semantics TBD — logged for analysis.
    static func parseStatusFrame(_ data: Data) -> AiDexStatusFrame? {
        guard data.count == AiDexFrame.statusFrameLength else {
            logger.warning("Status frame wrong length: \(data.count), expected \(AiDexFrame.statusFrameLength)")
            return nil
        }

        return AiDexStatusFrame(
            header: data[0]
        )
    }

    // MARK: - History Parsing (GET_HISTORIES op 515)

    /// Parse a GET_HISTORIES (op 515) response payload.
    ///
    /// Format:
    /// - bytes[0..1]: startOffset (u16 LE) — time offset in minutes
    /// - body: N * 2-byte rows
    ///   - row glucose = b0 | ((b1 & 0x03) << 8) — 10-bit value
    ///   - row status bit = (b1 & 0x04)
    static func parseHistoryResponse(_ data: Data) -> [AiDexHistoryRecord] {
        guard data.count >= 4 else {
            logger.warning("History response too short: \(data.count) bytes")
            return []
        }

        let startOffset = UInt16(data[0]) | (UInt16(data[1]) << 8)
        let bodyData = data.subdata(in: 2 ..< data.count)
        let rowCount = bodyData.count / AiDexHistoryOp.historyRowSize
        var records: [AiDexHistoryRecord] = []
        records.reserveCapacity(rowCount)

        for i in 0 ..< rowCount {
            let offset = i * AiDexHistoryOp.historyRowSize
            let b0 = bodyData[bodyData.startIndex + offset]
            let b1 = bodyData[bodyData.startIndex + offset + 1]

            let glucose = UInt16(b0) | (UInt16(b1 & 0x03) << 8)
            let statusBit = (b1 & 0x04) != 0
            let isSentinel = glucose == AiDexFrame.sentinelGlucose

            // Each row is 1 minute apart from startOffset
            let timeOffset = startOffset + UInt16(i)

            records.append(AiDexHistoryRecord(
                timeOffsetMinutes: timeOffset,
                glucoseMgDl: glucose,
                statusBit: statusBit,
                isSentinel: isSentinel
            ))
        }

        logger.info("Parsed \(records.count) history records starting at offset \(startOffset)")
        return records
    }

    // MARK: - Calibration Parsing (GET_CALIBRATION op 519)

    /// Parse a GET_CALIBRATION (op 519) or AUTO_UPDATE_CALIBRATION (op 65026) response.
    ///
    /// Format:
    /// - bytes[0..1]: startIndex (u16 LE)
    /// - body: N * 8-byte rows:
    ///   - [0..1] timeOffsetMin (u16 LE)
    ///   - [2..3] referenceGlucoseMgDl (u16 LE)
    ///   - [4..5] cf (u16 LE / 100)
    ///   - [6..7] offset (s16 LE / 100)
    static func parseCalibrationResponse(_ data: Data) -> [AiDexCalibrationRecord] {
        guard data.count >= 10 else { // 2-byte header + at least 1 row of 8 bytes
            logger.warning("Calibration response too short: \(data.count) bytes")
            return []
        }

        let startIndex = UInt16(data[0]) | (UInt16(data[1]) << 8)

        // Reject implausible startIndex values
        guard startIndex <= 10000 else {
            logger.warning("Calibration startIndex implausibly large: \(startIndex)")
            return []
        }

        let bodyData = data.subdata(in: 2 ..< data.count)

        // Reject if body is not a multiple of row size (indicates corrupt data)
        guard bodyData.count % AiDexHistoryOp.calibrationRowSize == 0 else {
            logger.warning("Calibration body size \(bodyData.count) not a multiple of \(AiDexHistoryOp.calibrationRowSize)")
            return []
        }

        let rowCount = bodyData.count / AiDexHistoryOp.calibrationRowSize
        var records: [AiDexCalibrationRecord] = []
        records.reserveCapacity(rowCount)

        for i in 0 ..< rowCount {
            let base = bodyData.startIndex + i * AiDexHistoryOp.calibrationRowSize

            let timeOffset = UInt16(bodyData[base]) | (UInt16(bodyData[base + 1]) << 8)
            let reference = UInt16(bodyData[base + 2]) | (UInt16(bodyData[base + 3]) << 8)
            let cfRaw = UInt16(bodyData[base + 4]) | (UInt16(bodyData[base + 5]) << 8)
            let offsetRaw = Int16(bitPattern: UInt16(bodyData[base + 6]) | (UInt16(bodyData[base + 7]) << 8))

            records.append(AiDexCalibrationRecord(
                index: Int(startIndex) + i,
                timeOffsetMinutes: timeOffset,
                referenceGlucoseMgDl: reference,
                calibrationFactor: Float(cfRaw) / 100.0,
                calibrationOffset: Float(offsetRaw) / 100.0
            ))
        }

        logger.info("Parsed \(records.count) calibration records starting at index \(startIndex)")
        return records
    }

    // MARK: - Broadcast Data Parsing (GET_BROADCAST_DATA op 257)

    /// Parse a GET_BROADCAST_DATA (op 257) response (10 bytes observed).
    ///
    /// Format:
    /// - [0..1] offset (u16 LE)
    /// - [4] trend byte
    /// - [5] glucose (1 byte, calibrated, mg/dL)
    static func parseBroadcastData(_ data: Data) -> (offset: UInt16, trend: UInt8, glucose: UInt8)? {
        guard data.count >= 6 else {
            logger.warning("Broadcast data too short: \(data.count) bytes")
            return nil
        }

        let offset = UInt16(data[0]) | (UInt16(data[1]) << 8)
        let trend = data[4]
        let glucose = data[5]

        return (offset: offset, trend: trend, glucose: glucose)
    }

    // MARK: - Connected Broadcast Parse

    /// Parse a connected-broadcast glucose reading from a decrypted GET_BROADCAST_DATA
    /// (wire 0x11) F002 response. Port of JugglucoNG native `parseBroadcastSamplePayload`
    /// (AiDexBleManager.kt:5767), accounting for the 2-byte echo header (opcode + status)
    /// that precedes the broadcast payload in the F002 response.
    ///
    /// Response layout (after decryption, including echo header):
    ///   data[0..1] = echo header (opcode 0x11, status 0x01)
    ///   data[2..5] = offset minutes (u32 LE, with u16 LE fallback)  — payload[0..3]
    ///   data[6]    = trend                                          — payload[4]
    ///   data[7]    = glucose low byte                               — payload[5]
    ///   data[8]    = glucose carry (bits 0-1 are the 10-bit high)   — payload[6]
    ///   data[9..]  = CRC16
    ///
    /// Returns nil when shorter than 9 bytes, the offset is non-positive / > 30 days,
    /// or the resolved glucose is outside [20, 500] mg/dL.
    static func parseConnectedBroadcast(_ data: Data) -> (offsetMin: UInt16, trend: UInt8, glucoseMgDl: Int)? {
        guard data.count >= 9 else { return nil }

        let minValid = 20, maxValid = 500
        let maxOffsetMinutes = 30 * 24 * 60

        let offset32 = UInt32(data[2]) | (UInt32(data[3]) << 8) | (UInt32(data[4]) << 16) | (UInt32(data[5]) << 24)
        let offset16 = Int(data[2]) | (Int(data[3]) << 8)
        let offsetCandidate = (offset32 > 0 && Int(offset32) <= maxOffsetMinutes) ? Int(offset32) : offset16
        guard offsetCandidate > 0, offsetCandidate <= maxOffsetMinutes else { return nil }

        let trend = data[6]
        let packed = Int(data[7]) | ((Int(data[8]) & 0x03) << 8)
        let fallback = Int(data[7])
        let glucose: Int
        if packed >= minValid, packed <= maxValid {
            glucose = packed
        } else if fallback >= minValid, fallback <= maxValid {
            glucose = fallback
        } else {
            return nil
        }

        return (offsetMin: UInt16(truncatingIfNeeded: offsetCandidate), trend: trend, glucoseMgDl: glucose)
    }

    // MARK: - History Fetch Plan

    /// Compute fetch start offsets for both history streams from a GET_HISTORY_RANGE response.
    ///
    /// 0x23 (GET_HISTORIES_RAW) and 0x24 (GET_HISTORIES) share a common time index but
    /// have separate start offsets in the range response. This function computes the correct
    /// starting point for each stream independently.
    ///
    /// Returns nil when history is already current (storedOffset >= newest → skip fetch).
    static func computeHistoryFetchPlan(
        briefStart: UInt16,
        rawStart: UInt16,
        newest: UInt16,
        storedOffset: Int,
        persistedCount: Int
    ) -> AiDexHistoryFetchPlan? {
        guard newest > 0 else { return nil }

        let stored = UInt16(exactly: storedOffset > 0 ? storedOffset : 0) ?? 0

        // Already current
        if storedOffset > 0, stored >= newest {
            return nil
        }

        // Incremental: stored offset must be beyond rawStart (the later-starting stream).
        // rawStart >= briefStart in practice, so stored >= rawStart implies stored >= briefStart too.
        if storedOffset > 0, stored >= rawStart, stored < newest {
            let expectedEntries = Int(stored - briefStart)
            let isStale = expectedEntries > 100 && persistedCount < expectedEntries / 4
            if !isStale {
                let next = stored + 1
                return AiDexHistoryFetchPlan(
                    rawFetchStart: next,
                    briefFetchStart: next,
                    isIncremental: true
                )
            }
        }

        // Full fetch — each stream from its own start offset
        return AiDexHistoryFetchPlan(
            rawFetchStart: rawStart,
            briefFetchStart: briefStart,
            isIncremental: false
        )
    }

    // MARK: - F002 Handshake Echo Validation

    /// Validate that an F002 notify is an echo of the command we sent.
    /// The echo starts with the same opcode byte as the write.
    static func isHandshakeEcho(sent: Data, received: Data) -> Bool {
        guard !sent.isEmpty, !received.isEmpty else { return false }
        return sent[0] == received[0]
    }

    // MARK: - Logging Helpers

    /// Format a Data blob as hex string for logging
    static func hexString(_ data: Data) -> String {
        data.map { String(format: "%02X", $0) }.joined(separator: " ")
    }

    /// Format a Data blob as a compact hex string (no spaces)
    static func compactHex(_ data: Data) -> String {
        data.map { String(format: "%02X", $0) }.joined()
    }

    /// Convert a hex string (e.g. "BE67CDEE") to Data
    static func dataFromHex(_ hex: String) -> Data {
        let clean = hex.replacingOccurrences(of: " ", with: "")
        var data = Data()
        data.reserveCapacity(clean.count / 2)
        var index = clean.startIndex
        while index < clean.endIndex {
            let nextIndex = clean.index(index, offsetBy: 2)
            if let byte = UInt8(clean[index ..< nextIndex], radix: 16) {
                data.append(byte)
            }
            index = nextIndex
        }
        return data
    }
}

// MARK: - AES-128-CFB Crypto Engine

/// AES-128-CFB encryption/decryption for AiDex vendor-native protocol.
///
/// The AiDex sensor uses a per-connection key exchange:
/// 1. F001 write: SN-derived challenge → F001 notify: PAIR key (16 bytes)
/// 2. F002 READ: 17-byte BOND data, decrypted with PAIR key + SN-derived IV → session key
/// 3. F003 data: decrypted with session key + SN-derived IV (AES-128-CFB)
///
/// All crypto operations use explicit key parameters — there is no hardcoded master key.
public enum AiDexCryptoEngine {
    private static let logger = Logger(subsystem: "com.iglucco", category: "AiDexCrypto")

    // MARK: - Key-Parameterized AES-128-CFB

    /// AES-128-CFB decryption with an explicit key.
    ///
    /// Used for:
    /// - BOND data decryption (key = PAIR key, IV = SN-derived IV)
    /// - F003 glucose data decryption (key = session key, IV = SN-derived IV)
    ///
    /// CFB decrypt algorithm:
    ///   for each block i:
    ///     feedbackBlock = (i == 0) ? IV : ciphertext[i-1]
    ///     encryptedFeedback = AES_ECB_ENCRYPT(key, feedbackBlock)
    ///     plaintext[i] = ciphertext[i] XOR encryptedFeedback
    static func decryptCFB(data: Data, iv: Data, key: [UInt8]) -> Data? {
        guard iv.count == 16, key.count == 16 else { return nil }
        guard !data.isEmpty else { return nil }

        let blockSize = 16
        var result = Data(capacity: data.count)
        var feedback = iv

        var offset = 0
        while offset < data.count {
            let chunkEnd = min(offset + blockSize, data.count)
            let chunkSize = chunkEnd - offset

            guard let encryptedFeedback = ecbEncryptWithKey(block: feedback, key: key) else {
                logger.error("CFB decrypt: ECB encrypt failed at offset \(offset)")
                return nil
            }

            let cipherChunk = data[offset ..< chunkEnd]
            var plainChunk = Data(count: chunkSize)
            for i in 0 ..< chunkSize {
                plainChunk[i] = cipherChunk[cipherChunk.startIndex + i] ^ encryptedFeedback[i]
            }
            result.append(plainChunk)

            if chunkSize == blockSize {
                feedback = Data(cipherChunk)
            }

            offset = chunkEnd
        }

        return result
    }

    /// AES-128-CFB encryption with an explicit key.
    ///
    /// Used for:
    /// - Post-BOND config encryption (key = session key, IV = SN-derived IV)
    /// - F002 command encryption (key = session key, IV = SN-derived IV)
    static func encryptCFB(data: Data, iv: Data, key: [UInt8]) -> Data? {
        guard iv.count == 16, key.count == 16 else { return nil }
        guard !data.isEmpty else { return nil }

        let blockSize = 16
        var result = Data(capacity: data.count)
        var feedback = iv

        var offset = 0
        while offset < data.count {
            let chunkEnd = min(offset + blockSize, data.count)
            let chunkSize = chunkEnd - offset

            guard let encryptedFeedback = ecbEncryptWithKey(block: feedback, key: key) else {
                logger.error("CFB encrypt: ECB encrypt failed at offset \(offset)")
                return nil
            }

            let plainChunk = data[offset ..< chunkEnd]
            var cipherChunk = Data(count: chunkSize)
            for i in 0 ..< chunkSize {
                cipherChunk[i] = plainChunk[plainChunk.startIndex + i] ^ encryptedFeedback[i]
            }
            result.append(cipherChunk)

            if chunkSize == blockSize {
                feedback = cipherChunk
            }

            offset = chunkEnd
        }

        return result
    }

    /// Decrypt the 17-byte BOND data from F002 READ to extract the 16-byte session key.
    ///
    /// The vendor library's `startEncryption()` (at 0x59dd4) performs:
    /// 1. AES-128-CFB-128 decrypt 17 bytes using PAIR key + SN-derived IV
    /// 2. Verify CRC-8/MAXIM: `decrypted[16] == CRC8(decrypted[0..15])`
    /// 3. On success, `decrypted[0..15]` is the session key for F003 decryption
    ///
    /// - Parameters:
    ///   - bondData: 17-byte encrypted BOND response read from F002
    ///   - pairKey: 16-byte PAIR key received from F001 notification
    ///   - iv: 16-byte IV derived from sensor serial number (`AiDexSerialCrypto.deriveIV()`)
    /// - Returns: 16-byte session key on success, nil if decryption or CRC check fails
    static func decryptBondData(bondData: Data, pairKey: [UInt8], iv: [UInt8]) -> [UInt8]? {
        guard bondData.count == 17, pairKey.count == 16, iv.count == 16 else {
            dlog(
                "[AIDEX-CRYPTO] decryptBondData: invalid sizes — bond=\(bondData.count), pairKey=\(pairKey.count), iv=\(iv.count)"
            )
            return nil
        }

        guard let decrypted = decryptCFB(data: bondData, iv: Data(iv), key: pairKey) else {
            dlog("[AIDEX-CRYPTO] decryptBondData: CFB decrypt failed")
            return nil
        }

        let sessionKeyBytes = Array(decrypted.prefix(16))
        let checksumByte = decrypted[16]
        let computedChecksum = AiDexCRC8.checksum(sessionKeyBytes)

        if checksumByte != computedChecksum {
            dlog(
                "[AIDEX-CRYPTO] decryptBondData: CRC-8 mismatch — got 0x\(String(checksumByte, radix: 16, uppercase: true)), expected 0x\(String(computedChecksum, radix: 16, uppercase: true))"
            )
            return nil
        }

        dlog("[AIDEX-CRYPTO] decryptBondData: CRC-8 VERIFIED — session key extracted")
        return sessionKeyBytes
    }

    /// AES-128-ECB encrypt a single 16-byte block with an arbitrary key.
    ///
    /// The fundamental building block for CFB mode. Public for use by
    /// key-parameterized CFB methods.
    static func ecbEncryptWithKey(block: Data, key: [UInt8]) -> Data? {
        guard block.count == 16, key.count == 16 else { return nil }
        guard let out = AESBlockCipher.run(
            CCOperation(kCCEncrypt),
            options: CCOptions(kCCOptionECBMode),
            key: Data(key),
            data: block
        ) else { return nil }
        return out.prefix(16)
    }

    // MARK: - Self-Test (AES-128-CFB Verification)

    /// Run a self-test of the AES-128-CFB implementation using NIST SP 800-38A test vectors.
    /// Logs PASS/FAIL to dlog. Call once at startup for confidence.
    ///
    /// NIST AES-128-CFB128 Test Vector (F.3.13):
    ///   Key:        2b7e151628aed2a6abf7158809cf4f3c
    ///   IV:         000102030405060708090a0b0c0d0e0f
    ///   Plaintext:  6bc1bee22e409f96e93d7e117393172a
    ///   Ciphertext: 3b3fd92eb72dad20333449f8e83cfb4a
    public static func runSelfTest() {
        dlog("[CRYPTO-TEST] ===== AES-128-CFB Self-Test =====")

        // --- NIST Test Vector ---
        let nistKey: [UInt8] = [
            0x2B, 0x7E, 0x15, 0x16, 0x28, 0xAE, 0xD2, 0xA6,
            0xAB, 0xF7, 0x15, 0x88, 0x09, 0xCF, 0x4F, 0x3C
        ]
        let nistIV = Data([
            0x00, 0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07,
            0x08, 0x09, 0x0A, 0x0B, 0x0C, 0x0D, 0x0E, 0x0F
        ])
        let nistPlaintext = Data([
            0x6B, 0xC1, 0xBE, 0xE2, 0x2E, 0x40, 0x9F, 0x96,
            0xE9, 0x3D, 0x7E, 0x11, 0x73, 0x93, 0x17, 0x2A
        ])
        let nistCiphertext = Data([
            0x3B, 0x3F, 0xD9, 0x2E, 0xB7, 0x2D, 0xAD, 0x20,
            0x33, 0x34, 0x49, 0xF8, 0xE8, 0x3C, 0xFB, 0x4A
        ])

        // Test ECB encrypt with NIST key
        let ecbResult = ecbEncryptWithKey(block: nistIV, key: nistKey)
        if let ecb = ecbResult {
            var xored = Data(count: 16)
            for i in 0 ..< 16 { xored[i] = ecb[i] ^ nistPlaintext[i] }
            let ecbXorMatch = (xored == nistCiphertext)
            dlog("[CRYPTO-TEST] NIST ECB(IV) XOR plaintext == ciphertext: \(ecbXorMatch ? "PASS" : "FAIL")")
            if !ecbXorMatch {
                dlog("[CRYPTO-TEST]   Expected: \(AiDexParser.hexString(nistCiphertext))")
                dlog("[CRYPTO-TEST]   Got:      \(AiDexParser.hexString(xored))")
            }
        } else {
            dlog("[CRYPTO-TEST] NIST ECB encrypt failed!")
        }

        // Test CFB round-trip with NIST key
        if let encrypted = encryptCFB(data: nistPlaintext, iv: nistIV, key: nistKey) {
            let encryptMatch = (encrypted == nistCiphertext)
            dlog("[CRYPTO-TEST] NIST CFB encrypt: \(encryptMatch ? "PASS" : "FAIL")")

            if let decrypted = decryptCFB(data: encrypted, iv: nistIV, key: nistKey) {
                let roundTrip = (decrypted == nistPlaintext)
                dlog("[CRYPTO-TEST] NIST CFB round-trip (encrypt→decrypt): \(roundTrip ? "PASS" : "FAIL")")
            } else {
                dlog("[CRYPTO-TEST] NIST CFB decrypt returned nil")
            }
        } else {
            dlog("[CRYPTO-TEST] NIST CFB encrypt returned nil")
        }

        // Test with a random key to verify key-parameterized path
        let testKey: [UInt8] = [
            0xAC, 0x4C, 0x8E, 0xCD, 0xD8, 0x76, 0x1B, 0x51,
            0x2E, 0xEB, 0x95, 0xD7, 0x07, 0x94, 0x29, 0x12
        ]
        let testIV = Data([
            0x48, 0x1B, 0x33, 0x85, 0x5D, 0xD7, 0xB8, 0xB8,
            0xFB, 0xDE, 0x15, 0xDC, 0xE1, 0x11, 0x00, 0x0B
        ])
        let testPlain = Data([
            0x01, 0x00, 0x02, 0x00, 0x2B, 0x00, 0x3F, 0x84,
            0x4F, 0x03, 0x86, 0x0B, 0x43, 0x02, 0x00, 0x7D
        ])

        if let encrypted = encryptCFB(data: testPlain, iv: testIV, key: testKey),
           let decrypted = decryptCFB(data: encrypted, iv: testIV, key: testKey)
        {
            let roundTrip = (decrypted == testPlain)
            dlog("[CRYPTO-TEST] Custom key CFB round-trip: \(roundTrip ? "PASS" : "FAIL")")
        } else {
            dlog("[CRYPTO-TEST] Custom key CFB round-trip: FAIL (encrypt or decrypt returned nil)")
        }

        dlog("[CRYPTO-TEST] ===== Self-Test Complete =====")
    }
}
