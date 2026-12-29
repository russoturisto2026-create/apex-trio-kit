import Foundation

/// The driver put together: every part made once and tied to the others, and the one queue all work
/// with the pump runs on. The pump works by request and answer only, so every command, the heartbeat's
/// reconciliation and the link setup each run in their turn on this queue, one at a time. The app's
/// side of the driver gives the link, the store and the seams to the app, and calls the commands.
public final class ApexDriver {

    public let log: ApexLog
    public let preferences: ApexPreferences
    public let store: ApexStore
    public let time: ApexTime
    public let pumpState = ApexPumpState()
    public let trace: ApexTrace
    public let exchange: ApexExchange
    public let bolusDelivery: ApexBolusDelivery
    public let manager: ApexManager
    public let pumpClock: ApexPumpClock
    public let tbrReconciliation: TbrReconciliation
    public let tbrCommand: TbrCommand
    public let deliveryCommand: ApexDeliveryCommand
    public let limits: ApexLimits
    public let pumpSetup: ApexPumpSetup
    public let heartbeatTick: HeartbeatTick
    public let heartbeatOverdue: HeartbeatOverdue
    public let linkSetup: LinkSetup
    public let bolusCommand: BolusCommand
    public let pumpAlarm: PumpAlarm

    private let link: ApexLink
    private let notifier: ApexNotifier

    /// The one queue of the driver: every turn with the pump runs here, in the order it was asked.
    public let queue = DispatchQueue(label: "apex.driver.commands")

    /// A reconciliation waits its turn already: one is enough for any number of heartbeats.
    @Atomic private var tickWaiting = false
    @Atomic private var overdueWaiting = false

    public init(
        link: ApexLink, store: ApexStore, preferences: ApexPreferences, notifier: ApexNotifier,
        carrier: HostCarrier, history: HostHistory, log: ApexLog, time: ApexTime = SystemTime()
    ) {
        self.link = link
        self.store = store
        self.preferences = preferences
        self.notifier = notifier
        self.log = log
        self.time = time
        let state = pumpState
        trace = ApexTrace(log, preferences, time)
        exchange = ApexExchange(log, preferences, link, trace, notifier, time)
        bolusDelivery = ApexBolusDelivery(log, time, exchange)
        let manager = ApexManager(log, preferences, time, state, trace, exchange, bolusDelivery)
        self.manager = manager
        pumpClock = ApexPumpClock(log, store, state, manager, bolusDelivery, time)
        tbrReconciliation = TbrReconciliation(log, store, carrier, trace)
        let tbrReader = TbrFactsReader(log, manager)
        let tbrCommand = TbrCommand(log, time, manager, exchange, pumpClock, history, tbrReconciliation, tbrReader, trace)
        self.tbrCommand = tbrCommand
        deliveryCommand = ApexDeliveryCommand(
            log, time, trace,
            readStatus: { manager.readStatus() },
            unsupported: { state.unsupported },
            cancelTemporaryBasal: { tbrCommand.cancel($0) },
            sendDelivery: { manager.setDelivery(stopped: $0) }
        )
        limits = ApexLimits(log, preferences, manager, state, notifier, tbrCommand, trace)
        pumpSetup = ApexPumpSetup(log, manager, state, notifier, preferences)
        let periodKeeper = BasalPeriodKeeper(log, preferences, store, history, trace)
        let reader = PictureReader(log, manager, store, state, tbrReader, periodKeeper, trace, time)
        let bolusReconciliation = BolusReconciliation(
            log, store, readWhole: { [reader] in reader.readWholeBolusJournal($0) }, carrier, history, preferences,
            reservoirNow: { [state] in state.statusCard?.status.reservoirUnits }, trace
        )
        let runningBolus = RunningBolus(log, manager, bolusDelivery, trace, time)
        let reconciliation = Reconciliation(
            log, store, bolusReconciliation, tbrReconciliation, periodKeeper,
            SuspendRow(log, history, carrier, trace), runningBolus, carrier, preferences, trace
        )
        let grid = HeartbeatGrid(log, manager, trace)
        pumpAlarm = PumpAlarm(log, notifier)
        let report = PictureReport(log, store, state, pumpClock, history, trace, pumpAlarm)
        let refillJournal = RefillJournal(
            log, readRefills: { [manager] in manager.readRefills() }, store, preferences, carrier, history, trace
        )
        let codeFault = CodeFault(log, notifier)
        let startTries = StartTries(log, notifier)
        heartbeatTick = HeartbeatTick(
            log, reader, grid, manager, state, pumpClock, reconciliation, tbrCommand, limits, report, codeFault, startTries,
            refillJournal, time
        )
        heartbeatOverdue = HeartbeatOverdue(log, state, manager, trace)
        linkSetup = LinkSetup(log, notifier, manager, state, heartbeatTick)
        bolusCommand = BolusCommand(log, bolusDelivery, store, carrier, state, heartbeatTick, trace)
        exchange.onHeartbeat = { [weak self] in self?.heartbeatCame() }
        exchange.onLinkReady = { [weak self] in self?.linkCameUp() }
    }

