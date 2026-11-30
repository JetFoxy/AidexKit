import Foundation

/// CGM sensors this kit drives.
///
/// Trio gets Libre through LibreTransmitter and Dexcom through CGMBLEKit/G7SensorKit,
/// so this deliberately does not mirror the full sensor list of the upstream library.
public enum SensorType: String, CaseIterable, Codable, Identifiable, Sendable {
    case aidex
    case anytime
    case ican
    case libre2

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .aidex: return "AiDex"
        case .anytime: return "Anytime"
        case .ican: return "iCan"
        case .libre2: return "Libre 2"
        }
    }

    public var manufacturer: String {
        switch self {
        case .aidex: return "Microtech"
        case .anytime: return "Yuwell"
        case .ican: return "Sinocare"
        case .libre2: return "Abbott"
        }
    }

    /// Advisory ceiling for sensor life. Readings are never gated on this.
    public var maxLifetimeDays: Int {
        switch self {
        case .aidex: return 15
        case .anytime: return 16
        case .ican: return 15
        case .libre2: return 15
        }
    }

    public var warmupMinutes: Int {
        switch self {
        case .aidex: return 7
        case .anytime: return 60 // default only: AnytimeCGMManager overrides it per family (see AnytimeFamilyEntry.warmupMinutes)
        case .ican: return 120 // default only: ICanCGMManager overrides it per model profile
        case .libre2: return 10
        }
    }

    /// iCan is paired by the code on its sensor. Anytime's family/model comes from the
    /// device name (`AnytimeFamilyTable.resolve`), not a QR.
    public var requiresQR: Bool {
        switch self {
        case .aidex: return false
        case .anytime: return false
        case .ican: return true
        case .libre2: return false
        }
    }

    public var sfSymbol: String {
        switch self {
        case .aidex: return "dot.radiowaves.right"
        case .anytime: return "dot.radiowaves.right"
        case .ican: return "dot.radiowaves.right"
        case .libre2: return "dot.radiowaves.right"
        }
    }
}

public enum SensorStatus: String, Codable, Sendable {
    case notStarted = "not_started"
    case warmingUp = "warming_up"
    case active
    case expiringSoon = "expiring_soon"
    case expired
    case error
    case unknown

    public var isUsable: Bool {
        switch self {
        case .active,
             .expiringSoon: return true
        default: return false
        }
    }
}
