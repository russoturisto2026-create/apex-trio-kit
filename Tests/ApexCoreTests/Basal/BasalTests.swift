import XCTest
@testable import ApexCore

/// The period of the basal account, closed by the pump's day record.
final class BasalPeriodTests: XCTestCase {

    /// 2026-11-08 00:00 UTC as the day's key, and the day before.
    private let today = 1_793_836_800
    private var yesterday: Int { today - 86_400 }
    /// A heartbeat at 10:05:02 of that day, phone clock.
    private var tenOhFive: Int { today * 1000 + 10 * 3_600_000 + 5 * 60_000 + 2_000 }
    private let minute = 60_000

    private func day(_ basalRaw: Int, _ tbrRaw: Int, bolusRaw: Int = 40, key: Int? = nil) -> ApexDailyRecord {
        ApexDailyRecord(
            index: 0, bolusUnits: Double(bolusRaw) * 0.025, basalUnits: Double(basalRaw) * 0.025, tbrUnits: Double(tbrRaw) * 0.025,
            dayClockSeconds: key ?? today
        )
    }

    private func step(_ start: BasalPeriod.Mark, _ atMs: Int, _ days: ApexDailyRecord..., broken: Bool = false, maxRate: Double = 25.0) -> BasalPeriod.Step {
        BasalPeriod.step(start, atMs: atMs, now: Delivered(days: days, broken: broken), readAtMs: atMs + 6_000, maxRate: maxRate)
    }

    /// The units and the next day of a step that closes; a test fails when the step does not close.
    private func closed(_ step: BasalPeriod.Step, file: StaticString = #filePath, line: UInt = #line) -> (units: Double, next: ApexDailyRecord?) {
        if case let .close(units, next) = step { return (units, next) }
        XCTFail("the step does not close: \(step)", file: file, line: line)
        return (-1.0, nil)
    }

    func testTheMarkSurvivesTheStoreAsOneLine() throws {
        let mark = BasalPeriod.Mark(atMs: tenOhFive, day: day(400, 20, bolusRaw: 123))
        let back = try XCTUnwrap(BasalPeriod.Mark.decode(mark.encode()))
        XCTAssertEqual(back.atMs, tenOhFive)
        XCTAssertEqual(back.day.dayClockSeconds, today)
        XCTAssertEqual(back.day.basalUnits, 400 * 0.025, accuracy: 1e-9)
        XCTAssertEqual(back.day.tbrUnits, 20 * 0.025, accuracy: 1e-9)
        XCTAssertEqual(back.day.bolusUnits, 123 * 0.025, accuracy: 1e-9)
        XCTAssertNil(BasalPeriod.Mark.decode("1;2;3"))
        XCTAssertNil(BasalPeriod.Mark.decode(nil))
    }

    func testTheNextHeartbeatClosesThePeriodTheSameHeartbeatDoesNot() {
        let start = BasalPeriod.Mark(atMs: tenOhFive, day: day(400, 20))
        XCTAssertEqual(step(start, tenOhFive, day(400, 20)), .wait)
        let close = closed(step(start, tenOhFive + 5 * minute, day(403, 20)))
        XCTAssertEqual(close.units, 3 * 0.025, accuracy: 1e-9)
        XCTAssertNil(close.next)
    }

    /// The units of a step the pump cannot have delivered; nil for any other step.
    private func impossible(_ step: BasalPeriod.Step) -> Double? {
        if case let .impossible(units, _) = step { return units }
        return nil
    }

    /// A real log: the oldest day stood on top, and the next heartbeat found nine days above it.
    func testMoreThanThePumpCanDeliverIsNotBelieved() throws {
        let oldest = BasalPeriod.Mark(atMs: tenOhFive, day: day(0, 0, key: yesterday))
        let nine = step(oldest, tenOhFive + 2 * minute, day(2, 41), day(150, 1464, key: yesterday))
        XCTAssertEqual(try XCTUnwrap(impossible(nine)), 40.35, accuracy: 1e-9)
        let one = step(BasalPeriod.Mark(atMs: tenOhFive, day: day(0, 0)), tenOhFive + 2 * minute, day(2, 41))
        XCTAssertEqual(try XCTUnwrap(impossible(one)), 1.075, accuracy: 1e-9)
    }

    func testOnePortionInAShortPeriodIsThePumpsWayTwoAtALowMaxBasalAreNot() {
        let start = BasalPeriod.Mark(atMs: tenOhFive, day: day(400, 20))
        XCTAssertEqual(closed(step(start, tenOhFive + 2 * minute, day(400, 21), maxRate: 0.125)).units, 0.025, accuracy: 1e-9)
        XCTAssertNotNil(impossible(step(start, tenOhFive + 2 * minute, day(400, 22), maxRate: 0.125)))
    }

    func testTheMaxBasalItselfClosesWithWhatWentInBetweenTheMarkAndTheRead() {
        let start = BasalPeriod.Mark(atMs: tenOhFive, day: day(400, 20))
        // 25 U/h over 126 s is 0.875 U, 35 steps.
        XCTAssertEqual(closed(step(start, tenOhFive + 2 * minute, day(435, 20))).units, 35 * 0.025, accuracy: 1e-9)
    }

    func testABrokenDayRecordPostpones() {
        let start = BasalPeriod.Mark(atMs: tenOhFive, day: day(400, 20))
        XCTAssertEqual(step(start, tenOhFive + 5 * minute, day(403, 20), broken: true), .postpone(why: "days_broken"))
    }

