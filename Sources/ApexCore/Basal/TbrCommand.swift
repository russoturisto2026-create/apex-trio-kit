/// A temporary basal from the order to its row in the host app, and its cancel. The pump's word on the
/// command is only the beginning: what counts is its state read after, Status V1 showing the
/// temporary basal running with the rate and minutes asked, or not running after a cancel. The
/// row begins at the moment of the order and ends at the moment of the cancel's order: the pump has
/// no better moment, its stamps are only minutes. A command the pump answered with silence is judged
/// the same way, with one more check: the start worked out from the status must be in the command's
/// minute, else what runs is an older temporary basal with the same numbers. Nothing is sent twice:
/// a second send would be a second order.
///
/// A new temporary basal over a running one is sent as it is: the pump replaces the running one,
/// and the app cuts the old row at the new row's start.
///
/// The status read after a command done is the last reconciliation, see `TbrReconciliation`. Before a command
/// goes, the status is read, and the last finished temporary basal when the gate asks for it: what the
/// pump did since the last read would be covered by the command, so it is settled first, see
/// `settleBeforeCommand`. When the pump does not answer that read, a new temporary basal is not sent:
/// the loop decides again. A cancel goes all the same: it only lowers the delivery, and the status
/// confirms it. Before it, the status read is settled alone.
public final class TbrCommand {

    private let log: ApexLog
    private let time: ApexTime
    private let manager: ApexManager
    private let exchange: ApexExchange
    private let pumpClock: ApexPumpClock
    private let history: HostHistory
    private let tbrReconciliation: TbrReconciliation
    private let tbrReader: TbrFactsReader
    private let trace: ApexTrace

    public init(
        _ log: ApexLog, _ time: ApexTime, _ manager: ApexManager, _ exchange: ApexExchange, _ pumpClock: ApexPumpClock,
        _ history: HostHistory, _ tbrReconciliation: TbrReconciliation, _ tbrReader: TbrFactsReader, _ trace: ApexTrace
    ) {
        self.log = log
        self.time = time
        self.manager = manager
        self.exchange = exchange
        self.pumpClock = pumpClock
        self.history = history
        self.tbrReconciliation = tbrReconciliation
        self.tbrReader = tbrReader
        self.trace = trace
    }

    /// What the command reports; `failure` nil when the pump did what was asked.
    public struct Outcome: Equatable {

        public let failure: ApexMessage?
        public let rate: Double
        public let durationMinutes: Int
        public let enacted: Bool

        public init(failure: ApexMessage?, rate: Double = 0.0, durationMinutes: Int = 0, enacted: Bool? = nil) {
            self.failure = failure
            self.rate = rate
            self.durationMinutes = durationMinutes
            self.enacted = enacted ?? (failure == nil)
        }
    }

    /// Start an absolute temporary basal of `rate` U/h for `minutes`, whole quarter hours.
    /// `type` is the row's type by name, see `HostWrite.normal`.
    public func set(_ serial: String, rate: Double, minutes: Int, type: String = HostWrite.normal) -> Outcome {
        let quarters = Rounding.nearest(Double(minutes) / Double(ApexProtocol.TbrPayload.durationUnitMinutes))
        if quarters <= 0 { return Outcome(failure: .tbrTooShort) }
        let wanted = quarters * ApexProtocol.TbrPayload.durationUnitMinutes
        guard let before = manager.readStatus() else { return Outcome(failure: .notConnected) }
        if !settleBeforeCommand(serial, before) {
            log.error("Apex: temporary basal command not sent: the temporary basal part could not be read before it")
            trace.event(.state, "tbr_not_settled")
            return Outcome(failure: .tbrNotSettled)
        }
        let sentAt = time.nowMs()
        let answer = exchange.sendControlAndWait(
            ApexProtocol.ControlOpcode.startTbr, payload: ApexPayload.absoluteTbr(rate: rate, quarterHours: quarters)
        )
        trace.event(.state, "tbr_sent", ["rate": rate, "minutes": wanted, "answer": "\(answer)"])
        if answer == .refused { return Outcome(failure: .refusedByPump) }
        guard let card = statusShows({ $0.tbrActive && ApexProtocol.sameDose($0.tbrRate, rate) && $0.tbrDurationMinutes == wanted }) else {
            return notDone("the status does not show the temporary basal of \(rate) U/h for \(wanted) min", .tbrNotConfirmed)
        }
        let offsetMs = pumpClock.offsetMs(serial)
        // With the clocks kept together the start the status works out is never before the minute of the command; it may be one later.
        let startAt = ApexClock.momentOf(TbrFacts.startFromStatus(card.status), offsetMs)
        if answer != .accepted && startAt < ApexClock.minuteStart(sentAt) {
            return notDone("no answer to the command, and the temporary basal the pump runs began before it", .tbrNotConfirmed)
        }
        // The row first, then the status after the command is the last reconciliation: a restart in between
        // leaves the status before it, and the next reconciliation writes the one that runs by the status.
        let created = history.tbrStarted(serial: serial, startAtMs: sentAt, rate: card.tbrRate, minutes: card.tbrDurationMinutes, type: type)
        log.info("Apex: temporary basal row \(card.tbrRate) U/h for \(card.tbrDurationMinutes) min from \(sentAt) \(created ? "written" : "was there")")
        trace.event(.state, "row_tbr_started", ["at": sentAt, "rate": card.tbrRate, "minutes": card.tbrDurationMinutes, "type": type])
        tbrReconciliation.ordered(serial, card)
        return Outcome(failure: nil, rate: card.tbrRate, durationMinutes: card.tbrDurationMinutes)
    }

