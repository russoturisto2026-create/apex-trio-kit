import ApexCore
import Foundation
import LoopKit

/// The rows of the driver in the app's history. The driver hands out what to write (`HostCarrier`) and
/// asks what the app holds (`HostHistory`); this class turns the first into pump events for the app and
/// answers the second from a short ledger of the rows it handed over.
///
/// The app keeps a row it was told is final as it is, for good. So a row that may still change is
/// handed over as not final: the bolus the pump accepted, until its record is read, and the temporary
/// basal that runs, until it ends.
final class ApexHostRows: HostCarrier, HostHistory {

    private let settings: ApexManagerSettings
    private let log: ApexLog

    /// The rows are changed from the driver's queue and looked at from the app's: one at a time.
    private let lock = NSRecursiveLock()

    /// Hands pump events to the app.
    var emit: (([NewPumpEvent]) -> Void)?
    /// The pump accepted our bolus: its first row was handed over. Not called for a bolus the pump did not answer to.
    var onBolusAccepted: (() -> Void)?
    var onNotice: ((HostWrite.Notice) -> Void)?
    var onJournalFailed: ((HostWrite.JournalFailed) -> Void)?
    var onOpenLoop: (() -> Void)?
    /// The basal rate of the pump's schedule now, U/h: a temporary basal in percent is of this rate.
    var scheduledRate: () -> Double = { 0.0 }
    /// Whether the pump gives boluses at the slow speed now: for a row that does not carry the speed.
    var slowSpeedNow: () -> Bool = { false }
    var insulinType: () -> InsulinType? = { nil }

    init(_ settings: ApexManagerSettings, _ log: ApexLog) {
        self.settings = settings
        self.log = log
    }

    /// The temporary basal row that runs in the app; nil when none does.
    var running: ApexManagerState.RunningTbr? { settings.state.runningTbr }

    // What the driver hands out

    func carry(_ write: HostWrite, serial: String) {
        lock.lock()
        defer { lock.unlock() }
        switch write {
        case let .earlyBolus(row): earlyBolus(row)
        case let .bolus(row): bolus(row)
        case let .tbr(row): tbr(row)
        case let .stopTbr(stop): _ = tbrStopped(serial: serial, endAtMs: stop.endMs)
        case let .notice(notice): onNotice?(notice)
        case let .refill(refill): self.refill(refill)
        case let .journalFailed(failed): onJournalFailed?(failed)
        case .openLoop: onOpenLoop?()
        }
    }

    private func earlyBolus(_ row: HostWrite.EarlyBolus) {
        let syncId = "apex-bolus-t\(row.tempId)"
        keep(ApexManagerState.Row(syncId: syncId, atMs: row.timestampMs, units: row.amountUnits, key: nil, waits: true))
        emit?([bolusEvent(syncId, atMs: row.timestampMs, units: row.amountUnits, type: row.type, slowSpeed: row.slowSpeed, final: false)])
        if !row.uncertain { onBolusAccepted?() }
    }

    private func bolus(_ row: HostWrite.Bolus) {
        let rows = settings.state.rows
        // A record the app has a row for keeps that row, under whatever name it was first handed over.
        let known = row.pumpId.flatMap { key in rows.first { $0.key == key } }
        let syncId: String
        if let known {
            syncId = known.syncId
        } else if let tempId = row.tempId {
            syncId = "apex-bolus-t\(tempId)"
        } else if let key = row.pumpId {
            syncId = "apex-bolus-k\(key)"
        } else {
            syncId = "apex-bolus-a\(row.timestampMs)"
        }
        if let before = rows.first(where: { $0.syncId == syncId }), !before.waits, abs(before.units - row.amountUnits) > ApexProtocol.rounding {
            log.warn("Apex: the bolus row \(syncId) is final in the app at \(before.units) U; it is not changed to \(row.amountUnits) U")
        }
        keep(ApexManagerState.Row(syncId: syncId, atMs: row.timestampMs, units: row.amountUnits, key: row.pumpId, waits: false))
        emit?([bolusEvent(syncId, atMs: row.timestampMs, units: row.amountUnits, type: row.type, slowSpeed: row.slowSpeed, final: true)])
    }

