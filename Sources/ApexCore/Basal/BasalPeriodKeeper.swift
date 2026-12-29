/// The exact basal record, see `BasalPeriod`: an overlay that writes the temporary basal rows over
/// again at each heartbeat. The period under way is kept in the store, so that a restart of the app
/// does not lose it. Its bounds are whole minutes: the heartbeat of minute M brings the pump up to
/// M:00, and M:00 is the mark that ends one period and begins the next. At the mark the rows are
/// replaced by the plan of `BasalPeriodRows`: one row of what went in before the mark, and after it
/// only the temporary basal the status shows running. Asked only at a heartbeat whose reconciliation
/// succeeded, after the bolus journal is settled: boluses first, then the basal. No bolus ran then,
/// and the records explain the pump's numbers, see `Reconciliation`; so nothing here asks the pump.
/// With the mode off nothing is written, and the period, if one was under way, is dropped.
public final class BasalPeriodKeeper {

    private let log: ApexLog
    private let preferences: ApexPreferences
    private let store: ApexStore
    private let history: HostHistory
    private let trace: ApexTrace

    public init(_ log: ApexLog, _ preferences: ApexPreferences, _ store: ApexStore, _ history: HostHistory, _ trace: ApexTrace) {
        self.log = log
        self.preferences = preferences
        self.store = store
        self.history = history
        self.trace = trace
    }

    /// The mode as the switch on the pump screen holds it.
    public func mode() -> ExactBasalMode {
        ExactBasalMode.of(preferences.exactBasal)
    }

    /// True when the heartbeat at `heartbeatAtMs`, with the statistics `now` read at `readAtMs` and
    /// `settings` of the pump, closes the period under way: its rows become one row of the statistics
    /// then, and the temporary basal after the mark is the one the status shows. The temporary basal facts
    /// add nothing to that, see `PictureReader`.
    public func closesAt(_ serial: String, heartbeatAtMs: Int, now: Delivered, readAtMs: Int, settings: ApexSettings?) -> Bool {
        if mode() == .off { return false }
        guard let start = BasalPeriod.Mark.decode(store.state(serial, Self.statePeriod)) else { return false }
        let step = BasalPeriod.step(
            start, atMs: ApexClock.minuteStart(heartbeatAtMs), now: now, readAtMs: readAtMs, maxRate: Self.maxRate(settings)
        )
        if case .close = step { return true }
        return false
    }

    /// The heartbeat of `picture`, whose reconciliation succeeded: the period under way is closed when due, and the next one begun.
    public func onHeartbeat(_ serial: String, _ picture: PumpPicture) {
        let start = BasalPeriod.Mark.decode(store.state(serial, Self.statePeriod))
        if mode() == .off {
            if let start {
                store.putState(serial, Self.statePeriod, nil)
                log.info("Apex: the exact basal record is off; the period begun at \(start.atMs) is dropped, its rows stay as ordered")
                trace.event(.state, "basal_period", ["state": "dropped", "why": "mode_off", "from": start.atMs])
            }
            return
        }
        let now = picture.delivered()
        let atMs = ApexClock.minuteStart(picture.heartbeatAtMs)
        guard let start else {
            begin(serial, atMs: atMs, now: now, why: "mode_on")
            return
        }
        let maxRate = Self.maxRate(picture.status.settings)
        switch BasalPeriod.step(start, atMs: atMs, now: now, readAtMs: picture.readAtMs, maxRate: maxRate) {
        case .wait:
            break
        case let .postpone(why):
            log.info("Apex: the basal period from \(start.atMs) is not closed or begun at this heartbeat, \(why); the next one asks again")
            trace.event(.state, "basal_period", ["state": "postponed", "why": why, "from": start.atMs])
        case let .restart(why):
            begin(serial, atMs: atMs, now: now, why: why)
        case let .impossible(units, mostUnits):
            log.error(
                "Apex: the statistics give \(units) U of basal since \(start.atMs), the pump can deliver \(mostUnits) U at most: " +
                    "not written, the rows stay as ordered"
            )
            begin(serial, atMs: atMs, now: now, why: "over_max_basal")
        case let .close(units, next):
            let ordered = history.basalBetween(startMs: start.atMs, endMs: atMs)
            write(serial, startMs: start.atMs, endMs: atMs, units: units, ordered: ordered, picture)
            begin(serial, atMs: atMs, now: now, why: "closed", from: next)
        }
    }

