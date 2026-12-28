import XCTest
@testable import ApexCore

/// A bolus record as the pump answers it, with its stamp: the frame of `BolusRecordFrames.frame` and
/// the key of its minute with the seconds byte.
func bolusRecord(
    _ minuteKey: Int, _ requestedRaw: Int, _ deliveredRaw: Int, extendedRaw: Int = 0, seconds: Int = 59,
    objectType: UInt8 = ApexProtocol.HistoryOpcode.latestBolus
) -> BolusCells.Answered {
    BolusCells.Answered(
        BolusRecordFrames.frame(
            minuteKey: minuteKey, requestedRaw: requestedRaw, deliveredRaw: deliveredRaw, extendedRaw: extendedRaw,
            seconds: seconds, objectType: objectType
        ),
        minuteKey + seconds
    )
}

/// A link a test drives by hand: its state, whether it is being paired, and what was attempted.
final class TestLink: ApexLink {

    var isConnected = true
    var linkUpAtMs = 0
    var passwordOK = true
    var pairing = false
    var passwordRefused = false
    var pairingGeneration = 0
    /// Simulates a pump that refuses the password presented while pairing.
    var refusePairing = false
    private(set) var dropped: [String] = []
    weak var listener: ApexLinkListener?

    func write(_ bytes: [UInt8]) -> Bool { false }

    // A connect outside a pairing begins a fresh attempt; one during a pairing is that attempt
    // already under way, whose refusal must not be erased here.
    func connect(_ reason: String) {
        if !pairing { passwordRefused = false }
    }

    @discardableResult func beginPairing() -> Int {
        pairingGeneration += 1
        pairing = true
        passwordRefused = false
        if refusePairing { passwordRefused = true }
        return pairingGeneration
    }

    func endPairing(_ token: Int) {
        if token == pairingGeneration { pairing = false }
    }

    func drop(_ reason: String) {
        dropped.append(reason)
        isConnected = false
    }

    func checkPassword() -> Bool { passwordOK }

    func noteHeartbeat() {}
}

/// A log that keeps its lines, for the tests.
final class CollectingLog: ApexLog {

    private(set) var lines: [String] = []

    func debug(_ message: String) { lines.append("D " + message) }
    func info(_ message: String) { lines.append("I " + message) }
    func warn(_ message: String) { lines.append("W " + message) }
    func error(_ message: String) { lines.append("E " + message) }

    /// The names of the trace events written so far, in order.
    func tracedEvents() -> [String] {
        lines.compactMap { line -> String? in
            let parts = line.split(separator: "|", omittingEmptySubsequences: false)
            guard parts.count >= 7, parts[0].hasSuffix(ApexTrace.marker) else { return nil }
            return String(parts[6])
        }
    }
}

/// The settings of the driver, as plain values a test sets.
final class TestPreferences: ApexPreferences {

    var serialNumber = "12345678"
    var heartbeatPeriod = 5
    var alarmDuration = ApexSettings.alarmDurationNormal
    var traceEnabled = true
    var pumpRegisteredAtMs = 0
    var btPassword = "000000"
    var btPasswordAlternate = ""
    var pumpAddress = ""
    var exactBasal = "off"
    var refillEvent = false
    var maxBolusUnits = 6.0
    var maxBasalRate = 2.5
}

/// A clock a test moves by hand: a sleep moves it on and returns at once.
final class TestTime: ApexTime {

    var now: Int
    var uptime = 1_000_000
    private(set) var sleeps: [Int] = []

    init(now: Int = 1_793_714_400_000) {
        self.now = now
    }

    func nowMs() -> Int { now }
    func uptimeMs() -> Int { uptime }

    func sleep(ms: Int) {
        sleeps.append(ms)
        now += ms
        uptime += ms
    }
}

/// Keeps what the account hands to the host app.
final class CollectingCarrier: HostCarrier {

    private(set) var written: [HostWrite] = []

    func carry(_ write: HostWrite, serial: String) {
        written.append(write)
    }

    func clear() {
        written.removeAll()
    }
}

