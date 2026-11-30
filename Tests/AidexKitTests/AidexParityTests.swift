@testable import AidexKit
import XCTest

final class AidexParityTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_790_000_000)

    func testRebrandedAdvertisementNamesAreRecognized() {
        for name in [
            "AiDEX X-AIDEXTEST01",
            "Lumiflex X-AIDEXTEST01",
            "VistaX-AIDEXTEST01",
            "Smart-AIDEXTEST01",
            "IndiaX-AIDEXTEST01",
            "VitaTok-AIDEXTEST01",
            "F-AIDEXTEST01"
        ] {
            XCTAssertTrue(AiDexAdvertisement.isAiDexDevice(name: name), "\(name) should be recognized")
        }
    }

    func testStripPrefixHandlesFamilyPrefixes() {
        let bare = "AIDEXTEST01"
        for name in [
            "AiDEX X-\(bare)",
            "Linx X-\(bare)",
            "Lumiflex X-\(bare)",
            "VistaX-\(bare)",
            "Smart-\(bare)",
            "IndiaX-\(bare)",
            "VitaTok-\(bare)",
            "F-\(bare)",
            bare
        ] {
            XCTAssertEqual(AiDexSerialCrypto.stripPrefix(name), bare, "\(name) should strip to \(bare)")
        }
    }

    func testReadingPolicyRejectsUnknownOrFutureTimestamps() {
        let nowStartMs: Int64 = 1_790_000_000_000
        let earlierStartMs: Int64 = 1_789_999_000_000

        XCTAssertNil(AiDexReadingGuard.sensorTimestamp(startTimeMs: 0, offsetMinutes: 2, now: now))
        XCTAssertNil(AiDexReadingGuard.sensorTimestamp(startTimeMs: nowStartMs, offsetMinutes: -1, now: now))
        XCTAssertNil(AiDexReadingGuard.sensorTimestamp(startTimeMs: nowStartMs, offsetMinutes: 11, now: now))
        XCTAssertEqual(
            AiDexReadingGuard.sensorTimestamp(startTimeMs: earlierStartMs, offsetMinutes: 2, now: now),
            Date(timeIntervalSince1970: 1_789_999_120)
        )
        XCTAssertFalse(AiDexReadingGuard.isAcceptable(now.addingTimeInterval(601), now: now))
        XCTAssertTrue(AiDexReadingGuard.isAcceptable(now.addingTimeInterval(-3600), now: now))
    }

    func testDataFrameCRCValidationRejectsCorruption() {
        var payload = Data(repeating: 0, count: 15)
        payload[0] = 0x01
        payload[6] = 120
        let crc = AiDexCRC16.checksum(payload)
        var frame = payload + Data([UInt8(truncatingIfNeeded: crc), UInt8(truncatingIfNeeded: crc >> 8)])

        XCTAssertTrue(AiDexParser.isValidDataFrameCRC(frame))
        frame[7] ^= 1
        XCTAssertFalse(AiDexParser.isValidDataFrameCRC(frame))
    }

    func testHistorySentinelIsNotAReading() {
        XCTAssertFalse(AiDexHistoryPolicy.isUsableReading(calibratedMgDl: 1023, briefMgDl: 0))
        XCTAssertFalse(AiDexHistoryPolicy.isUsableReading(calibratedMgDl: 0, briefMgDl: 1023))
        XCTAssertTrue(AiDexHistoryPolicy.isUsableReading(calibratedMgDl: 100, briefMgDl: 0))
        XCTAssertTrue(AiDexHistoryPolicy.isUsableReading(calibratedMgDl: 0, briefMgDl: 100))
    }

    func testSerialIdentityIsCanonicalAcrossNames() {
        XCTAssertEqual(
            AiDexSerialCrypto.stripPrefix("AiDEX X-AIDEXTEST01"),
            AiDexSerialCrypto.stripPrefix("AIDEXTEST01")
        )
    }

    private func frame(opcode: UInt8, raw: UInt16) -> Data {
        var payload = Data(repeating: 0, count: 15)
        payload[0] = opcode
        payload[6] = UInt8(truncatingIfNeeded: raw)
        payload[7] = UInt8(truncatingIfNeeded: raw >> 8)
        let crc = AiDexCRC16.checksum(payload)
        return payload + Data([UInt8(truncatingIfNeeded: crc), UInt8(truncatingIfNeeded: crc >> 8)])
    }

    func testLiveScalingTableAndSentinel() throws {
        let half = try XCTUnwrap(AiDexParser.parseDataFrame(frame(opcode: 0xD2, raw: 600)))
        XCTAssertEqual(half.glucoseMgDl, 300)
        XCTAssertTrue(half.isValid)

        let halfTop = try XCTUnwrap(AiDexParser.parseDataFrame(frame(opcode: 0xD2, raw: 1000)))
        XCTAssertEqual(halfTop.glucoseMgDl, 500)
        XCTAssertTrue(halfTop.isValid)

        let halfOver = try XCTUnwrap(AiDexParser.parseDataFrame(frame(opcode: 0xD2, raw: 1001)))
        XCTAssertFalse(halfOver.isValid)

        let sentinel = try XCTUnwrap(AiDexParser.parseDataFrame(frame(opcode: 0xA1, raw: 1023)))
        XCTAssertFalse(sentinel.isValid)

        let low = try XCTUnwrap(AiDexParser.parseDataFrame(frame(opcode: 0xA1, raw: 19)))
        XCTAssertFalse(low.isValid)
    }

    func testDataFrameRequiresExactLength() {
        XCTAssertNil(AiDexParser.parseDataFrame(Data(repeating: 0, count: 16)))
        XCTAssertNil(AiDexParser.parseDataFrame(Data(repeating: 0, count: 18)))
    }

    func testF002DispatchRequiresValidCRC() {
        XCTAssertTrue(AiDexF002Policy.canDispatch(frame(opcode: 0x21, raw: 0)))
        var corrupt = frame(opcode: 0x21, raw: 0)
        corrupt[3] ^= 1
        XCTAssertFalse(AiDexF002Policy.canDispatch(corrupt))
    }

    func testHeartbeatIdentifierAcceptsOnlyUUIDs() {
        XCTAssertNil(AiDexHeartbeat.identifier("AIDEXTEST01"))
        let uuid = "E9F7A234-6366-4FB4-ACB8-DF3B092D6E72"
        XCTAssertEqual(AiDexHeartbeat.identifier(uuid), uuid)
        XCTAssertEqual(AiDexHeartbeat.identifier(uuid.lowercased()), uuid)
    }

    func testPairKeyVaultSavesLoadsAndRefusesConflicts() {
        let store = InMemorySensorStateStore()
        let key = [UInt8](repeating: 0xAB, count: 16)

        XCTAssertTrue(AiDexPairKeyVault.saveIfAbsent(store, serial: "AiDEX X-AIDEXTEST01", key: key))
        XCTAssertEqual(AiDexPairKeyVault.load(store, serial: "AIDEXTEST01"), key)

        XCTAssertFalse(
            AiDexPairKeyVault.saveIfAbsent(store, serial: "AIDEXTEST01", key: [UInt8](repeating: 0xCD, count: 16))
        )
        XCTAssertEqual(AiDexPairKeyVault.load(store, serial: "AIDEXTEST01"), key)

        AiDexPairKeyVault.clear(store, serial: "AIDEXTEST01")
        XCTAssertNil(AiDexPairKeyVault.load(store, serial: "AIDEXTEST01"))
    }

    func testRuntimePolicyChoosesSavedKeyBeforeFreshPair() {
        XCTAssertEqual(
            AiDexRuntimePolicy.startAction(hasSavedKey: false),
            .freshPair
        )
        XCTAssertEqual(
            AiDexRuntimePolicy.startAction(hasSavedKey: true, resetPending: true),
            .freshPair
        )
        XCTAssertEqual(
            AiDexRuntimePolicy.startAction(hasSavedKey: true, savedKeyExhausted: true, bonded: true),
            .freshPair
        )
        XCTAssertEqual(
            AiDexRuntimePolicy.startAction(hasSavedKey: true, savedKeyExhausted: true, bonded: false),
            .useSavedKey
        )
        XCTAssertEqual(AiDexRuntimePolicy.startAction(hasSavedKey: true), .useSavedKey)

        XCTAssertEqual(AiDexRuntimePolicy.failureAction(failures: 1, maxFailures: 3), .retryCleanGATT)
        XCTAssertEqual(
            AiDexRuntimePolicy.failureAction(failures: 3, maxFailures: 3, freshPairAfterReset: true),
            .restoreSavedKey
        )
        XCTAssertEqual(
            AiDexRuntimePolicy.failureAction(failures: 3, maxFailures: 3, usedSavedKey: true, bonded: true),
            .replaceSavedKey
        )
        XCTAssertEqual(AiDexRuntimePolicy.failureAction(failures: 3, maxFailures: 3), .broadcastOnly)

        XCTAssertEqual(AiDexRuntimePolicy.shortBondAction(replyLength: 17, rereads: 0, maxRereads: 1), .accept)
        XCTAssertEqual(AiDexRuntimePolicy.shortBondAction(replyLength: 1, rereads: 0, maxRereads: 1), .reread)
        XCTAssertEqual(AiDexRuntimePolicy.shortBondAction(replyLength: 1, rereads: 1, maxRereads: 1), .failKeyExchange)
    }
}