    /// The app started the driver: the pump is known by the serial the user gave, and the watch over the heartbeat begins.
    public func start() {
        if pumpState.serialNumber.isEmpty { pumpState.serialNumber = preferences.serialNumber }
        heartbeatOverdue.start(nowMs: time.nowMs())
        link.connect("start")
    }

    /// Looked at by the app every `HeartbeatOverdue.checkMs`: when the heartbeat is overdue, the pump is asked in its turn.
    /// `ready`: a pump is paired and its password given. The app brings the link up first when it is down.
    public func checkHeartbeatOverdue(ready: Bool) {
        if !heartbeatOverdue.check(nowMs: time.nowMs(), ready: ready, alreadyWaiting: overdueWaiting) { return }
        overdueWaiting = true
        queue.async { [self] in
            overdueWaiting = false
            if linkUp() { _ = heartbeatOverdue.ask() }
        }
    }

    /// A new link is set up once, in its turn, before the first heartbeat is answered.
    private func linkCameUp() {
        queue.async { [self] in linkSetup.run() }
    }

    /// The heartbeat came: the reconciliation is put on the queue, so that it runs in its turn among the
    /// commands. While our bolus runs there is no reconciliation: the bolus command notes the heartbeat
    /// and answers it once the bolus is settled, see `BolusCommand`. A queue busy with another command
    /// gets the reconciliation behind it: it runs late by the length of that command, not skipped.
    private func heartbeatCame() {
        let now = time.nowMs()
        pumpState.lastHeartbeatAtMs = now
        if bolusDelivery.heartbeatCame(atMs: now) {
            log.debug("Apex: heartbeat during our bolus, answered when the bolus ends")
            return
        }
        if tickWaiting {
            log.debug("Apex: heartbeat while a reconciliation already waits its turn, nothing more queued")
            trace.event(.state, "heartbeat_skipped")
            return
        }
        tickWaiting = true
        queue.async { [self] in
            tickWaiting = false
            heartbeatTick.run(heartbeatAtMs: now)
        }
    }

    /// How long a command waits for the link to come up before it is given back as not done.
    public static let linkWaitMs = 20_000

    /// True when the link is up, asked for and waited for when it is not. Run on the driver's queue.
    private func linkUp() -> Bool {
        if manager.linked { return true }
        link.connect("command")
        let until = time.uptimeMs() + Self.linkWaitMs
        while !manager.linked && time.uptimeMs() < until { time.sleep(ms: 200) }
        return manager.linked
    }

    /// Why no insulin command goes now, or nil when one may: the pump is stopped, under an alarm, locked,
    /// not reconciled yet, or has extended boluses allowed. Run on the driver's queue.
    private func refusedByPumpState() -> ApexMessage? {
        if !linkUp() { return .notConnected }
        if pumpState.takesNoCommands { return .pumpNotTakingCommands }
        if !heartbeatTick.startIfNeeded() { return .noReconciliation }
        if pumpState.settings?.extendedBolusAllowed == true {
            notifier.post(.pumpSettings, detail: ApexMessage.extendedAllowed.text, urgent: true)
            return .extendedAllowed
        }
        return nil
    }

    /// Deliver a bolus, in its turn. `type` is the app's name for the row, for example SMB or NORMAL.
    public func deliverBolus(
        units: Double, type: String, onProgress: @escaping (Double) -> Void = { _ in },
        completion: @escaping (BolusCommand.Result) -> Void
    ) {
        queue.async { [self] in
            if let refused = refusedByPumpState() {
                completion(BolusCommand.Result(success: false, enacted: false, deliveredUnits: 0.0, failure: refused))
                return
            }
            completion(bolusCommand.deliver(asked: units, type: type, serial: serial(), onProgress: onProgress))
        }
    }

    /// Stop the running bolus. Not in a turn of the queue: the bolus holds the queue while it runs.
    public func stopBolus() {
        bolusDelivery.stopBolus()
    }