/// Keeps the alerts posted and dismissed.
final class CollectingNotifier: ApexNotifier {

    private(set) var posted: [ApexAlert] = []
    private(set) var dismissed: [ApexAlert] = []

    func post(_ alert: ApexAlert, detail: String, urgent: Bool) { posted.append(alert) }
    func dismiss(_ alert: ApexAlert) { dismissed.append(alert) }
}

/// The host app's history, as plain values a test sets.
final class FakeHistory: HostHistory {

    /// How long the insulin acts, ms; five hours by default; nil while the app cannot tell.
    var actsMs: Int? = 5 * 3_600_000
    /// When the newest bolus in the app was given; nil while it has none.
    var newestBolus: Int?
    /// The rows of this pump the app holds: the time of each by its key.
    var pumpRows: [Int: Int] = [:]
    var ordered: Double?
    var tbrRowsHeld: [BasalPeriodRows.Row] = []
    private(set) var placed: [BasalPeriodRows.Place] = []
    private(set) var removed: [Int] = []
    private(set) var started: [(startAtMs: Int, rate: Double, minutes: Int, type: String)] = []
    private(set) var stopped: [Int] = []
    var midnight = 0

    func insulinActsMs() -> Int? { actsMs }
    func newestBolusMs(fromMs: Int) -> Int? { newestBolus }
    func pumpRowsMs(serial: String, fromMs: Int) -> [Int: Int] { pumpRows }
    func basalBetween(startMs: Int, endMs: Int) -> Double? { ordered }
    func tbrRows(serial: String, fromMs: Int, toMs: Int) -> [BasalPeriodRows.Row] { tbrRowsHeld }
    func placeTbr(_ row: BasalPeriodRows.Place, serial: String) { placed.append(row) }
    func removeTbr(pumpId: Int, serial: String) { removed.append(pumpId) }

    func tbrStarted(serial: String, startAtMs: Int, rate: Double, minutes: Int, type: String) -> Bool {
        started.append((startAtMs, rate, minutes, type))
        return true
    }

    func tbrStopped(serial: String, endAtMs: Int) -> Bool {
        stopped.append(endAtMs)
        return true
    }

    /// The suspension row that runs in the app, and the answer to whether it holds a refill.
    var suspension: SuspendRow.Open?
    var refillHeld = true

    func openSuspension(serial: String, atMs: Int) -> SuspendRow.Open? { suspension }
    func holdsRefill(_ refill: HostWrite.Refill) -> Bool { refillHeld }
    func midnightMs(before atMs: Int) -> Int { midnight }
}

/// The real `BolusReconciliation` over a pump that answers from a queue, for the tests of whole journal
/// pictures. The rows carried to the host app are collected in `written`. The pump's clock stands at UTC:
/// a record's key is its moment in seconds.
final class JournalBench {

    let store = MemoryStore()
    let serial = "12345678"
    let log = CollectingLog()
    let history = FakeHistory()
    let preferences = TestPreferences()
    private let carrier = CollectingCarrier()
    private var told: [HostWrite] = []
    private var whole: [ApexJournalAnswer<ApexBolusRecord>] = []

    /// The pump holds a full journal, of which the answers show the newest records, see `past`.
    private var full = false

    /// How many times the whole journal was asked for.
    private(set) var wholeReads = 0

    private lazy var journal: BolusReconciliation = BolusReconciliation(
        log, store,
        readWhole: { [unowned self] _ in
            self.wholeReads += 1
            return self.whole.isEmpty ? nil : self.whole.removeFirst()
        },
        carrier, history, preferences, reservoirNow: { nil }, ApexTrace(log, preferences, TestTime())
    )

    /// Everything that went to the host app, the line drawn too, in order.
    var written: [HostWrite] { carrier.written + told }

    /// Forget what went to the host app so far: the next settling is looked at alone.
    func clearWritten() {
        carrier.clear()
        told.removeAll()
    }

