import Foundation

struct AV2BinaryWriter {
    private(set) var data = Data()

    mutating func int(_ value: Int32) { write(value.bigEndian) }
    mutating func long(_ value: Int64) { write(value.bigEndian) }
    mutating func float(_ value: Float) { write(value.bitPattern.bigEndian) }
    mutating func double(_ value: Double) { write(value.bitPattern.bigEndian) }
    mutating func bool(_ value: Bool) { data.append(value ? 1 : 0) }

    private mutating func write<T: FixedWidthInteger>(_ value: T) {
        var copy = value
        withUnsafeBytes(of: &copy) { data.append(contentsOf: $0) }
    }
}

struct AV2BinaryReader {
    private let data: Data
    private var offset = 0

    init(_ data: Data) { self.data = data }

    var isAtEnd: Bool { offset >= data.count }

    mutating func int() -> Int32? { read() }
    mutating func long() -> Int64? { read() }
    mutating func float() -> Float? { read().map { Float(bitPattern: $0) } }
    mutating func double() -> Double? { read().map { Double(bitPattern: $0) } }
    mutating func bool() -> Bool? {
        guard offset < data.count else { return nil }
        let value = data[data.startIndex + offset]
        offset += 1
        return value != 0
    }

    private mutating func read<T: FixedWidthInteger>() -> T? {
        let size = MemoryLayout<T>.size
        guard offset + size <= data.count else { return nil }
        var value: T = 0
        withUnsafeMutableBytes(of: &value) { bytes in
            bytes.copyBytes(from: data[data.startIndex + offset ..< data.startIndex + offset + size])
        }
        offset += size
        return T(bigEndian: value)
    }
}

enum AV2CRC32 {
    static func checksum(_ data: Data) -> UInt32 {
        var crc: UInt32 = 0xFFFF_FFFF
        for byte in data {
            crc ^= UInt32(byte)
            for _ in 0 ..< 8 { crc = (crc >> 1) ^ (crc & 1 != 0 ? 0xEDB8_8320 : 0) }
        }
        return ~crc
    }
}

struct AV2EstimatorSnapshot {
    var factorySensitivity: Float = 1
    var initialized = false
    var lastIndex: Int32 = -1
    var lastTimestampMs: Int64 = 0
    var lastReferenceTimestampMs: Int64 = 0
    var lastInnovation = 0.0
    var lastMeasurementVariance = 0.0
    var biasPrior = 0.0
    var logSensitivityPrior = 0.0
    var modeProbability = [Double](repeating: 0, count: 4)
    var modes: [(x: [Double], p: [Double])] = []
    var lastTemperature = Double.nan
    var impedanceBaseline = Double.nan
    var measurementVariance = 0.030
    var reversalEvidence = 0.0
    var episodeDistrust = 0.0
    var surpriseVariance = 0.0
    var gapVariance = 0.0
    var observationBeforeLast = Double.nan
    var lastObservation = Double.nan
}
