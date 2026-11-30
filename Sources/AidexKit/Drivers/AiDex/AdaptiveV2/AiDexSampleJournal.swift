import Foundation

/// Durable record of the original sensor inputs, so an Adaptive V2 context can be
/// rebuilt after a relaunch or an algorithm-mode change. A CRC32 trailer makes a
/// torn write detectable instead of silently replaying corrupted history.
public struct AiDexSampleJournal {
    public struct Entry: Codable, Equatable, Sendable {
        public let timestampMs: Int64
        public let sessionStartMs: Int64
        public let factoryMgDl: Float
        public let rawMgDl: Float
        public let temperatureC: Float

        public init(
            timestampMs: Int64,
            sessionStartMs: Int64,
            factoryMgDl: Float,
            rawMgDl: Float,
            temperatureC: Float
        ) {
            self.timestampMs = timestampMs
            self.sessionStartMs = sessionStartMs
            self.factoryMgDl = factoryMgDl
            self.rawMgDl = rawMgDl
            self.temperatureC = temperatureC
        }
    }

    private struct Payload: Codable {
        var entries: [Entry] = []
    }

    private static let storeKey = "aidex_sample_journal_v1"
    private static let maximumEntries = 10080

    private let store: SensorStateStore
    private var payload = Payload()

    public init(store: SensorStateStore) {
        self.store = store
        load()
    }

    public var entries: [Entry] { payload.entries }

    public mutating func append(_ entry: Entry) {
        if let last = payload.entries.last, entry.timestampMs <= last.timestampMs { return }
        payload.entries.append(entry)
        if payload.entries.count > Self.maximumEntries {
            payload.entries.removeFirst(payload.entries.count - Self.maximumEntries)
        }
        save()
    }

    public mutating func clear() {
        payload = Payload()
        store.removeValue(forKey: Self.storeKey)
        store.commit()
    }

    public func entries(from sessionStartMs: Int64) -> [Entry] {
        payload.entries.filter { $0.sessionStartMs == sessionStartMs }
    }

    private mutating func load() {
        guard let data = store.data(forKey: Self.storeKey), data.count > 4 else {
            payload = Payload()
            return
        }
        let body = data.dropLast(4)
        let expected = crc32(body)
        let actual = data.suffix(4).reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
        guard expected == actual,
              let decoded = try? JSONDecoder().decode(Payload.self, from: body)
        else {
            payload = Payload()
            return
        }
        payload = decoded
    }

    private func save() {
        guard let body = try? JSONEncoder().encode(payload) else { return }
        var data = body
        let checksum = crc32(body)
        data.append(UInt8(truncatingIfNeeded: checksum >> 24))
        data.append(UInt8(truncatingIfNeeded: checksum >> 16))
        data.append(UInt8(truncatingIfNeeded: checksum >> 8))
        data.append(UInt8(truncatingIfNeeded: checksum))
        store.setData(data, forKey: Self.storeKey)
        store.commit()
    }

    private func crc32(_ data: Data) -> UInt32 {
        var crc: UInt32 = 0xFFFF_FFFF
        for byte in data {
            crc ^= UInt32(byte)
            for _ in 0 ..< 8 {
                crc = (crc >> 1) ^ (crc & 1 != 0 ? 0xEDB8_8320 : 0)
            }
        }
        return ~crc
    }
}
