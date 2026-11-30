import CoreBluetooth
import Foundation

/// Whether this host may ask CoreBluetooth for state restoration.
///
/// `CBCentralManager(delegate:queue:options:)` does not fail gracefully when handed a
/// restore identifier by a host that lacks the `bluetooth-central` background mode — it
/// raises `NSInternalInconsistencyException` and takes the process down. A driver
/// framework has no say over the host's Info.plist, so it asks first.
///
/// Trio itself declares the mode, so nothing changes there. What this buys is that a test
/// bundle, a preview host, or an app extension can construct a manager instead of
/// crashing, and a genuinely misconfigured host gets a log line naming the missing key
/// rather than a stack trace inside CoreBluetooth.
public enum BluetoothRestoration {
    public static var isAvailable: Bool {
        let modes = Bundle.main.object(forInfoDictionaryKey: "UIBackgroundModes") as? [String]
        return modes?.contains("bluetooth-central") ?? false
    }

    /// Central-manager options carrying `identifier`, or none when the host cannot
    /// support restoration.
    public static func options(identifier: String) -> [String: Any]? {
        guard isAvailable else {
            dlog(
                "Background restoration unavailable: host does not declare the "
                    + "bluetooth-central background mode. Reconnecting in the background will not work.",
                category: "Transport"
            )
            return nil
        }
        return [CBCentralManagerOptionRestoreIdentifierKey: identifier]
    }
}
