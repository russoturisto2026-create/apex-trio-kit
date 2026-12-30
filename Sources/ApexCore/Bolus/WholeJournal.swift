/// The bolus journal read whole: the first journal of a pump the driver holds no records of. Its records become
/// cells, each at its own stamp. A faulty record (one the pump cannot have written, or stamped before a record
/// below it with no zone move between) stands in the middle of the window between the sound records around it,
/// so that the insulin stays where it went in.
///
/// The days are held against the bolus field of the statistics, see `WholeJournalDays`: today, and yesterday when
/// it holds a record the host app gets, each when the journal holds it whole. What the sound records of the day
/// leave goes to our boluses with no record, then to its faulty records; what none takes is an error of the driver.
///
/// The app gets the records of the time the insulin acts that came more than a minute after its newest bolus,
/// from whatever source it came but a row that waits for its record, see `HostHistory.newestBolusMs`, and none from
/// before the pump was registered: the later of the three bounds counts. What is older is taken as in the app
/// already and stays in the cells only; so does a faulty record whose window starts before the bound: the app may
/// hold its bolus. A record whose key the app holds, see `BolusKey`, is sound at the time of that row and nothing
/// is written for it: the row was made when the driver knew the zone of the stamp, which a lost clock log no
/// longer tells. Each cell keeps when this ran and the bolus field of its day, see `BolusCells.Filled`.
public final class WholeJournal {

    private let log: ApexLog
    private let store: ApexStore
    private let readWhole: (String) -> ApexJournalAnswer<ApexBolusRecord>?
    private let carrier: HostCarrier
    private let history: HostHistory
    private let trace: ApexTrace

    /// - Parameter readWhole: reads the whole bolus journal of the pump with that serial, newest first, by the
    ///   one rule of reading again; nil when it was not read
    public init(
        _ log: ApexLog, _ store: ApexStore, readWhole: @escaping (String) -> ApexJournalAnswer<ApexBolusRecord>?,
        _ carrier: HostCarrier, _ history: HostHistory, _ trace: ApexTrace
    ) {
        self.log = log
        self.store = store
        self.readWhole = readWhole
        self.carrier = carrier
        self.history = history
        self.trace = trace
    }

    /// Read the whole bolus journal, newest first. Nil when it was not read: nothing is settled, the next heartbeat tries again.
    public func read(_ serial: String) -> ApexJournalAnswer<ApexBolusRecord>? {
        readWhole(serial)
    }

    /// The whole journal read until it `lays` over the cells, `ReadRule.reads` times at most. The pump can name a wrong
    /// count of its records once, so one read is not enough to say that its journal failed: only the same answer at
    /// every read is returned as it is, see `JournalFailure`. Nil when a read got no answer or the reads differ: the
    /// next heartbeat tries again.
    func readUntilLaid(_ serial: String, lays: (ApexJournalAnswer<ApexBolusRecord>) -> Bool) -> ApexJournalAnswer<ApexBolusRecord>? {
        var last: ApexJournalAnswer<ApexBolusRecord>?
        for _ in 0..<ReadRule.reads {
            guard let whole = read(serial) else { return nil }
            if lays(whole) { return whole }
            if let last, !BrokenRecord.sameAnswer(last, whole) {
                log.warn("Apex: the whole bolus journal does not lay over the cells and changes from read to read: nothing is settled, the next heartbeat reads again")
                return nil
            }
            last = whole
        }
        return last
    }