    /// The journal as it stands before the test: `records`, newest first, taken as the past, and today's bolus
    /// field at `dayRaw`. The pump holds a full journal, `BolusCells.capacity` records, of which `records` are the newest.
    func past(_ records: [BolusCells.Answered], dayRaw: Int) throws {
        // The first answer of a pump reads the whole journal.
        thenWhole(records)
        history.newestBolus = Int.max / 2
        XCTAssertTrue(try settle(records, dayRaw: dayRaw))
        full = true
        history.newestBolus = nil
        wholeReads = 0
        carrier.clear()
        told.removeAll()
    }

    /// The last status seen, with the reservoir at `reservoirUnits`: the bound of `BolusReconciliation`.
    func status(reservoirUnits: Double) {
        store.saveSnapshot(serial, .status, Snapshot(frames: [Self.statusFrame(reservoirUnits: reservoirUnits)], readAtMs: Self.nowMs))
    }

    /// Our bolus accepted at `acceptedAtMs`, its last word from the pump at `deliveredUnits`: completed when it
    /// gave all, else stopped by the user's cancel the pump accepted. `seen` false: nothing of it was seen.
    @discardableResult
    func ours(_ acceptedAtMs: Int, units: Double, deliveredUnits: Double, type: String = "SMB", seen: Bool = true) -> Action {
        let account = BolusAccount(store, serial)
        let action = account.commandAccepted(acceptedAtMs: acceptedAtMs, units: units, type: type).action
        if !seen { return action }
        let full = deliveredUnits >= units - ApexProtocol.doseScale / 2
        return account.finished(action, reportedUnits: deliveredUnits, frames: 1, cancelPressed: !full, cancelAccepted: !full, completed: full)
    }

    /// The whole journal of the pump, newest first, as it answers when asked for it.
    func thenWhole(_ records: [BolusCells.Answered], recordCount: Int? = nil) {
        whole.append(Self.answerOf(records, recordCount: recordCount ?? countOf(records)))
    }

    /// Forget the answers queued and not asked for.
    func dropQueued() {
        whole.removeAll()
    }

    private func countOf(_ records: [BolusCells.Answered]) -> Int {
        full && !records.isEmpty ? BolusCells.capacity : records.count
    }

    /// One answer settled as a reconciliation with no bolus running does it, see `Reconciliation`; the line drawn
    /// is told after it: `answer`, newest first, with today's bolus field at `dayRaw`. The day is kept only when
    /// the reconciliation succeeded: true then.
    @discardableResult
    func settle(_ answer: [BolusCells.Answered], dayRaw: Int, nowMs: Int = JournalBench.nowMs, recordCount: Int? = nil) throws -> Bool {
        try settleWith(answer, days: Self.days(bolusRaw: dayRaw), nowMs: nowMs, recordCount: recordCount)
    }

    /// `answer` settled with the daily statistics `days` read after it at `nowMs`.
    @discardableResult
    func settleWith(
        _ answer: [BolusCells.Answered], days: ApexJournalAnswer<ApexDailyRecord>, nowMs: Int, allDays: Bool = false, recordCount: Int? = nil
    ) throws -> Bool {
        guard let settled = try journal.settle(
            serial, Self.answerOf(answer, recordCount: recordCount ?? countOf(answer)), days: days, offsetMs: 0, nowMs: nowMs, allDays: allDays
        ) else { return false }
        told += settled.told
        StatisticsDays(store, serial).keepReconciled(days, readAtMs: nowMs)
        return true
    }

    /// The trace events of the settling, by name.
    func traced() -> [String] {
        log.tracedEvents()
    }

    func rows() -> [HostWrite.Bolus] {
        written.compactMap { $0.bolusRow }
    }

    func notices() -> [HostWrite.Notice] {
        written.compactMap { write -> HostWrite.Notice? in
            if case let .notice(notice) = write { return notice }
            return nil
        }
    }

    func openCommands() -> [Action] {
        BolusAccount(store, serial).openActions()
    }

    static func answerOf(_ records: [BolusCells.Answered], recordCount: Int? = nil) -> ApexJournalAnswer<ApexBolusRecord> {
        ApexJournalAnswer(
            records.compactMap { record in ApexBolusRecord.decode(record.frame).map { ApexRead(record.frame, $0) } },
            recordCount: recordCount ?? records.count
        )
    }

