import Foundation

/// Model and rated-wear information decoded from the sensor's `0x10` startup reply.
public struct AiDexStartupInfo: Equatable, Sendable {
    public let firmwareVersion: String
    public let hardwareVersion: String
    public let wearDays: Int
    public let modelName: String

    public init(firmwareVersion: String, hardwareVersion: String, wearDays: Int, modelName: String) {
        self.firmwareVersion = firmwareVersion
        self.hardwareVersion = hardwareVersion
        self.wearDays = wearDays
        self.modelName = modelName
    }
}

/// Official default-parameter model families and their rated wear.
///
/// The sensor's own `wear_days` byte always wins; the catalog fills in while the
/// sensor has not supplied one yet. Nothing here stops readings — it only drives
/// the displayed day/expiry information.
public enum AiDexWearProfile {
    private static let ratedDaysBySettingType: [String: Int] = [
        "1034_GX01S": 15,
        "1034_GX02S": 10,
        "1034_GX03S": 8,
        "1034_GXXXS_7": 7,
        "1034_GXXXS_14": 14,
        "1034_GXXXS_16": 16
    ]

    private static let settingTypeByFamily: [String: String] = [
        "GX01S": "1034_GX01S",
        "GX02S": "1034_GX02S",
        "GX03S": "1034_GX03S",
        "GXXXS14": "1034_GXXXS_14",
        "GXXXS16": "1034_GXXXS_16",
        "GXXXS7": "1034_GXXXS_7"
    ]

    public static func normalizeCatalogModelName(_ modelName: String?) -> String? {
        guard let modelName, !modelName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        let normalized = modelName.uppercased().filter { $0.isLetter || $0.isNumber }
        for (family, settingType) in settingTypeByFamily where normalized.contains(family) {
            return settingType
        }
        return nil
    }

    public static func ratedDays(modelName: String?) -> Int? {
        guard let settingType = normalizeCatalogModelName(modelName) else { return nil }
        return ratedDaysBySettingType[settingType]
    }

    public static func resolve(sensorDays: Int?, modelDays: Int?) -> Int? {
        if let sensorDays, sensorDays > 0 { return sensorDays }
        if let modelDays, modelDays > 0 { return modelDays }
        return nil
    }

    public static func resolve(sensorDays: Int?, rememberedSensorDays: Int?, modelDays: Int?) -> Int? {
        resolve(sensorDays: sensorDays?.takeIfPositive ?? rememberedSensorDays?.takeIfPositive, modelDays: modelDays)
    }
}

private extension Int {
    var takeIfPositive: Int? { self > 0 ? self : nil }
}

extension AiDexParser {
    /// Parses `0x10` startup/device info. The response may start with an echo byte,
    /// an ACK byte and a model code before the ASCII model name.
    static func parseStartupDeviceInfo(frame: Data, payloadEndExclusive: Int? = nil) -> AiDexStartupInfo? {
        let end = min(payloadEndExclusive ?? frame.count, frame.count)
        guard end > 1 else { return nil }
        if let payload = parseStartupPayload(frame.subdata(in: 1 ..< end)) { return payload }
        guard end > 2 else { return nil }
        let body = frame.subdata(in: 2 ..< end)
        if let payload = parseStartupPayload(body) { return payload }
        guard frame.count > 1, frame[1] == 0x01, let info = parseStartupBody(body) else { return nil }
        guard info.modelName.unicodeScalars.allSatisfy({ $0.value >= 0x20 && $0.value <= 0x7E }) else { return nil }
        return info
    }

    private static func parseStartupPayload(_ payload: Data) -> AiDexStartupInfo? {
        guard payload.count >= 16 else { return nil }
        let status = UInt16(payload[0]) | (UInt16(payload[1]) << 8)
        guard status == 0 else { return nil }
        return parseStartupBody(payload)
    }

    private static func parseStartupBody(_ payload: Data) -> AiDexStartupInfo? {
        guard payload.count >= 16 else { return nil }
        let firmware = "\(payload[2]).\(payload[3])"
        let hardware = "\(payload[4]).\(payload[5])"
        let wearDays = Int(payload[6])
        let modelBytes = payload.subdata(in: 8 ..< payload.count)
        let ascii = String(decoding: modelBytes, as: UTF8.self)
        let modelName = String(ascii.prefix { $0 != "\0" })
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !modelName.isEmpty else { return nil }
        return AiDexStartupInfo(
            firmwareVersion: firmware,
            hardwareVersion: hardware,
            wearDays: wearDays,
            modelName: modelName
        )
    }
}
