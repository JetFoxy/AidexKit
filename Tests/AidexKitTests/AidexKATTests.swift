@testable import AidexKit
import XCTest

/// Known-answer vectors ported from JugglucoNG's Kotlin test suite.
final class AidexKATTests: XCTestCase {
    func testNISTAESCFBVector() {
        let key: [UInt8] = [
            0x2B, 0x7E, 0x15, 0x16, 0x28, 0xAE, 0xD2, 0xA6,
            0xAB, 0xF7, 0x15, 0x88, 0x09, 0xCF, 0x4F, 0x3C
        ]
        let iv = Data([
            0x00, 0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07,
            0x08, 0x09, 0x0A, 0x0B, 0x0C, 0x0D, 0x0E, 0x0F
        ])
        let plaintext = Data([
            0x6B, 0xC1, 0xBE, 0xE2, 0x2E, 0x40, 0x9F, 0x96,
            0xE9, 0x3D, 0x7E, 0x11, 0x73, 0x93, 0x17, 0x2A
        ])
        let ciphertext = Data([
            0x3B, 0x3F, 0xD9, 0x2E, 0xB7, 0x2D, 0xAD, 0x20,
            0x33, 0x34, 0x49, 0xF8, 0xE8, 0x3C, 0xFB, 0x4A
        ])

        XCTAssertEqual(AiDexCryptoEngine.encryptCFB(data: plaintext, iv: iv, key: key), ciphertext)
        XCTAssertEqual(AiDexCryptoEngine.decryptCFB(data: ciphertext, iv: iv, key: key), plaintext)
    }

    func testCommandCRCVectors() {
        XCTAssertEqual(AiDexCRC16.makeCommand(0x11), Data([0x11, 0xE0, 0xE3]))
        XCTAssertEqual(AiDexCRC16.makeCommand(0x10), Data([0x10, 0xC1, 0xF3]))
        XCTAssertEqual(AiDexCRC16.makeCommand(0x21), Data([0x21, 0xB3, 0xD5]))
        XCTAssertEqual(AiDexCRC16.makeCommand(0xF2), Data([0xF2, 0xAD, 0x2E]))
    }

    func testReferenceDataFrame() throws {
        let frame = try XCTUnwrap(AiDexParser.dataFromHex("010002002B003F844F03860B4302007DCE"))
        let parsed = try XCTUnwrap(AiDexParser.parseDataFrame(frame))

        XCTAssertEqual(parsed.glucoseMgDl, 63)
        XCTAssertEqual(parsed.i1, 8.47, accuracy: 0.001)
        XCTAssertEqual(parsed.i2, 29.5, accuracy: 0.001)
        XCTAssertTrue(parsed.isValid)
    }
}