    func testAcrossThePumpsMidnightThePeriodClosesByTheOldDayAndTheNextBeginsFromNothingInTheNewOne() throws {
        let start = BasalPeriod.Mark(atMs: tenOhFive, day: day(400, 20, key: yesterday))
        // The old day closed at 410 + 30 below the new one; the new day got 6 steps before the statistics were read.
        let close = closed(step(start, tenOhFive + 25 * minute, day(6, 0, bolusRaw: 0), day(410, 30, key: yesterday)))
        XCTAssertEqual(close.units, (10 + 10) * 0.025, accuracy: 1e-9)
        XCTAssertEqual(close.next, ApexDailyRecord(index: 0, bolusUnits: 0.0, basalUnits: 0.0, tbrUnits: 0.0, dayClockSeconds: today))
        // The next heartbeat counts the new day whole.
        let next = BasalPeriod.Mark(atMs: tenOhFive + 25 * minute, day: try XCTUnwrap(close.next))
        let after = closed(step(next, tenOhFive + 30 * minute, day(5, 6, bolusRaw: 0), day(410, 30, key: yesterday)))
        XCTAssertEqual(after.units, 11 * 0.025, accuracy: 1e-9)
    }

    func testTheHeartbeatAtMidnightAPortionOfTheNewDayReadAfterTheMarkGoesToTheNewPeriod() throws {
        // 4.65 U of temporary basal; the pump closes its day at 4.9, and one portion of 0.025 falls after midnight.
        let start = BasalPeriod.Mark(atMs: tenOhFive, day: day(129, 186, key: yesterday))
        let atMidnight = closed(step(start, tenOhFive + 5 * minute, day(0, 1, bolusRaw: 0), day(129, 196, key: yesterday)))
        XCTAssertEqual(atMidnight.units, 10 * 0.025, accuracy: 1e-9)
        let next = BasalPeriod.Mark(atMs: tenOhFive + 5 * minute, day: try XCTUnwrap(atMidnight.next))
        let atFive = closed(step(next, tenOhFive + 10 * minute, day(0, 5, bolusRaw: 0), day(129, 196, key: yesterday)))
        XCTAssertEqual(atFive.units, 5 * 0.025, accuracy: 1e-9)
        XCTAssertNil(atFive.next)
    }

    func testTheDayThePeriodBeganInIsGoneOrBeganOverThePeriodBeginsAnew() {
        let start = BasalPeriod.Mark(atMs: tenOhFive, day: day(400, 20))
        XCTAssertEqual(step(start, tenOhFive + 5 * minute, day(3, 0, key: today + 86_400)), .restart(why: "kept_day_gone"))
        // The same date, but less than the kept day held, and no day without a date under it: begun over.
        XCTAssertEqual(step(start, tenOhFive + 5 * minute, day(3, 0)), .restart(why: "kept_day_gone"))
    }

    func testThePowerWasLostTheKeptDayGoesOnInTheDayWithoutADateUnderTheNewOne() {
        let start = BasalPeriod.Mark(atMs: tenOhFive, day: day(400, 20))
        let close = closed(step(start, tenOhFive + 5 * minute, day(2, 0, bolusRaw: 0), day(401, 20, key: 0)))
        XCTAssertEqual(close.units, 3 * 0.025, accuracy: 1e-9)
        XCTAssertNil(close.next)
    }

    func testTheBasalOfThePeriodIsInWholeStepsOfThePump() {
        let start = BasalPeriod.Mark(atMs: tenOhFive, day: day(400, 20))
        let close = closed(step(start, tenOhFive + 5 * minute, day(407, 20)))
        XCTAssertEqual(close.units, 7 * 0.025, accuracy: 1e-9)
        XCTAssertEqual(close.units / 0.025, 7.0, accuracy: 1e-9)
    }

    func testTheStoredLineOfTheDayRecordKindIsReadAsBefore() throws {
        let back = try XCTUnwrap(BasalPeriod.Mark.decode("\(tenOhFive);\(today);40;400;20"))
        XCTAssertEqual(back.atMs, tenOhFive)
        XCTAssertEqual(back.day.dayClockSeconds, today)
        XCTAssertEqual(back.day.basalUnits, 400 * 0.025, accuracy: 1e-9)
        XCTAssertNil(BasalPeriod.Mark.decode("\(tenOhFive);X;40;400"))
        XCTAssertEqual(back.encode(), "\(tenOhFive);\(today);40;400;20")
    }

    func testALineOfAnotherShapeIsNoMark() {
        XCTAssertNil(BasalPeriod.Mark.decode("\(tenOhFive);C;493;20000"))
    }
}

/// The rows of a closed period: before the mark one row of the fact; after it only what the status
/// shows running, from the mark for the minutes it has left. Every other row is cut or taken out.
final class BasalPeriodRowsTests: XCTestCase {

    private typealias Row = BasalPeriodRows.Row
    private typealias Place = BasalPeriodRows.Place
    private typealias Op = BasalPeriodRows.Op

    private let minute = 60_000
    private let start = 1_793_873_100_000
    private var end: Int { start + 30 * minute }

    private func row(_ id: Int, _ startMs: Int, _ minutes: Int, _ rate: Double = 1.0, suspend: Bool = false) -> Row {
        Row(pumpId: id, startMs: startMs, durationMs: minutes * minute, rate: rate, isAbsolute: true, suspend: suspend)
    }

    private func factRow(_ units: Double, suspend: Bool = false) -> Op {
        .place(Place(pumpId: BasalPeriodRows.factId(startMs: start), startMs: start, durationMs: end - start, rate: units * 2.0, isAbsolute: true, suspend: suspend))
    }

    private func placed(_ id: Int, _ startMs: Int, _ durationMs: Int, _ rate: Double) -> Place {
        Place(pumpId: id, startMs: startMs, durationMs: durationMs, rate: rate, isAbsolute: true, suspend: false)
    }

    private func plan(_ rows: [Row], _ units: Double, _ running: BasalPeriodRows.Running? = nil) -> BasalPeriodRows.Plan {
        BasalPeriodRows.plan(rows: rows, startMs: start, endMs: end, units: units, running: running)
    }

