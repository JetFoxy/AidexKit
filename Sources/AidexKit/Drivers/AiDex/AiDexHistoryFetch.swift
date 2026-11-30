import CoreBluetooth
import Foundation

// MARK: - Post-BOND Command Sequence

extension AiDexSensorManager {
    /// Execute the post-BOND command sequence that the Android app performs after key exchange.
    ///
    /// Observed sequence from all 3 connections in the HCI trace:
    /// 1. GET_DEVICE_INFO (0x21) → activation date, firmware, model
    /// 2. SET_CONFIG_35 (0x35 0x01) → unknown config
    /// 3. SET_CONFIG_34 (0x34 0x01) → unknown config
    /// 4. GET_START_TIME (0x11) → current time offset
    /// 5. GET_HISTORY_RANGE (0x22) → briefStart, rawStart, newest
    /// 6. GET_CALIBRATION_RANGE (0x26) → calibration range (usually empty)
    /// 7. GET_HISTORIES pages → brief/calibrated history
    /// 8. GET_HISTORIES_RAW pages → raw history
    func sendPostBondCommandSequence() {
        dlog("[AIDEX] ===== STARTING POST-BOND COMMAND SEQUENCE =====")

        // Startup device info (0x10) carries firmware/hardware, the sensor-reported
        // wear days and the model name. Ask for it first; failure must not block the
        // rest of the sequence.
        let startupInfoCmd = AiDexCRC16.makeCommand(AiDexF002Opcode.postBondConfig)
        sendEncryptedF002Command(startupInfoCmd, label: "STARTUP_DEVICE_INFO") { [weak self] response in
            self?.handleStartupInfoResponse(response)
            self?.sendDeviceInfoSequence()
        }
    }

    func sendDeviceInfoSequence() {
        // Step 1: GET_DEVICE_INFO
        let getDeviceInfoCmd = AiDexCRC16.makeCommand(AiDexF002Opcode.getDeviceInfo)
        sendEncryptedF002Command(getDeviceInfoCmd, label: "GET_DEVICE_INFO") { [weak self] response in
            self?.handleDeviceInfoResponse(response)
            // Chain: Step 2 after device info
            self?.sendConfig35()
        }
    }

    func sendConfig35() {
        let cmd = AiDexCRC16.makeCommand(AiDexF002Opcode.setConfig35, 0x01)
        sendEncryptedF002Command(cmd, label: "SET_CONFIG_35") { [weak self] _ in
            dlog("[AIDEX] SET_CONFIG_35 acknowledged")
            self?.sendConfig34()
        }
    }

    func sendConfig34() {
        let cmd = AiDexCRC16.makeCommand(AiDexF002Opcode.setConfig34, 0x01)
        sendEncryptedF002Command(cmd, label: "SET_CONFIG_34") { [weak self] _ in
            dlog("[AIDEX] SET_CONFIG_34 acknowledged")
            self?.sendGetStartTime()
        }
    }

    func sendGetStartTime() {
        let cmd = AiDexCRC16.makeCommand(AiDexF002Opcode.getStartTime)
        sendEncryptedF002Command(cmd, label: "GET_START_TIME") { [weak self] response in
            guard let self = self else { return }
            let isActivated = self.handleStartTimeResponse(response)

            if isActivated {
                // Sensor has a valid start time — proceed with history fetch
                self.sendGetHistoryRange()
            } else if !self.newSensorAttempted {
                // Sensor not activated — auto-activate (once per connection)
                self.newSensorAttempted = true
                dlog("[AIDEX] Auto-activating sensor via SET_NEW_SENSOR")
                self.sendStartNewSensor()
            } else {
                // Already tried activation this connection — proceed anyway
                dlog("[AIDEX] GET_START_TIME still zeros after activation attempt — proceeding with data flow")
                self.sendGetHistoryRange()
            }
        }
    }

    func sendGetHistoryRange() {
        let cmd = AiDexCRC16.makeCommand(AiDexF002Opcode.getHistoryRange)
        sendEncryptedF002Command(cmd, label: "GET_HISTORY_RANGE") { [weak self] response in
            self?.handleHistoryRangeResponse(response)
        }
    }
}

