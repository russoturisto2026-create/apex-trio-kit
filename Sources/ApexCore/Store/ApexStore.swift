/// What the driver keeps a snapshot of: the status and the days of the daily statistics, see `StatisticsDays`.
/// The bolus journal is kept in cells, see `BolusCell`.
public enum SnapshotKind: String, Codable, CaseIterable {
    case status = "STATUS"
    case daily = "DAILY"
}

/// The last answer of the pump to one question, as it came: the frames newest first for a journal,
/// one frame for the status. The next answer is compared with it and then takes its place.
public struct Snapshot: Equatable, Codable {

    public var frames: [[UInt8]]
    public var readAtMs: Int

    public init(frames: [[UInt8]], readAtMs: Int) {
        self.frames = frames
        self.readAtMs = readAtMs
    }
}

/// The driver's picture of its own bolus, what is known of it before the reconciliation: the moment
/// the pump accepted it, to the second, what was asked, where the journal stood, so that the pump's
/// record of it is found by its place, and what the pump showed of it while it ran: its progress frames,
/// the cancel, the completion. It lives in the cell of the bolus, see `BolusCell`.
public struct Action: Equatable, Codable {

    /// The id of the cell the picture lives in.
    public var id: Int
    /// UTC milliseconds of the pump's acknowledgement.
    public var acceptedAtMs: Int
    /// Units of the bolus.
    public var amount: Double
    /// The type of the row, as the host names it, for example SMB or NORMAL.
    public var type: String
    /// The count of records the journal had given so far, read just before the command: the action's record comes after it.
    public var journalTopSeq: Int
    /// Units the pump reported delivered: from its progress frames while the bolus runs, from its completion frame at the end.
    public var seenUnits: Double?
    /// Progress frames of the bolus seen.
    public var frames: Int
    /// The user asked to stop the bolus.
    public var cancelPressed: Bool
    /// The pump accepted the cancel.
    public var cancelAccepted: Bool
    /// The pump's completion frame came.
    public var completed: Bool
    /// The bolus speed of the pump at the command, slow or not; nil when it was not known.
    public var slowSpeed: Bool?

    public init(
        id: Int = 0,
        acceptedAtMs: Int,
        amount: Double,
        type: String,
        journalTopSeq: Int,
        seenUnits: Double? = nil,
        frames: Int = 0,
        cancelPressed: Bool = false,
        cancelAccepted: Bool = false,
        completed: Bool = false,
        slowSpeed: Bool? = nil
    ) {
        self.id = id
        self.acceptedAtMs = acceptedAtMs
        self.amount = amount
        self.type = type
        self.journalTopSeq = journalTopSeq
        self.seenUnits = seenUnits
        self.frames = frames
        self.cancelPressed = cancelPressed
        self.cancelAccepted = cancelAccepted
        self.completed = completed
        self.slowSpeed = slowSpeed
    }

    /// The temporary number of the row written when the pump accepted the bolus: the moment it did.
    public var tempId: Int { acceptedAtMs }

    /// The pump's last word on the bolus was seen: its completion frame, or the accepted cancel after a progress frame.
    public var lastWordSeen: Bool { completed || (cancelAccepted && frames > 0) }

    /// The pump said the bolus is over: its completion frame came, or it accepted the cancel.
    public var endSeen: Bool { completed || cancelAccepted }

    /// Nothing of the bolus was seen: no progress frame and no completion.
    public var seenNothing: Bool { frames == 0 && !completed }
}

/// One cell of the driver's own bolus journal: the pump's journal as the driver corrected it, the step
/// before the host app. A cell holds a record of the pump, our picture of a bolus of ours, or both once the
/// reconciliation matched them. Our bolus gets its cell when the pump accepts it, before any record of
/// it is read; the record comes at a later read, so a cell has no number until then.
///
/// The cells keep as many records as the pump's journal holds, see `BolusCells`.
public struct BolusCell: Equatable, Codable {

    /// The cell's own number, in the order cells were made.
    public var id: Int
    /// The number of the pump's record, which only grows; nil while no record is in the cell.
    public var seq: Int?
    /// The record as the pump gave it; nil while no record is in the cell.
    public var bytes: [UInt8]?
    /// The offset of the pump's clock the record was stamped in: pump wall clock minus UTC, milliseconds.
    public var offsetMs: Int?
    /// Our picture of the bolus, before the reconciliation; nil for a bolus of somebody else.
    public var action: Action?
    /// The record as corrected: what went in, U. Nil before the reconciliation, and for a record of the past.
    public var units: Double?
    /// The record as corrected: when, UTC milliseconds. Nil when `units` is.
    public var atMs: Int?
    /// The record did not agree with the pump's statistics and was corrected.
    public var faulty: Bool
    /// The cell's row is in the host app: written or corrected there.
    public var inHost: Bool
    /// When the reconciliation that filled the cell ran, UTC milliseconds. Nil before it.
    public var settledAtMs: Int?
    /// The bolus field of the pump's statistics for the day of the bolus at that reconciliation, U.
    /// Nil when the statistics had no such day.
    public var dayBolusUnits: Double?

