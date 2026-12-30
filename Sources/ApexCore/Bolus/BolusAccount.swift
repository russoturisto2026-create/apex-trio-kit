/// The plain path of the bolus account, our own picture of each bolus of ours, see `Action`. The picture
/// lives in a cell of the driver's bolus journal, see `BolusCell`.
///
/// - The pump accepts our bolus: it gets its cell, and its row goes to the host app at once, at the ordered
///   dose, under a temporary number, see `commandAccepted`. More insulin on board than went in is less harm than less.
///   So does a bolus the pump did not answer to: it may have been delivered.
/// - While it runs, the picture keeps what the pump shows: its progress frames, the cancel.
/// - It ends: when the pump's last word on it was seen (the completion frame, or the accepted cancel
///   after a progress frame) and it gave less than ordered, the row shows that at once, see `seenRow`.
/// - At the heartbeat with no bolus running, the reconciliation pairs each new record of the journal with
///   our picture by what was ordered and what was written, see `pair`. A pair is final: its row takes
///   the record's key (see `BolusKey`) and dose, see `row`. What is left on either side is in `BolusReconciliation`.
public final class BolusAccount {

    private let store: ApexStore
    private let serial: String

    public init(_ store: ApexStore, _ serial: String) {
        self.store = store
        self.serial = serial
    }

    /// Our boluses not reconciled yet, oldest first.
    public func openActions() -> [Action] {
        store.cells(serial).filter { $0.open }.compactMap { $0.action }.sorted { $0.acceptedAtMs < $1.acceptedAtMs }
    }

    /// The end of a bolus of ours was not seen, and it is not reconciled yet: the pump may still deliver it, or
    /// have delivered less. No new bolus goes until the reconciliation settles it.
    public func waitsForItsEnd() -> Bool {
        openActions().contains { !$0.endSeen }
    }

    /// The pump accepted a bolus of ours at `acceptedAtMs`, or did not answer to it, `uncertain`: it gets its
    /// cell, with the place the journal stood at by the records kept at the last heartbeat, and the row that
    /// goes to the host app at once.
    /// `slowSpeed`: the bolus speed of the pump now, nil when it is not known.
    public func commandAccepted(
        acceptedAtMs: Int, units: Double, type: String, uncertain: Bool = false, slowSpeed: Bool? = nil
    ) -> (action: Action, row: HostWrite.EarlyBolus) {
        var action = Action(
            acceptedAtMs: acceptedAtMs, amount: units, type: type, journalTopSeq: BolusCells(store, serial).topSeq(), slowSpeed: slowSpeed
        )
        let cell = store.putCell(serial, BolusCell(action: action, inHost: true))
        // The picture carries the id of its cell from here on.
        action = cell.action ?? action
        return (action, HostWrite.EarlyBolus(
            tempId: action.tempId, timestampMs: acceptedAtMs, amountUnits: units, type: type, uncertain: uncertain, slowSpeed: slowSpeed
        ))
    }

    /// The pump reported `seenUnits` delivered of our running bolus in a progress frame. Nothing is stored
    /// while the bolus runs: `finished` keeps the last word.
    public func progress(_ action: Action, seenUnits: Double) -> Action {
        var next = action
        next.seenUnits = seenUnits
        next.frames = max(action.frames, 1)
        return next
    }

    /// Put the picture `action` back in its cell.
    private func update(_ action: Action) {
        guard var cell = store.cells(serial).first(where: { $0.id == action.id }) else { return }
        cell.action = action
        store.putCell(serial, cell)
    }

    /// Our bolus ended: `reportedUnits` is what the pump said last, after `frames` progress frames;
    /// `cancelPressed` the user asked to stop it, `cancelAccepted` the pump accepted that, `completed` its
    /// completion frame came.
    public func finished(
        _ action: Action, reportedUnits: Double, frames: Int, cancelPressed: Bool, cancelAccepted: Bool, completed: Bool
    ) -> Action {
        var next = action
        next.seenUnits = reportedUnits
        next.frames = max(action.frames, frames)
        next.cancelPressed = cancelPressed
        next.cancelAccepted = cancelAccepted
        next.completed = completed
        update(next)
        return next
    }

