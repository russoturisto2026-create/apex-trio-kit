import XCTest
@testable import ApexCore

private let two = JournalBench.two
private let benchNowMs = JournalBench.nowMs
private let capacity = BolusCells.capacity

private func at(_ minutesAfterTwo: Int, _ raw: Int) -> BolusCells.Answered {
    JournalBench.at(minutesAfterTwo, raw)
}

private func ten() -> [BolusCells.Answered] {
    JournalBench.ten()
}

/// The pump's bolus journal fails: it does not hold the driver's copy under its new records. The past: ten
/// records of 0.2 U, the newest a minute before two, reconciled at a quarter past two.
final class JournalFailureTests: XCTestCase {

    private var bench = JournalBench()

    /// Our bolus of the test: accepted sixteen minutes after two.
    private let acceptedAt = two * 1000 + 16 * 60_000

    /// The old records the pump gives back: of two days before, none of them in the copy.
    private let old = (0..<40).map { bolusRecord(two - 48 * 3600 - $0 * 300, 9, 9) }

    override func setUpWithError() throws {
        try startOver()
    }

    private func startOver() throws {
        bench = JournalBench()
        try bench.past(ten(), dayRaw: 80)
    }

    /// A heartbeat `minutes` after the past: the pump answers `journal`, `count` records, at every read.
    private func heartbeat(_ minutes: Int, _ journal: [BolusCells.Answered], dayRaw: Int, count: Int = capacity) throws -> Bool {
        bench.clearWritten()
        for _ in 0..<3 { bench.thenWhole(journal, recordCount: count) }
        defer { bench.dropQueued() }
        return try bench.settle(Array(journal.prefix(10)), dayRaw: dayRaw, nowMs: benchNowMs + minutes * 60_000, recordCount: count)
    }

    private func failures(_ bench: JournalBench) -> [HostWrite.JournalFailed] {
        bench.written.compactMap { write -> HostWrite.JournalFailed? in
            if case let .journalFailed(failed) = write { return failed }
            return nil
        }
    }

    private func assertFailed(
        _ ours: Double, _ journal: Double, _ statistics: Double?, match: Bool, file: StaticString = #filePath, line: UInt = #line
    ) {
        XCTAssertEqual(failures(bench).count, 1, file: file, line: line)
        guard let told = failures(bench).first else { return }
        XCTAssertEqual(told.oursUnits, ours, accuracy: 1e-9, file: file, line: line)
        XCTAssertEqual(told.journalUnits, journal, accuracy: 1e-9, file: file, line: line)
        XCTAssertEqual(told.statisticsUnits == nil, statistics == nil, file: file, line: line)
        if let given = told.statisticsUnits, let expected = statistics {
            XCTAssertEqual(given, expected, accuracy: 1e-9, file: file, line: line)
        }
        XCTAssertEqual(told.match, match, file: file, line: line)
        XCTAssertEqual(bench.written.contains(.openLoop), !match, file: file, line: line)
        XCTAssertTrue(bench.rows().isEmpty, file: file, line: line)
    }

    private func assertOneRow(_ units: Double, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(bench.rows().count, 1, file: file, line: line)
        XCTAssertEqual(bench.rows().first?.amountUnits ?? -1.0, units, accuracy: 1e-9, file: file, line: line)
        XCTAssertTrue(failures(bench).isEmpty, file: file, line: line)
    }

    func testTheJournalComesEmptyThenWithOurBolusOverOldRecordsTwoWarningsTheLoopGoesOnTheNextHeartbeatIsAPlainOne() throws {
        XCTAssertTrue(try heartbeat(5, [], dayRaw: 80, count: 0))
        assertFailed(0.0, 0.0, 0.0, match: true)

        XCTAssertTrue(try heartbeat(10, [], dayRaw: 80, count: 0))
        XCTAssertTrue(bench.written.isEmpty)

        bench.ours(benchNowMs + 12 * 60_000, units: 0.175, deliveredUnits: 0.175)
        let back = [at(27, 7)] + old
        XCTAssertTrue(try heartbeat(15, back, dayRaw: 87))
        assertFailed(0.175, 0.175, 0.175, match: true)
        XCTAssertTrue(bench.openCommands().isEmpty)

        XCTAssertTrue(try heartbeat(20, back, dayRaw: 87))
        XCTAssertTrue(bench.written.isEmpty)

        XCTAssertTrue(try heartbeat(25, [at(38, 8)] + back, dayRaw: 95))
        assertOneRow(0.2)
    }