    private func keep(_ row: ApexManagerState.Row) {
        settings.update { state in
            state.rows.removeAll { $0.syncId == row.syncId }
            state.rows.append(row)
            if state.rows.count > ApexManagerState.rowsKept { state.rows.removeFirst(state.rows.count - ApexManagerState.rowsKept) }
        }
    }

    private func bolusEvent(_ syncId: String, atMs: Int, units: Double, type: String, slowSpeed: Bool?, final: Bool) -> NewPumpEvent {
        let start = Self.date(atMs)
        let raw = Data(syncId.utf8)
        if type == Self.priming {
            return NewPumpEvent(date: start, dose: nil, raw: raw, title: "Apex prime \(units) U", type: .prime)
        }
        let lengthMs = BolusTiming.durationMs(units: units, slowSpeed: slowSpeed ?? slowSpeedNow())
        let dose = DoseEntry(
            type: .bolus, startDate: start, endDate: start.addingTimeInterval(Double(lengthMs) / 1000.0), value: units, unit: .units,
            deliveredUnits: final ? units : nil, insulinType: insulinType(), automatic: type == Self.smb, isMutable: !final
        )
        return NewPumpEvent(date: start, dose: dose, raw: raw, title: "Apex bolus", type: .bolus)
    }

    // Reservoir and cannula changes

    /// A new reservoir is a rewind of the pump for the app, a filled cannula a change of the infusion set.
    private func refill(_ refill: HostWrite.Refill) {
        if holdsRefill(refill) { return }
        settings.update { state in
            if refill.cannula { state.cannulaChangedAtMs = refill.atMs } else { state.reservoirChangedAtMs = refill.atMs }
        }
        let date = Self.date(refill.atMs)
        if refill.cannula {
            emit?([NewPumpEvent(
                date: date, dose: nil, raw: Data("apex-cannula-\(refill.atMs)".utf8), title: "Apex cannula fill \(refill.units) U",
                type: .replaceComponent(componentType: .infusionSet)
            )])
        } else {
            emit?([NewPumpEvent(
                date: date, dose: nil, raw: Data("apex-reservoir-\(refill.atMs)".utf8),
                title: "Apex new reservoir, tubing \(refill.units) U", type: .rewind
            )])
        }
    }

    func holdsRefill(_ refill: HostWrite.Refill) -> Bool {
        let state = settings.state
        guard let last = refill.cannula ? state.cannulaChangedAtMs : state.reservoirChangedAtMs else { return false }
        return last >= refill.atMs
    }

    // Temporary basal rows

    private func tbr(_ row: HostWrite.Tbr) {
        let rate = row.isAbsolute ? row.rate : scheduledRate() * row.rate / 100.0
        let new = ApexManagerState.RunningTbr(
            syncId: "apex-tbr-p\(row.pumpId)", startMs: row.startMs, rate: rate, endMs: row.startMs + row.durationMs,
            suspensionId: row.type == HostWrite.suspension ? row.pumpId : nil
        )
        if running?.syncId == new.syncId {
            settings.update { $0.runningTbr = new }
            emit?([tbrEvent(new, final: false)])
            return
        }
        var events = closeRunning(at: new.startMs)
        if new.endMs > Self.nowMs() {
            settings.update { $0.runningTbr = new }
            events.append(tbrEvent(new, final: false))
        } else {
            events.append(tbrEvent(new, final: true))
        }
        emit?(events)
    }

    func tbrStarted(serial: String, startAtMs: Int, rate: Double, minutes: Int, type: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        let new = ApexManagerState.RunningTbr(
            syncId: "apex-tbr-o\(startAtMs)", startMs: startAtMs, rate: rate, endMs: startAtMs + minutes * ApexClock.minuteMs
        )
        if running?.syncId == new.syncId { return false }
        var events = closeRunning(at: startAtMs)
        settings.update { $0.runningTbr = new }
        events.append(tbrEvent(new, final: false))
        emit?(events)
        return true
    }

