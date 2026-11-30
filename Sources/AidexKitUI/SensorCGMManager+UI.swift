import AidexKit
import LoopKit
import LoopKitUI
import SwiftUI
import UIKit

/// Status highlight shown on Trio's home screen.
public struct SensorStatusHighlight: DeviceStatusHighlight, Equatable {
    public let localizedMessage: String
    public let imageName: String
    public let state: DeviceStatusHighlightState
}

extension SensorCGMManager {
    /// Shared status highlight logic. Warm-up and signal loss are the two states worth
    /// interrupting the user for; everything else is visible in settings.
    var sharedStatusHighlight: DeviceStatusHighlight? {
        guard state.sensorSerial != nil else {
            return SensorStatusHighlight(
                localizedMessage: String(localized: "No\nSensor", comment: "Status highlight when no sensor is paired"),
                imageName: "dot.radiowaves.left.and.right",
                state: .critical
            )
        }

        if warmupEndDate != nil {
            return SensorStatusHighlight(
                localizedMessage: String(localized: "Sensor\nWarmup", comment: "Status highlight during warmup"),
                imageName: "clock",
                state: .normalCGM
            )
        }

        // Both sensors report every five minutes, so three missed readings means the
        // connection is genuinely gone rather than a single dropped packet.
        if let latest = state.latestReadingDate, latest.timeIntervalSinceNow < -60 * 15 {
            return SensorStatusHighlight(
                localizedMessage: String(localized: "Signal\nLoss", comment: "Status highlight on signal loss"),
                imageName: "exclamationmark.circle.fill",
                state: .warning
            )
        }

        return nil
    }

    var sharedLifecycleProgress: DeviceLifecycleProgress? { nil }
}

extension AiDexCGMManager: CGMManagerUI {
    public static var onboardingImage: UIImage? { nil }

    public static func setupViewController(
        bluetoothProvider _: BluetoothProvider,
        displayGlucosePreference: DisplayGlucosePreference,
        colorPalette: LoopUIColorPalette,
        allowDebugFeatures _: Bool,
        prefersToSkipUserInteraction _: Bool
    ) -> SetupUIResult<CGMManagerViewController, CGMManagerUI> {
        .userInteractionRequired(
            SensorUICoordinator<AiDexCGMManager>(
                colorPalette: colorPalette,
                displayGlucosePreference: displayGlucosePreference
            )
        )
    }

    public func settingsViewController(
        bluetoothProvider _: BluetoothProvider,
        displayGlucosePreference: DisplayGlucosePreference,
        colorPalette: LoopUIColorPalette,
        allowDebugFeatures _: Bool
    ) -> CGMManagerViewController {
        SensorUICoordinator<AiDexCGMManager>(
            cgmManager: self,
            colorPalette: colorPalette,
            displayGlucosePreference: displayGlucosePreference
        )
    }

    public var smallImage: UIImage? { nil }
    public var cgmStatusHighlight: DeviceStatusHighlight? { sharedStatusHighlight }
    public var cgmStatusBadge: DeviceStatusBadge? { nil }
    public var cgmLifecycleProgress: DeviceLifecycleProgress? { sharedLifecycleProgress }
}
