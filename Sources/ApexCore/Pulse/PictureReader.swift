/// The pump as seen at one heartbeat: the objects read in answer to it. This is what the
/// reconciliation compares with the copy kept from the last heartbeat.
public struct PumpPicture {

    /// Phone clock when the heartbeat came, milliseconds.
    public let heartbeatAtMs: Int
    public let status: ApexPumpState.StatusCard
    /// The bolus journal; nil when the daily statistics showed no bolus since the last heartbeat and it was not read, see `bolusGate`.
    public let boluses: JournalRead<ApexBolusRecord>?
    /// Why the bolus journal was read, or was not.
    public let bolusGate: BolusGate.Decision
    /// The daily statistics, read once, right after the status, see `PictureReader`.
    public let days: JournalRead<ApexDailyRecord>
    /// The temporary basal facts; nil when the status showed what was expected and they were not read, see `tbrGate`.
    public let tbr: TbrFacts?
    /// Why the temporary basal part was read, or was not.
    public let tbrGate: TbrGate.Decision
    /// Phone clock when the last answer came, milliseconds.
    public let readAtMs: Int
    /// The first reconciliation since the app started: the closed days of the statistics are checked and kept too, see `StatisticsDays.keep`.
    public let start: Bool

    public init(
        heartbeatAtMs: Int, status: ApexPumpState.StatusCard, boluses: JournalRead<ApexBolusRecord>?, bolusGate: BolusGate.Decision,
        days: JournalRead<ApexDailyRecord>, tbr: TbrFacts?, tbrGate: TbrGate.Decision, readAtMs: Int, start: Bool = false
    ) {
        self.heartbeatAtMs = heartbeatAtMs
        self.status = status
        self.boluses = boluses
        self.bolusGate = bolusGate
        self.days = days
        self.tbr = tbr
        self.tbrGate = tbrGate
        self.readAtMs = readAtMs
        self.start = start
    }

    /// What the pump had delivered up to this heartbeat: its daily statistics.
    public func delivered() -> Delivered {
        Delivered(days: days.answer.entries.map { $0.record }, broken: days.repeatedBroken)
    }
}

/// Reads the pump's picture at a heartbeat, one object after the other. Status V1 first, as the
/// main object, then the daily statistics: together they say what the pump delivered since the last
/// heartbeat, by kind, see `BolusGate`. Status V2 carries the battery and nothing that moves fast:
/// it is read on the half hour, and once when it is not known yet, and only when the pump has it. The
/// temporary basal facts come next, by `TbrGate` and `TbrFactsReader`: the status is held against the
/// status of the last reconciliation, and the last finished temporary basal is read when they differ, or
/// neither shows one running. With the exact basal record on, they are not read at a heartbeat that closes
/// its period, see `BasalPeriodKeeper.closesAt`: the statistics are the row then. The bolus journal comes
/// last, by `BolusGate`. The statistics are read once: no bolus runs at a reconciled heartbeat, the two
/// reads of the status show it, see `RunningBolus`, so no bolus ends between the statistics and the journal.
/// The exchange keeps the pause between requests, see `ApexConst.requestGapMs`.
///
/// Every object is asked again while the pump is silent or its answer is not sound, by one rule, see
/// `ReadAgain`. A pump that still does not answer ends the picture: the exchange's own watch on the link
/// counts the silence and drops a dead link, and this heartbeat's reconciliation is skipped.
public final class PictureReader {

    private let log: ApexLog
    private let manager: ApexManager
    private let store: ApexStore
    private let pumpState: ApexPumpState
    private let tbrReader: TbrFactsReader
    private let basalPeriod: BasalPeriodKeeper
    private let trace: ApexTrace
    private let time: ApexTime

    public init(
        _ log: ApexLog, _ manager: ApexManager, _ store: ApexStore, _ pumpState: ApexPumpState,
        _ tbrReader: TbrFactsReader, _ basalPeriod: BasalPeriodKeeper, _ trace: ApexTrace, _ time: ApexTime
    ) {
        self.log = log
        self.manager = manager
        self.store = store
        self.pumpState = pumpState
        self.tbrReader = tbrReader
        self.basalPeriod = basalPeriod
        self.trace = trace
        self.time = time
    }

    /// Why every object is read, whatever the objects before it show; `reason` goes to the log.
    public enum ReadAll: Equatable {

        /// The first reconciliation since the app started: the bolus journal is settled whatever the statistics show, the closed days are checked.
        case start
        /// The clock is written after this heartbeat: a write closes a period, everything before it is read.
        case clock
        /// The last reconciliation broke on an error of the code: everything is read again.
        case again

        public var reason: String {
            switch self {
            case .start: return "the first reconciliation since the app started"
            case .clock: return "the clock is written after this heartbeat, everything before it is read"
            case .again: return "the last reconciliation broke on an error of the code, everything is read again"
            }
        }
    }

    /// Status V1 alone, the first read of every reconciliation: whether a bolus runs is asked from it before
    /// anything else is read. Nil when the pump fell silent.
    public func readStatus() -> ApexPumpState.StatusCard? {
        if let card = manager.readStatus() { return card }
        silent("Status V1")
        return nil
    }

