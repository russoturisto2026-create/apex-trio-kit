import ApexBluetooth
import ApexCore
import LoopKit
import LoopKitUI
import SwiftUI
import UIKit

/// The screens of the Apex pump, as the app asks for them.
extension ApexPumpManager: PumpManagerUI {

    static func setupViewController(
        initialSettings settings: PumpManagerSetupSettings, bluetoothProvider: BluetoothProvider, colorPalette: LoopUIColorPalette,
        allowDebugFeatures: Bool, prefersToSkipUserInteraction: Bool, allowedInsulinTypes: [InsulinType]
    ) -> SetupUIResult<PumpManagerViewController, PumpManagerUI> {
        .userInteractionRequired(ApexUICoordinator(pumpManager: nil, setup: settings, insulinTypes: allowedInsulinTypes))
    }

    func settingsViewController(
        bluetoothProvider: BluetoothProvider, colorPalette: LoopUIColorPalette, allowDebugFeatures: Bool, allowedInsulinTypes: [InsulinType]
    ) -> PumpManagerViewController {
        ApexUICoordinator(pumpManager: self, setup: nil, insulinTypes: allowedInsulinTypes)
    }

    func deliveryUncertaintyRecoveryViewController(
        colorPalette: LoopUIColorPalette, allowDebugFeatures: Bool
    ) -> (UIViewController & CompletionNotifying) {
        ApexUICoordinator(pumpManager: self, setup: nil, insulinTypes: [])
    }

    func hudProvider(
        bluetoothProvider: BluetoothProvider, colorPalette: LoopUIColorPalette, allowedInsulinTypes: [InsulinType]
    ) -> HUDProvider? {
        nil
    }

    static func createHUDView(rawValue: [String: Any]) -> BaseHUDView? { nil }

    static var onboardingImage: UIImage? { nil }

    var smallImage: UIImage? { nil }

    var pumpStatusHighlight: PumpStatusHighlight? {
        let pump = driver.pumpState
        if settings.state.accountOpen {
            return PumpStatusHighlight(localizedMessage: "Account not settled", imageName: "exclamationmark.circle.fill", state: .critical)
        }
        if !pump.activeAlarmCodes.isEmpty {
            return PumpStatusHighlight(localizedMessage: "Pump alarm", imageName: "exclamationmark.circle.fill", state: .critical)
        }
        if pump.unsupported {
            return PumpStatusHighlight(localizedMessage: "Pump not supported", imageName: "exclamationmark.circle.fill", state: .critical)
        }
        if let lastSync, Date().timeIntervalSince(lastSync) > Self.signalLossSeconds {
            return PumpStatusHighlight(localizedMessage: "Signal loss", imageName: "exclamationmark.circle.fill", state: .critical)
        }
        if pump.suspended {
            return PumpStatusHighlight(localizedMessage: "Pump stopped", imageName: "pause.circle.fill", state: .warning)
        }
        return nil
    }

    var pumpLifecycleProgress: DeviceLifecycleProgress? { nil }

    var pumpStatusBadge: DeviceStatusBadge? { nil }

    /// With no answer of the pump for this long the app shows the signal as lost: two of the longest heartbeat periods.
    private static let signalLossSeconds = 12.0 * 60.0

    // Pairing

    /// Pair the pump found at `address`: the link is asked for and the status read once. `done` gets nil
    /// when the pump answered, else why it did not; it is called on the main queue.
    func pair(address: String, serial: String, password: String, insulin: InsulinType?, done: @escaping (String?) -> Void) {
        settings.update { state in
            state.pumpAddress = address
            state.serialNumber = serial
            state.btPassword = password
            state.btPasswordAlternate = ""
            state.insulinType = insulin?.rawValue
            state.pumpRegisteredAtMs = ApexHostRows.nowMs()
        }
        driver.pumpState.serialNumber = serial
        var refused = false
        link.onPasswordRefused = { refused = true }
        link.connect("pairing")
        driver.pair { [weak self] answered in
            DispatchQueue.main.async {
                guard let self else { return }
                self.link.onPasswordRefused = nil
                if answered {
                    self.settings.update { $0.onboarded = true }
                    self.startDriver()
                    done(nil)
                } else {
                    self.link.release("pairing failed")
                    done(refused ? "The pump refused the password." : "The pump did not answer. Check the serial number and keep the pump near the phone.")
                }
            }
        }
    }
}

/// The navigation of the Apex screens: the pairing for a new pump, the pump screen for a paired one.
final class ApexUICoordinator: UINavigationController, PumpManagerOnboarding, CompletionNotifying {

    var pumpManagerOnboardingDelegate: PumpManagerOnboardingDelegate?
    var completionDelegate: CompletionDelegate?

    private let pumpManager: ApexPumpManager
    private let insulinTypes: [InsulinType]

    init(pumpManager: ApexPumpManager?, setup: PumpManagerSetupSettings?, insulinTypes: [InsulinType]) {
        if let pumpManager {
            self.pumpManager = pumpManager
        } else {
            var state = ApexManagerState()
            state.maxBolusUnits = setup?.maxBolusUnits ?? 0.0
            state.maxBasalRate = setup?.maxBasalRateUnitsPerHour ?? 0.0
            self.pumpManager = ApexPumpManager(state: state)
        }
        self.insulinTypes = insulinTypes
        super.init(navigationBarClass: UINavigationBar.self, toolbarClass: UIToolbar.self)
    }

    @available(*, unavailable) required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        if viewControllers.isEmpty { setViewControllers([pumpManager.isOnboarded ? pumpScreen() : pairingScreen()], animated: false) }
    }

    private func pairingScreen() -> UIViewController {
        let model = ApexPairingModel(pumpManager, insulinTypes) { [weak self] in
            guard let self else { return }
            pumpManagerOnboardingDelegate?.pumpManagerOnboarding(didCreatePumpManager: pumpManager)
            pumpManagerOnboardingDelegate?.pumpManagerOnboarding(didOnboardPumpManager: pumpManager)
            completionDelegate?.completionNotifyingDidComplete(self)
        }
        let screen = UIHostingController(rootView: ApexPairingView(model: model, cancel: { [weak self] in self?.close() }))
        screen.title = "Apex TruCare III"
        return screen
    }

    private func pumpScreen() -> UIViewController {
        let model = ApexPumpScreenModel(pumpManager)
        let view = ApexPumpScreen(
            model: model, done: { [weak self] in self?.close() },
            remove: { [weak self] in
                guard let self else { return }
                pumpManager.forgetPump()
                pumpManager.notifyDelegateOfDeactivation { DispatchQueue.main.async { self.close() } }
            }
        )
        let screen = UIHostingController(rootView: view)
        screen.title = "Apex TruCare III"
        return screen
    }

    private func close() {
        completionDelegate?.completionNotifyingDidComplete(self)
    }
}
