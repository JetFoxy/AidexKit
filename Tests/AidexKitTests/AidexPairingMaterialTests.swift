@testable import AidexKit
import XCTest

final class AidexPairingMaterialTests: XCTestCase {
    func testMaterialRequiresTwoSixteenByteValues() {
        XCTAssertNil(AiDexPairingMaterial(secret: [UInt8](repeating: 1, count: 15), iv: [UInt8](repeating: 2, count: 16)))
        XCTAssertNil(AiDexPairingMaterial(secret: [UInt8](repeating: 1, count: 16), iv: [UInt8](repeating: 2, count: 15)))
        XCTAssertNotNil(AiDexPairingMaterial(secret: [UInt8](repeating: 1, count: 16), iv: [UInt8](repeating: 2, count: 16)))
    }

    func testRegistryPersistsMaterialForCanonicalSerial() {
        let store = InMemorySensorStateStore()
        let secret = [UInt8](repeating: 0xAB, count: 16)
        let iv = [UInt8](repeating: 0xCD, count: 16)
        let serial = "AiDEX X-AIDEXTEST01"

        AiDexPairingMaterialRegistry.shared.remove(serial: serial, store: store)
        XCTAssertTrue(AiDexPairingMaterialRegistry.shared.install(serial: serial, secret: secret, iv: iv, store: store))

        let found = AiDexPairingMaterialRegistry.shared.find(serial: "AIDEXTEST01", store: store)
        XCTAssertEqual(found?.secret, secret)
        XCTAssertEqual(found?.iv, iv)

        AiDexPairingMaterialRegistry.shared.remove(serial: serial, store: store)
        XCTAssertNil(AiDexPairingMaterialRegistry.shared.find(serial: serial, store: store))
    }

    func testKeyGateRequiresKeysForFSeries() {
        XCTAssertTrue(AiDexSetupKeyGate.requiresKeys(advertisedName: "AIDEX F-12345678", observedRequirements: []))
        XCTAssertTrue(
            AiDexSetupKeyGate
                .requiresKeys(advertisedName: "AIDEX X-AIDEXTEST01", observedRequirements: ["AIDEXTEST01"])
        )
        XCTAssertFalse(AiDexSetupKeyGate.requiresKeys(advertisedName: "AIDEX X-AIDEXTEST01", observedRequirements: []))
        XCTAssertFalse(AiDexSetupKeyGate.requiresKeys(advertisedName: nil, observedRequirements: []))
    }

    func testKeyGateAcceptsSavedPairKey() {
        XCTAssertTrue(AiDexSetupKeyGate.hasKeys(serial: "AIDEXTEST01", hasSavedPairKey: true))
        XCTAssertFalse(AiDexSetupKeyGate.hasKeys(serial: "AIDEXTEST01", hasSavedPairKey: false))
    }
}