    /// Make the cells anew from `whole`, the whole journal, freshen the copy of the statistics with `days`
    /// and write to the app what it has not, see the class. `comparedAtMs`: when this reconciliation ran. Run
    /// inside a transaction of the store.
    public func settle(
        _ serial: String, _ journal: BolusCells, _ whole: ApexJournalAnswer<ApexBolusRecord>, days: ApexJournalAnswer<ApexDailyRecord>,
        offsetMs: Int, nowMs: Int, notBeforeMs: Int, reservoir: Double?, comparedAtMs: Int? = nil, allDays: Bool = false,
        bound: (HostWrite) -> HostWrite = { $0 }
    ) -> BolusReconciliation.Settled {
        let comparedAtMs = comparedAtMs ?? nowMs
        let account = BolusAccount(store, serial)
        let records = journal.restart(BolusCells.boluses(whole), offsetMs: offsetMs, nowMs: nowMs).records
        let actingFromMs = nowMs - (history.insulinActsMs() ?? Self.actsMs)
        let newestMs = history.newestBolusMs(fromMs: actingFromMs - ApexClock.minuteMs)
        // The pump stamps the minute a bolus started and 59 s: a record within a minute of the newest bolus in the app is that bolus.
        // Nothing before the line drawn last goes to the app, see MismatchLine.
        let mark = MismatchLine(store, serial).mark()
        let fromMs = max(notBeforeMs, actingFromMs, newestMs.map { $0 + ApexClock.minuteMs } ?? actingFromMs, mark?.atMs ?? Int.min)
        log.warn("Apex: a new bolus journal, \(records.count) bolus records, the newest bolus in the app at \(newestMs.map { "\($0)" } ?? "none"): the records from \(fromMs) go to the app")
        trace.event(.state, "bolus_start", ["records": records.count, "newest": newestMs, "from": fromMs])
        // A record pairs only with our bolus of its time, see BolusAccount.pair.
        var open = account.openActions()
        let pairs = account.pair(records, open: &open)
        var paired: [Int: Action] = [:]
        for (record, action) in zip(records, pairs) {
            if let action { paired[record.seq] = action }
        }
        let keys = journal.keys()
        // A stamp is off by its zone at most by a day: the rows from a day before the oldest record hold every key of the journal.
        let rows = records.map { $0.atMs }.min().map { history.pumpRowsMs(serial: serial, fromMs: $0 - ApexClock.dayMs) } ?? [:]
        var held: [Int: Int] = [:]
        for (seq, key) in keys {
            if let rowMs = rows[key] { held[seq] = rowMs }
        }
        let lines = makeLines(
            records, paired: paired, account: account, reservoir: reservoir, nowMs: nowMs, notBeforeMs: notBeforeMs,
            offsetMs: offsetMs, zoneLog: store.clockLog(serial), held: held
        )
        let newestFirst = days.entries.map { $0.record }
        var writes: [HostWrite] = []
        var seen: [Int: Double] = [:]
        for action in open { seen[action.id] = FaultyCell.startUnits(action, account) }
        let daysCheck = WholeJournalDays(log, trace, ours: seen)
        let checked = daysCheck.checkDays(lines, open: open, newestFirst: newestFirst, offsetMs: offsetMs, fromMs: fromMs, line: mark)
        let ours = daysCheck.ours
        writes += checked.notices
        let told = checked.leftFromMs.map {
            MismatchLine(store, serial).draw(fromMs: $0, atMs: comparedAtMs, units: checked.leftUnits, newestFirst: newestFirst)
        } ?? []
        var filled: [BolusCells.Filled] = []
        let sharedOn = lines.contains { $0.faulty && $0.units >= ApexProtocol.halfStep }
        for line in lines {
            let key = keys[line.record.seq]
            let dayUnits = StatisticsDays.bolusOfDay(newestFirst, dayClockSeconds: StatisticsDays.dayOf(atMs: line.atMs, offsetMs: offsetMs))
            let inHost: Bool
            if let action = line.action {
                writes.append(.bolus(account.row(line.bolus, action, key: key, notBeforeMs: notBeforeMs)))
                inHost = true
            } else if line.held {
                inHost = true
            } else if line.faulty && line.windowFromMs >= fromMs {
                let some = line.units >= ApexProtocol.halfStep
                if some {
                    var row = account.foreignRow(line.record, line.bolus, key: key, notBeforeMs: notBeforeMs)
                    row.amountUnits = line.units
                    row.timestampMs = line.atMs
                    writes.append(.bolus(row))
                }
                if let notice = FaultyCell.notice(faulty: true, ours: false, hasRecord: true, units: line.units, atMs: line.atMs, sharedOn: sharedOn) {
                    writes.append(.notice(notice))
                }
                inHost = some
            } else if line.atMs < fromMs || line.faulty {
                inHost = line.atMs >= notBeforeMs
            } else {
                writes.append(.bolus(account.foreignRow(line.record, line.bolus, key: key, notBeforeMs: notBeforeMs)))
                inHost = true
            }
            filled.append(BolusCells.Filled(
                seq: line.record.seq, actionId: line.action?.id, units: line.units, atMs: line.atMs, faulty: line.faulty,
                inHost: inHost, settledAtMs: comparedAtMs, dayBolusUnits: dayUnits
            ))
        }
        // Our bolus with no record: the field of its day set it, when the day was checked; a change is told.
        for action in open {
            let dayUnits = StatisticsDays.bolusOfDay(newestFirst, dayClockSeconds: StatisticsDays.dayOf(atMs: action.acceptedAtMs, offsetMs: offsetMs))
            let units = ours[action.id] ?? 0.0
            let changed = abs(units - (seen[action.id] ?? 0.0)) >= ApexProtocol.halfStep
            if changed {
                writes.append(.bolus(HostWrite.Bolus(
                    pumpId: nil, timestampMs: max(action.acceptedAtMs, notBeforeMs), amountUnits: units, type: action.type, tempId: action.tempId,
                    slowSpeed: action.slowSpeed
                )))
            }
            if let notice = FaultyCell.notice(faulty: changed, ours: true, hasRecord: false, units: units, atMs: action.acceptedAtMs, sharedOn: sharedOn) {
                writes.append(.notice(notice))
            }
            filled.append(BolusCells.Filled(
                seq: nil, actionId: action.id, units: units, atMs: action.acceptedAtMs, faulty: changed, inHost: true,
                settledAtMs: comparedAtMs, dayBolusUnits: dayUnits
            ))
        }
        StatisticsDays(store, serial).keep(days, readAtMs: nowMs, closedToo: allDays)
        for write in writes.map(bound) { carrier.carry(write, serial: serial) }
        journal.settled(filled)
        journal.prune()
        return BolusReconciliation.Settled(writes: writes, told: told)
    }