    func testTheJournalStartsOverWithOurCancelledBolusAWarningTheRecordsAfterItArePlain() throws {
        bench.ours(acceptedAt, units: 0.75, deliveredUnits: 0.075)
        let cancelled = bolusRecord(two + 16 * 60, 30, 3)
        XCTAssertTrue(try heartbeat(5, [cancelled], dayRaw: 83, count: 1))
        assertFailed(0.075, 0.075, 0.075, match: true)

        bench.ours(acceptedAt + 5 * 60_000, units: 0.3, deliveredUnits: 0.3)
        XCTAssertTrue(try heartbeat(10, [at(21, 12), cancelled], dayRaw: 95, count: 2))
        assertOneRow(0.3)
    }

    func testOurBolusIsLostWithTheJournalTheLoopIsOpenedOnceOurBolusStaysAndWaits() throws {
        bench.ours(acceptedAt, units: 0.175, deliveredUnits: 0.175)
        XCTAssertTrue(try heartbeat(5, [], dayRaw: 87, count: 0))
        assertFailed(0.175, 0.0, 0.175, match: false)
        XCTAssertEqual(bench.openCommands().count, 1)

        XCTAssertTrue(try heartbeat(10, [], dayRaw: 87, count: 0))
        XCTAssertTrue(bench.written.isEmpty)
    }

    func testTheJournalComesBackWholeWithOurBolusOnTopSettledAsUsualOneRow() throws {
        bench.ours(acceptedAt, units: 0.175, deliveredUnits: 0.175)
        XCTAssertTrue(try heartbeat(5, [], dayRaw: 87, count: 0))
        XCTAssertTrue(try heartbeat(10, [at(16, 7)] + ten(), dayRaw: 87))
        assertOneRow(0.175)
        XCTAssertTrue(bench.openCommands().isEmpty)
    }

    func testAFailureAfterOneThatWasOverIsToldAgain() throws {
        XCTAssertTrue(try heartbeat(5, [], dayRaw: 80, count: 0))
        XCTAssertTrue(try heartbeat(10, ten(), dayRaw: 80))
        XCTAssertTrue(try heartbeat(15, [], dayRaw: 80, count: 0))
        assertFailed(0.0, 0.0, 0.0, match: true)
    }

    func testABolusOnThePumpIsLostWithItsRecordTheStatisticsShowItTheLoopIsOpened() throws {
        XCTAssertTrue(try heartbeat(5, old, dayRaw: 100))
        assertFailed(0.0, 0.0, 0.5, match: false)
    }

    func testTheStatisticsLostTheDayKeptTheyDoNotTellTheLoopIsOpened() throws {
        bench.ours(acceptedAt, units: 0.175, deliveredUnits: 0.175)
        XCTAssertTrue(try heartbeat(5, [at(16, 7)] + old, dayRaw: 7))
        assertFailed(0.175, 0.175, nil, match: false)
        XCTAssertTrue(bench.openCommands().isEmpty)
    }

    func testABolusOnThePumpIsLostAndTheJournalStaysEmptyTheAlarmIsNotReplacedByAWordThatAllIsWell() throws {
        XCTAssertTrue(try heartbeat(5, [], dayRaw: 100, count: 0))
        assertFailed(0.0, 0.0, 0.5, match: false)
        XCTAssertTrue(try heartbeat(10, [], dayRaw: 100, count: 0))
        XCTAssertTrue(bench.written.isEmpty)
        // One more bolus on the pump is lost: told.
        XCTAssertTrue(try heartbeat(15, [], dayRaw: 120, count: 0))
        assertFailed(0.0, 0.0, 0.5, match: false)
    }

    func testTheJournalStaysEmptyOverMidnightOfThePumpToldOnce() throws {
        XCTAssertTrue(try heartbeat(5, [], dayRaw: 80, count: 0))
        bench.clearWritten()
        for _ in 0..<3 { bench.thenWhole([], recordCount: 0) }
        let days = ApexJournalAnswer(
            [JournalBench.day(bolusRaw: 0, dayOfMonth: 4, index: 0), JournalBench.day(bolusRaw: 80, dayOfMonth: 3, index: 1)], recordCount: 2
        )
        XCTAssertTrue(try bench.settleWith([], days: days, nowMs: benchNowMs + 10 * 3_600_000))
        XCTAssertTrue(bench.written.isEmpty)
    }