    /// Cancel the running temporary basal; with none running there is nothing to do and nothing is sent.
    public func cancel(_ serial: String) -> Outcome {
        guard let before = manager.readStatus() else { return Outcome(failure: .notConnected) }
        let settled = settleBeforeCommand(serial, before)
        // None runs: there is nothing to send, and the heartbeat settles what is left.
        if !before.tbrActive { return Outcome(failure: nil, enacted: false) }
        // A cancel only lowers the delivery, and the status after it says whether it was done: it goes
        // even when the temporary basal part could not be read. Only a new temporary basal waits for it.
        // The status read now is settled on its own first: after the cancel it is no longer the last
        // reconciliation, and another's temporary basal it shows would get no row.
        if !settled {
            log.warn("Apex: the temporary basal part could not be read before the cancel; settled by the status alone, the cancel goes all the same")
            tbrReconciliation.settle(
                serial, before, facts: TbrFacts(end: nil, endAsked: false), offsetMs: pumpClock.offsetMs(serial), boundMs: before.readAtMs
            )
        }
        let sentAt = time.nowMs()
        let answer = exchange.sendControlAndWait(ApexProtocol.ControlOpcode.cancelTbr, payload: [])
        trace.event(.state, "tbr_cancel_sent", ["answer": "\(answer)"])
        if answer == .refused { return Outcome(failure: .refusedByPump) }
        guard let after = statusShows({ !$0.tbrActive }) else {
            return notDone("the status still shows the temporary basal running", .tbrStillRunning)
        }
        // The row is cut first, then the status after the cancel is the last reconciliation.
        let cut = history.tbrStopped(serial: serial, endAtMs: sentAt)
        log.info("Apex: temporary basal row \(cut ? "cut" : "not cut, none was running in the app") at \(sentAt)")
        trace.event(.state, "row_tbr_stopped", ["at": sentAt, "cut": cut])
        tbrReconciliation.ordered(serial, after)
        return Outcome(failure: nil)
    }

    /// Before our command, with the status `card` just read: a reconciliation like any other, see
    /// `TbrGate`. The minute is not over: the read knows the pump up to its own moment.
    ///
    /// - Returns: false when the pump gave no sound answer to these reads: the command is not sent then,
    ///   as it would cover what the pump did without the rows knowing it
    private func settleBeforeCommand(_ serial: String, _ card: ApexPumpState.StatusCard) -> Bool {
        let offsetMs = pumpClock.offsetMs(serial)
        let gate = TbrGate.decide(last: tbrReconciliation.last(serial)?.status, now: card.status)
        var facts: TbrFacts?
        if gate.read {
            guard let read = tbrReader.read() else {
                log.warn("Apex: before our command, no sound answer to the read of the temporary basal facts")
                return false
            }
            facts = read
        }
        tbrReconciliation.settle(serial, card, facts: facts, offsetMs: offsetMs, boundMs: card.readAtMs)
        return true
    }

    /// The status read until it says what `check` asks, up to `statusReads` reads, see `AwaitResult`; nil when
    /// it never did, or the pump fell silent.
    private func statusShows(_ check: (ApexPumpState.StatusCard) -> Bool) -> ApexPumpState.StatusCard? {
        let awaited = AwaitResult.until(
            time, tries: Self.statusReads, pauseMs: 0, silenceEnds: true, read: { manager.readStatus() }, took: check
        )
        return awaited.took ? awaited.last : nil
    }

    private func notDone(_ why: String, _ message: ApexMessage) -> Outcome {
        log.error("Apex: temporary basal command not done: \(why)")
        trace.event(.state, "tbr_not_done", ["why": why])
        return Outcome(failure: message)
    }

    /// Reads of the status before the command is judged not done: the status follows the acknowledgement by a moment.
    private static let statusReads = 2
}