    /// The max basal the pump holds, U/h; the most any Apex pump can do while its settings are not known.
    private static func maxRate(_ settings: ApexSettings?) -> Double {
        settings.map { Double($0.maxBasalRaw) * ApexProtocol.doseScale } ?? pumpMaxRate
    }

    /// The period begins at this heartbeat, from `from` or else today's day of `now`; the one before it, when
    /// it was not closed, leaves its rows as ordered.
    private func begin(_ serial: String, atMs: Int, now: Delivered, why: String, from: ApexDailyRecord? = nil) {
        guard let today = from ?? now.days.first else {
            log.warn("Apex: no basal period begins at \(atMs), the daily statistics came with no day")
            return
        }
        store.putState(serial, Self.statePeriod, BasalPeriod.Mark(atMs: atMs, day: today).encode())
        if why != "closed" || from != nil {
            log.info("Apex: a basal period begins at \(atMs), \(why); day basal \(today.basalUnits) temporary \(today.tbrUnits) U")
        }
        trace.event(.state, "basal_period", ["state": "begun", "why": why, "at": atMs, "basal": today.basalUnits, "tbr": today.tbrUnits])
    }

    /// The rows of the period closed at the mark `endMs`, see `BasalPeriodRows`: one row of the basal
    /// that went in, and after the mark the temporary basal the status of `picture` shows running.
    /// `ordered` is what the rows ordered over the period, for the log.
    private func write(_ serial: String, startMs: Int, endMs: Int, units: Double, ordered: Double?, _ picture: PumpPicture) {
        let rows = history.tbrRows(serial: serial, fromMs: startMs, toMs: picture.readAtMs + Self.rowsAheadMs)
        let status = picture.status.status
        let running = status.tbrActive
            ? BasalPeriodRows.Running(rate: status.tbrRate, leftMs: (status.tbrDurationMinutes - status.tbrElapsedMinutes) * ApexClock.minuteMs)
            : nil
        let plan = BasalPeriodRows.plan(rows: rows, startMs: startMs, endMs: endMs, units: units, running: running)
        var removed = 0
        for op in plan.ops {
            switch op {
            case let .place(row):
                history.placeTbr(row, serial: serial)
            case let .remove(pumpId):
                history.removeTbr(pumpId: pumpId, serial: serial)
                removed += 1
            }
        }
        let after = plan.running
        let fact = plan.fact
        let placed = plan.ops.count - removed - 1 - (after != nil ? 1 : 0)
        log.info(
            "Apex: basal period from \(startMs) to \(endMs), \((endMs - startMs) / 1000) s: \(units) U by the pump's day record" +
                (ordered.map { ", \($0) U ordered" } ?? ", the order is not known") +
                "; row \(fact.pumpId) at \(fact.rate) U/h; \(rows.count) row(s) touched the period, \(placed) placed again, \(removed) taken out" +
                (after.map { "; after the mark row \($0.pumpId) at \($0.rate) U/h for \($0.durationMs / 1000) s" } ?? "; after the mark no temporary basal runs")
        )
        trace.event(.state, "basal_period", [
            "state": "closed", "from": startMs, "to": endMs, "s": (endMs - startMs) / 1000, "units": units, "rate": fact.rate,
            "ordered": ordered, "diff": ordered.map { units - $0 }, "rows": rows.count, "placed": placed, "removed": removed
        ])
    }

    /// The period under way, see `BasalPeriod.Mark.encode`; absent with the mode off.
    public static let statePeriod = "basalPeriod"

    /// The highest basal rate an Apex pump can be set to, U/h.
    private static let pumpMaxRate = 25.0

    /// How far past the read rows are looked for: a row placed in the minute under way lies a little after the mark.
    private static let rowsAheadMs = ApexClock.hourMs
}