    func testAJournalOfOneRecordGetsASecondOneOfTheSameMinuteAndDoseANewBolusNoFailure() throws {
        let fresh = JournalBench()
        fresh.thenWhole([at(5, 8)])
        fresh.history.newestBolus = benchNowMs
        XCTAssertTrue(try fresh.settle([at(5, 8)], dayRaw: 8))
        XCTAssertTrue(try fresh.settle([at(5, 8), at(5, 8)], dayRaw: 16, nowMs: benchNowMs + 60_000))
        XCTAssertEqual(fresh.rows().count, 1)
        XCTAssertEqual(try XCTUnwrap(fresh.rows().first).amountUnits, 0.2, accuracy: 1e-9)
        XCTAssertTrue(failures(fresh).isEmpty)
    }

    func testAnyRecordOfTheCopyLostOrChangedIsAFailure() throws {
        let past = ten()
        let withoutTheNewest = Array(past.dropFirst(1)) + old
        let withoutOneInside = Array(past.prefix(4)) + Array(past.dropFirst(5)) + old
        let changed = [past[0], bolusRecord(two - 2 * 60, 30, 30)] + Array(past.dropFirst(2))
        let swapped = [past[0], past[2], past[1]] + Array(past.dropFirst(3))
        for journal in [withoutTheNewest, withoutOneInside, changed, swapped] {
            try startOver()
            XCTAssertTrue(try heartbeat(5, journal, dayRaw: 80))
            assertFailed(0.0, 0.0, 0.0, match: true)
        }
    }

    func testAJournalNotFullLostItsOldestRecordAFailure() throws {
        let fresh = JournalBench()
        fresh.thenWhole(ten())
        XCTAssertTrue(try fresh.settle(ten(), dayRaw: 80))
        let nine = Array(ten().prefix(9))
        for _ in 0..<3 { fresh.thenWhole(nine) }
        XCTAssertTrue(try fresh.settle(nine, dayRaw: 80))
        XCTAssertEqual(failures(fresh).count, 1)
    }

    func testThePumpNamesAWrongCountOnceTheWholeJournalLaysOverTheCopyNothingToTell() throws {
        bench.thenWhole(ten(), recordCount: capacity)
        XCTAssertTrue(try bench.settle(ten(), dayRaw: 80, recordCount: 88))
        XCTAssertTrue(bench.written.isEmpty)
        XCTAssertEqual(bench.wholeReads, 1)
    }

    func testTheReadsDifferNothingIsSettledAndNothingIsToldTheNextHeartbeatReadsAgain() throws {
        bench.ours(acceptedAt, units: 0.175, deliveredUnits: 0.175)
        bench.thenWhole([], recordCount: 0)
        bench.thenWhole([], recordCount: 0)
        bench.thenWhole(old, recordCount: capacity)
        XCTAssertFalse(try bench.settle([], dayRaw: 87, recordCount: 0))
        XCTAssertTrue(bench.written.isEmpty)
        XCTAssertEqual(bench.openCommands().count, 1)
    }

    func testMoreBolusesThanTheJournalHoldsSinceTheLastReadNoneOfTheCopyIsLeftTheLoopIsOpened() throws {
        let all = stride(from: capacity, through: 1, by: -1).map { bolusRecord(two + 16 * 60 + 6 * $0, 4, 4) }
        XCTAssertTrue(try heartbeat(20, all, dayRaw: 80 + 4 * capacity))
        assertFailed(0.0, 0.1 * Double(capacity), 0.1 * Double(capacity), match: false)
    }

    func testCellsLostFromTheBaseThePumpsRecordsAboveTheOnesLeftAreNotTakenAsNew() throws {
        let cells = bench.store.cells(bench.serial).filter { $0.seq != nil }.sorted { ($0.seq ?? 0) < ($1.seq ?? 0) }
        bench.store.dropCells(bench.serial, cells.suffix(3).map { $0.id })
        XCTAssertTrue(try heartbeat(5, ten(), dayRaw: 80))
        assertFailed(0.0, 0.0, 0.0, match: true)
    }
}