    func testNoRowsAndNoneRunningTheFactRowAloneAtTheRateOfThePeriod() {
        let made = plan([], 0.275)
        XCTAssertEqual(made.ops, [factRow(0.275)])
        XCTAssertEqual(made.fact.pumpId, start + 1)
        XCTAssertNil(made.running)
    }

    func testARowBegunBeforeAndEndedInsideIsCutAtTheStart() {
        let made = plan([row(7, start - 10 * minute, 25, 2.0)], 0.5)
        XCTAssertEqual(made.ops, [.place(placed(7, start - 10 * minute, 10 * minute, 2.0)), factRow(0.5)])
    }

    func testARowBegunAndEndedInsideIsTakenOut() {
        XCTAssertEqual(plan([row(7, start + 5 * minute, 15)], 0.5).ops, [.remove(pumpId: 7), factRow(0.5)])
    }

    func testNoneRunsAtTheMarkARowRunningPastItIsTakenOut() {
        XCTAssertEqual(plan([row(7, start + 20 * minute, 30, 1.5)], 0.5).ops, [.remove(pumpId: 7), factRow(0.5)])
    }

    func testOneRunsItsRowBegunInsideThePeriodTakenOutANewRowFromTheMarkForTheMinutesTheStatusGives() {
        let made = plan([row(7, start + 20 * minute, 30, 1.5)], 0.5, BasalPeriodRows.Running(rate: 1.5, leftMs: 17 * minute))
        let after = placed(BasalPeriodRows.continuedId(endMs: end), end, 17 * minute, 1.5)
        XCTAssertEqual(made.ops, [.remove(pumpId: 7), factRow(0.5), .place(after)])
        XCTAssertEqual(made.running, after)
        XCTAssertEqual(after.pumpId, end + 2)
    }

    func testOneRunsItsRowBegunBeforeThePeriodCutAtTheStartANewRowFromTheMark() {
        let made = plan([row(7, start - 10 * minute, 60, 1.5)], 0.5, BasalPeriodRows.Running(rate: 1.5, leftMs: 20 * minute))
        let after = placed(BasalPeriodRows.continuedId(endMs: end), end, 20 * minute, 1.5)
        XCTAssertEqual(made.ops, [.place(placed(7, start - 10 * minute, 10 * minute, 1.5)), factRow(0.5), .place(after)])
    }

    func testTwoRowsPastTheMarkBothTakenOutAfterTheMarkOnlyTheRateOfTheStatus() {
        // An old row of ours still ran past the mark in the app; another's runs now as the status shows.
        let rows = [row(7, start + 2 * minute, 60, 0.0), row(9, start + 18 * minute, 30, 2.0)]
        let made = plan(rows, 0.5, BasalPeriodRows.Running(rate: 2.0, leftMs: 15 * minute))
        XCTAssertEqual(made.ops, [
            .remove(pumpId: 7), .remove(pumpId: 9), factRow(0.5),
            .place(placed(BasalPeriodRows.continuedId(endMs: end), end, 15 * minute, 2.0))
        ])
    }

    func testARowThatBeginsPastTheMarkIsTakenOut() {
        XCTAssertEqual(plan([row(7, end + 20_000, 30)], 0.5).ops, [.remove(pumpId: 7), factRow(0.5)])
    }

    func testRowsBeforeThePeriodAndThePeriodsOwnRowAreLeftAlone() {
        let rows = [row(1, start - 60 * minute, 30), row(BasalPeriodRows.factId(startMs: start), start, 30)]
        XCTAssertEqual(plan(rows, 0.5).ops, [factRow(0.5)])
    }

    func testAPeriodThePumpStoodSuspendedThroughIsASuspensionAPeriodWithADoseIsNot() {
        let suspended = plan([row(7, start - 5 * minute, 40, 0.0, suspend: true)], 0.0)
        XCTAssertTrue(suspended.fact.suspend)
        let dosed = plan([row(7, start - 5 * minute, 40, 0.0, suspend: true)], 0.025)
        XCTAssertFalse(dosed.fact.suspend)
        let mixed = plan([row(7, start - 5 * minute, 10, 0.0, suspend: true), row(8, start + 5 * minute, 10)], 0.0)
        XCTAssertFalse(mixed.fact.suspend)
    }

    func testAFiveMinutePeriodTheFactRateIsTheDoseTimesTwelve() {
        let made = BasalPeriodRows.plan(rows: [], startMs: start, endMs: start + 5 * minute, units: 0.05, running: nil)
        XCTAssertEqual(made.fact.rate, 0.6, accuracy: 1e-9)
    }
}

/// The temporary basal frames of the pump as the tests build them: Status V1 with a temporary
/// basal written over the fixture, and the last finished temporary basal (0x0B). Every stamp is a wall
/// clock of 2026-10-31; the pump's clock is taken to stand at UTC, so a stamp's key is its moment in seconds.
enum TbrFrames {

    /// The key of `hour`:`minute` on 2026-10-31, and its moment with the clock at UTC.
    static func key(_ hour: Int, _ minute: Int, _ second: Int = 0) -> Int {
        utcKey(2026, 10, 31, hour, minute, second)
    }

    static func ms(_ hour: Int, _ minute: Int, _ second: Int = 0) -> Int {
        key(hour, minute, second) * 1000
    }