// MARK: - History Range + Page Fetch

extension AiDexSensorManager {
    /// Parse GET_HISTORY_RANGE (0x22) response.
    ///
    /// Format: `[0x22, 0x01, briefStart_u16LE, rawStart_u16LE, newest_u16LE, CRC16_u16LE]`
    /// Total: 10 bytes.
    func handleHistoryRangeResponse(_ data: Data) {
        guard data.count >= 8 else {
            dlog("[AIDEX] GET_HISTORY_RANGE response too short: \(data.count) bytes")
            return
        }

        let briefStart = UInt16(data[2]) | (UInt16(data[3]) << 8)
        let rawStart = UInt16(data[4]) | (UInt16(data[5]) << 8)
        let newest = UInt16(data[6]) | (UInt16(data[7]) << 8)

        historyBriefStart = briefStart
        historyRawStart = rawStart
        historyNewest = newest

        dlog("[AIDEX] GET_HISTORY_RANGE: briefStart=\(briefStart), rawStart=\(rawStart), newest=\(newest)")
        dlog("[AIDEX] History spans \(newest - briefStart) minutes of brief data, \(newest - rawStart) minutes of raw data")

        // Determine starting offset for fetch:
        // - Check if we have a stored last-fetched offset for this sensor (incremental fetch)
        // - Otherwise fetch all available history from briefStart
        guard newest > 0 else {
            dlog("[AIDEX] No history available (newest=0)")
            return
        }

        let storedKey = "aidex_last_history_offset_\(sensorSerial)"
        let storedOffset = stateStore.integer(forKey: storedKey)
        let persistedCount = lookupPersistedReadingCount?(sensorSerial) ?? 0

        guard let plan = AiDexParser.computeHistoryFetchPlan(
            briefStart: briefStart, rawStart: rawStart, newest: newest,
            storedOffset: storedOffset, persistedCount: persistedCount
        ) else {
            dlog(
                "[AIDEX] History already current at offset \(storedOffset) (newest=\(newest), DB has \(persistedCount) readings) — skipping history fetch"
            )
            briefHistoryEntries = []
            rawHistoryEntries = []
            historyBriefFetchComplete = true
            historyRawFetchComplete = true
            historyDownloadActive = false
            sendGetCalibrationRange()
            return
        }

        if plan.isIncremental {
            dlog(
                "[AIDEX] Incremental history fetch: raw from \(plan.rawFetchStart), brief from \(plan.briefFetchStart) (last stored: \(storedOffset), DB has \(persistedCount) readings)"
            )
        } else {
            if storedOffset > 0 {
                stateStore.removeValue(forKey: storedKey)
                dlog(
                    "[AIDEX] STALE incremental offset — forcing full fetch: raw from \(plan.rawFetchStart), brief from \(plan.briefFetchStart)"
                )
            } else {
                dlog("[AIDEX] Full history fetch: raw from \(plan.rawFetchStart), brief from \(plan.briefFetchStart)")
            }
        }

        // Store brief fetch start so handleHistoriesRawResponse can chain the brief fetch correctly.
        historyBriefFetchStart = plan.briefFetchStart

        // Clear previous entries for fresh fetch
        briefHistoryEntries = []
        rawHistoryEntries = []
        historyBriefFetchComplete = false
        historyRawFetchComplete = false
        historyPageRetryCount = 0
        historyDownloadActive = true

        sendGetHistoriesRawPage(startOffset: plan.rawFetchStart)
    }

    /// Fetch a page of brief/sensor history.
    ///
    /// Command: `[0x24, offset_lo, offset_hi, CRC16_lo, CRC16_hi]`
    /// Response: `[0x24, 0x01, startOffset_u16LE, ...2-byte entries..., CRC16_u16LE]`
    func sendGetHistoriesPage(startOffset: UInt16) {
        let cmd = AiDexCRC16.makeCommandWithU16(AiDexF002Opcode.getHistories, param: startOffset)
        sendEncryptedF002Command(
            cmd,
            label: "GET_HISTORIES(\(startOffset))",
            timeout: Self.historyPageTimeout
        ) { [weak self] response in
            self?.handleHistoriesResponse(response, startOffset: startOffset)
        }
    }

