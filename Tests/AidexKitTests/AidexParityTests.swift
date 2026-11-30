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
        let startMs: Int64 = 1_789_999_000_000

        XCTAssertNil(AiDexReadingGuard.sensorTimestamp(startTimeMs: 0, offsetMinutes: 2, now: now))
        XCTAssertNil(AiDexReadingGuard.sensorTimestamp(startTimeMs: startMs, offsetMinutes: -1, now: now))
        XCTAssertNil(AiDexReadingGuard.sensorTimestamp(startTimeMs: startMs, offsetMinutes: 11, now: now))
        XCTAssertEqual(
            AiDexReadingGuard.sensorTimestamp(startTimeMs: startMs, offsetMinutes: 2, now: now),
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
}