    /// The Status V1 frame of the fixture, with a temporary basal of `rateRaw` steps for `minutes` written
    /// over it when one runs, and its clock set to the key `clock` when given.
    static func status(running: Bool, rateRaw: Int = 48, minutes: Int = 30, elapsed: Int = 0, clock: Int? = nil) -> ApexResponseFrame {
        var raw = hexToBytes(Frames.statusV1)
        let base = ApexResponseFrame.dataBaseOffset
        raw[base + ApexStatusV1.Offset.tbrActive] = running ? 1 : 0
        putU16(&raw, base + ApexStatusV1.Offset.tbrRate, rateRaw)
        putU16(&raw, base + ApexStatusV1.Offset.tbrDuration, minutes)
        putU16(&raw, base + ApexStatusV1.Offset.tbrElapsed, elapsed)
        raw[base + ApexStatusV1.Offset.tbrMode] = ApexProtocol.TbrPayload.modeAbsolute
        if let clock {
            for (index, byte) in ApexStatusV1.encodeClock(clock).enumerated() { raw[base + ApexStatusV1.Offset.clock + index] = byte }
        }
        return ApexResponseFrame(raw)
    }

    static func statusOf(_ frame: ApexResponseFrame) -> ApexStatusV1 {
        ApexStatusV1.decode(frame)!
    }

    /// The last finished temporary basal: started at `startHour`:`startMinute`, ended at `endHour`:`endMinute` with `result`.
    static func finished(
        _ startHour: Int, _ startMinute: Int, _ endHour: Int, _ endMinute: Int,
        result: Int = ApexFinishedTbr.Offset.resultCancelledOnPump, rateRaw: Int = 48, quarters: Int = 2, startSecond: Int = 0
    ) -> ApexResponseFrame {
        var raw = [UInt8](repeating: 0, count: ApexFinishedTbr.frameSize)
        raw[0] = ApexResponseFrame.marker
        raw[ApexResponseFrame.lengthOffset] = UInt8(raw.count - 2)
        raw[ApexResponseFrame.frameIdOffset] = ApexProtocol.modeHistory
        raw[ApexResponseFrame.objectOffset] = ApexProtocol.ReadOpcode.tbrFinished
        let base = ApexResponseFrame.dataBaseOffset
        raw[base + ApexFinishedTbr.Offset.result] = UInt8(result)
        putClock(&raw, base + ApexFinishedTbr.Offset.startClock, startHour, startMinute, startSecond)
        putClock(&raw, base + ApexFinishedTbr.Offset.startClockRepeat, startHour, startMinute, startSecond)
        raw[base + ApexFinishedTbr.Offset.mode] = ApexProtocol.TbrPayload.modeAbsolute
        putU16(&raw, base + ApexFinishedTbr.Offset.duration, quarters)
        putU16(&raw, base + ApexFinishedTbr.Offset.rate, rateRaw)
        putClock(&raw, base + ApexFinishedTbr.Offset.endClock, endHour, endMinute, 0)
        return ApexResponseFrame(raw)
    }

    private static func putClock(_ raw: inout [UInt8], _ at: Int, _ hour: Int, _ minute: Int, _ second: Int) {
        raw[at] = 26; raw[at + 1] = 10; raw[at + 2] = 31
        raw[at + 3] = UInt8(hour); raw[at + 4] = UInt8(minute); raw[at + 5] = UInt8(second)
    }

    private static func putU16(_ raw: inout [UInt8], _ at: Int, _ value: Int) {
        raw[at] = UInt8(value & 0xFF)
        raw[at + 1] = UInt8((value >> 8) & 0xFF)
    }
}

private func key(_ hour: Int, _ minute: Int, _ second: Int = 0) -> Int {
    TbrFrames.key(hour, minute, second)
}

private func ms(_ hour: Int, _ minute: Int, _ second: Int = 0) -> Int {
    TbrFrames.ms(hour, minute, second)
}

/// The status of the last reconciliation held against the status now: the last finished one is read only when something may have happened.
final class TbrGateTests: XCTestCase {

    private func running(_ rateRaw: Int, _ minutes: Int, elapsed: Int, clock: Int) -> ApexStatusV1 {
        TbrFrames.statusOf(TbrFrames.status(running: true, rateRaw: rateRaw, minutes: minutes, elapsed: elapsed, clock: clock))
    }

    private func none(_ clock: Int) -> ApexStatusV1 {
        TbrFrames.statusOf(TbrFrames.status(running: false, clock: clock))
    }

    /// Five minutes of the statistics: the basal field moved by the schedule less `shortSteps` steps, the temporary basal field by `tbrUnits`.
    private func fiveMinutes(shortSteps: Int, tbrUnits: Double = 0.0) -> StatisticsDays.Moved {
        let due = none(key(9, 15)).scheduledBasalRate * 5 / 60.0
        return StatisticsDays.Moved(basalUnits: due - Double(shortSteps) * ApexProtocol.doseScale, tbrUnits: tbrUnits, ms: 5 * 60_000)
    }

    func testLevel1TheSameTemporaryBasalRunsItsMinutesGoneHaveGrownNothingIsRead() {
        let decision = TbrGate.decide(last: running(80, 60, elapsed: 3, clock: key(9, 15, 40)), now: running(80, 60, elapsed: 8, clock: key(9, 20, 40)))
        XCTAssertFalse(decision.read)
    }

    func testLevel1TheStartWorkedOutOneMinuteApartIsTheSameStart() {
        XCTAssertFalse(TbrGate.decide(last: running(80, 60, elapsed: 3, clock: key(9, 15, 40)), now: running(80, 60, elapsed: 7, clock: key(9, 20, 5))).read)
    }

    func testLevel2bAnotherRateAnotherLengthOrAnotherStartItIsRead() {
        let before = running(80, 60, elapsed: 3, clock: key(9, 15, 40))
        XCTAssertTrue(TbrGate.decide(last: before, now: running(60, 60, elapsed: 8, clock: key(9, 20, 40))).read)
        XCTAssertTrue(TbrGate.decide(last: before, now: running(80, 30, elapsed: 8, clock: key(9, 20, 40))).read)
        XCTAssertTrue(TbrGate.decide(last: before, now: running(80, 60, elapsed: 2, clock: key(9, 20, 40))).read)
        XCTAssertTrue(TbrGate.decide(last: before, now: none(key(9, 20))).read)
        XCTAssertTrue(TbrGate.decide(last: none(key(9, 15)), now: running(80, 60, elapsed: 2, clock: key(9, 20, 40))).read)
    }

