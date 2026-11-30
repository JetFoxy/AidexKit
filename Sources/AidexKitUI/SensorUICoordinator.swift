import AidexKit
import CoreBluetooth
import LoopKit
import LoopKitUI
import SwiftUI

/// Hosts onboarding and settings for one sensor.
///
/// LoopKit asks for a `CGMManagerViewController` in both cases and tells them apart by
/// whether a manager already exists, so one coordinator covers both.
final class SensorUICoordinator<Manager>: UINavigationController,
    CGMManagerOnboarding, CompletionNotifying where Manager: SensorCGMManager & CGMManagerUI
{
    var cgmManagerOnboardingDelegate: CGMManagerOnboardingDelegate?
    var completionDelegate: CompletionDelegate?

    private let colorPalette: LoopUIColorPalette
    private let displayGlucosePreference: DisplayGlucosePreference
    private var manager: Manager
    private let isOnboarding: Bool
    private lazy var viewModel = SensorSettingsViewModel(
        manager: manager,
        displayGlucosePreference: displayGlucosePreference
    )

    init(
        cgmManager: Manager? = nil,
        colorPalette: LoopUIColorPalette,
        displayGlucosePreference: DisplayGlucosePreference
    ) {
        // Onboarding needs a live manager to scan with, so one is built up front and
        // handed to Trio only once the user has actually paired a sensor.
        isOnboarding = cgmManager == nil
        manager = cgmManager ?? Manager()
        self.colorPalette = colorPalette
        self.displayGlucosePreference = displayGlucosePreference
        super.init(navigationBarClass: UINavigationBar.self, toolbarClass: UIToolbar.self)
    }

    @available(*, unavailable) required init?(coder _: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        navigationBar.prefersLargeTitles = true
        setViewControllers([rootViewController()], animated: false)
    }

    private func rootViewController() -> UIViewController {
        if isOnboarding {
            let view = SensorPairingView(
                viewModel: viewModel,
                didPair: { [weak self] in self?.finishOnboarding() },
                didCancel: { [weak self] in self?.finish() }
            )
            return DismissibleHostingController(content: view, colorPalette: colorPalette)
        }

        let view = SensorSettingsView(
            viewModel: viewModel,
            didFinish: { [weak self] in self?.finish() },
            deleteCGM: { [weak self] in
                guard let self else { return }
                self.manager.deleteManager()
                self.finish()
            }
        )
        return DismissibleHostingController(content: view, colorPalette: colorPalette)
    }

    private func finishOnboarding() {
        cgmManagerOnboardingDelegate?.cgmManagerOnboarding(didCreateCGMManager: manager)
        cgmManagerOnboardingDelegate?.cgmManagerOnboarding(didOnboardCGMManager: manager)

        // Straight to the settings screen: the sensor is paired but still warming up,
        // and that is exactly what the user wants to see next.
        setViewControllers([
            DismissibleHostingController(
                content: SensorSettingsView(
                    viewModel: viewModel,
                    didFinish: { [weak self] in self?.finish() },
                    deleteCGM: { [weak self] in
                        guard let self else { return }
                        self.manager.deleteManager()
                        self.finish()
                    }
                ),
                colorPalette: colorPalette
            )
        ], animated: true)
    }

    private func finish() {
        completionDelegate?.completionNotifyingDidComplete(self)
    }
}