    /// Start an absolute temporary basal of `rate` U/h for `minutes`, in its turn.
    public func setTempBasal(rate: Double, minutes: Int, completion: @escaping (TbrCommand.Outcome) -> Void) {
        queue.async { [self] in
            if let refused = refusedByPumpState() {
                completion(TbrCommand.Outcome(failure: refused))
                return
            }
            completion(tbrCommand.set(serial(), rate: ApexProtocol.onDial(rate), minutes: minutes))
        }
    }

    /// Cancel the running temporary basal, in its turn.
    public func cancelTempBasal(completion: @escaping (TbrCommand.Outcome) -> Void) {
        queue.async { [self] in
            if let refused = refusedByPumpState() {
                completion(TbrCommand.Outcome(failure: refused))
                return
            }
            completion(tbrCommand.cancel(serial()))
        }
    }

    /// Stop delivery in its turn. Called only for a person's stop; the loop never calls it. A bolus
    /// of ours is stopped first; the pump stop waits for the bolus command to leave the queue.
    public func suspendDelivery(completion: @escaping (ApexDeliveryCommand.Outcome) -> Void) {
        if bolusDelivery.bolusInProgress { stopBolus() }
        queue.async { [self] in
            guard linkUp() else {
                completion(ApexDeliveryCommand.Outcome(
                    failure: .notConnected, suspended: pumpState.suspended, enacted: false
                ))
                return
            }
            completion(deliveryCommand.suspend(serial()))
        }
    }

    /// Start delivery in its turn. Called only for a person's start; the loop never calls it.
    /// Deliberately does not use `refusedByPumpState`: a stopped pump takes no insulin command, but
    /// it can be started.
    public func resumeDelivery(completion: @escaping (ApexDeliveryCommand.Outcome) -> Void) {
        queue.async { [self] in
            guard linkUp() else {
                completion(ApexDeliveryCommand.Outcome(
                    failure: .notConnected, suspended: pumpState.suspended, enacted: false
                ))
                return
            }
            completion(deliveryCommand.resume(serial()))
        }
    }

    /// Put the app's basal schedule into the pump's slot and read it back, in its turn. `rates`: 48 half
    /// hour rates, U/h, see `ApexPumpState.buildBasalSlots`. The completion gets nil on success, else what did not match.
    public func setBasalSchedule(_ rates: [Double], completion: @escaping (String?) -> Void) {
        queue.async { [self] in
            if !linkUp() {
                completion(ApexMessage.notConnected.text)
                return
            }
            completion(manager.writeBasalProfile(rates))
        }
    }

    /// Whether the pump holds `rates` as its active schedule. True while nothing was read yet: a mismatch
    /// would ask for a write that cannot be carried out.
    public func isScheduleSet(_ rates: [Double]) -> Bool {
        guard let all = pumpState.profiles?.rates, ApexConst.driverProfileIndex < all.count else { return true }
        if pumpState.activeProfileIndex != ApexConst.driverProfileIndex { return false }
        return ApexPumpState.differingSlots(wanted: rates, fromPump: all[ApexConst.driverProfileIndex]).isEmpty
    }

    /// The first connection to a pump being paired: a status read in its turn, since the pump accepts a
    /// link before it has looked at the password. The completion gets true when the pump answered.
    public func pair(completion: @escaping (Bool) -> Void) {
        queue.async { [self] in completion(linkUp() && manager.readStatus() != nil) }
    }

    /// Set the pump up for the app, in its turn, see `ApexPumpSetup.setupForApp`.
    public func setupForApp(completion: @escaping (ApexPumpSetup.Outcome) -> Void) {
        queue.async { [self] in completion(pumpSetup.setupForApp()) }
    }

    /// Give the pump a new random Bluetooth password, in its turn: the link the pump drops afterwards takes nothing else with it.
    public func changeBtPassword(completion: @escaping (ApexPumpSetup.Outcome, [String]) -> Void) {
        queue.async { [self] in
            let changed = pumpSetup.changeBtPassword()
            completion(changed.outcome, changed.candidates)
        }
    }

    /// The phone's time moved: the pump's clock follows at the next heartbeat, see `ApexPumpClock`.
    public func phoneTimeChanged(_ what: String) {
        pumpClock.onPhoneTimeChanged(what)
    }

    /// The daily totals, from the days the last heartbeat reconciled, see `DailyTotals`; empty before the first.
    public func dailyTotals() -> [DailyTotals.Dated] {
        DailyTotals.kept(store, serial(), nowMs: time.nowMs())
    }

    /// The serial of the pump the driver works with.
    public func serial() -> String {
        pumpState.serialNumber.isEmpty ? preferences.serialNumber : pumpState.serialNumber
    }
}