    /// `records`, oldest first, as lines: ours at the row of our bolus, a record whose key the app holds at the time of
    /// that row, `held` by its number, the others as the record says. A record the pump cannot have written is faulty:
    /// at nothing, in the middle of its window. A record stamped before a sound record below it is a candidate, its
    /// dose checked with its day, see `WholeJournalDays.checkDays`. When `zoneLog` holds no zone move in its window,
    /// nothing natural puts it there: its date is faulty, it stands in the middle of the window, the newest one's up
    /// to now. Else it stays at its stamp. A window across midnight, `offsetMs` the clock offset, keeps one day only,
    /// see `WholeJournalDays.pickDays`.
    private func makeLines(
        _ records: [JournalEntry], paired: [Int: Action], account: BolusAccount, reservoir: Double?, nowMs: Int, notBeforeMs: Int,
        offsetMs: Int, zoneLog: [ClockLogEntry], held: [Int: Int]
    ) -> [JournalLine] {
        var latestBelowMs: Int?
        var lines: [JournalLine] = []
        for record in records {
            guard let bolus = ApexBolusRecord.decode(record.frame) else { continue }
            let action = paired[record.seq]
            let heldMs = action == nil ? held[record.seq] : nil
            let suspicion: FaultyCell.Suspicion = (action != nil || heldMs != nil)
                ? .sound
                : FaultyCell.suspicion(bolus, atMs: record.atMs, belowMs: latestBelowMs, reservoir: reservoir, nowMs: nowMs)
            let faulty = suspicion == .faulty
            let candidate = suspicion == .outOfPlace
            let soundMs = heldMs ?? record.atMs
            if suspicion == .sound { latestBelowMs = max(latestBelowMs ?? soundMs, soundMs) }
            if faulty || candidate {
                log.warn(
                    "Apex: whole journal, record \(record.seq) is \(faulty ? "a faulty cell" : "stamped before a record below it, a candidate"): " +
                        "\(bolus.requestedUnits) U asked, \(bolus.totalDeliveredUnits) U given, stamped at \(record.atMs)"
                )
                trace.event(.state, "bolus_start_suspect", ["seq": record.seq, "stamp": record.atMs, "faulty": faulty])
            }
            if let action {
                let row = account.row(bolus, action, key: nil, notBeforeMs: notBeforeMs)
                lines.append(JournalLine(record, bolus, action: action, faulty: false, candidate: false, units: row.amountUnits, atMs: row.timestampMs))
            } else if let heldMs {
                let line = JournalLine(record, bolus, action: nil, faulty: false, candidate: false, units: bolus.totalDeliveredUnits, atMs: heldMs)
                line.held = true
                lines.append(line)
            } else {
                lines.append(JournalLine(
                    record, bolus, action: nil, faulty: faulty, candidate: candidate,
                    units: faulty ? 0.0 : bolus.totalDeliveredUnits, atMs: record.atMs
                ))
            }
        }
        // The window of a suspect record lies between the sound records around it, the newest one's up to now.
        for (index, line) in lines.enumerated() where line.faulty || line.candidate {
            let sound: (JournalLine) -> Bool = { !$0.faulty && !$0.candidate }
            let fromMs = lines[..<index].last(where: sound)?.soundMs ?? line.record.atMs
            let toMs = lines[(index + 1)...].first(where: sound)?.soundMs ?? nowMs
            // Across midnight the record stands in one day only, the one the statistics give it, see checkDays.
            let firstMidnightMs = ApexClock.momentOf(StatisticsDays.dayOf(atMs: fromMs, offsetMs: offsetMs) + ApexClock.daySeconds, offsetMs)
            let lastMidnightMs = ApexClock.momentOf(StatisticsDays.dayOf(atMs: toMs, offsetMs: offsetMs), offsetMs)
            if fromMs < firstMidnightMs && firstMidnightMs <= lastMidnightMs && lastMidnightMs < toMs {
                line.earlyFromMs = fromMs
                line.earlyMiddleMs = FaultyCell.middle(fromMs: fromMs, toMs: firstMidnightMs - 1)
                line.windowFromMs = lastMidnightMs
                line.middleMs = FaultyCell.middle(fromMs: lastMidnightMs, toMs: toMs)
            } else {
                line.windowFromMs = fromMs
                line.middleMs = FaultyCell.middle(fromMs: fromMs, toMs: toMs)
            }
            // No zone move in its window can put a record before the one below it: its date is faulty, it stands in the window.
            let zoneMoved = fromMs <= toMs && zoneLog.contains {
                $0.oldOffsetMs != nil && $0.oldOffsetMs != $0.newOffsetMs && $0.writtenAtMs >= fromMs && $0.writtenAtMs <= toMs
            }
            if line.candidate && !zoneMoved {
                line.faulty = true
                log.warn("Apex: whole journal, record \(line.record.seq): no zone move between the records around it, its date is faulty, it stands at \(line.middleMs)")
            }
            if line.faulty { line.atMs = line.middleMs }
        }
        return lines
    }

    /// How long insulin acts while the app cannot tell it: five hours.
    private static let actsMs = 5 * 60 * 60_000
}