    func tbrStopped(serial: String, endAtMs: Int) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard let row = running else { return false }
        let cut = endAtMs < row.endMs
        emit?(closeRunning(at: endAtMs))
        return cut
    }

    /// The row that runs has run its length: it is handed over as final. Looked at with every status.
    func settle() {
        lock.lock()
        defer { lock.unlock() }
        guard let row = running, row.endMs <= Self.nowMs() else { return }
        emit?(closeRunning(at: row.endMs))
    }

    /// The row that runs ends at `atMs`, or at its own end when that is earlier, and is final from now on.
    private func closeRunning(at atMs: Int) -> [NewPumpEvent] {
        guard var row = running else { return [] }
        row.endMs = max(row.startMs, min(row.endMs, atMs))
        settings.update { $0.runningTbr = nil }
        return [tbrEvent(row, final: true)]
    }

    private func tbrEvent(_ row: ApexManagerState.RunningTbr, final: Bool) -> NewPumpEvent {
        let dose = DoseEntry(
            type: .tempBasal, startDate: Self.date(row.startMs), endDate: Self.date(row.endMs), value: row.rate, unit: .unitsPerHour,
            insulinType: insulinType(), automatic: true, isMutable: !final
        )
        return NewPumpEvent(date: dose.startDate, dose: dose, raw: Data(row.syncId.utf8), title: "Apex temporary basal", type: .tempBasal)
    }

    /// The row that runs as a dose, for the status the app shows.
    func runningDose() -> DoseEntry? {
        guard let row = running, row.endMs > Self.nowMs() else { return nil }
        return DoseEntry(
            type: .tempBasal, startDate: Self.date(row.startMs), endDate: Self.date(row.endMs), value: row.rate, unit: .unitsPerHour,
            insulinType: insulinType(), automatic: true, isMutable: true
        )
    }

    // What the driver asks of the app's history

    func openSuspension(serial: String, atMs: Int) -> SuspendRow.Open? {
        guard let row = running, let pumpId = row.suspensionId, row.startMs <= atMs, row.endMs > atMs else { return nil }
        return SuspendRow.Open(pumpId: pumpId, startMs: row.startMs)
    }

    func insulinActsMs() -> Int? { nil }

    func newestBolusMs(fromMs: Int) -> Int? {
        settings.state.rows.filter { !$0.waits && $0.atMs >= fromMs }.map { $0.atMs }.max()
    }

    func pumpRowsMs(serial: String, fromMs: Int) -> [Int: Int] {
        var found: [Int: Int] = [:]
        for row in settings.state.rows where row.atMs >= fromMs {
            if let key = row.key { found[key] = row.atMs }
        }
        return found
    }

    // The basal by periods is off in this app, see `ApexManagerSettings.exactBasal`: nothing asks these.

    func basalBetween(startMs: Int, endMs: Int) -> Double? { nil }

    func tbrRows(serial: String, fromMs: Int, toMs: Int) -> [BasalPeriodRows.Row] { [] }

    func placeTbr(_ row: BasalPeriodRows.Place, serial: String) {
        log.error("Apex: a basal period row was asked for, and this app keeps none")
    }

    func removeTbr(pumpId: Int, serial: String) {
        log.error("Apex: a basal period row was to be taken out, and this app keeps none")
    }

    func midnightMs(before atMs: Int) -> Int {
        Int(Calendar.current.startOfDay(for: Self.date(atMs)).timeIntervalSince1970 * 1000.0)
    }

    static func date(_ ms: Int) -> Date {
        Date(timeIntervalSince1970: Double(ms) / 1000.0)
    }

    static func nowMs() -> Int {
        Int(Date().timeIntervalSince1970 * 1000.0)
    }

    /// The app's names for the bolus rows, as the commands give them.
    static let smb = "SMB"
    static let priming = "PRIMING"
}
