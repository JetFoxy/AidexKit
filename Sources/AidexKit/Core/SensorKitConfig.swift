import Foundation
import os.log

/// Host-supplied identifiers, so this kit carries no hardcoded bundle or keychain names.
public struct SensorKitConfig: Sendable {
    /// Logger subsystem, and the CoreBluetooth central restore identifier prefix.
    public var bundleIdentifier: String

    /// Keychain service used for any per-sensor secret a driver needs to persist.
    public var keychainService: String

    public init(
        bundleIdentifier: String = "org.nightscout.trio.AidexKit",
        keychainService: String = "org.nightscout.trio.AidexKit"
    ) {
        self.bundleIdentifier = bundleIdentifier
        self.keychainService = keychainService
    }

    public static let `default` = SensorKitConfig()
}

/// Diagnostics for the whole kit.
///
/// The upstream library printed to stdout from 80-odd call sites; this routes through
/// `os.Logger` so output is capturable and respects privacy annotations.
public enum SensorKitLog {
    nonisolated(unsafe) private static var subsystem = SensorKitConfig.default.bundleIdentifier

    /// Additional sink, for surfacing a diagnostic trace in the settings UI.
    public typealias Handler = @Sendable(String) -> Void
    nonisolated(unsafe) public static var handler: Handler?

    public static func configure(subsystem: String) {
        Self.subsystem = subsystem
    }

    static func log(_ category: String, _ message: String) {
        Logger(subsystem: subsystem, category: category).debug("\(message, privacy: .public)")
        SensorKitFileLog.write(category, message)
        handler?(message)
    }
}

/// Driver-facing diagnostic entry point.
///
/// Message-first so the ported drivers' `dlog("[AIDEX] ...")` call sites carry over
/// unchanged.
func dlog(_ message: String, category: String = "Sensor") {
    SensorKitLog.log(category, message)
}