    func testLevel2aNoneBeforeAndNoneNowTheStatisticsNotKnownItIsRead() {
        XCTAssertTrue(TbrGate.decide(last: none(key(9, 15)), now: none(key(9, 20))).read)
    }

    func testLevel2aNoneBeforeAndNoneNowTheStatisticsShowNoneBetweenNothingIsRead() {
        XCTAssertFalse(TbrGate.decide(last: none(key(9, 15)), now: none(key(9, 20)), days: fiveMinutes(shortSteps: 0)).read)
        // The basal comes in portions: two steps behind the schedule is the portions, not a stop.
        XCTAssertFalse(TbrGate.decide(last: none(key(9, 15)), now: none(key(9, 20)), days: fiveMinutes(shortSteps: 2)).read)
    }

    func testLevel2aTheTemporaryBasalFieldMovedOrTheBasalFieldStoppedOneRanBetweenItIsRead() {
        XCTAssertTrue(TbrGate.decide(last: none(key(9, 15)), now: none(key(9, 20)), days: fiveMinutes(shortSteps: 0, tbrUnits: 0.025)).read)
        XCTAssertTrue(TbrGate.decide(last: none(key(9, 15)), now: none(key(9, 20)), days: fiveMinutes(shortSteps: 3)).read)
    }

    func testTheFirstReconciliationNothingToHoldAgainstNothingIsRead() {
        XCTAssertFalse(TbrGate.decide(last: nil, now: running(80, 60, elapsed: 3, clock: key(9, 15, 40))).read)
    }

    func testTheStartIsTheMinuteOfTheStatusClockLessTheMinutesGone() throws {
        let running3 = try XCTUnwrap(TbrFacts.runningOf(running(80, 60, elapsed: 3, clock: key(9, 15, 40))))
        XCTAssertEqual(running3.startClockSeconds, key(9, 12))
        XCTAssertEqual(running3.rate, 2.0, accuracy: 1e-9)
        XCTAssertEqual(running3.durationMinutes, 60)
        XCTAssertEqual(TbrFacts.runningOf(running(80, 60, elapsed: 0, clock: key(9, 15, 47)))?.startClockSeconds, key(9, 15))
        XCTAssertNil(TbrFacts.runningOf(none(key(9, 15))))
    }
}

/// The status of the last reconciliation held against the status now. Our rows stand at the moments
/// of our orders; a point the pump gives only by its minute, or only by the status, goes in the middle
/// of the span nothing is known of, and several share it evenly.
final class TbrReconciliationTests: XCTestCase {

    private let store = MemoryStore()
    private let serial = "12345678"
    private let carrier = CollectingCarrier()
    private let log = CollectingLog()
    private lazy var journal = TbrReconciliation(log, store, carrier, ApexTrace(log, TestPreferences(), TestTime()))

    private var written: [HostWrite] { carrier.written }

    private func running(_ rateRaw: Int, _ minutes: Int, elapsed: Int, clock: Int) -> ApexResponseFrame {
        TbrFrames.status(running: true, rateRaw: rateRaw, minutes: minutes, elapsed: elapsed, clock: clock)
    }

    private func none(_ clock: Int) -> ApexResponseFrame {
        TbrFrames.status(running: false, clock: clock)
    }

    private func card(_ frame: ApexResponseFrame, _ atMs: Int) -> ApexPumpState.StatusCard {
        ApexPumpState.StatusCard(status: TbrFrames.statusOf(frame), raw: frame.raw, readAtMs: atMs, settings: nil)
    }

    /// A reconciliation: the status `frame` read at `atMs`, the last finished one `end` read when the gate says so.
    private func reconcile(_ frame: ApexResponseFrame, _ atMs: Int, _ end: ApexResponseFrame?, boundMs: Int) {
        let gate = TbrGate.decide(last: journal.last(serial)?.status, now: TbrFrames.statusOf(frame))
        var facts: TbrFacts?
        if gate.read {
            facts = TbrFacts(end: end.flatMap { ApexFinishedTbr.decode($0) }.map { TbrFacts.endOf($0) }, endAsked: true)
        }
        journal.settle(serial, card(frame, atMs), facts: facts, offsetMs: 0, boundMs: boundMs)
    }

    /// A heartbeat at `atMs`: it knows the pump up to the start of its minute.
    private func heartbeat(_ frame: ApexResponseFrame, _ atMs: Int, _ end: ApexResponseFrame? = nil) {
        reconcile(frame, atMs, end, boundMs: ApexClock.minuteStart(atMs))
    }

    /// The read before our command at `atMs`: the minute is not over.
    private func beforeCommand(_ frame: ApexResponseFrame, _ atMs: Int, _ end: ApexResponseFrame? = nil) {
        reconcile(frame, atMs, end, boundMs: atMs)
    }

    /// Our command done: the status `frame` read after it at `atMs`. The row itself is the command's, not the journal's.
    private func ordered(_ frame: ApexResponseFrame, _ atMs: Int) {
        journal.ordered(serial, card(frame, atMs))
    }

    private func stop(_ atMs: Int) -> HostWrite {
        .stopTbr(HostWrite.StopTbr(endMs: atMs))
    }

    private func row(_ stampMs: Int, _ startMs: Int, _ rate: Double, _ lengthMs: Int) -> HostWrite {
        .tbr(HostWrite.Tbr(pumpId: stampMs, startMs: startMs, rate: rate, isAbsolute: true, durationMs: lengthMs, type: HostWrite.normal))
    }

