import CoreBluetooth
import Foundation

// MARK: - Hardware Calibration (GET/SET/AUTO_UPDATE)

extension AiDexSensorManager {
    /// Send GET_CALIBRATION_RANGE (0x26) to query the sensor's calibration record index range.
    ///
    /// Response: [0x26, 0x01, calStart_u16LE, calNewest_u16LE, CRC16]
    /// On success, triggers paginated GET_CALIBRATION requests for each index.
    func sendGetCalibrationRange() {
        let cmd = AiDexCRC16.makeCommand(AiDexF002Opcode.getCalibrationRange)
        sendEncryptedF002Command(cmd, label: "GET_CALIBRATION_RANGE") { [weak self] response in
            self?.handleCalibrationRangeResponse(response)
        }
    }

    /// Handle GET_CALIBRATION_RANGE response.
    ///
    /// Response payload (after echo opcode + status): [calStart_u16LE, calNewest_u16LE]
    func handleCalibrationRangeResponse(_ data: Data) {
        guard data.count >= 6 else {
            dlog("[AIDEX] GET_CALIBRATION_RANGE response too short: \(data.count) bytes")
            return
        }

        let calStart = UInt16(data[2]) | (UInt16(data[3]) << 8)
        let calNewest = UInt16(data[4]) | (UInt16(data[5]) << 8)

        calibrationRangeStart = calStart
        calibrationNewestIndex = calNewest

        dlog("[AIDEX] GET_CALIBRATION_RANGE: start=\(calStart), newest=\(calNewest)")

        guard calNewest > 0, calStart <= calNewest else {
            dlog("[AIDEX] No calibration records available (start=\(calStart), newest=\(calNewest))")
            return
        }

        // Fetch all calibration records
        calibrationDownloading = true
        sendGetCalibration(index: calStart, through: calNewest)
    }

