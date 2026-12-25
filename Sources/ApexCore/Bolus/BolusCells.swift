/// A record new in an answer: its number, which only grows, its frame, its stamp as a key, the offset
/// of the pump's clock it was stamped in, and its moment.
public struct JournalEntry: Equatable, Hashable {

    public let seq: Int
    public let frame: ApexResponseFrame
    public let clockSeconds: Int
    public let atMs: Int
    public let offsetMs: Int

    public init(seq: Int, frame: ApexResponseFrame, clockSeconds: Int, atMs: Int, offsetMs: Int = 0) {
        self.seq = seq
        self.frame = frame
        self.clockSeconds = clockSeconds
        self.atMs = atMs
        self.offsetMs = offsetMs
    }
}

/// The driver's own bolus journal: the cells, see `BolusCell`. Each answer of the pump is laid over
/// the records the cells hold (see `JournalOverlay`) to find the records new since; each new record
/// gets the next number and a cell of its own. The reconciliation then fills the cells: what went in,
/// when, whether the record was faulty, whether its row is in the host app, see `settled`.
///
/// The cells keep as many records as the pump's journal holds, see `prune`. Only the records of the
/// journal the pump keeps now are laid over: a journal started anew starts from its first number, see
/// `restart`.
///
/// A flickering record (nothing delivered, or no date) never comes here: the answer is read again until it
/// goes, see `BrokenRecord`. One that came the same at every read is what the pump holds: it gets its cell
/// like any record, and the reconciliation takes it as a faulty cell.
public final class BolusCells {

    private let store: ApexStore
    private let serial: String

    public init(_ store: ApexStore, _ serial: String) {
        self.store = store
        self.serial = serial
    }

    /// One record of an answer: its frame and its stamp as the protocol decoded it.
    public struct Answered: Equatable {

        public let frame: ApexResponseFrame
        public let clockSeconds: Int

        public init(_ frame: ApexResponseFrame, _ clockSeconds: Int) {
            self.frame = frame
            self.clockSeconds = clockSeconds
        }
    }

    /// The records new in an answer, oldest first, now numbered. On a journal started anew (see
    /// `restart`) every record is new.
    public struct Added {

        public let records: [JournalEntry]
        /// The latest moment among the records of the last answer that this one repeats: a new record
        /// before it is out of place. Nil when the answer repeats none of them. A record stamped in the
        /// future does not count: it is a faulty cell.
        public let previousTopAtMs: Int?
        /// When the last answer was read: the new records came after it. Nil when none was read.
        public let previousReadAtMs: Int?

        public init(records: [JournalEntry], previousTopAtMs: Int?, previousReadAtMs: Int? = nil) {
            self.records = records
            self.previousTopAtMs = previousTopAtMs
            self.previousReadAtMs = previousReadAtMs
        }
    }

    /// What the reconciliation made of one cell: the record `seq`, our bolus `actionId`, what went in and
    /// when, whether the record was faulty, whether the row went to the host app; when the reconciliation
    /// ran and the bolus field of the statistics for the day of the bolus then, see `StatisticsDays.bolusOfDay`.
    public struct Filled {

        public let seq: Int?
        public let actionId: Int?
        public let units: Double
        public let atMs: Int
        public let faulty: Bool
        public let inHost: Bool
        public let settledAtMs: Int?
        public let dayBolusUnits: Double?

        public init(
            seq: Int?, actionId: Int?, units: Double, atMs: Int, faulty: Bool, inHost: Bool,
            settledAtMs: Int? = nil, dayBolusUnits: Double? = nil
        ) {
            self.seq = seq
            self.actionId = actionId
            self.units = units
            self.atMs = atMs
            self.faulty = faulty
            self.inHost = inHost
            self.settledAtMs = settledAtMs
            self.dayBolusUnits = dayBolusUnits
        }
    }

    /// Lay `answer`, newest first, over the records the cells hold under the clock offset `offsetMs`, and
    /// give each new record its cell. The pump holds `recordCount` records, see `newIn`.
    ///
    /// - Returns: the new records; nil when the answer does not lay over the cells, see `newIn`: nothing is kept then
    public func take(_ answer: [Answered], recordCount: Int, offsetMs: Int, nowMs: Int) -> Added? {
        guard let newCount = newIn(answer, recordCount: recordCount) else { return nil }
        return keep(answer, newCount: newCount, past: false, offsetMs: offsetMs, nowMs: nowMs)
    }