    /// Today's day of the statistics, 03.11.2026, with the bolus field at `bolusRaw` steps.
    static func days(bolusRaw: Int) -> ApexJournalAnswer<ApexDailyRecord> {
        ApexJournalAnswer([day(bolusRaw: bolusRaw, dayOfMonth: 3, index: 0)], recordCount: 1)
    }

    /// A day of November 2026, `dayOfMonth`, with the bolus field at `bolusRaw` steps, at `index` of its answer.
    static func day(bolusRaw: Int, dayOfMonth: Int, index: Int, basalRaw: Int = 0, tbrRaw: Int = 0) -> ApexRead<ApexDailyRecord> {
        var raw = [UInt8](repeating: 0, count: ApexDailyRecord.recordSize)
        raw[0] = ApexResponseFrame.marker
        raw[1] = 0x12
        raw[2] = 23
        raw[3] = 0xA3
        raw[4] = ApexProtocol.HistoryOpcode.latestDailyStats
        raw[5] = UInt8(index)
        raw[6] = UInt8(bolusRaw & 0xFF); raw[7] = UInt8((bolusRaw >> 8) & 0xFF)
        raw[8] = UInt8(basalRaw & 0xFF); raw[9] = UInt8((basalRaw >> 8) & 0xFF)
        raw[10] = UInt8(tbrRaw & 0xFF); raw[11] = UInt8((tbrRaw >> 8) & 0xFF)
        raw[12] = 26; raw[13] = 11; raw[14] = UInt8(dayOfMonth)
        let frame = ApexResponseFrame(raw)
        return ApexRead(frame, ApexDailyRecord.decode(frame)!)
    }

    /// 2026-11-03 14:00 UTC, a whole minute, in seconds.
    static let two = 1_793_714_400
    static let nowMs = two * 1000 + 15 * 60_000

    /// Ten records a minute apart, newest first, the newest `minutesBeforeTwo` before two, each of `raw` steps.
    static func ten(minutesBeforeTwo: Int = 1, raw: Int = 8) -> [BolusCells.Answered] {
        (minutesBeforeTwo..<minutesBeforeTwo + 10).map { bolusRecord(two - $0 * 60, raw, raw) }
    }

    /// A record at `minutesAfterTwo` of `raw` steps, asked and delivered.
    static func at(_ minutesAfterTwo: Int, _ raw: Int) -> BolusCells.Answered {
        bolusRecord(two + minutesAfterTwo * 60, raw, raw)
    }

    /// A record of `raw` steps whose stamp has no month and no day, as the pump has left in a cell.
    static func undated(_ raw: Int) -> BolusCells.Answered {
        var bytes = at(0, raw).frame.raw
        bytes[7] = 0
        bytes[8] = 0
        let frame = ApexResponseFrame(bytes)
        return BolusCells.Answered(frame, ApexBolusRecord.decode(frame)!.clockSeconds)
    }

    /// An old record in a new cell: 02.11 16:32:59, asked and delivered 0.675 U.
    static func oldCell() -> BolusCells.Answered {
        let frame = ApexResponseFrame(packedToBytes("aa1680a321001a0b0210203b1b001b0000000000d869"))
        return BolusCells.Answered(frame, ApexBolusRecord.decode(frame)!.clockSeconds)
    }

    /// The Status V1 frame of the fixture with the reservoir at `reservoirUnits`.
    static func statusFrame(reservoirUnits: Double) -> [UInt8] {
        var raw = hexToBytes(Frames.statusV1)
        let at = ApexResponseFrame.dataBaseOffset + ApexStatusV1.Offset.reservoir
        let steps = Int((reservoirUnits / ApexProtocol.reservoirScale).rounded())
        raw[at] = UInt8(steps & 0xFF)
        raw[at + 1] = UInt8((steps >> 8) & 0xFF)
        raw[at + 2] = UInt8((steps >> 16) & 0xFF)
        return raw
    }
}