    /// Fetch a page of raw history.
    ///
    /// Command: `[0x23, offset_lo, offset_hi, CRC16_lo, CRC16_hi]`
    /// Response: `[0x23, 0x01, startOffset_u16LE, ...2-byte entries..., CRC16_u16LE]`
    func sendGetHistoriesRawPage(startOffset: UInt16) {
        let cmd = AiDexCRC16.makeCommandWithU16(AiDexF002Opcode.getHistoriesRaw, param: startOffset)
        sendEncryptedF002Command(
            cmd,
            label: "GET_HISTORIES_RAW(\(startOffset))",
            timeout: Self.historyPageTimeout
        ) { [weak self] response in
            self?.handleHistoriesRawResponse(response, startOffset: startOffset)
        }
    }

    /// Parse GET_HISTORIES (0x24) response.
    ///
    /// Wire format: `[0x24, 0x01, startOffset_u16LE, ...5-byte entries..., CRC16_u16LE]`
    /// Entry (5 bytes): `[i1_lo, i1_hi, i2_lo, i2_hi, vc]`
    ///   - i1 = u16LE(i1_lo, i1_hi) / 100.0  — raw ADC channel 1
    ///   - i2 = u16LE(i2_lo, i2_hi) / 100.0  — raw ADC channel 2
    ///   - vc = u8(vc) / 100.0               — voltage/calibration
    ///   - sensorGlucose = i1 * 10.0         — matching Android selectVendorRawLane()
    ///   - isValid = !(i1_raw == 0 && i2_raw == 0 && vc_raw == 0)
    ///
    /// NOTE: The Android Kotlin parser uses 2-byte entries because the native C++ library
    /// (`libblecomm-lib.so`) converts the 5-byte wire entries into 2-byte glucose+flags
    /// before passing to Java. Our iOS code parses the wire format directly.
    func handleHistoriesResponse(_ data: Data, startOffset: UInt16) {
        switch AiDexHistoryPageOutcome.decide(responseEmpty: data.isEmpty, retryCount: historyPageRetryCount, maxRetries: 1) {
        case .retry:
            historyPageRetryCount += 1
            dlog("[AIDEX] GET_HISTORIES timed out — retry \(historyPageRetryCount) from offset \(startOffset)")
            sendGetHistoriesPage(startOffset: startOffset)
            return
        case .finalize:
            dlog(
                "[AIDEX] GET_HISTORIES timed out after retry — finalizing brief with \(briefHistoryEntries.count) entries, routing to repository"
            )
            historyBriefFetchComplete = true
            logBriefRawComparison()
            routeMergedHistoryToRepository()
            return
        case .parse:
            historyPageRetryCount = 0
        }

        guard data.count >= 6 else {
            dlog("[AIDEX] GET_HISTORIES response too short: \(data.count) bytes")
            return
        }

        let respOffset = UInt16(data[2]) | (UInt16(data[3]) << 8)
        // Payload = everything between header (4 bytes) and CRC trailer (2 bytes)
        let payloadSize = data.count - 4 - 2
        guard payloadSize >= 0 else {
            dlog("[AIDEX] GET_HISTORIES: no payload data")
            return
        }

        // 5-byte entries: [i1_lo, i1_hi, i2_lo, i2_hi, vc]
        let entrySize = 5
        let entryCount = payloadSize / entrySize
        dlog("[AIDEX] GET_HISTORIES: respOffset=\(respOffset), entries=\(entryCount), payloadBytes=\(payloadSize)")

        var skippedZeroCount = 0
        for i in 0 ..< entryCount {
            let base = 4 + i * entrySize
            guard base + entrySize <= data.count - 2 else { break }

            let i1Raw = UInt16(data[base]) | (UInt16(data[base + 1]) << 8)
            let i2Raw = UInt16(data[base + 2]) | (UInt16(data[base + 3]) << 8)
            let vcRaw = data[base + 4]
            let entryOffset = respOffset + UInt16(i)

            // Skip all-zero entries — invalid/warmup readings
            if i1Raw == 0 && i2Raw == 0 && vcRaw == 0 {
                skippedZeroCount += 1
                if skippedZeroCount <= 3 {
                    dlog("[AIDEX]   brief[\(entryOffset)]: SKIPPING zero entry (invalid/warmup)")
                }
                continue
            }

            let i1 = Float(i1Raw) / 100.0
            let i2 = Float(i2Raw) / 100.0
            // sensorGlucose = i1 * 18.0182 (treating i1 as mmol/L, converting to mg/dL).
            // This gives pre-calibration values close to but distinct from factory-calibrated auto values.
            // Note: rawValue uses i1 * 10 (matching Android's selectVendorRawLane), computed in routeMergedHistoryToRepository.
            let sensorGlucose = min(i1 * 18.0182, 500.0)

            briefHistoryEntries.append((offset: entryOffset, sensorGlucoseMgDl: sensorGlucose, rawI1: i1, rawI2: i2))

            if i < 5 || i == entryCount - 1 {
                dlog(
                    "[AIDEX]   brief[\(entryOffset)]: i1=\(String(format: "%.2f", i1)) i2=\(String(format: "%.2f", i2)) vc=\(String(format: "%.2f", Float(vcRaw) / 100.0)) → sensorGlucose=\(String(format: "%.1f", sensorGlucose)) mg/dL (i1×18), raw=\(String(format: "%.1f", i1 * 10.0)) mg/dL (i1×10)"
                )
            } else if i == 5 {
                dlog("[AIDEX]   ... (\(entryCount - 6) more entries) ...")
            }
        }
        if skippedZeroCount > 0 {
            dlog("[AIDEX] Skipped \(skippedZeroCount) brief entries with all-zero (invalid/warmup)")
        }

        dlog("[AIDEX] Total brief history entries: \(briefHistoryEntries.count)")

        // Check if we need to fetch more brief pages
        let lastEntryOffset = respOffset + UInt16(entryCount)
        if let newest = historyNewest, lastEntryOffset < newest, entryCount > 0 {
            // More pages available — fetch next
            dlog("[AIDEX] Brief history page complete, fetching next page from offset \(lastEntryOffset) (newest=\(newest))")
            sendGetHistoriesPage(startOffset: lastEntryOffset)
        } else {
            // Brief history fetch complete
            historyBriefFetchComplete = true
            dlog("[AIDEX] Brief history fetch complete: \(briefHistoryEntries.count) total entries")

            logBriefRawComparison()
            routeMergedHistoryToRepository()
        }
    }

