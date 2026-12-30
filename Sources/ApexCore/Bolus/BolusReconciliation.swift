/// The one reconciliation of boluses, at the heartbeat with no bolus running. The answer is laid over the
/// cells, see `BolusCells`; one that does not lay over them is read whole, see `WholeJournal`. A whole journal
/// that does not lay over them either is a failure of the pump, see `JournalFailure`. Each new record is paired
/// with our bolus, see `BolusAccount.pair`, and the rows must sum to the move of the bolus field of the
/// statistics. A record that looks sound goes as it is, ours or another's; a difference goes only to faulty
/// records, see `FaultyCell.suspicion`, and to our boluses whose end was not seen whole. What none can take
/// draws a line, see `MismatchLine`. The cells are filled with what went in and whether the row is in the host app.
public final class BolusReconciliation {

    private let log: ApexLog
    private let store: ApexStore
    private let carrier: HostCarrier
    private let preferences: ApexPreferences
    private let reservoirNow: () -> Double?
    private let trace: ApexTrace
    private let table: WholeJournal
    private let failure: JournalFailure

    /// - Parameters:
    ///   - readWhole: reads the whole bolus journal, see `WholeJournal`
    ///   - reservoirNow: the reservoir of the newest status read, U; nil before the first status
    public init(
        _ log: ApexLog, _ store: ApexStore, readWhole: @escaping (String) -> ApexJournalAnswer<ApexBolusRecord>?,
        _ carrier: HostCarrier, _ history: HostHistory, _ preferences: ApexPreferences,
        reservoirNow: @escaping () -> Double?, _ trace: ApexTrace
    ) {
        self.log = log
        self.store = store
        self.carrier = carrier
        self.preferences = preferences
        self.reservoirNow = reservoirNow
        self.trace = trace
        table = WholeJournal(log, store, readWhole: readWhole, carrier, history, trace)
        failure = JournalFailure(log, store, trace)
    }

    /// What the reconciliation made: the rows and notices, and what each line of the span came to. `told`: the
    /// line drawn, see `MismatchLine`, or the failure of the journal, see `JournalFailure`; it is told only once the
    /// reconciliation is kept, see `Reconciliation`.
    public struct Settled {

        public let writes: [HostWrite]
        public let lines: [Line]
        public let told: [HostWrite]

        public init(writes: [HostWrite], lines: [Line] = [], told: [HostWrite] = []) {
            self.writes = writes
            self.lines = lines
            self.told = told
        }

        /// One line of the span: the record `seq`, our bolus `actionId`, what went in and when, and its row, nil
        /// when none was written; when the reconciliation ran and the bolus field of the statistics for the day
        /// of the bolus then.
        public struct Line {

            public let seq: Int?
            public let actionId: Int?
            public let units: Double
            public let atMs: Int
            public let faulty: Bool
            public let row: HostWrite.Bolus?
            public let settledAtMs: Int?
            public let dayBolusUnits: Double?

            func filled(inHost: Bool) -> BolusCells.Filled {
                BolusCells.Filled(
                    seq: seq, actionId: actionId, units: units, atMs: atMs, faulty: faulty, inHost: inHost,
                    settledAtMs: settledAtMs, dayBolusUnits: dayBolusUnits
                )
            }
        }
    }

    /// Who takes a difference first: our bolus in a faulty record, then our bolus whose end we did not see whole,
    /// then a faulty record of somebody else; a sound record never.
    private enum Priority: Int {
        case oursFaulty = 0, oursUnsure, foreignFaulty, never
    }

    /// One row of the span and what it may take of a difference, see `FaultyCell.give`.
    private final class Row {

        var row: HostWrite.Bolus
        let priority: Priority
        let ceiling: Double
        let suspicion: FaultyCell.Suspicion
        let seq: Int?
        var faulty: Bool
        let actionId: Int?

