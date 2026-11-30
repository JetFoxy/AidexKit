@testable import AidexKit
import XCTest

final class AidexWearProfileTests: XCTestCase {
    private func frame(wearDays: UInt8, model: String) -> Data {
        var body = Data([0, 0, 1, 7, 1, 8, wearDays, 0x80])
        let ascii = Array(model.utf8)
        body.append(contentsOf: ascii)
        body.append(contentsOf: [UInt8](repeating: 0, count: max(0, 16 - body.count)))
        return Data([0x10, 0x01]) + body
    }

    func testStartupFrameYieldsWearDaysAndModel() throws {
        let info = try XCTUnwrap(AiDexParser.parseStartupDeviceInfo(frame: frame(wearDays: 15, model: "GX-01S")))
        XCTAssertEqual(info.wearDays, 15)
        XCTAssertEqual(info.modelName, "GX-01S")
        XCTAssertEqual(info.firmwareVersion, "1.7")
        XCTAssertEqual(info.hardwareVersion, "1.8")
    }

    func testModelCatalogResolvesRatedWear() {
        XCTAssertEqual(AiDexWearProfile.ratedDays(modelName: "GX-01S"), 15)
        XCTAssertEqual(AiDexWearProfile.ratedDays(modelName: "1034_GX02S"), 10)
        XCTAssertEqual(AiDexWearProfile.ratedDays(modelName: "GX-03S"), 8)
        XCTAssertEqual(AiDexWearProfile.ratedDays(modelName: "LUMI GXXXS-16"), 16)
        XCTAssertNil(AiDexWearProfile.ratedDays(modelName: "unknown"))

        XCTAssertEqual(AiDexWearProfile.resolve(sensorDays: 16, modelDays: 15), 16)
        XCTAssertEqual(AiDexWearProfile.resolve(sensorDays: nil, rememberedSensorDays: 14, modelDays: 15), 14)
        XCTAssertEqual(AiDexWearProfile.resolve(sensorDays: nil, modelDays: 15), 15)
    }

    func testMalformedStartupFrameIsRejected() {
        XCTAssertNil(AiDexParser.parseStartupDeviceInfo(frame: Data([0x10, 0x01])))
        var blank = frame(wearDays: 15, model: "GX-01S")
        for index in 10 ..< blank.count { blank[index] = 0 }
        XCTAssertNil(AiDexParser.parseStartupDeviceInfo(frame: blank))
    }
}