    /// Ours: 1.5 U/h for 30 min ordered at 9:00:12, the status after it read at 9:00:14.
    private func ours() {
        ordered(running(60, 30, elapsed: 0, clock: key(9, 0, 14)), ms(9, 0, 14))
    }

    private let cancelledByCommand = ApexFinishedTbr.Offset.resultCancelledByCommand
    private let completed = ApexFinishedTbr.Offset.resultCompleted

    func testTheFirstReconciliationWithATemporaryBasalRunningItsRowFromTheMiddleOfItsStartMinute() {
        heartbeat(running(80, 60, elapsed: 3, clock: key(9, 15, 0)), ms(9, 15, 0))
        XCTAssertEqual(written, [row(ms(9, 12), ms(9, 12, 30), 2.0, 60 * 60_000)])
        XCTAssertEqual(journal.last(serial)?.atMs, ms(9, 15))
    }

    func testLevel1TheSameOneRunsAtTheNextHeartbeatNothingIsWritten() {
        ours()
        heartbeat(running(60, 30, elapsed: 5, clock: key(9, 5, 0)), ms(9, 5))
        XCTAssertTrue(written.isEmpty)
    }

    func testOursCancelledOnThePumpItsRowEndsInTheMiddleOfTheMinuteTheLastFinishedOneGives() {
        ours()
        heartbeat(none(key(9, 20)), ms(9, 20), TbrFrames.finished(9, 0, 9, 17, rateRaw: 60))
        XCTAssertEqual(written, [stop(ms(9, 17, 30))])
    }

    func testOursRanItsLengthItsRowEndsByItselfNothingIsWritten() {
        ours()
        heartbeat(none(key(9, 35)), ms(9, 35), TbrFrames.finished(9, 0, 9, 30, result: completed, rateRaw: 60))
        XCTAssertTrue(written.isEmpty)
    }

    func testAnothersReplacedOursOurEndAndItsStartAreOnePointInTheMiddleOfItsMinute() {
        ours()
        let oursEnd = TbrFrames.finished(9, 0, 9, 3, result: cancelledByCommand, rateRaw: 60)
        heartbeat(running(80, 30, elapsed: 2, clock: key(9, 5, 0)), ms(9, 5), oursEnd)
        XCTAssertEqual(written, [stop(ms(9, 3, 30)), row(ms(9, 3), ms(9, 3, 30), 2.0, 30 * 60_000)])
    }

    func testAnothersInTheMinuteOfOurOrderOnePointInTheMiddleFromTheStatusAfterOurOrderToTheEndOfTheMinute() {
        ours()
        let oursEnd = TbrFrames.finished(9, 0, 9, 0, result: cancelledByCommand, rateRaw: 60)
        heartbeat(running(80, 30, elapsed: 5, clock: key(9, 5, 0)), ms(9, 5), oursEnd)
        XCTAssertEqual(written, [stop(ms(9, 0, 37)), row(ms(9, 0), ms(9, 0, 37), 2.0, 30 * 60_000)])
    }

    func testAnothersBeganAndEndedWhileOursRanNoneRunsNowOursEndsWhereItBeganItsRow() {
        ours()
        heartbeat(none(key(9, 10)), ms(9, 10), TbrFrames.finished(9, 7, 9, 8, rateRaw: 80, quarters: 1))
        XCTAssertEqual(written, [stop(ms(9, 7, 30)), row(ms(9, 7), ms(9, 7, 30), 2.0, 60_000)])
    }

    func testNoneBeforeAndNoneNowAnothersThatPassedBetweenGetsItsRowOnce() {
        heartbeat(none(key(9, 5)), ms(9, 5))
        let keypad = TbrFrames.finished(9, 7, 9, 8, rateRaw: 80, quarters: 1)
        heartbeat(none(key(9, 10)), ms(9, 10), keypad)
        XCTAssertEqual(written, [row(ms(9, 7), ms(9, 7, 30), 2.0, 60_000)])
        // The next heartbeat finds the same record: it ended before the last reconciliation, nothing more.
        heartbeat(none(key(9, 15)), ms(9, 15), keypad)
        XCTAssertEqual(written.count, 1)
    }

    func testNoneBeforeAndNoneNowAnOldRecordNothing() {
        heartbeat(none(key(9, 5)), ms(9, 5))
        heartbeat(none(key(9, 10)), ms(9, 10), TbrFrames.finished(9, 0, 9, 2, rateRaw: 80, quarters: 1))
        XCTAssertTrue(written.isEmpty)
    }

    func testAnothersSetAndCancelledInOneMinuteTwoPointsShareTheMinuteItsRowIsAThirdOfIt() {
        heartbeat(none(key(9, 5)), ms(9, 5))
        heartbeat(none(key(9, 10)), ms(9, 10), TbrFrames.finished(9, 7, 9, 7, rateRaw: 80, quarters: 1))
        XCTAssertEqual(written, [row(ms(9, 7), ms(9, 7, 20), 2.0, 20_000)])
    }

    func testAnothersThatRanItsWholeLengthBetweenTwoReconciliationsItsRowHasItsLength() {
        heartbeat(none(key(9, 0)), ms(9, 0))
        heartbeat(none(key(9, 20)), ms(9, 20), TbrFrames.finished(9, 2, 9, 17, result: completed, rateRaw: 80, quarters: 1))
        XCTAssertEqual(written, [row(ms(9, 2), ms(9, 2, 30), 2.0, 15 * 60_000)])
    }

    func testOurCancelInTheMinuteOfOurOrderItsRecordIsNotTakenForAnothers() {
        ordered(running(60, 30, elapsed: 0, clock: key(9, 18, 7)), ms(9, 18, 7))
        ordered(none(key(9, 18, 42)), ms(9, 18, 42))
        heartbeat(none(key(9, 21)), ms(9, 21), TbrFrames.finished(9, 18, 9, 18, result: cancelledByCommand, rateRaw: 60))
        XCTAssertTrue(written.isEmpty)
    }