    /// Parse GET_HISTORIES_RAW (0x23) response.
    ///
    /// Format: `[0x23, 0x01, startOffset_u16LE, ...2-byte entries..., CRC16_u16LE]`
    /// Entry (2 bytes): `[glucose_lo, flags]`
    ///   - glucose = glucose_lo | ((flags & 0x03) << 8) — 10-bit packed, range 0-1023 mg/dL
    ///   - flags bit 2: status, bits 3-4: quality
    ///
    /// Despite the name "RAW", this returns factory-CALIBRATED glucose (what the official app displays).
    /// The Android app's `parseVendorRawHistoryPacked()` with 5-byte entries is for native lib
    /// post-processing, NOT for wire protocol parsing.
    func handleHistoriesRawResponse(_ data: Data, startOffset: UInt16) {
        switch AiDexHistoryPageOutcome.decide(responseEmpty: data.isEmpty, retryCount: historyPageRetryCount, maxRetries: 1) {
        case .retry:
            historyPageRetryCount += 1
            dlog("[AIDEX] GET_HISTORIES_RAW timed out — retry \(historyPageRetryCount) from offset \(startOffset)")
            sendGetHistoriesRawPage(startOffset: startOffset)
            return
        case .finalize:
            dlog(
                "[AIDEX] GET_HISTORIES_RAW timed out after retry — finalizing raw with \(rawHistoryEntries.count) entries, starting brief fetch"
            )
            historyRawFetchComplete = true
            let briefStart = historyBriefFetchStart ?? historyBriefStart ?? startOffset
            sendGetHistoriesPage(startOffset: briefStart)
            return
        case .parse:
            historyPageRetryCount = 0
        }

        guard data.count >= 6 else {
            dlog("[AIDEX] GET_HISTORIES_RAW response too short: \(data.count) bytes")
            return
        }

        let respOffset = UInt16(data[2]) | (UInt16(data[3]) << 8)
        let payloadSize = data.count - 4 - 2
        guard payloadSize >= 0 else {
            dlog("[AIDEX] GET_HISTORIES_RAW: no payload data")
            return
        }

        // 2-byte entries — identical format to brief (0x24) history
        let entrySize = 2
        let entryCount = payloadSize / entrySize
        dlog("[AIDEX] GET_HISTORIES_RAW: respOffset=\(respOffset), entries=\(entryCount), payloadBytes=\(payloadSize)")

        var skippedZeroCount = 0
        for i in 0 ..< entryCount {
            let base = 4 + i * entrySize
            guard base + entrySize <= data.count - 2 else { break }
            let glucoseLo = data[base]
            let flags = data[base + 1]
            let glucose10bit = UInt16(glucoseLo) | ((UInt16(flags) & 0x03) << 8)
            let glucoseMgDl = Float(glucose10bit)
            let entryOffset = respOffset + UInt16(i)

            // Filter out zero-glucose entries — invalid/missing readings
            if glucose10bit == 0 {
                skippedZeroCount += 1
                if skippedZeroCount <= 3 {
                    dlog("[AIDEX]   raw[\(entryOffset)]: SKIPPING zero glucose (invalid)")
                }
                continue
            }

            rawHistoryEntries.append((offset: entryOffset, calibratedGlucoseMgDl: glucoseMgDl))

            if i < 5 || i == entryCount - 1 {
                dlog(
                    "[AIDEX]   raw[\(entryOffset)]: glucose=\(glucoseMgDl) mg/dL (0x\(String(glucoseLo, radix: 16)) flags=0x\(String(flags, radix: 16)))"
                )
            } else if i == 5 {
                dlog("[AIDEX]   ... (\(entryCount - 6) more entries) ...")
            }
        }
        if skippedZeroCount > 0 {
            dlog("[AIDEX] Filtered out \(skippedZeroCount) raw history entries (zero glucose)")
        }

        dlog("[AIDEX] Total raw history entries: \(rawHistoryEntries.count)")

        // Check if we need to fetch more raw pages
        let lastEntryOffset = respOffset + UInt16(entryCount)
        if let newest = historyNewest, lastEntryOffset < newest, entryCount > 0 {
            // More pages available — fetch next
            dlog("[AIDEX] Raw history page complete, fetching next page from offset \(lastEntryOffset) (newest=\(newest))")
            sendGetHistoriesRawPage(startOffset: lastEntryOffset)
        } else {
            // Raw history fetch complete — now start brief history fetch
            historyRawFetchComplete = true
            dlog("[AIDEX] Raw history fetch complete: \(rawHistoryEntries.count) total entries")

            let briefStart = historyBriefFetchStart ?? historyBriefStart ?? startOffset
            dlog("[AIDEX] Starting brief history fetch from offset \(briefStart)")
            sendGetHistoriesPage(startOffset: briefStart)
        }
    }
}

