/// How the basal is written into the host app: as the commands ordered it, or as the pump counted it
/// from one heartbeat to the next, see `BasalPeriod`. The length of the period is the period of the
/// heartbeat the user chose.
public enum ExactBasalMode: String {

    /// The rows stay as the commands made them.
    case off
    /// A period is one heartbeat to the next, whatever the heartbeat's period is.
    case heartbeat

    /// The mode the setting holds; anything else is off.
    public static func of(_ value: String) -> ExactBasalMode {
        ExactBasalMode(rawValue: value) ?? .off
    }
}

/// The period of the basal account. The pump delivers a rate in portions on a count of its own, so
/// what was ordered and what went in drift apart inside a period; what does not drift is the pump's
/// day record: its basal and temporary basal fields together are the basal that went in. So:
///
/// - inside the period the app holds the rows as they were ordered;
/// - a period begins and ends only at a heartbeat whose reconciliation succeeded, see `Reconciliation`:
///   no bolus ran, and the new records explain how the pump's numbers moved. The basal of the period
///   is the move of the two fields since the heartbeat it began at, in whole steps of the pump;
/// - boluses first: the bolus journal is settled before the period is closed, so that a bolus row and
///   the basal row of the same span come from the same picture;
/// - across the pump's midnight the day the period began in is found again below the new one: the
///   period closes by the records of the old days, and the next one begins from nothing in the new
///   day. What the new day holds went in after the pump's midnight, though the statistics are read
///   a few seconds after the mark; so the days of the app and of the pump hold the same basal;
/// - no more basal than the pump can deliver is taken, see `mostUnits`;
/// - when the pump's numbers cannot be held against the mark, the period waits or begins anew, see `step`.
///
/// Arithmetic only; the keeper holds the period in the store and writes the rows.
public enum BasalPeriod {

    /// The heartbeat a period is counted from: when it came, and what the pump had delivered by then.
    public struct Mark: Equatable {

        public let atMs: Int
        public let day: ApexDailyRecord

        public init(atMs: Int, day: ApexDailyRecord) {
            self.atMs = atMs
            self.day = day
        }

        /// One line for the store: the moment, the day's key and its three fields in pump steps.
        public func encode() -> String {
            [atMs, day.dayClockSeconds, Self.steps(day.bolusUnits), Self.steps(day.basalUnits), Self.steps(day.tbrUnits)]
                .map { String($0) }
                .joined(separator: Self.separator)
        }

        /// The mark in `line`; a line of another shape is none.
        public static func decode(_ line: String?) -> Mark? {
            guard let parts = line?.split(separator: ";", omittingEmptySubsequences: false), parts.count == dayParts else { return nil }
            var numbers: [Int] = []
            for part in parts {
                guard let number = Int(part) else { return nil }
                numbers.append(number)
            }
            return Mark(atMs: numbers[0], day: ApexDailyRecord(
                index: 0, bolusUnits: units(numbers[2]), basalUnits: units(numbers[3]), tbrUnits: units(numbers[4]),
                dayClockSeconds: numbers[1]
            ))
        }

        private static func steps(_ units: Double) -> Int {
            Rounding.nearest(units / ApexProtocol.doseScale)
        }

        private static func units(_ steps: Int) -> Double {
            Double(steps) * ApexProtocol.doseScale
        }

        private static let separator = ";"
        private static let dayParts = 5
    }

    /// What a heartbeat comes to for the period under way.
    public enum Step: Equatable {

        /// Not the heartbeat the period ends at.
        case wait
        /// The period ends at this heartbeat: `units` of basal went in over it, in whole steps of the pump.
        /// `next`: the pump's midnight was in the period, the next one begins from this day, empty; else nil.
        case close(units: Double, next: ApexDailyRecord?)
        /// The heartbeat the period ends at, but it cannot be closed yet; the next heartbeat asks again.
        case postpone(why: String)
        /// There is no count to close from: the period begins anew at this heartbeat, its rows stay as ordered.
        case restart(why: String)
        /// The statistics moved by `units`, more than the `mostUnits` the pump can deliver: they are not believed. As `restart`.
        case impossible(units: Double, mostUnits: Double)
    }

    /// - Parameters:
    ///   - now: what the pump had delivered by this heartbeat. Broken statistics: the period waits for the next
    ///     heartbeat. The day the period began in is gone from the answer: it begins anew, its rows stay as ordered.
    ///   - readAtMs: when the statistics were read: they hold what went in after the mark `atMs` too.
    ///   - maxRate: the max basal of the pump, U/h.
    public static func step(_ start: Mark, atMs: Int, now: Delivered, readAtMs: Int, maxRate: Double) -> Step {
        if !isDue(startMs: start.atMs, atMs: atMs) { return .wait }
        if now.broken { return .postpone(why: "days_broken") }
        let from = start.day
        let days = now.days
        guard let at = ApexDailyRecord.indexOfKept(days, from), let top = days.first else { return .restart(why: "kept_day_gone") }
        // A new date on top, not a day begun over after the power was lost: it goes to the next period.
        let newDay = at > 0 && top.hasDate && top.dayClockSeconds != from.dayClockSeconds
        let counted = StatisticsDays.counted(Array(days.prefix(at)))
        let after = newDay ? Array(counted.dropFirst(1)) : counted
        let moved = after.reduce(0.0) { $0 + $1.basalUnits + $1.tbrUnits } +
            (days[at].basalUnits + days[at].tbrUnits) - (from.basalUnits + from.tbrUnits)
        let most = mostUnits(ms: readAtMs - start.atMs, maxRate: maxRate)
        if moved > most + ApexProtocol.rounding { return .impossible(units: moved, mostUnits: most) }
        let next = newDay ? ApexDailyRecord(index: 0, bolusUnits: 0.0, basalUnits: 0.0, tbrUnits: 0.0, dayClockSeconds: top.dayClockSeconds) : nil
        return .close(units: Double(Rounding.nearest(moved / ApexProtocol.doseScale)) * ApexProtocol.doseScale, next: next)
    }

