/// The bolus journal of the pump failed: the whole journal, the same at every read, does not hold the records
/// of the driver's copy under its new ones, see `BolusCells.newIn`. The pump lost records, or gave old ones back.
///
/// Our boluses are the fact: their rows stay as they are, and no record of the pump goes to the host app. Three
/// numbers since the last reconciliation are held against each other: our boluses, the records of the pump's
/// journal and the move of its statistics. When they match, the user is told and the loop goes on. When they do
/// not, the loop is opened too, and the user sets the treatments right by hand.
///
/// The journal the pump holds now becomes the copy, and our boluses are settled. An empty journal is no copy:
/// the old one stays, our boluses wait, and the failure is told again only when a bolus was given since.
final class JournalFailure {

    private let log: ApexLog
    private let store: ApexStore
    private let trace: ApexTrace

    init(_ log: ApexLog, _ store: ApexStore, _ trace: ApexTrace) {
        self.log = log
        self.store = store
        self.trace = trace
    }

    /// Our boluses, the pump's journal and its statistics since the last reconciliation, U; `statistics` nil when they do not tell.
    private struct Numbers {

        let ours: Double
        let journal: Double
        let statistics: Double?

        var match: Bool {
            JournalFailure.same(ours, journal) && JournalFailure.same(ours, statistics) && JournalFailure.same(journal, statistics)
        }

        var statisticsText: String { statistics.map { "\($0)" } ?? "unknown" }

        /// The numbers as they are kept to tell one failure from the next.
        var text: String { "\(ours);\(journal);\(statisticsText)" }
    }

    /// Settle the failure `whole` shows against the copy in `journal`. Run inside a transaction of the store.
    func settle(
        _ serial: String, _ journal: BolusCells, _ whole: ApexJournalAnswer<ApexBolusRecord>, days: ApexJournalAnswer<ApexDailyRecord>,
        offsetMs: Int, nowMs: Int, comparedAtMs: Int
    ) -> BolusReconciliation.Settled {
        let account = BolusAccount(store, serial)
        let open = account.openActions()
        let fromMs = StatisticsDays(store, serial).keptAtMs() ?? journal.readAtMs() ?? comparedAtMs
        let numbers = Numbers(
            ours: ApexProtocol.onStep(open.reduce(0.0) { $0 + FaultyCell.startUnits($1, account) }),
            journal: ApexProtocol.onStep(
                recordsSince(fromMs, whole, journal, offsetMs: offsetMs).reduce(0.0) { $0 + $1.totalDeliveredUnits }
            ),
            statistics: BolusGate(store, serial).bolusMovedSinceKept(days).map { ApexProtocol.onStep($0) }
        )
        // An empty journal holds no bolus: numbers that match say that none was given since the last word to the user.
        let before = store.state(serial, Self.toldKey)
        let toldBefore = whole.empty && before != nil && (numbers.match || before == numbers.text)
        store.putState(serial, Self.toldKey, whole.empty ? numbers.text : nil)
        if !toldBefore { dump(serial, journal, whole, days, numbers) }
        if !whole.empty {
            let records = journal.restart(BolusCells.boluses(whole), offsetMs: offsetMs, nowMs: nowMs).records
            let ofPump = records.map { record in
                BolusCells.Filled(
                    seq: record.seq, actionId: nil, units: ApexBolusRecord.decode(record.frame)?.totalDeliveredUnits ?? 0.0,
                    atMs: record.atMs, faulty: false, inHost: false, settledAtMs: comparedAtMs
                )
            }
            let ofOurs = open.map { action in
                BolusCells.Filled(
                    seq: nil, actionId: action.id, units: FaultyCell.startUnits(action, account),
                    atMs: action.acceptedAtMs, faulty: false, inHost: true, settledAtMs: comparedAtMs
                )
            }
            journal.settled(ofPump + ofOurs)
            journal.prune()
        }
        if toldBefore { return BolusReconciliation.Settled(writes: []) }
        let failed = HostWrite.JournalFailed(
            oursUnits: numbers.ours, journalUnits: numbers.journal, statisticsUnits: numbers.statistics,
            fromMs: fromMs, atMs: comparedAtMs, match: numbers.match
        )
        return BolusReconciliation.Settled(writes: [], told: numbers.match ? [.journalFailed(failed)] : [.journalFailed(failed), .openLoop])
    }

    /// The journal lay over the copy: a failure told before is over.
    func over(_ serial: String) {
        if store.state(serial, Self.toldKey) != nil { store.putState(serial, Self.toldKey, nil) }
    }

    /// The records of `whole` given since `fromMs` by their stamps: not in the copy, and not stamped more than a
    /// minute before. The pump stamps the minute, and its clock may be a little behind.
    private func recordsSince(
        _ fromMs: Int, _ whole: ApexJournalAnswer<ApexBolusRecord>, _ journal: BolusCells, offsetMs: Int
    ) -> [ApexBolusRecord] {
        let kept = Set((journal.keptFrames() ?? []).map { ApexResponseFrame($0).recordIdentity() })
        let firstMs = ApexClock.minuteStart(fromMs) - ApexClock.minuteMs
        return whole.entries.filter { read in
            !read.record.dateBroken && ApexClock.momentOf(read.record.clockSeconds, offsetMs) >= firstMs &&
                !kept.contains(read.frame.recordIdentity())
        }.map { $0.record }
    }

    /// Everything the failure is judged by goes to the log, for the developer.
    private func dump(
        _ serial: String, _ journal: BolusCells, _ whole: ApexJournalAnswer<ApexBolusRecord>, _ days: ApexJournalAnswer<ApexDailyRecord>,
        _ numbers: Numbers
    ) {
        func write(_ what: String, _ frames: [[UInt8]]) {
            for frame in frames { log.error("Apex: \(what): \(ApexFrame.hex(frame))") }
        }
        let kept = journal.keptFrames() ?? []
        log.error(
            "Apex: the bolus journal of the pump failed: it holds \(whole.recordCount) records and does not lay over the \(kept.count) kept; " +
                "since the last reconciliation ours \(numbers.ours) U, the journal \(numbers.journal) U, the statistics \(numbers.statisticsText) U"
        )
        trace.event(.state, "bolus_journal_failed", [
            "records": whole.recordCount, "kept": kept.count, "ours": numbers.ours, "journal": numbers.journal,
            "statistics": numbers.statistics, "match": numbers.match
        ])
        write("bolus record kept", kept)
        write("bolus record of the pump", whole.entries.map { $0.frame.raw })
        write("day kept", StatisticsDays(store, serial).keptFrames())
        write("day of the pump", days.entries.map { $0.frame.raw })
    }

    /// True when `statistics`, nil when they do not tell, are `units` U. The record of a stopped bolus may stand
    /// one step short of what the pump showed: one step is no difference.
    static func same(_ units: Double, _ statistics: Double?) -> Bool {
        guard let statistics else { return false }
        return abs(units - statistics) <= ApexProtocol.doseScale + ApexProtocol.rounding
    }

    /// The numbers told while the pump's journal stays empty; nil when none stand.
    private static let toldKey = "bolus_journal_failure_told"
}