// MARK: - History Merge + Routing

extension AiDexSensorManager {
    /// Log comparison between brief (sensor pre-cal glucose) and raw (calibrated glucose) history for diagnostics.
    /// Brief (0x24) = 5-byte ADC entries, sensorGlucose = i1 * 18.0182 (treating i1 as mmol/L → mg/dL)
    /// Raw (0x23) = factory-calibrated glucose (what official app shows)
    /// Delta = brief(i1×18) - raw(calibrated) — typically small and negative (e.g., -4 mg/dL)
    func logBriefRawComparison() {
        guard !briefHistoryEntries.isEmpty, !rawHistoryEntries.isEmpty else { return }

        let briefDict = Dictionary(
            briefHistoryEntries.map { ($0.offset, (glucose: $0.sensorGlucoseMgDl, i1: $0.rawI1, i2: $0.rawI2)) },
            uniquingKeysWith: { first, _ in first }
        )
        let rawDict = Dictionary(
            rawHistoryEntries.map { ($0.offset, $0.calibratedGlucoseMgDl) },
            uniquingKeysWith: { first, _ in first }
        )
        var diffCount = 0
        for raw in rawHistoryEntries.suffix(5) {
            if let brief = briefDict[raw.offset] {
                let rawMgDl = raw.calibratedGlucoseMgDl
                let delta = rawMgDl - brief.glucose
                diffCount += 1
                dlog(
                    "[AIDEX]   offset \(raw.offset): raw(calibrated)=\(String(format: "%.1f", rawMgDl)) vs brief(i1*10)=\(String(format: "%.1f", brief.glucose)) (delta: \(String(format: "%+.1f", delta))) [i1=\(String(format: "%.2f", brief.i1)) i2=\(String(format: "%.2f", brief.i2))]"
                )
            }
        }
        if diffCount > 0 {
            dlog("[AIDEX] Compared \(diffCount) offsets: raw(calibrated) vs brief(i1*10) — delta is factory calibration offset")
        }
    }