    /// How many records of `answer` are new above the copy; nil when the answer does not lay over it, or no answer
    /// was kept yet. The pump holds `recordCount` records: it only adds records, and drops the oldest ones only when
    /// its journal is full. So a journal not full holds the copy and the new records, and nothing else. Over an empty
    /// copy every record is new, and the answer must be the whole journal.
    public func newIn(_ answer: [Answered], recordCount: Int) -> Int? {
        if readAtMs() == nil { return nil }
        let cells = journalCells()
        // The newest record given always has its cell: without it the base lost cells, and the records
        // above the ones left would be taken as new. The empty journal kept (see restart) has none to lose.
        if cells.last?.seq != topSeq() && journalFrom() <= topSeq() { return nil }
        let full = recordCount >= Self.capacity && !cells.isEmpty
        let grown = recordCount - cells.count
        guard let newCount = JournalOverlay.newOfFrames(
            answer.map { $0.frame }, kept: cells.compactMap { $0.bytes }, atLeast: full ? 0 : max(grown, 0)
        ) else { return nil }
        return full || newCount == grown ? newCount : nil
    }

    /// True when the cells hold records of the journal the pump keeps now.
    public func holdsRecords() -> Bool {
        !(keptFrames() ?? []).isEmpty
    }

    /// Keep `answer` as the start of the journal read whole, see `WholeJournal` and `JournalFailure`: its records are
    /// numbered anew above the cells.
    public func restart(_ answer: [Answered], offsetMs: Int, nowMs: Int) -> Added {
        store.putState(serial, Self.fromKey, String(topSeq() + 1))
        return keep(answer, newCount: answer.count, past: true, offsetMs: offsetMs, nowMs: nowMs)
    }

    private func keep(_ answer: [Answered], newCount: Int, past: Bool, offsetMs: Int, nowMs: Int) -> Added {
        let previousReadAtMs = readAtMs().flatMap { $0 > 0 ? $0 : nil }
        // The records below the new ones are the cells kept, newest first, each in the offset it came in.
        var previousTopAtMs: Int?
        if !past {
            let keptNewestFirst = journalCells().reversed()
            previousTopAtMs = zip(answer.dropFirst(newCount), keptNewestFirst)
                .compactMap { record, cell in cell.offsetMs.map { ApexClock.momentOf(record.clockSeconds, $0) } }
                .filter { $0 <= nowMs + ApexClock.stampAheadMs }
                .max()
        }
        let records = number(Array(answer.prefix(newCount)), offsetMs: offsetMs, byStamp: past, nowMs: nowMs)
        for record in records {
            store.putCell(serial, BolusCell(seq: record.seq, bytes: record.frame.raw, offsetMs: record.offsetMs))
        }
        store.putState(serial, Self.readAtKey, String(nowMs))
        return Added(records: records, previousTopAtMs: previousTopAtMs, previousReadAtMs: previousReadAtMs)
    }

    /// The count of records given so far: the number of the newest one.
    public func topSeq() -> Int {
        store.state(serial, Self.counterKey).flatMap { Int($0) } ?? 0
    }

    /// When the last answer was read; nil before the first.
    public func readAtMs() -> Int? {
        store.state(serial, Self.readAtKey).flatMap { Int($0) }
    }

    /// The records of the journal the pump keeps now, as it gave them, newest first. Nil before the first answer.
    public func keptFrames() -> [[UInt8]]? {
        readAtMs() == nil ? nil : journalCells().reversed().compactMap { $0.bytes }
    }

    /// The key in the host app of each record the cells hold, by its number, see `BolusKey`: its repeat is
    /// counted over the records the cells hold before it. Taken once for a reconciliation: every cell is read for it.
    public func keys() -> [Int: Int] {
        var repeats: [BolusKey.Same: Int] = [:]
        var keys: [Int: Int] = [:]
        for cell in journalCells() {
            guard let bytes = cell.bytes, let seq = cell.seq, let record = ApexBolusRecord.decode(ApexResponseFrame(bytes)) else { continue }
            let same = BolusKey.sameAs(record)
            let repeatCount = repeats[same] ?? 0
            repeats[same] = repeatCount + 1
            keys[seq] = BolusKey.of(record, repeatCount: repeatCount)
        }
        return keys
    }

    /// The number of the first record of the journal the pump keeps now, see `restart`.
    private func journalFrom() -> Int {
        store.state(serial, Self.fromKey).flatMap { Int($0) } ?? 0
    }

    /// The cells with a record of the journal the pump keeps now, oldest first.
    private func journalCells() -> [BolusCell] {
        let from = journalFrom()
        return store.cells(serial)
            .filter { $0.bytes != nil && ($0.seq ?? 0) >= from }
            .sorted { ($0.seq ?? 0) < ($1.seq ?? 0) }
    }