        init(
            _ row: HostWrite.Bolus, _ priority: Priority, ceiling: Double, _ suspicion: FaultyCell.Suspicion,
            seq: Int?, faulty: Bool, actionId: Int? = nil
        ) {
            self.row = row
            self.priority = priority
            self.ceiling = ceiling
            self.suspicion = suspicion
            self.seq = seq
            self.faulty = faulty
            self.actionId = actionId
        }

        var units: Double { row.amountUnits }
    }

    /// Settle `answer`, read at `nowMs` under the clock offset `offsetMs`, against the statistics `days`
    /// read after it, and write the rows. Nil when nothing is kept: the next answer shows the same records.
    /// `allDays`: the first reconciliation since the app started, the closed days of `days` were checked and are taken.
    ///
    /// - Throws: `CodeFaultError` when the store refuses what the reconciliation keeps
    public func settle(
        _ serial: String, _ answer: ApexJournalAnswer<ApexBolusRecord>, days: ApexJournalAnswer<ApexDailyRecord>,
        offsetMs: Int, nowMs: Int, comparedAtMs: Int? = nil, allDays: Bool = false
    ) throws -> Settled? {
        if answer.entries.isEmpty && !answer.empty {
            log.warn("Apex: the bolus answer has no record it could read, taken as silence: nothing is settled")
            return nil
        }
        // The rows go to the app inside the transaction: cut short, the next answer writes them again over themselves.
        return try store.transaction {
            settleRows(serial, answer, days: days, offsetMs: offsetMs, nowMs: nowMs, comparedAtMs: comparedAtMs ?? nowMs, allDays: allDays)
        }
    }