    func testNothingTellsHowOursEndedTheMiddleOfTheSpanFromTheLastReconciliationToTheStartOfTheHeartbeatsMinute() {
        ours()
        heartbeat(running(60, 30, elapsed: 15, clock: key(9, 15)), ms(9, 15))
        heartbeat(none(key(9, 20)), ms(9, 20), TbrFrames.finished(8, 0, 8, 30, rateRaw: 60))
        XCTAssertEqual(written, [stop(ms(9, 17, 30))])
    }

    func testNothingTellsHowOursEndedItsLengthIsOverItRanOut() {
        ours()
        heartbeat(none(key(9, 30)), ms(9, 30))
        XCTAssertTrue(written.isEmpty)
    }

    func testBeforeOurCommandOursCancelledOnThePumpInThisMinuteEndsInTheMiddleFromTheMinutesStartToTheRead() {
        ours()
        beforeCommand(none(key(9, 3, 20)), ms(9, 3, 20), TbrFrames.finished(9, 0, 9, 3, rateRaw: 60))
        XCTAssertEqual(written, [stop(ms(9, 3, 10))])
    }

    func testBeforeOurCommandAnothersBegunAndOverSinceTheHeartbeatGetsItsRowItsEndBeforeTheRead() {
        heartbeat(none(key(9, 15)), ms(9, 15))
        let keypad = TbrFrames.finished(9, 16, 9, 18, rateRaw: 80, quarters: 1)
        beforeCommand(none(key(9, 18, 20)), ms(9, 18, 20), keypad)
        XCTAssertEqual(written, [row(ms(9, 16), ms(9, 16, 30), 2.0, 100_000)])
        heartbeat(none(key(9, 20)), ms(9, 20), keypad)
        XCTAssertEqual(written.count, 1)
    }

    func testWithoutTheLastFinishedOneOursEndsWhereTheNextOneBegan() {
        ours()
        journal.settle(
            serial, card(running(80, 30, elapsed: 2, clock: key(9, 5, 0)), ms(9, 5)), facts: TbrFacts(end: nil, endAsked: false),
            offsetMs: 0, boundMs: ms(9, 5)
        )
        XCTAssertEqual(written, [stop(ms(9, 3, 30)), row(ms(9, 3), ms(9, 3, 30), 2.0, 30 * 60_000)])
    }

    func testBeforeOurCancelTheLastFinishedOneIsNotReadAnothersThatReplacedOursGetsItsRowByTheStatusOnce() {
        ours()
        // Another's 2 U/h began at 9:03; the read before our cancel at 9:05 has no 0x0B.
        journal.settle(
            serial, card(running(80, 30, elapsed: 2, clock: key(9, 5, 0)), ms(9, 5)), facts: TbrFacts(end: nil, endAsked: false),
            offsetMs: 0, boundMs: ms(9, 5)
        )
        // Our cancel cut it at 9:05:02 (the row of the command), the status after it is the last reconciliation.
        ordered(none(key(9, 5, 4)), ms(9, 5, 4))
        heartbeat(none(key(9, 10)), ms(9, 10), TbrFrames.finished(9, 3, 9, 5, result: cancelledByCommand, rateRaw: 80))
        XCTAssertEqual(written, [stop(ms(9, 3, 30)), row(ms(9, 3), ms(9, 3, 30), 2.0, 30 * 60_000)])
    }

    func testTheMomentOfTheLastReconciliationNeverGoesBackAHeartbeatQueuedBehindOurCommand() {
        ordered(running(60, 30, elapsed: 0, clock: key(9, 21, 2)), ms(9, 21, 2))
        heartbeat(running(60, 30, elapsed: 0, clock: key(9, 21, 4)), ms(9, 21, 4))
        XCTAssertEqual(journal.last(serial)?.atMs, ms(9, 21, 2))
        XCTAssertTrue(written.isEmpty)
    }

    func testAnothersBeganTheMinuteAfterOursAndWasCancelledInItOursEndsWhereItBeganItGetsItsRow() {
        // The record is not ours, its rate and length are another's.
        ordered(running(0, 30, elapsed: 0, clock: key(9, 20, 34)), ms(9, 20, 34))
        heartbeat(none(key(9, 25)), ms(9, 25), TbrFrames.finished(9, 21, 9, 21, result: cancelledByCommand, rateRaw: 80, quarters: 1))
        XCTAssertEqual(written, [stop(ms(9, 21, 20)), row(ms(9, 21), ms(9, 21, 20), 2.0, 20_000)])
    }

    func testAnothersBeganInTheSameMinuteAsOursOursEndsWhereItBeganItGetsItsRowToItsEnd() {
        // The same start minute, another rate and length.
        ordered(running(0, 120, elapsed: 0, clock: key(9, 30, 10)), ms(9, 30, 10))
        heartbeat(none(key(9, 35)), ms(9, 35), TbrFrames.finished(9, 30, 9, 32, result: cancelledByCommand, rateRaw: 80, quarters: 1))
        XCTAssertEqual(written, [stop(ms(9, 30, 35)), row(ms(9, 30), ms(9, 30, 35), 2.0, 115_000)])
    }

    func testOursWithItsStartSomeSecondsIntoTheMinuteAfterAClockWriteTheRecordIsOurs() {
        ordered(running(0, 120, elapsed: 0, clock: key(9, 25, 12)), ms(9, 25, 21))
        let end = TbrFrames.finished(9, 25, 9, 31, result: cancelledByCommand, rateRaw: 0, quarters: 8, startSecond: 12)
        heartbeat(none(key(9, 35)), ms(9, 35), end)
        XCTAssertEqual(written, [stop(ms(9, 31, 30))])
    }
}

