/// A bolus of ours, from the order to its end, all in one turn. Nothing is read of the pump
/// around it: the command itself shows whether the link works, and a pump that takes no command
/// (an alarm, waiting for priming) refuses it. The journal is read only at the heartbeat.
///
/// 1. The bolus: a state of the whole driver, see `ApexBolusDelivery`: nothing is asked of the pump in it.
///    The moment the pump accepts it, our picture of it is opened and its row goes to the host app at the
///    ordered dose, see `BolusAccount.commandAccepted`. While it runs, the picture keeps the progress frames.
///    A pump that does not answer may have taken it: the row goes all the same, and the app is told it is uncertain.
/// 2. It ends with the completion frame, the accepted cancel, or the end by the ordered dose (see
///    `BolusTiming`) and five seconds more. The picture keeps what the pump showed last, the cancel and
///    the completion. When the pump's last word was seen and it gave less than ordered, the row shows
///    that at once, see `BolusAccount.seenRow`.
/// 3. The reconciliation at the next heartbeat with no bolus running holds the picture against the
///    pump's records and its total, and closes it, see `BolusReconciliation`. A heartbeat noted during the
///    bolus is answered as a heartbeat once the bolus ends. After a bolus whose end was not seen
///    no new one goes until this reconciliation, see `BolusAccount.waitsForItsEnd`.
public final class BolusCommand {

    private let log: ApexLog
    private let delivery: ApexBolusDelivery
    private let store: ApexStore
    private let carrier: HostCarrier
    private let pumpState: ApexPumpState
    private let heartbeatTick: HeartbeatTick
    private let trace: ApexTrace

    public init(
        _ log: ApexLog, _ delivery: ApexBolusDelivery, _ store: ApexStore, _ carrier: HostCarrier,
        _ pumpState: ApexPumpState, _ heartbeatTick: HeartbeatTick, _ trace: ApexTrace
    ) {
        self.log = log
        self.delivery = delivery
        self.store = store
        self.carrier = carrier
        self.pumpState = pumpState
        self.heartbeatTick = heartbeatTick
        self.trace = trace
    }

    /// What the command reports: `success` false with `enacted` true is a bolus that fell short. With the failure
    /// `deliveryUncertain` nobody knows yet what the pump delivered: the row stands at the ordered dose.
    public struct Result: Equatable {
        public let success: Bool
        public let enacted: Bool
        public let deliveredUnits: Double
        public let failure: ApexMessage?
    }

    /// Whether the pump's last word says that less insulin went in than was ordered. Without that
    /// word—no completion frame and no accepted cancel—the last progress frame is not the end of
    /// the bolus, and the reconciliation will settle it from the pump's journal.
    static func reportsShort(ordered: Double, reported: Double, completed: Bool, cancelled: Bool) -> Bool {
        guard completed, !cancelled else { return false }
        return ordered - reported >= ApexProtocol.doseScale - ApexProtocol.rounding
    }

    /// Deliver `asked` U as a bolus of the type `type`, the host app's name for it, for example SMB or NORMAL.
    /// `onProgress` gets what the pump reported delivered so far, U.
    public func deliver(asked: Double, type: String, serial: String, onProgress: (Double) -> Void = { _ in }) -> Result {
        let units = ApexProtocol.onDial(asked)
        if abs(units - asked) > 1e-9 {
            log.warn("Apex: a bolus of \(asked) U is not on the pump's step, delivering \(units) U")
        }
        if units <= 0.0 { return Result(success: false, enacted: false, deliveredUnits: 0.0, failure: .bolusZero) }
        let account = BolusAccount(store, serial)
        if account.waitsForItsEnd() {
            log.warn("Apex: a bolus of \(units) U not sent, \(ApexMessage.bolusNotSettled.text)")
            return Result(success: false, enacted: false, deliveredUnits: 0.0, failure: .bolusNotSettled)
        }
        var action: Action?
        var heartbeatDuringBolus: Int?
        let slowSpeed = pumpState.settings?.lowBolusSpeed
        let outcome = delivery.bolus(
            units: units,
            // Settings not read yet: the slow speed, the longer wait, is the safe one.
            durationMs: BolusTiming.durationMs(units: units, slowSpeed: slowSpeed ?? true),
            onAccepted: { atMs, uncertain in
                let accepted = account.commandAccepted(
                    acceptedAtMs: atMs, units: units, type: type, uncertain: uncertain, slowSpeed: slowSpeed
                )
                action = accepted.action
                carrier.carry(.earlyBolus(accepted.row), serial: serial)
                trace.event(.state, "bolus_accepted", ["order": atMs, "units": units, "type": type, "uncertain": uncertain])
            },
            onProgress: { delivered in
                onProgress(delivered)
                if let running = action { action = account.progress(running, seenUnits: delivered) }
            },
            onHeartbeat: { atMs in
                heartbeatDuringBolus = atMs
                log.info("Apex: heartbeat during our bolus: no reconciliation while it runs, it is answered when the bolus ends")
            }
        )
        if case let .uncertain(seen) = outcome, let order = action {
            // A cancel the pump accepted in the wait ends the bolus: the picture keeps it.
            _ = account.finished(
                order, reportedUnits: seen.reportedUnits, frames: seen.frames, cancelPressed: seen.cancelPressed,
                cancelAccepted: seen.cancelled, completed: seen.completed
            )
            if let noted = delivery.takeNotedHeartbeat() { heartbeatTick.run(heartbeatAtMs: noted) }
            return Result(success: false, enacted: false, deliveredUnits: 0.0, failure: .deliveryUncertain)
        }
        guard case let .delivered(delivered) = outcome, let order = action else {
            let failure: ApexMessage = outcome == .refused ? .refusedByPump : .bolusFailed
            log.error("Apex: bolus of \(units) U not started, \(failure.text)")
            trace.event(.state, "bolus_not_started", ["units": units, "outcome": "\(outcome)"])
            // A heartbeat that came while the command was sent is answered as a heartbeat.
            if let noted = heartbeatDuringBolus ?? delivery.takeNotedHeartbeat() { heartbeatTick.run(heartbeatAtMs: noted) }
            return Result(success: false, enacted: false, deliveredUnits: 0.0, failure: failure)
        }
        let ended = account.finished(
            order, reportedUnits: delivered.reportedUnits, frames: delivered.frames, cancelPressed: delivered.cancelPressed,
            cancelAccepted: delivered.cancelled, completed: delivered.completed
        )
        if let seen = account.seenRow(ended) {
            log.info("Apex: the pump's last word on our bolus of \(units) U says \(seen.amountUnits) U: the row shows it until the reconciliation")
            carrier.carry(.bolus(seen), serial: serial)
        }
        let answered = heartbeatDuringBolus.map { heartbeatTick.run(heartbeatAtMs: $0) } ?? true
        let given = delivered.reportedUnits
        trace.event(.state, "bolus_done", [
            "order": order.acceptedAtMs, "units": given, "frames": delivered.frames, "completed": delivered.completed,
            "cancel_pressed": delivered.cancelPressed, "cancelled": delivered.cancelled, "answered": answered
        ])
        let short = Self.reportsShort(
            ordered: units, reported: given, completed: delivered.completed, cancelled: delivered.cancelled
        )
        if short {
            log.error("Apex: the pump delivered \(given) U of the \(units) U ordered")
            return Result(success: false, enacted: true, deliveredUnits: given, failure: .bolusShort)
        }
        return Result(success: true, enacted: true, deliveredUnits: given, failure: nil)
    }
}