    private func settleRows(
        _ serial: String, _ answer: ApexJournalAnswer<ApexBolusRecord>, days: ApexJournalAnswer<ApexDailyRecord>,
        offsetMs: Int, nowMs: Int, comparedAtMs: Int, allDays: Bool
    ) -> Settled? {
        let journal = BolusCells(store, serial)
        let account = BolusAccount(store, serial)
        let reservoir = reservoirUnits(serial)
        let anyMove = BolusGate(store, serial).bolusMovedSinceKept(days)
        let moved = anyMove.flatMap { usable($0, reservoir) ? $0 : nil }
        func first(_ whole: ApexJournalAnswer<ApexBolusRecord>) -> Settled {
            table.settle(
                serial, journal, whole, days: days, offsetMs: offsetMs, nowMs: nowMs, notBeforeMs: notBeforeMs(),
                reservoir: reservoir, comparedAtMs: comparedAtMs, allDays: allDays, bound: { inBounds($0, reservoir) }
            )
        }
        if journal.readAtMs() == nil {
            guard let whole = table.read(serial) else { return nil }
            return first(whole)
        }
        func lays(_ read: ApexJournalAnswer<ApexBolusRecord>) -> Bool {
            journal.newIn(BolusCells.boluses(read), recordCount: read.recordCount) != nil
        }
        // More records came than one answer carries: the whole journal lays over the cells, and is reconciled as usual.
        guard let laying = lays(answer) ? answer : table.readUntilLaid(serial, lays: lays) else { return nil }
        if journal.holdsRecords() {
            if !lays(laying) {
                return failure.settle(serial, journal, laying, days: days, offsetMs: offsetMs, nowMs: nowMs, comparedAtMs: comparedAtMs)
            }
        } else if !lays(laying) || !JournalFailure.same(laying.entries.reduce(0.0) { $0 + $1.record.totalDeliveredUnits }, anyMove) {
            // Anything lays over the empty journal of a new pump: records the statistics did not move by may be old ones.
            return first(laying)
        }
        // Our bolus is held against the statistics: with none read, nothing is laid and the next heartbeat tries.
        if anyMove == nil && !account.openActions().isEmpty {
            log.warn("Apex: a bolus of ours waits and no statistics came to hold it against: nothing is settled, the next heartbeat tries")
            return nil
        }
        guard let added = journal.take(
            BolusCells.boluses(laying), recordCount: laying.recordCount, offsetMs: offsetMs, nowMs: nowMs
        ) else { return nil }
        failure.over(serial)
        let keys = journal.keys()
        func suspicion(_ record: JournalEntry) -> FaultyCell.Suspicion {
            guard let bolus = ApexBolusRecord.decode(record.frame) else { return .faulty }
            return FaultyCell.suspicion(bolus, atMs: record.atMs, belowMs: added.previousTopAtMs, reservoir: reservoir, nowMs: nowMs)
        }
        // Pairing takes the paired boluses out of the list: what stays has no record of its own.
        var open = account.openActions()
        let pairs = account.pair(added.records, open: &open)
        var rows: [Row] = []
        for (record, action) in zip(added.records, pairs) {
            guard let action, let bolus = ApexBolusRecord.decode(record.frame) else { continue }
            // A bolus whose end we did not see whole, cancelled or with its frames lost, is not sure: its record may take the difference.
            let sure = action.completed && !action.cancelPressed
            rows.append(Row(
                account.row(bolus, action, key: keys[record.seq], notBeforeMs: notBeforeMs()), sure ? .never : .oursUnsure,
                ceiling: action.amount, .sound, seq: record.seq, faulty: false, actionId: action.id
            ))
        }
        let left = added.records.indices.filter { pairs[$0] == nil }.map { added.records[$0] }.sorted {
            let first = suspicion($0)
            let second = suspicion($1)
            return first != second ? first > second : $0.seq < $1.seq
        }
        // Sound records that sum to the move are what the pump did: our bolus with no pair takes none of them.
        // When they do not sum, one of them is a faulty cell: our bolus may take it, the most faulty first.
        let soundUnits = rows.reduce(0.0) { $0 + $1.units } + left.filter { suspicion($0) == .sound }
            .reduce(0.0) { $0 + (ApexBolusRecord.decode($1.frame)?.totalDeliveredUnits ?? 0.0) }
        let soundSum = moved.map { abs(ApexProtocol.onStep($0 - soundUnits)) < ApexProtocol.halfStep } ?? false
        let faulty = soundSum ? left.filter { suspicion($0) != .sound } : left
        for (index, action) in open.enumerated() {
            let record = index < faulty.count ? faulty[index] : nil
            rows.append(ourRow(action, record, record.map { suspicion($0) } ?? .sound, keys, account))
        }
        let taken = Set(faulty.prefix(open.count).map { $0.seq })
        for record in left where !taken.contains(record.seq) {
            guard let bolus = ApexBolusRecord.decode(record.frame) else { continue }
            let suspect = suspicion(record)
            var row = account.foreignRow(record, bolus, key: keys[record.seq], notBeforeMs: notBeforeMs())
            if suspect != .sound {
                row.amountUnits = 0.0
                rows.append(Row(row, .foreignFaulty, ceiling: FaultyCell.noCeiling, suspect, seq: record.seq, faulty: true))
            } else {
                rows.append(Row(row, .never, ceiling: FaultyCell.noCeiling, suspect, seq: record.seq, faulty: false))
            }
        }
        var unplaced = 0.0
        if let moved {
            let gap = ApexProtocol.onStep(moved - rows.reduce(0.0) { $0 + $1.units })
            if abs(gap) >= ApexProtocol.halfStep { unplaced = spread(rows, gap: gap, moved: moved) }
        }
        middleOfWindow(rows, added, endMs: comparedAtMs)
        let sharedOn = moved != nil && rows.contains { $0.faulty && $0.units >= ApexProtocol.halfStep }
        let ordered = rows.enumerated().sorted {
            let first = $0.element.seq ?? Int.max
            let second = $1.element.seq ?? Int.max
            return first != second ? first < second : $0.offset < $1.offset
        }.map { $0.element }
        let foreignFaulty = rows.filter { $0.priority == .foreignFaulty }
        let shared = foreignFaulty.first { $0.units >= ApexProtocol.halfStep }.flatMap {
            FaultyCell.sharedNotice(faultyCount: foreignFaulty.count, units: $0.units, atMs: $0.row.timestampMs)
        }
        let newestFirst = days.entries.map { $0.record }
        var writes: [HostWrite] = []
        var lines: [Settled.Line] = []
        for row in ordered {
            let out = write(row, sharedOn: sharedOn)
            writes += out
            let day = StatisticsDays.bolusOfDay(newestFirst, dayClockSeconds: StatisticsDays.dayOf(atMs: row.row.timestampMs, offsetMs: offsetMs))
            lines.append(Settled.Line(
                seq: row.seq, actionId: row.actionId, units: row.row.amountUnits, atMs: row.row.timestampMs, faulty: row.faulty,
                row: out.compactMap { $0.bolusRow }.first, settledAtMs: comparedAtMs, dayBolusUnits: day
            ))
        }
        if let shared { writes.append(.notice(shared)) }
        let line = abs(unplaced) < ApexProtocol.halfStep
            ? []
            : MismatchLine(store, serial).draw(fromMs: added.previousReadAtMs ?? comparedAtMs, atMs: comparedAtMs, units: unplaced, newestFirst: newestFirst)
        for write in writes { carrier.carry(inBounds(write, reservoir), serial: serial) }
        // A row the bound turned into a notice did not go to the app.
        journal.settled(lines.map { line in
            line.filled(inHost: line.row.map { !FaultyCell.aboveReservoir($0.amountUnits, reservoir) } ?? false)
        })
        journal.prune()
        return Settled(writes: writes, lines: lines, told: line)
    }