    /// The row of our bolus set to what the pump showed, when its last word was seen and it gave less than
    /// ordered; nil otherwise: the row stays at the ordered dose until the reconciliation.
    public func seenRow(_ action: Action) -> HostWrite.Bolus? {
        guard let seen = action.seenUnits else { return nil }
        // A completion frame with no dose in it and no progress frame before: nothing was seen.
        if action.frames == 0 && seen <= 0.0 { return nil }
        if !action.lastWordSeen || seen > action.amount - ApexProtocol.halfStep { return nil }
        return HostWrite.Bolus(
            pumpId: nil, timestampMs: action.acceptedAtMs, amountUnits: seen, type: action.type, tempId: action.tempId,
            slowSpeed: action.slowSpeed
        )
    }

    /// Which of our pictures in `open` each of `records` is the record of, in the records' order: the
    /// oldest picture whose place in the journal lies before the record, that the record is not stamped
    /// before, that ordered what the record asks for, and that the record's delivered dose agrees with,
    /// see `agrees`. The pictures taken are removed from `open`. A record with an extended part is nobody's
    /// here, and so is a record with no date or that delivered nothing: a bolus that gave nothing leaves
    /// no record, such a record is faulty, see `FaultyCell.implausible`.
    public func pair(_ records: [JournalEntry], open: inout [Action]) -> [Action?] {
        var pairs: [Action?] = []
        for record in records {
            guard let bolus = ApexBolusRecord.decode(record.frame), !bolus.carriesExtendedPart, !bolus.flickers else {
                pairs.append(nil)
                continue
            }
            let at = open.firstIndex { action in
                action.journalTopSeq < record.seq && !stampedBefore(record, action) &&
                    ApexProtocol.sameDose(action.amount, bolus.requestedUnits) && Self.agrees(action, delivered: bolus.deliveredUnits)
            }
            pairs.append(at.map { open.remove(at: $0) })
        }
        return pairs
    }

    /// A record stamped a minute or more before the minute the pump accepted `action` is not its record. The pump
    /// stamps the minute the bolus started; one minute is left for its clock. A record the driver has not read in
    /// time can stand above the place of our picture in the journal, so the place alone does not tell.
    private func stampedBefore(_ record: JournalEntry, _ action: Action) -> Bool {
        record.atMs < ApexClock.minuteStart(action.acceptedAtMs) - ApexClock.minuteMs
    }

    /// The final row of our picture `action` paired with `bolus`: the record's `key` and dose, the moment
    /// and type of our command. What we saw of the bolus, its frames and the cancel, is never the dose:
    /// it only finds the record, see `pair`, and stands in for a faulty one, see `BolusReconciliation`.
    public func row(_ bolus: ApexBolusRecord, _ action: Action, key: Int?, notBeforeMs: Int) -> HostWrite.Bolus {
        HostWrite.Bolus(
            pumpId: key, timestampMs: max(action.acceptedAtMs, notBeforeMs), amountUnits: bolus.deliveredUnits,
            type: action.type, tempId: action.tempId, slowSpeed: action.slowSpeed
        )
    }

    /// The row of a record nobody here ordered: its `key`, its minute, what it delivered, immediate and extended together.
    public func foreignRow(_ record: JournalEntry, _ bolus: ApexBolusRecord, key: Int?, notBeforeMs: Int) -> HostWrite.Bolus {
        HostWrite.Bolus(
            pumpId: key, timestampMs: max(ApexClock.minuteStart(record.atMs), notBeforeMs),
            amountUnits: bolus.totalDeliveredUnits, type: HostWrite.normal
        )
    }

    /// How far a stopped bolus's record may stand from its last progress frame, U: two steps. The last frame
    /// may come a portion before the stop, and the record of a stopped bolus may stand a step short of what
    /// the frames showed: the two together.
    private static let stoppedSlackUnits = 2 * ApexProtocol.doseScale

    /// True when `delivered` agrees with what the picture saw: within `stoppedSlackUnits` of the last word,
    /// or anything up to the order when that was not seen.
    private static func agrees(_ action: Action, delivered: Double) -> Bool {
        if delivered > action.amount + ApexProtocol.rounding { return false }
        guard action.lastWordSeen, let seen = action.seenUnits else { return true }
        return abs(delivered - seen) <= stoppedSlackUnits + ApexProtocol.rounding
    }
}