    /// Merge brief (sensor glucose) and raw (calibrated glucose) history entries by offset, then route to repository.
    ///
    /// Data mapping:
    ///   - Brief history (GET_HISTORIES 0x24): 5-byte wire entries (i1/i2/vc ADC data)
    ///     → sensorGlucose = i1 × 18.0182 (pre-cal estimate, treating i1 as mmol/L)
    ///     → rawValue = i1 × 10 (matching Android selectVendorRawLane)
    ///   - Raw history (GET_HISTORIES_RAW 0x23): 2-byte entries, 10-bit packed mg/dL → factory-calibrated glucose
    ///
    /// Stored fields:
    ///   - value (Auto/green line): calibrated glucose from raw history (0x23) — primary display value
    ///   - sensorGlucose (Sensor/blue line): i1 × 18.0182 from brief history (0x24) — pre-cal estimate
    ///   - rawValue (Raw/orange line): i1 × 10 from brief history — matches Android raw
    ///   - rawI1: i1 from brief history (ADC channel 1)
    ///   - rawI2: i2 from brief history (ADC channel 2)
    func routeMergedHistoryToRepository() {
        // Terminal step of the history download — clear the in-flight gate on every exit path.
        historyDownloadActive = false
        guard let activationDate = sensorActivationDate else {
            dlog("[AIDEX] Cannot route history: no activation date available yet")
            return
        }

        let serial = sensorSerial

        // Build lookup dictionaries
        // briefDict: i1*10 sensor glucose + raw ADC data from GET_HISTORIES (0x24)
        // rawDict: factory-calibrated glucose from GET_HISTORIES_RAW (0x23)
        let briefDict = Dictionary(
            briefHistoryEntries.map { ($0.offset, (glucose: $0.sensorGlucoseMgDl, i1: $0.rawI1, i2: $0.rawI2)) },
            uniquingKeysWith: { first, _ in first }
        )
        let rawDict = Dictionary(
            rawHistoryEntries.map { ($0.offset, $0.calibratedGlucoseMgDl) },
            uniquingKeysWith: { first, _ in first }
        )

        // Collect all unique offsets from both sources
        var allOffsets = Set(briefDict.keys)
        allOffsets.formUnion(rawDict.keys)

        guard !allOffsets.isEmpty else {
            dlog("[AIDEX] No history entries to route (both brief and raw empty)")
            return
        }

        var readings: [GlucoseSample] = []

        for offset in allOffsets.sorted() {
            let calibrated = rawDict[offset] ?? 0 // Factory-calibrated (0x23) — Auto/green
            let brief = briefDict[offset]
            let sensorGlucose = brief?.glucose ?? 0 // i1×18.0182 (0x24) — Sensor/blue (pre-cal)
            let i1 = brief?.i1 ?? 0 // ADC channel 1
            let i2 = brief?.i2 ?? 0 // ADC channel 2
            let rawValue = i1 > 0 ? min(i1 * 10.0, 500.0) : Float(0) // i1×10 — Raw/orange (matches Android)

            // Skip offsets with no data, and the 10-bit 1023 sentinel which is not a glucose value.
            guard AiDexHistoryPolicy.isUsableReading(
                calibratedMgDl: calibrated,
                briefMgDl: sensorGlucose
            ) else { continue }

            let timestamp = activationDate.addingTimeInterval(TimeInterval(offset) * 60.0)
            readings.append(GlucoseSample(
                timestamp: timestamp,
                valueMgDl: calibrated,
                rawValue: rawValue,
                rawI1: i1,
                rawI2: i2,
                sensorGlucose: sensorGlucose,
                sensorSerial: serial
            ))
        }

        guard !readings.isEmpty else {
            dlog("[AIDEX] No valid history readings to route (all zero)")
            return
        }

        // Save the highest offset we've fetched for incremental fetch on reconnect
        if let maxOffset = allOffsets.max() {
            let key = "aidex_last_history_offset_\(serial)"
            stateStore.setInteger(Int(maxOffset), forKey: key)
            dlog("[AIDEX] Saved last history offset: \(maxOffset) for sensor \(serial)")
        }

        let briefCount = briefHistoryEntries.count
        let rawCount = rawHistoryEntries.count
        let mergedCount = readings.count
        let firstOffset = allOffsets.min() ?? 0
        let lastOffset = allOffsets.max() ?? 0
        let sensorWithData = readings.filter { $0.sensorGlucose > 0 }.count
        dlog(
            "[AIDEX] Routing \(mergedCount) merged history readings to repository (brief=\(briefCount), raw=\(rawCount), sensorWithData=\(sensorWithData), offsets \(firstOffset)...\(lastOffset))"
        )

        // Compute calibration delta from the most recent entries where both brief and raw exist.
        let briefGlucoseDict = Dictionary(
            briefHistoryEntries.map { ($0.offset, $0.sensorGlucoseMgDl) },
            uniquingKeysWith: { first, _ in first }
        )
        computeCalibrationDelta(briefDict: briefGlucoseDict, rawDict: rawDict, allOffsets: allOffsets)

        onHistoryReadings?(readings)

        // After history is complete, fetch calibration records from the sensor
        sendGetCalibrationRange()
    }