    /// Our bolus whose record did not pair. Its record may be a faulty cell, `record`; or there is none. A
    /// sound record is never ours here. The row starts from what we saw, see `FaultyCell.startUnits`, and the
    /// move of the statistics sets it, see `spread`: sound records that sum to the move leave it nothing.
    private func ourRow(
        _ action: Action, _ record: JournalEntry?, _ suspicion: FaultyCell.Suspicion, _ keys: [Int: Int], _ account: BolusAccount
    ) -> Row {
        let row = HostWrite.Bolus(
            pumpId: record.flatMap { keys[$0.seq] }, timestampMs: max(action.acceptedAtMs, notBeforeMs()),
            amountUnits: FaultyCell.startUnits(action, account), type: action.type, tempId: action.tempId,
            slowSpeed: action.slowSpeed
        )
        return Row(row, .oursFaulty, ceiling: action.amount, suspicion, seq: record?.seq, faulty: suspicion != .sound, actionId: action.id)
    }

    /// `gap` U, the move less the rows, given to the rows by priority, the most suspect first, see `FaultyCell.give`.
    /// Returns what none could take, U: the rows must sum to the move, else a line is drawn, see `MismatchLine`.
    private func spread(_ rows: [Row], gap: Double, moved: Double) -> Double {
        log.error("Apex: the bolus rows give \(moved - gap) U, the statistics moved \(moved) U: the difference goes to the rows")
        trace.event(.state, "bolus_records_off_move", ["rows": moved - gap, "moved": moved])
        let takers = rows.enumerated().filter { $0.element.priority != .never }.sorted { first, second in
            let a = first.element
            let b = second.element
            if a.priority != b.priority { return a.priority.rawValue < b.priority.rawValue }
            if a.suspicion != b.suspicion { return a.suspicion > b.suspicion }
            let aSeq = a.seq ?? Int.max
            let bSeq = b.seq ?? Int.max
            return aSeq != bSeq ? aSeq < bSeq : first.offset < second.offset
        }.map { $0.element }
        let was = takers.map { $0.units }
        var now = was
        let left = FaultyCell.give(&now, ceilings: takers.map { $0.ceiling }, rest: gap)
        for (index, taker) in takers.enumerated() {
            taker.row.amountUnits = now[index]
            // A record the move changed was faulty, and is told.
            if abs(now[index] - was[index]) < ApexProtocol.halfStep { continue }
            taker.faulty = true
            trace.event(.state, "bolus_by_move", ["id": taker.row.pumpId ?? taker.row.tempId, "was": was[index], "now": taker.units, "moved": moved])
        }
        if left == 0.0 { return 0.0 }
        log.error("Apex: the bolus rows do not sum to the move of the statistics, \(moved) U: \(left) U is left with no faulty record to take it, a line is drawn")
        trace.event(.state, "bolus_move_left", ["units": left, "moved": moved])
        return left
    }