    /// Send GET_CALIBRATION (0x27) for a specific index, chaining through `lastIndex`.
    ///
    /// Wire: [0x27, index_lo, index_hi, CRC16_lo, CRC16_hi]
    func sendGetCalibration(index: UInt16, through lastIndex: UInt16) {
        let cmd = AiDexCRC16.makeCommandWithU16(AiDexF002Opcode.getCalibration, param: index)
        sendEncryptedF002Command(cmd, label: "GET_CALIBRATION[\(index)]") { [weak self] response in
            guard let self = self else { return }
            self.handleCalibrationResponse(response)

            // Chain to next index if needed
            let nextIndex = index + 1
            if nextIndex <= lastIndex {
                // Small delay between requests (matching Android's Thread.sleep(100))
                let gen = self.connectionGeneration
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
                    guard let self = self, self.connectionGeneration == gen else { return }
                    self.sendGetCalibration(index: nextIndex, through: lastIndex)
                }
            } else {
                self.calibrationDownloading = false
                dlog("[AIDEX] Calibration download complete: \(self.calibrationRecords.count) records")
            }
        }
    }

    /// Handle GET_CALIBRATION response — parse calibration record(s) and merge.
    ///
    /// Uses the existing `AiDexParser.parseCalibrationResponse()` which expects
    /// the payload starting at startIndex (bytes after echo opcode + status).
    func handleCalibrationResponse(_ data: Data) {
        guard data.count >= 4 else {
            dlog("[AIDEX] GET_CALIBRATION response too short: \(data.count) bytes")
            return
        }

        let statusByte = data[1]
        guard statusByte == 0x01 else {
            dlog("[AIDEX] GET_CALIBRATION response: status=0x\(String(statusByte, radix: 16)) (not success)")
            return
        }

        // Strip echo opcode (1 byte) + status (1 byte) + strip CRC (2 bytes) → payload
        guard data.count > 4 else {
            dlog("[AIDEX] GET_CALIBRATION response: no payload after header/CRC")
            return
        }
        let payloadEnd = data.count - 2 // strip CRC16
        let payload = data.subdata(in: 2 ..< payloadEnd)

        let newRecords = AiDexParser.parseCalibrationResponse(payload)
        guard !newRecords.isEmpty else {
            dlog("[AIDEX] GET_CALIBRATION: no records parsed from \(payload.count) bytes")
            return
        }

        mergeCalibrationRecords(newRecords)
    }

    /// Merge new calibration records into the local list, deduplicating by index.
    func mergeCalibrationRecords(_ newRecords: [AiDexCalibrationRecord]) {
        for rec in newRecords {
            calibrationRecords.removeAll { $0.index == rec.index }
            calibrationRecords.append(rec)
        }
        calibrationRecords.sort { $0.index < $1.index }

        // Log and deliver to callback
        for rec in newRecords {
            let valid = isValidCalibrationRecord(rec)
            dlog(
                "[AIDEX] CALIBRATION: index=\(rec.index) glucose=\(rec.referenceGlucoseMgDl)mg/dL offset=\(rec.timeOffsetMinutes)min cf=\(String(format: "%.2f", rec.calibrationFactor)) calOffset=\(String(format: "%.2f", rec.calibrationOffset)) valid=\(valid)"
            )
        }

        onCalibrationRecords?(calibrationRecords, sensorSerial)
    }

    /// Validate a calibration record (matching Android's validation logic).
    func isValidCalibrationRecord(_ record: AiDexCalibrationRecord) -> Bool {
        let maxOffsetDays: UInt16 = 30
        let maxOffsetMinutes = maxOffsetDays * 24 * 60
        return record.timeOffsetMinutes > 0
            && record.timeOffsetMinutes <= maxOffsetMinutes
            && record.referenceGlucoseMgDl >= 30
            && record.referenceGlucoseMgDl <= 500
    }

    /// Send SET_CALIBRATION (0x25) — send a blood glucose reference to the sensor.
    ///
    /// Wire: [0x25, glucose_lo, glucose_hi, offset_lo, offset_hi, CRC16_lo, CRC16_hi]
    ///
    /// - Parameter glucoseMgDl: Blood glucose reference value in mg/dL (e.g., from finger-stick)
    /// - Returns: true if the command was sent
    @discardableResult func sendSetCalibration(glucoseMgDl: Int) -> Bool {
        // Guard: must have session key (encryption required)
        guard vendorSessionKey != nil else {
            dlog("[AIDEX] Cannot send calibration: no session key (handshake not complete)")
            return false
        }

        // Guard: must not be in warmup
        if let warmupEnd = warmupEndTime, Date() < warmupEnd {
            let remaining = Int(warmupEnd.timeIntervalSince(Date()))
            dlog("[AIDEX] Cannot send calibration: sensor is warming up (\(remaining)s remaining)")
            return false
        }

        guard let currentOffset = sensorCurrentOffset, currentOffset > 0 else {
            dlog("[AIDEX] Cannot send calibration: no current sensor offset available")
            return false
        }

        guard glucoseMgDl >= 30, glucoseMgDl <= 500 else {
            dlog("[AIDEX] Cannot send calibration: glucose \(glucoseMgDl) out of range (30-500)")
            return false
        }

        let glucoseU16 = UInt16(glucoseMgDl)
        // Wire format: [0x25, offset_lo, offset_hi, glucose_lo, glucose_hi, CRC16]
        // Confirmed by ARM64 disassembly of AidexXController::calibration() at 0x5a254
        let cmd = AiDexCRC16.makeCommand(
            AiDexF002Opcode.setCalibration,
            UInt8(currentOffset & 0xFF),
            UInt8((currentOffset >> 8) & 0xFF),
            UInt8(glucoseU16 & 0xFF),
            UInt8((glucoseU16 >> 8) & 0xFF)
        )

        dlog("[AIDEX] Sending SET_CALIBRATION: glucose=\(glucoseMgDl)mg/dL, offset=\(currentOffset)min")
        sendEncryptedF002Command(cmd, label: "SET_CALIBRATION") { [weak self] response in
            self?.handleSetCalibrationResponse(response)
        }
        return true
    }

    /// Handle SET_CALIBRATION response.
    func handleSetCalibrationResponse(_ data: Data) {
        // Empty data = timeout (synthetic response from command timeout handler)
        guard data.count >= 2 else {
            dlog("[AIDEX] SET_CALIBRATION: \(data.isEmpty ? "TIMED OUT" : "response too short (\(data.count) bytes)")")
            onCalibrationResult?(
                false,
                data.isEmpty ? "Calibration timed out — no response from sensor" : "Invalid response from sensor"
            )
            return
        }

        let statusByte = data[1]
        if statusByte == 0x01 {
            dlog("[AIDEX] SET_CALIBRATION: SUCCESS — refreshing calibration data")
            onCalibrationResult?(true, "Calibration accepted by sensor")
            // Refresh calibration list to include the new calibration
            sendGetCalibrationRange()
        } else {
            dlog("[AIDEX] SET_CALIBRATION: FAILED (status=0x\(String(statusByte, radix: 16)))")
            onCalibrationResult?(
                false,
                "Sensor rejected calibration (status: 0x\(String(statusByte, radix: 16, uppercase: true)))"
            )
        }
    }

    /// Handle AUTO_UPDATE_CALIBRATION push notification from sensor.
    ///
    /// The sensor pushes this when its internal calibration state changes.
    /// Same payload format as GET_CALIBRATION response.
    func handleAutoUpdateCalibration(_ data: Data) {
        guard data.count >= 4 else {
            dlog("[AIDEX] AUTO_UPDATE_CALIBRATION too short: \(data.count) bytes")
            return
        }

        // Strip echo opcode + status + CRC (same as GET_CALIBRATION)
        let payloadEnd = data.count - 2
        guard payloadEnd > 2 else {
            dlog("[AIDEX] AUTO_UPDATE_CALIBRATION: no payload")
            return
        }
        let payload = data.subdata(in: 2 ..< payloadEnd)

        let newRecords = AiDexParser.parseCalibrationResponse(payload)
        guard !newRecords.isEmpty else {
            dlog("[AIDEX] AUTO_UPDATE_CALIBRATION: no records parsed")
            return
        }

        dlog("[AIDEX] AUTO_UPDATE_CALIBRATION: received \(newRecords.count) record(s)")
        mergeCalibrationRecords(newRecords)
    }
}

// MARK: - CalibrationProvider

extension AiDexSensorManager: CalibrationProvider {
    public var calibrationKind: CalibrationKind { .hardware }

    @discardableResult public func submitFingerCalibration(mgDl: Int) -> Bool {
        sendSetCalibration(glucoseMgDl: mgDl)
    }
}