    /// Compute the estimated factory calibration delta from recent history data.
    ///
    /// The delta is `brief - raw`, where:
    ///   - brief (GET_HISTORIES 0x24): sensorGlucose = i1 × 18.0182 (pre-calibration estimate in mg/dL)
    ///   - raw (GET_HISTORIES_RAW 0x23): factory-calibrated glucose (what official app shows)
    ///
    /// The delta is typically small and negative (e.g., -4.0) because the pre-cal estimate
    /// is slightly lower than the factory-calibrated value.
    ///
    /// This delta is used to estimate the sensor (pre-cal) glucose from live F003 data:
    ///   sensorGlucose = F003_glucose + delta
    func computeCalibrationDelta(
        briefDict: [UInt16: Float],
        rawDict: [UInt16: Float],
        allOffsets: Set<UInt16>
    ) {
        // Find offsets where both brief and raw exist
        let pairedOffsets = allOffsets.filter { briefDict[$0] != nil && rawDict[$0] != nil }
        guard !pairedOffsets.isEmpty else {
            dlog("[AIDEX] Cannot compute calibration delta: no paired brief+raw entries")
            return
        }

        // Take the most recent entries (up to 10) for averaging
        let recentOffsets = pairedOffsets.sorted().suffix(10)
        var totalDelta: Float = 0
        for offset in recentOffsets {
            let brief = briefDict[offset]!
            let raw = rawDict[offset]!
            totalDelta += (brief - raw)
        }
        let avgDelta = totalDelta / Float(recentOffsets.count)

        estimatedCalibrationDelta = avgDelta
        hasCalibrationDelta = true

        let oldestSample = recentOffsets.first!
        let newestSample = recentOffsets.last!
        dlog(
            "[AIDEX] Calibration delta estimated: \(String(format: "%+.1f", avgDelta)) mg/dL (from \(recentOffsets.count) entries, offsets \(oldestSample)...\(newestSample))"
        )
    }
}
