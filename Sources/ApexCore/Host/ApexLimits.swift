/// The pump's own maximum bolus and maximum basal kept the same as the host app's. The app leads.
/// At a heartbeat between boluses the settings the status carries are held against the app's values;
/// when they differ, the whole settings block goes to the pump with the two changed, and the pump's
/// status proves the write. The user is told either way: the values now stand in the pump and in the
/// app, or the write failed.
///
/// A temporary basal that runs above the new maximum basal is cancelled first, and the user is told:
/// the pump would hold a maximum below what it delivers. When the cancel fails, the limits are not
/// written; the next heartbeat tries again.
///
/// Nothing is written while the pump is suspended, under an alarm or locked: it takes no commands then.
/// Nor while a limit of the app is 0: no app lets the user choose 0, so the app has not told it yet.
public final class ApexLimits {

    private let log: ApexLog
    private let preferences: ApexPreferences
    private let manager: ApexManager
    private let pumpState: ApexPumpState
    private let notifier: ApexNotifier
    private let tbrCommand: TbrCommand
    private let trace: ApexTrace

    public init(
        _ log: ApexLog, _ preferences: ApexPreferences, _ manager: ApexManager, _ pumpState: ApexPumpState,
        _ notifier: ApexNotifier, _ tbrCommand: TbrCommand, _ trace: ApexTrace
    ) {
        self.log = log
        self.preferences = preferences
        self.manager = manager
        self.pumpState = pumpState
        self.notifier = notifier
        self.tbrCommand = tbrCommand
        self.trace = trace
    }

    /// True when the pump's `settings` hold the app's maximum bolus and basal, to the pump's step.
    public func matches(_ settings: ApexSettings) -> Bool {
        settings.maxBolusRaw == Self.steps(preferences.maxBolusUnits) && settings.maxBasalRaw == Self.steps(preferences.maxBasalRate)
    }

    /// At a heartbeat between boluses, with the status `card` it read: the pump made to hold the app's limits.
    public func onHeartbeat(_ serial: String, _ card: ApexPumpState.StatusCard) {
        guard let settings = card.settings, !matches(settings) else { return }
        if pumpState.takesNoCommands { return }
        let bolus = preferences.maxBolusUnits
        let basal = preferences.maxBasalRate
        if bolus <= 0.0 || basal <= 0.0 {
            log.warn("Apex: the app has not told its limits yet, max bolus \(bolus) U and max basal \(basal) U/h: the pump keeps its own")
            return
        }
        let tbrRate = card.status.tbrRate
        let tbrCancelled = card.status.tbrActive && tbrRate > basal && !ApexProtocol.sameDose(tbrRate, basal)
        if tbrCancelled {
            log.info("Apex: the temporary basal of \(tbrRate) U/h runs above the new max basal \(basal) U/h: cancelled first")
            let failure = tbrCommand.cancel(serial).failure
            trace.event(.state, "limits_tbr_cancel", ["rate": tbrRate, "basal": basal, "ok": failure == nil])
            if let failure {
                log.error("Apex: the temporary basal above the new max basal was not cancelled, \(failure.text); the limits are not written")
                notifier.post(
                    .pumpSettings,
                    detail: "the temporary basal of \(tbrRate) U/h above the new max basal \(basal) U/h was not cancelled, \(failure.text); the limits are not written",
                    urgent: true
                )
                return
            }
        }
        var wanted = settings
        wanted.maxBolusRaw = Self.steps(bolus)
        wanted.maxBasalRaw = Self.steps(basal)
        log.info(
            "Apex: the pump holds max bolus \(Double(settings.maxBolusRaw) * ApexProtocol.doseScale) U and max basal " +
                "\(Double(settings.maxBasalRaw) * ApexProtocol.doseScale) U/h, the app \(bolus) U and \(basal) U/h: writing the app's"
        )
        let failure = manager.writeSettings(wanted)
        trace.event(.state, "limits_written", ["bolus": bolus, "basal": basal, "ok": failure == nil])
        if let failure {
            log.error("Apex: the max bolus and basal did not go to the pump, \(failure.text)")
            notifier.post(.pumpSettings, detail: "the max bolus \(bolus) U and max basal \(basal) U/h did not go to the pump, \(failure.text)", urgent: true)
            return
        }
        let cancelled = tbrCancelled ? "; the temporary basal of \(tbrRate) U/h was cancelled" : ""
        notifier.post(.pumpSettings, detail: "the pump now holds max bolus \(bolus) U and max basal \(basal) U/h\(cancelled)", urgent: false)
    }