    /// A faulty record of somebody else stands in the middle of the window its place in the journal gives, see `FaultyCell.middle`.
    private func middleOfWindow(_ rows: [Row], _ added: BolusCells.Added, endMs: Int) {
        var known: [(seq: Int, atMs: Int)] = []
        for row in rows where !row.faulty {
            if let seq = row.seq { known.append((seq, row.row.timestampMs)) }
        }
        let lastReadMs = added.previousReadAtMs ?? endMs
        for row in rows where row.priority == .foreignFaulty {
            guard let seq = row.seq else { continue }
            let fromMs = (known.filter { $0.seq < seq }.map { $0.atMs } + [lastReadMs]).max() ?? lastReadMs
            let toMs = (known.filter { $0.seq > seq }.map { $0.atMs } + [endMs]).min() ?? endMs
            row.row.timestampMs = max(notBeforeMs(), FaultyCell.middle(fromMs: fromMs, toMs: toMs))
        }
    }

    /// The row and its notice, see `FaultyCell.notice`: a row of somebody else with nothing is not written.
    private func write(_ row: Row, sharedOn: Bool) -> [HostWrite] {
        var out: [HostWrite] = []
        if row.units >= ApexProtocol.halfStep || row.row.tempId != nil { out.append(.bolus(row.row)) }
        if let notice = FaultyCell.notice(
            faulty: row.faulty, ours: row.actionId != nil, hasRecord: row.seq != nil, units: row.units,
            atMs: row.row.timestampMs, sharedOn: sharedOn
        ) {
            out.append(.notice(notice))
        }
        return out
    }

    /// A bolus row above the reservoir is not written: a notice takes its place.
    private func inBounds(_ write: HostWrite, _ reservoir: Double?) -> HostWrite {
        guard let row = write.bolusRow, FaultyCell.aboveReservoir(row.amountUnits, reservoir) else { return write }
        log.error("Apex: bolus row \(row.pumpId ?? row.tempId ?? 0) of \(row.amountUnits) U is more than the reservoir held, \(reservoir ?? 0.0) U: not written")
        trace.event(.state, "bolus_row_out_of_bounds", ["id": row.pumpId ?? row.tempId, "units": row.amountUnits, "reservoir": reservoir])
        return .notice(HostWrite.Notice(.implausibleRow, units: row.amountUnits, atMs: row.timestampMs))
    }

    /// A move above the reservoir is not used: the rows stand as the records say.
    private func usable(_ moved: Double, _ reservoir: Double?) -> Bool {
        if !FaultyCell.aboveReservoir(moved, reservoir) { return true }
        trace.event(.state, "bolus_days_out_of_bounds", ["moved": moved, "reservoir": reservoir])
        return false
    }

    /// The reservoir bound, U: the larger of the last reconciliation and the newest status read; nil before the first status.
    private func reservoirUnits(_ serial: String) -> Double? {
        let kept = TbrReconciliation.lastOf(store, serial)?.status.reservoirUnits
        return [kept, reservoirNow()].compactMap { $0 }.max()
    }

    /// The moment the host app registered this pump: the app refuses a row dated before it.
    private func notBeforeMs() -> Int {
        preferences.pumpRegisteredAtMs
    }
}