    /// The rest of the picture after `status`, the Status V1 of this heartbeat read first, see `readStatus`:
    /// nil when the pump fell silent or a journal could not be read soundly. `serial` empty reads both
    /// journals all the same. `readAll`: not nil, every object is read whatever the objects before it show,
    /// the bolus journal and the last finished temporary basal too, see `ReadAll`.
    public func read(heartbeatAtMs: Int, serial: String, status: ApexPumpState.StatusCard, readAll: ReadAll? = nil) -> PumpPicture? {
        guard let days = readJournal("daily statistics", read: manager.readDailyStats, brokenIn: { [store] answer in
            BrokenRecord.brokenDay(answer, kept: StatisticsDays(store, serial).keptFrames(), closedToo: readAll == .start)
        }) else { return nil }
        // A pump whose version is not known yet is not asked: the battery comes from Status V1 then.
        let hasStatusV2 = pumpState.version?.hasStatusV2 == true
        // Status V2 goes to the pump state as it is read; the picture does not hold it.
        if hasStatusV2 && (pumpState.statusV2 == nil || HeartbeatGrid.onHalfHour(HeartbeatGrid.minuteOf(heartbeatAtMs))) {
            if manager.readStatusV2() == nil {
                silent("Status V2")
                return nil
            }
        }
        let delivered = Delivered(days: days.answer.entries.map { $0.record }, broken: days.repeatedBroken)
        let tbrGate: TbrGate.Decision
        if serial.isEmpty {
            tbrGate = TbrGate.Decision(false, "no pump known yet")
        } else if let readAll {
            tbrGate = TbrGate.Decision(true, readAll.reason)
        } else if basalPeriod.closesAt(
            serial, heartbeatAtMs: heartbeatAtMs, now: delivered, readAtMs: time.nowMs(), settings: status.settings
        ) {
            tbrGate = TbrGate.Decision(false, "the exact basal record closes its period at this heartbeat: the statistics are the row")
        } else {
            let moved = days.answer.entries.first.flatMap { StatisticsDays(store, serial).movedSinceKept($0.record, atMs: status.readAtMs) }
            tbrGate = TbrGate.decide(last: TbrReconciliation.lastOf(store, serial)?.status, now: status.status, days: moved)
        }
        log.info("Apex: last finished temporary basal \(tbrGate.read ? "read" : "not read"), \(tbrGate.reason)")
        trace.event(.state, "tbr_gate", ["read": tbrGate.read, "reason": tbrGate.reason])
        var tbr: TbrFacts?
        if tbrGate.read {
            guard let facts = tbrReader.read() else { return nil }
            tbr = facts
        }

        let bolusGate: BolusGate.Decision
        if serial.isEmpty {
            bolusGate = BolusGate.Decision(true, "no pump known yet")
        } else if let readAll {
            bolusGate = BolusGate.Decision(true, readAll.reason)
        } else {
            bolusGate = BolusGate(store, serial).decide(counterUnits: status.deliveredTodayUnits, days: days)
        }
        log.info(
            "Apex: bolus journal \(bolusGate.read ? "read" : "not read"), \(bolusGate.reason); since the last heartbeat bolus " +
                "\(Self.shown(bolusGate.bolusMovedUnits)) basal \(Self.shown(bolusGate.basalMovedUnits)) temporary " +
                "\(Self.shown(bolusGate.tbrMovedUnits)) U, sum gap \(Self.shown(bolusGate.sumGapUnits)) U"
        )
        trace.event(.state, "bolus_gate", [
            "read": bolusGate.read, "reason": bolusGate.reason, "bolus": bolusGate.bolusMovedUnits,
            "basal": bolusGate.basalMovedUnits, "tbr": bolusGate.tbrMovedUnits, "gap": bolusGate.sumGapUnits
        ])
        var boluses: JournalRead<ApexBolusRecord>?
        if bolusGate.read {
            guard let journal = readBolusJournal("bolus journal", read: manager.readBolusHistory, serial: serial) else { return nil }
            boluses = journal
        }
        return PumpPicture(
            heartbeatAtMs: heartbeatAtMs, status: status, boluses: boluses, bolusGate: bolusGate, days: days,
            tbr: tbr, tbrGate: tbrGate, readAtMs: time.nowMs(), start: readAll == .start
        )
    }

    private static func shown(_ units: Double?) -> String {
        units.map { "\($0)" } ?? "unknown"
    }

    /// One journal, `what`, read by the one rule of reading again, see `ReadAgain.journal`.
    public func readJournal<Record>(
        _ what: String,
        read: () -> ApexJournalAnswer<Record>?,
        brokenIn: (ApexJournalAnswer<Record>) -> [ApexRead<Record>]
    ) -> JournalRead<Record>? {
        ReadAgain.journal(log, what: what, read: read, notWorking: manager.pumpNotWorking, brokenIn: brokenIn)
    }

    /// The bolus journal of `serial`, `what`, read by `read`: a flickering record new above the cells is read
    /// again, see `BrokenRecord.brokenBolus`.
    public func readBolusJournal(_ what: String, read: () -> ApexJournalAnswer<ApexBolusRecord>?, serial: String) -> JournalRead<ApexBolusRecord>? {
        readJournal(what, read: read, brokenIn: { [store] in BrokenRecord.brokenBolus($0, kept: BolusCells(store, serial).keptFrames()) })
    }

    /// The whole bolus journal of `serial`, for `WholeJournal`: nil when it was not read.
    public func readWholeBolusJournal(_ serial: String) -> ApexJournalAnswer<ApexBolusRecord>? {
        readBolusJournal("whole bolus journal", read: manager.readWholeBolusHistory, serial: serial)?.answer
    }

    private func silent(_ what: String) {
        log.warn("Apex: no answer to the read of the \(what), the picture of this heartbeat is dropped")
    }
}