    /// The most basal, U, that can go in over `ms` at `maxRate` U/h, and one portion more: the pump gives in
    /// portions, so a short period may hold one that was gathered before it.
    public static func mostUnits(ms: Int, maxRate: Double) -> Double {
        maxRate * Double(ms) / Double(ApexClock.hourMs) + ApexProtocol.doseScale
    }

    /// True when the heartbeat at `atMs` ends the period begun at `startMs`: the next heartbeat.
    public static func isDue(startMs: Int, atMs: Int) -> Bool {
        atMs > startMs
    }
}

/// The rows of a closed period. The pump runs one temporary basal or none, so at the mark:
/// - Everything before the mark, back to the period's start, is one row of the basal that went in.
///   A row begun before the period is cut at its start; any other row that reaches the period or
///   lies past it is taken out.
/// - After the mark there is only what the status shows running now: one row from the mark, at its
///   rate, for the minutes it has left; none when no temporary basal runs. The ends of the rows in
///   the app are not used.
///
/// The row after the mark is a new one: the next heartbeat takes it out with the rest of its period.
/// The plan is made first and carried out after, so that it can be tested on its own.
public enum BasalPeriodRows {

    /// A temporary basal row as the app holds it, the rate in the pump's units.
    public struct Row: Equatable {

        public let pumpId: Int
        public let startMs: Int
        public let durationMs: Int
        public let rate: Double
        public let isAbsolute: Bool
        public let suspend: Bool

        public init(pumpId: Int, startMs: Int, durationMs: Int, rate: Double, isAbsolute: Bool, suspend: Bool) {
            self.pumpId = pumpId
            self.startMs = startMs
            self.durationMs = durationMs
            self.rate = rate
            self.isAbsolute = isAbsolute
            self.suspend = suspend
        }

        public var endMs: Int { startMs + durationMs }
    }

    /// The temporary basal the status shows running at the mark: `rate` U/h for `leftMs` more.
    public struct Running: Equatable {

        public let rate: Double
        public let leftMs: Int

        public init(rate: Double, leftMs: Int) {
            self.rate = rate
            self.leftMs = leftMs
        }
    }

    /// A row under `pumpId` with these bounds: a new one, or the one of that id placed again.
    public struct Place: Equatable {

        public let pumpId: Int
        public let startMs: Int
        public let durationMs: Int
        public let rate: Double
        public let isAbsolute: Bool
        public let suspend: Bool

        public init(pumpId: Int, startMs: Int, durationMs: Int, rate: Double, isAbsolute: Bool, suspend: Bool) {
            self.pumpId = pumpId
            self.startMs = startMs
            self.durationMs = durationMs
            self.rate = rate
            self.isAbsolute = isAbsolute
            self.suspend = suspend
        }
    }

    public enum Op: Equatable {
        case place(Place)
        /// The row of `pumpId` is taken out of the app.
        case remove(pumpId: Int)
    }

    /// The plan, and the row placed after the mark for the one that runs; nil when none runs.
    public struct Plan: Equatable {
        public let ops: [Op]
        public let fact: Place
        public let running: Place?
    }

    /// The id of the period's own row: a millisecond after its start. The start is a whole minute,
    /// and another's row has the id of the pump's stamp, a whole minute too.
    public static func factId(startMs: Int) -> Int {
        startMs + 1
    }

    /// The id of the row after the mark.
    public static func continuedId(endMs: Int) -> Int {
        endMs + 2
    }

    /// - Parameters:
    ///   - rows: every row that reaches the period or lies past its start, read before anything is written
    ///   - units: the basal that went in over the period, U
    ///   - running: what the status shows running at the mark, `endMs`; nil when none runs
    public static func plan(rows: [Row], startMs: Int, endMs: Int, units: Double, running: Running?) -> Plan {
        var ops: [Op] = []
        let touched = rows.filter { $0.pumpId != factId(startMs: startMs) && $0.endMs > startMs }
        for row in touched {
            if row.startMs < startMs {
                ops.append(.place(Place(
                    pumpId: row.pumpId, startMs: row.startMs, durationMs: startMs - row.startMs,
                    rate: row.rate, isAbsolute: row.isAbsolute, suspend: row.suspend
                )))
            } else {
                ops.append(.remove(pumpId: row.pumpId))
            }
        }
        // A period the pump stood suspended through stays a suspension in the list of the app.
        let inPeriod = touched.filter { $0.startMs < endMs }
        let suspend = units <= 0.0 && !inPeriod.isEmpty && inPeriod.allSatisfy { $0.suspend }
        let hours = Double(endMs - startMs) / Double(ApexClock.hourMs)
        let fact = Place(pumpId: factId(startMs: startMs), startMs: startMs, durationMs: endMs - startMs, rate: units / hours, isAbsolute: true, suspend: suspend)
        ops.append(.place(fact))
        var after: Place?
        if let running, running.leftMs > 0 {
            let row = Place(pumpId: continuedId(endMs: endMs), startMs: endMs, durationMs: running.leftMs, rate: running.rate, isAbsolute: true, suspend: false)
            ops.append(.place(row))
            after = row
        }
        return Plan(ops: ops, fact: fact, running: after)
    }
}
