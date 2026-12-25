/// What the pump delivered up to a heartbeat, by kind: its daily statistics as read, newest day first.
/// The basal is the move of two of their fields. `broken`: they came with the same broken-looking day at every read, see `ReadAgain`.
public struct Delivered {

    public let days: [ApexDailyRecord]
    public let broken: Bool

    public init(days: [ApexDailyRecord], broken: Bool = false) {
        self.days = days
        self.broken = broken
    }
}

/// The driver's copy of the pump's daily statistics, newest day first. The top day is the active one, the
/// day the next heartbeat counts from. The days under it are closed: they are only for the start and for the
/// first heartbeat after midnight, so none older than the oldest bolus cell is kept. A heartbeat adds to the
/// copy only from the top, the new days and the day it kept last; the closed days of its answer are not
/// taken, so a closed day read broken never spoils the copy. The start takes them too, checked against the
/// copy, see `BrokenRecord.brokenDay`.
///
/// Days are counted by the rule of `counted`: a date can stand more than once. A day with no date is
/// of the day after the first day with a date below it, see `datesOf`.
public final class StatisticsDays {

    private let store: ApexStore
    private let serial: String

    public init(_ store: ApexStore, _ serial: String) {
        self.store = store
        self.serial = serial
    }

    /// The frames of the days kept, newest first; empty when none is.
    public func keptFrames() -> [[UInt8]] {
        frames()
    }

    /// The days kept, newest first; empty when none is.
    public func kept() -> [ApexDailyRecord] {
        frames().compactMap { ApexDailyRecord.decode(ApexResponseFrame($0)) }
    }

    /// The day the next heartbeat counts from: the top of the copy.
    public func active() -> ApexDailyRecord? {
        frames().first.flatMap { ApexDailyRecord.decode(ApexResponseFrame($0)) }
    }

    /// When the day kept was read, UTC milliseconds: the last reconciliation. Nil when none is kept.
    public func keptAtMs() -> Int? {
        store.snapshot(serial, .daily)?.readAtMs
    }

    /// How the basal and the temporary basal fields moved since the day kept, U, over `ms`.
    public struct Moved: Equatable {
        public let basalUnits: Double
        public let tbrUnits: Double
        public let ms: Int
    }

    /// The move of `today`, read at `atMs`, since the day kept. Nil when no day is kept, when today is another
    /// date, or when today fell below the day kept (the pump started the day over): the move is not known then.
    public func movedSinceKept(_ today: ApexDailyRecord, atMs: Int) -> Moved? {
        guard let kept = active() else { return nil }
        if today.dayClockSeconds != kept.dayClockSeconds || !ApexDailyRecord.holdsKept(today, kept) { return nil }
        guard let readAtMs = keptAtMs() else { return nil }
        return Moved(basalUnits: today.basalUnits - kept.basalUnits, tbrUnits: today.tbrUnits - kept.tbrUnits, ms: atMs - readAtMs)
    }

    /// `keep` at the end of a reconciliation that succeeded: today's day becomes the one the next heartbeat
    /// counts from. Not while a bolus of ours waits for its record: it is counted from the day kept already,
    /// and would be lost if the field that holds it became the new start.
    public func keepReconciled(_ answer: ApexJournalAnswer<ApexDailyRecord>, readAtMs: Int, closedToo: Bool = false) {
        if store.cells(serial).contains(where: { $0.open && $0.action != nil }) { return }
        keep(answer, readAtMs: readAtMs, closedToo: closedToo)
    }

    /// Lay `answer` over the copy, read at `readAtMs`, and drop the days older than the bolus cells. `closedToo`: the
    /// start, the closed days of the answer are taken too. The answer alone when the copy is empty, or its top
    /// day is not in the answer.
    public func keep(_ answer: ApexJournalAnswer<ApexDailyRecord>, readAtMs: Int, closedToo: Bool = false) {
        let fresh = answer.entries.map { $0.frame.raw }
        if fresh.isEmpty { return }
        let kept = frames()
        let top = kept.first.flatMap { ApexDailyRecord.decode(ApexResponseFrame($0)) }
        let at = top.flatMap { ApexDailyRecord.indexOfKept(answer.entries.map { $0.record }, $0) }
        let days: [[UInt8]]
        if let at {
            if closedToo {
                days = fresh + kept.dropFirst(max(fresh.count - at, 0))
            } else {
                days = Array(fresh.prefix(at + 1)) + kept.dropFirst(1)
            }
        } else {
            days = fresh
        }
        store.saveSnapshot(serial, .daily, Snapshot(frames: prune(days), readAtMs: readAtMs))
    }

    private func frames() -> [[UInt8]] {
        store.snapshot(serial, .daily)?.frames ?? []
    }

    /// `newestFirst` down to the last day of a date not older than the oldest record of the bolus
    /// cells with a date (a faulty cell may have none), and the days with no date right under it: one may be the
    /// start of that day, lost with the power, see `datesOf`. All of it when no record is kept.
    private func prune(_ newestFirst: [[UInt8]]) -> [[UInt8]] {
        let records = BolusCells(store, serial).keptFrames()?.compactMap { ApexBolusRecord.decode(ApexResponseFrame($0)) }
        guard let oldest = records?.last(where: { !$0.dateBroken }) else { return newestFirst }
        let oldestDay = floorDiv(oldest.clockSeconds, Self.secondsPerDay) * Self.secondsPerDay
        let days = newestFirst.map { ApexDailyRecord.decode(ApexResponseFrame($0)) }
        guard var last = days.lastIndex(where: { day in
            guard let day else { return false }
            return day.hasDate && day.dayClockSeconds >= oldestDay
        }) else { return Array(newestFirst.prefix(1)) }
        while last + 1 < days.count, let next = days[last + 1], !next.hasDate { last += 1 }
        return Array(newestFirst.prefix(last + 1))
    }