    /// A value in the pump's steps of 0.025.
    private static func steps(_ units: Double) -> Int {
        Rounding.nearest(units / ApexProtocol.doseScale)
    }
}

/// The pump's settings for the host app, written on the user's word from the driver's screen: extended
/// boluses off, so that the account of insulin holds; brightness at the lowest and the screen off
/// after the shortest time, to spare the battery; alarms by vibration. The whole block goes as the
/// pump last reported it, with these four changed, and the pump's status proves the write.
public final class ApexPumpSetup {

    private let log: ApexLog
    private let manager: ApexManager
    private let pumpState: ApexPumpState
    private let notifier: ApexNotifier
    private let preferences: ApexPreferences

    public init(_ log: ApexLog, _ manager: ApexManager, _ pumpState: ApexPumpState, _ notifier: ApexNotifier, _ preferences: ApexPreferences) {
        self.log = log
        self.manager = manager
        self.pumpState = pumpState
        self.notifier = notifier
        self.preferences = preferences
    }

    /// What a setup command came to: `failure` nil when it was done, `enacted` false when nothing had to change.
    public struct Outcome: Equatable {
        public let failure: String?
        public let enacted: Bool
    }

    /// The screen-off time set up for the app, tenths of a second: 15 s.
    public static let screenTimeoutRaw = 150

    public func setupForApp() -> Outcome {
        if !manager.linked { return failed(ApexMessage.notConnected.text) }
        if pumpState.takesNoCommands { return failed(ApexMessage.pumpNotTakingCommands.text) }
        guard let current = manager.readStatus()?.settings else { return failed(ApexMessage.notConnected.text) }
        var wanted = current
        wanted.extendedBolusAllowed = false
        wanted.brightnessLevel = 0
        wanted.alarmSignalType = ApexSettings.alarmTypeVibration
        wanted.screenTimeoutRaw = Self.screenTimeoutRaw
        if wanted.mirroredFieldsMatch(current) {
            notifier.post(.pumpSettings, detail: ApexMessage.setupAlready.text, urgent: false)
            return Outcome(failure: nil, enacted: false)
        }
        if let failure = manager.writeSettings(wanted) {
            log.error("Apex: setup for the app failed, \(failure.text)")
            notifier.post(.pumpSettings, detail: "\(ApexMessage.setupFailed.text), \(failure.text)", urgent: true)
            return failed(failure.text)
        }
        log.info("Apex: the pump is set up for the app")
        notifier.post(.pumpSettings, detail: "the pump is set up for the app", urgent: false)
        return Outcome(failure: nil, enacted: true)
    }

    /// A new random Bluetooth password for the pump. Both readings the pump may take are stored before
    /// the link comes back, and returned: the first is presented, the second once if the first is refused.
    /// The password is not shown: it is on the pump's status screen, as B/P.
    public func changeBtPassword() -> (outcome: Outcome, candidates: [String]) {
        if !manager.linked { return (failed(ApexMessage.notConnected.text), []) }
        if pumpState.takesNoCommands { return (failed(ApexMessage.pumpNotTakingCommands.text), []) }
        if !pumpState.canChangePassword { return (failed(ApexMessage.passwordUnsupported.text), []) }
        let value = ApexBtPassword.random()
        if let failure = manager.setBtPassword(value) {
            log.error("Apex: Bluetooth password change failed, \(failure.text)")
            notifier.post(.pumpSettings, detail: "\(ApexMessage.passwordChangeFailed.text), \(failure.text)", urgent: true)
            return (failed(failure.text), [])
        }
        // Both readings are stored before the link, which the pump drops after a change, comes back.
        let candidates = ApexBtPassword.candidatesFor(value)
        preferences.btPassword = candidates[0]
        preferences.btPasswordAlternate = candidates[1]
        log.info("Apex: the pump has a new Bluetooth password")
        notifier.post(.pumpSettings, detail: "the pump has a new Bluetooth password", urgent: false)
        return (Outcome(failure: nil, enacted: true), candidates)
    }

    private func failed(_ text: String) -> Outcome {
        Outcome(failure: text, enacted: false)
    }
}