    /// The reconciliation filled the cells: each `Filled` goes to its cell. A record that is the record of
    /// our bolus moves into our bolus's cell, and its own cell goes.
    public func settled(_ filled: [Filled]) {
        let cells = store.cells(serial)
        for fill in filled {
            let record = fill.seq.flatMap { seq in cells.first { $0.seq == seq } }
            let ours = fill.actionId.flatMap { id in cells.first { $0.id == id } }
            if var cell = ours {
                // The cell of the record goes first: the number is the key of one cell only.
                if let record { store.dropCells(serial, [record.id]) }
                cell.seq = record?.seq
                cell.bytes = record?.bytes
                cell.offsetMs = record?.offsetMs
                cell.units = fill.units
                cell.atMs = fill.atMs
                cell.faulty = fill.faulty
                cell.inHost = true
                cell.settledAtMs = fill.settledAtMs
                cell.dayBolusUnits = fill.dayBolusUnits
                store.putCell(serial, cell)
            } else if var cell = record {
                cell.units = fill.units
                cell.atMs = fill.atMs
                cell.faulty = fill.faulty
                cell.inHost = fill.inHost
                cell.settledAtMs = fill.settledAtMs
                cell.dayBolusUnits = fill.dayBolusUnits
                store.putCell(serial, cell)
            }
        }
    }

    /// Keep as many records as the pump's journal holds, `capacity`: a cell whose record is that many
    /// below the newest goes, and so does a cell of ours with no record, once reconciled, when the place
    /// its record would have had is that far down.
    public func prune(capacity: Int = BolusCells.capacity) {
        let floor = topSeq() - capacity
        let gone = store.cells(serial).filter { cell in
            if let seq = cell.seq { return seq <= floor }
            return !cell.open && (cell.action?.journalTopSeq ?? 0) <= floor
        }
        store.dropCells(serial, gone.map { $0.id })
    }

    /// Number `newestFirst` above the newest record given. `byStamp`: the records of a journal taken whole
    /// (the first answer, a journal started anew) came before their new numbers, and the clock log counted
    /// them by the old ones: each stands at its own stamp, in the offset of the span of the clock log the
    /// stamp falls in. After the zone moved back, a stamp of the old clock fits the new span too, an hour or
    /// more ahead: the span that puts it no later than the record above it wins. When no span does, it stays
    /// at its stamp: the records around it never move it, a faulty cell with an old stamp is found by the
    /// reconciliation.
    private func number(_ newestFirst: [Answered], offsetMs: Int, byStamp: Bool, nowMs: Int) -> [JournalEntry] {
        var byStampOffsets: [Int] = []
        if byStamp {
            var aboveMs = Int.max
            for record in newestFirst {
                let bounded = ApexClock.momentOfStamp(
                    store, serial, clockSeconds: record.clockSeconds, currentOffsetMs: offsetMs, nowMs: nowMs, notAfterMs: aboveMs
                )
                let moment = bounded <= aboveMs
                    ? bounded
                    : ApexClock.momentOfStamp(store, serial, clockSeconds: record.clockSeconds, currentOffsetMs: offsetMs, nowMs: nowMs)
                aboveMs = moment
                byStampOffsets.append(record.clockSeconds * 1000 - moment)
            }
            byStampOffsets.reverse()
        }
        var seq = topSeq()
        var entries: [JournalEntry] = []
        for (index, record) in newestFirst.reversed().enumerated() {
            seq += 1
            let offset = byStamp
                ? byStampOffsets[index]
                : ApexClock.offsetOfBolusRecord(store, serial, seq: seq, currentOffsetMs: offsetMs)
            entries.append(JournalEntry(
                seq: seq, frame: record.frame, clockSeconds: record.clockSeconds,
                atMs: ApexClock.momentOf(record.clockSeconds, offset), offsetMs: offset
            ))
        }
        if !entries.isEmpty { store.putState(serial, Self.counterKey, String(seq)) }
        return entries
    }

    /// The count of records given so far.
    public static let counterKey = "recordsSeen.BOLUS"
    /// When the last bolus answer was read.
    public static let readAtKey = "bolusJournalReadAtMs"
    /// The number of the first record of the journal the pump keeps now.
    public static let fromKey = "bolusJournalFromSeq"
    /// How many records the pump's journal holds.
    public static let capacity = 128

    /// The records of a bolus journal answer, each with its stamp.
    public static func boluses(_ answer: ApexJournalAnswer<ApexBolusRecord>) -> [Answered] {
        answer.entries.map { Answered($0.frame, $0.record.clockSeconds) }
    }
}