    private static let secondsPerDay = 86_400

    /// `newestFirst` without the copies. A day is a copy when the day right above it has the same
    /// date and holds it in every field. Every other day is a part of the day and counts: a day with
    /// no date, parts of one date that do not stand together, a day the one above does not hold.
    public static func counted(_ newestFirst: [ApexDailyRecord]) -> [ApexDailyRecord] {
        newestFirst.indices.filter { !isCopy(newestFirst, at: $0) }.map { newestFirst[$0] }
    }

    /// True when the day at `at` of `newestFirst` is a copy of the day right above it, see `counted`.
    public static func isCopy(_ newestFirst: [ApexDailyRecord], at: Int) -> Bool {
        guard at >= 1, at < newestFirst.count else { return false }
        let above = newestFirst[at - 1]
        let day = newestFirst[at]
        return day.hasDate && above.hasDate && above.dayClockSeconds == day.dayClockSeconds && ApexDailyRecord.holdsKept(above, day)
    }

    /// The bolus field of the day `dayClockSeconds` in `newestFirst`, U, its parts added and its copies left out;
    /// nil when no part has that date.
    public static func bolusOfDay(_ newestFirst: [ApexDailyRecord], dayClockSeconds: Int) -> Double? {
        let dates = datesOf(newestFirst)
        let parts = newestFirst.indices.filter { dates[$0] == dayClockSeconds && !isCopy(newestFirst, at: $0) }
        if parts.isEmpty { return nil }
        return ApexProtocol.onStep(parts.reduce(0.0) { $0 + newestFirst[$1].bolusUnits })
    }

    /// The pump's day, its start in pump clock seconds, of the moment `atMs` under the clock offset `offsetMs`.
    public static func dayOf(atMs: Int, offsetMs: Int) -> Int {
        floorDiv(floorDiv(atMs + offsetMs, 1000), secondsPerDay) * secondsPerDay
    }

    /// The date of each day of `newestFirst`. A day with no date is a day the pump started at midnight and lost
    /// with its power: the day after the first day with a date below it. The day above it is when the power came
    /// back, a day or more later. With no day with a date below, it has the date of the first one above; nil
    /// when there is none either.
    public static func datesOf(_ newestFirst: [ApexDailyRecord]) -> [Int?] {
        let dated: [Int?] = newestFirst.map { $0.hasDate ? $0.dayClockSeconds : nil }
        return newestFirst.indices.map { at -> Int? in
            if let own = dated[at] { return own }
            if let below = dated[(at + 1)...].first(where: { $0 != nil }), let date = below { return date + secondsPerDay }
            if let above = dated[..<at].last(where: { $0 != nil }), let date = above { return date }
            return nil
        }
    }
}

/// The daily totals the host app asks the pump for. They come from the driver's copy of the pump's daily
/// statistics, the one the last heartbeat reconciled: the pump is not read for them. The day under
/// way is given too, as it stood at that heartbeat; a later load gives it again under the same key.
public enum DailyTotals {

    /// One day of the pump: its boluses, and its basal with the temporary basals in it, U.
    public struct Day: Equatable {

        public let dayClockSeconds: Int
        public let bolusUnits: Double
        public let basalUnits: Double

        public init(dayClockSeconds: Int, bolusUnits: Double, basalUnits: Double) {
            self.dayClockSeconds = dayClockSeconds
            self.bolusUnits = bolusUnits
            self.basalUnits = basalUnits
        }

        public var totalUnits: Double { ApexProtocol.onStep(bolusUnits + basalUnits) }
    }

    /// One day with the moment its midnight stands at under the pump's clock offset.
    public struct Dated: Equatable {
        public let midnightMs: Int
        public let day: Day
    }

    /// The days kept for the pump `serial`, newest first, each with its moment. Empty when no day is kept
    /// yet: no heartbeat was reconciled.
    public static func kept(_ store: ApexStore, _ serial: String, nowMs: Int) -> [Dated] {
        let offsetMs = ApexClock.offsetMs(store, serial, phoneOffsetMs: ApexClock.phoneOffsetMs(nowMs))
        return days(StatisticsDays(store, serial).kept()).map {
            Dated(midnightMs: ApexClock.momentOf($0.dayClockSeconds, offsetMs), day: $0)
        }
    }

    /// The days of `newestFirst`, newest first, one for each date: the parts of a date are added and
    /// the copies left out, by the rules of `StatisticsDays.counted` and `StatisticsDays.datesOf`. A
    /// day whose date cannot be told is left out.
    public static func days(_ newestFirst: [ApexDailyRecord]) -> [Day] {
        let dates = StatisticsDays.datesOf(newestFirst)
        var order: [Int] = []
        var parts: [Int: [ApexDailyRecord]] = [:]
        for index in newestFirst.indices {
            guard let date = dates[index], !StatisticsDays.isCopy(newestFirst, at: index) else { continue }
            if parts[date] == nil { order.append(date) }
            parts[date, default: []].append(newestFirst[index])
        }
        return order.map { date -> Day in
            let dayParts = parts[date] ?? []
            return Day(
                dayClockSeconds: date,
                bolusUnits: ApexProtocol.onStep(dayParts.reduce(0.0) { $0 + $1.bolusUnits }),
                basalUnits: ApexProtocol.onStep(dayParts.reduce(0.0) { $0 + $1.basalUnits + $1.tbrUnits })
            )
        }.sorted { $0.dayClockSeconds > $1.dayClockSeconds }
    }
}