    public init(
        id: Int = 0,
        seq: Int? = nil,
        bytes: [UInt8]? = nil,
        offsetMs: Int? = nil,
        action: Action? = nil,
        units: Double? = nil,
        atMs: Int? = nil,
        faulty: Bool = false,
        inHost: Bool = false,
        settledAtMs: Int? = nil,
        dayBolusUnits: Double? = nil
    ) {
        self.id = id
        self.seq = seq
        self.bytes = bytes
        self.offsetMs = offsetMs
        self.action = action
        self.units = units
        self.atMs = atMs
        self.faulty = faulty
        self.inHost = inHost
        self.settledAtMs = settledAtMs
        self.dayBolusUnits = dayBolusUnits
    }

    /// The reconciliation has not reached the cell yet.
    public var open: Bool { units == nil }
}

/// The offset the pump's clock was last written in: pump wall clock minus UTC, milliseconds.
public struct ClockOffset: Equatable, Codable {

    public var offsetMs: Int
    public var writtenAtMs: Int
    public var reason: String

    public init(offsetMs: Int, writtenAtMs: Int, reason: String) {
        self.offsetMs = offsetMs
        self.writtenAtMs = writtenAtMs
        self.reason = reason
    }
}

/// One clock write: when, from which offset to which, and how many bolus records had been seen by
/// then. A bolus record counted here was stamped before the write.
public struct ClockLogEntry: Equatable, Codable {

    public var writtenAtMs: Int
    public var oldOffsetMs: Int?
    public var newOffsetMs: Int
    public var reason: String
    public var bolusCount: Int

    public init(writtenAtMs: Int, oldOffsetMs: Int?, newOffsetMs: Int, reason: String, bolusCount: Int) {
        self.writtenAtMs = writtenAtMs
        self.oldOffsetMs = oldOffsetMs
        self.newOffsetMs = newOffsetMs
        self.reason = reason
        self.bolusCount = bolusCount
    }
}

/// What the driver keeps on disk, all of it under the pump's serial number. The account
/// speaks only to this protocol; the app's side implements it.
public protocol ApexStore: AnyObject {

    /// Run `block` so that everything it stores lands together at its end, or not at all when it
    /// throws or broke a rule of the store. The tick keeps its copies and marks this way: a tick the pump cut short leaves the store
    /// as the last whole tick left it, and the next tick sees the same difference again.
    func transaction<T>(_ block: () throws -> T) throws -> T

    /// The last answer of this kind, or nil before the first.
    func snapshot(_ serial: String, _ kind: SnapshotKind) -> Snapshot?

    /// Put `snapshot` in place of the last one.
    func saveSnapshot(_ serial: String, _ kind: SnapshotKind, _ snapshot: Snapshot)

    /// Every cell of the bolus journal kept for this pump, in the order they were made.
    func cells(_ serial: String) -> [BolusCell]

    /// Store `cell`: a new one when its id is 0, then returned with its id; else in place of the one with its id.
    @discardableResult
    func putCell(_ serial: String, _ cell: BolusCell) -> BolusCell

    /// Drop the cells with these ids.
    func dropCells(_ serial: String, _ ids: [Int])

    func clock(_ serial: String) -> ClockOffset?

    /// Store the offset the clock was just written in, and a line in the log with the count of bolus records seen.
    func saveClock(_ serial: String, _ offset: ClockOffset, bolusCount: Int)

    func clockLog(_ serial: String) -> [ClockLogEntry]

    func pruneClockLog(_ serial: String, olderThanMs: Int)

    /// Drop the lines of the clock log that counted more bolus records than `bolusCount`; how many went.
    func dropClockLogAbove(_ serial: String, bolusCount: Int) -> Int

    /// A short note about the current state, by key; nil when none.
    func state(_ serial: String, _ key: String) -> String?

    /// Store a note, or remove it with nil.
    func putState(_ serial: String, _ key: String, _ value: String?)

    /// Drop everything kept for this pump: the answers, the bolus cells, the clock and its log, the notes.
    func forgetPump(_ serial: String)
}