/// The phone moves from zone +8 to zone +9 at noon; records stamped by the pump before the clock write keep the old offset.
final class ApexClockTests: XCTestCase {

    private let store = MemoryStore()
    private let serial = "12345678"
    private lazy var journal = BolusCells(store, serial)
    private let plus8 = 8 * 3_600_000
    private let plus9 = 9 * 3_600_000
    /// 2026-10-20 00:00 UTC.
    private let dayUtcMs = 1_792_540_800_000

    /// A bolus record frame whose stamp reads `hour`:`minute` on the pump's wall clock, with a dose so that records differ.
    private func record(_ hour: Int, _ minute: Int, _ dose: Int) -> BolusCells.Answered {
        bolusRecord(wallMs(hour, minute) / 1000, dose, dose)
    }

    private func wallMs(_ hour: Int, _ minute: Int) -> Int {
        dayUtcMs + hour * 3_600_000 + minute * 60_000
    }

    /// The moment a record stamped `hour`:`minute` (seconds byte 59) stands for under `offsetMs`.
    private func recordMs(_ hour: Int, _ minute: Int, _ offsetMs: Int) -> Int {
        wallMs(hour, minute) + 59_000 - offsetMs
    }

    private func written(_ offsetMs: Int, _ atMs: Int, _ reason: String, _ bolusCount: Int) {
        ApexClock.clockWritten(store, serial, offsetMs: offsetMs, atMs: atMs, reason: reason, bolusCount: bolusCount)
    }

    private func moment(_ stampMs: Int, _ currentOffsetMs: Int, _ nowMs: Int) -> Int {
        ApexClock.momentOfStamp(store, serial, clockSeconds: stampMs / 1000, currentOffsetMs: currentOffsetMs, nowMs: nowMs)
    }

    func testARecordStampedBeforeTheClockWriteKeepsTheOffsetOfItsTime() throws {
        // Before noon, zone +8: the clock written at link up, then the first read, one record stamped 11:30 on the pump.
        written(plus8, wallMs(8, 0) - plus8, "link up", 0)
        let first = journal.restart([record(11, 30, 20)], offsetMs: plus8, nowMs: wallMs(11, 30) - plus8)
        XCTAssertEqual(first.records.map { $0.atMs }, [recordMs(11, 30, plus8)])
        // The phone moves to +9. The pump still stands in +8 and stamps a bolus 12:02. The tick that will write
        // the clock reads the journal first, still under +8, and then writes the clock with the journal counted at two.
        let read = try XCTUnwrap(journal.take([record(12, 2, 25), record(11, 30, 20)], recordCount: 2, offsetMs: plus8, nowMs: wallMs(13, 3) - plus9))
        XCTAssertEqual(read.records.map { $0.atMs }, [recordMs(12, 2, plus8)])
        written(plus9, wallMs(13, 3) - plus9, "phone time changed", 2)
        // The next read, under +9: a 13:10 record (number 3, after the write); the record before it (number 2) keeps +8.
        let next = try XCTUnwrap(journal.take(
            [record(13, 10, 30), record(12, 2, 25), record(11, 30, 20)], recordCount: 3, offsetMs: plus9, nowMs: wallMs(13, 12) - plus9
        ))
        XCTAssertEqual(next.records.map { $0.seq }, [3])
        XCTAssertEqual(next.records.map { $0.atMs }, [recordMs(13, 10, plus9)])
        XCTAssertEqual(next.previousTopAtMs, recordMs(12, 2, plus8))
    }

    func testAStampWithoutANumberIsPlacedInTheSpanOfTheClockLogItFallsIn() {
        written(plus8, wallMs(8, 0) - plus8, "link up", 0)
        written(plus9, wallMs(13, 3) - plus9, "phone time changed", 1)
        let now = wallMs(14, 0) - plus9
        // A stamp 12:00 fits the +8 span and not the +9 span.
        XCTAssertEqual(moment(wallMs(12, 0), plus9, now), wallMs(12, 0) - plus8)
        // A stamp 13:10 fits the +9 span.
        XCTAssertEqual(moment(wallMs(13, 10), plus9, now), wallMs(13, 10) - plus9)
        // A stamp before the log takes the current offset.
        XCTAssertEqual(moment(wallMs(7, 0), plus9, now), wallMs(7, 0) - plus9)
    }

    func testAStampInTheMinuteOfTheWriteAfterItBelongsToTheNewSpan() {
        written(plus8, wallMs(8, 0) - plus8, "link up", 0)
        // The clock is written at 13:03:40 in +9; a temporary basal started 13:03:50 is stamped 13:03:00.
        written(plus9, wallMs(13, 3) + 40_000 - plus9, "phone time changed", 1)
        let now = wallMs(14, 0) - plus9
        XCTAssertEqual(moment(wallMs(13, 3), plus9, now), wallMs(13, 3) - plus9)
        // A stamp of the old clock in the minute of the write, before it, is still the old span.
        XCTAssertEqual(moment(wallMs(12, 3), plus9, now), wallMs(12, 3) - plus8)
    }

    func testAfterTheZoneMovedBackAnOldStampAheadOfNowInTheNewOffsetBelongsToTheSpanBefore() {
        written(plus8, wallMs(2, 0) - plus8, "link up", 0)
        // At 07:20 in +8 the clock goes back from +9; a temporary basal started 08:18 in +9 is read at 07:25.
        written(plus9, wallMs(3, 50) - plus9, "phone time changed", 1)
        written(plus8, wallMs(7, 20) - plus8, "phone time changed", 2)
        let now = wallMs(7, 25) - plus8
        XCTAssertEqual(moment(wallMs(8, 18), plus8, now), wallMs(8, 18) - plus9)
        // A stamp of the new clock before now stays in the new span.
        XCTAssertEqual(moment(wallMs(7, 22), plus8, now), wallMs(7, 22) - plus8)
    }
}
