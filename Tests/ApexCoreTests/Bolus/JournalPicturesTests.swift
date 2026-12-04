import XCTest
@testable import ApexCore

private let two = JournalBench.two
private let benchNowMs = JournalBench.nowMs

private func ten(minutesBeforeTwo: Int = 1, raw: Int = 8) -> [BolusCells.Answered] {
    JournalBench.ten(minutesBeforeTwo: minutesBeforeTwo, raw: raw)
}

private func at(_ minutesAfterTwo: Int, _ raw: Int) -> BolusCells.Answered {
    JournalBench.at(minutesAfterTwo, raw)
}

private func rounded(_ units: [Double]) -> [Double] {
    units.map { ($0 * 1000).rounded() / 1000 }
}

private func sum(_ rows: [HostWrite.Bolus]) -> Double {
    rows.reduce(0.0) { $0 + $1.amountUnits }
}

/// Whole journal pictures through the real bolus journal: how many records moved, an answer that
/// does not lay over the cells, a journal the pump starts over: it is read whole. Each test is one answer
/// of the pump after the past of ten records of 0.2 U, the newest a minute before two.
final class JournalPicturesTests: XCTestCase {

    private let bench = JournalBench()
    private let acceptedAt = two * 1000 + 5_000

    override func setUpWithError() throws {
        try bench.past(ten(), dayRaw: 200)
    }

    func testPlainOneNewRecordOfOurBolusOurRow() throws {
        bench.ours(acceptedAt, units: 0.5, deliveredUnits: 0.5)
        XCTAssertTrue(try bench.settle([at(0, 20)] + ten().prefix(9), dayRaw: 220))
        XCTAssertEqual(bench.rows().count, 1)
        let row = try XCTUnwrap(bench.rows().first)
        XCTAssertEqual(row.amountUnits, 0.5, accuracy: 1e-9)
        XCTAssertEqual(row.type, "SMB")
        XCTAssertTrue(bench.notices().isEmpty)
        XCTAssertTrue(bench.openCommands().isEmpty)
    }

    func testOurBolusOrderedOneStepBelowTheRecordPairsTheRecordTheRowIsTheRecord() throws {
        bench.ours(acceptedAt, units: 2.025, deliveredUnits: 2.05, type: "NORMAL")
        XCTAssertTrue(try bench.settle([bolusRecord(two, 82, 82)] + ten().prefix(9), dayRaw: 282))
        XCTAssertEqual(bench.rows().count, 1)
        let row = try XCTUnwrap(bench.rows().first)
        XCTAssertEqual(row.amountUnits, 2.05, accuracy: 1e-9)
        XCTAssertEqual(row.type, "NORMAL")
        XCTAssertTrue(bench.notices().isEmpty)
        XCTAssertTrue(bench.openCommands().isEmpty)
    }

    func testThreeRecordsMovedAtOnceABolusOnThePumpOursAnotherOnThePumpThreeRows() throws {
        bench.ours(acceptedAt, units: 0.5, deliveredUnits: 0.5)
        XCTAssertTrue(try bench.settle([at(2, 8), at(1, 20), at(0, 12)] + ten().prefix(7), dayRaw: 240))
        XCTAssertEqual(rounded(bench.rows().map { $0.amountUnits }), [0.3, 0.5, 0.2])
        XCTAssertEqual(bench.rows().map { $0.type }, ["NORMAL", "SMB", "NORMAL"])
    }

    func testNineRecordsMovedTheCopysNewestIsTheLastOfTheAnswerNineRows() throws {
        let nine = stride(from: 8, through: 0, by: -1).map { at($0, 4) }
        XCTAssertTrue(try bench.settle(nine + ten().prefix(1), dayRaw: 236))
        XCTAssertEqual(bench.rows().count, 9)
        XCTAssertEqual(sum(bench.rows()), 0.9, accuracy: 1e-9)
    }

    private func tenNew(_ raw: Int) -> [BolusCells.Answered] {
        stride(from: 9, through: 0, by: -1).map { at($0, raw) }
    }

    func testNothingOfTheCellsNorInTheWholeJournalTheStartWritesOnlyWhatIsNewerThanTheNewestBolusInTheApp() throws {
        bench.ours(acceptedAt, units: 0.5, deliveredUnits: 0.5)
        bench.store.putState(bench.serial, BasalPeriodKeeper.statePeriod, "kept")
        bench.thenWhole(tenNew(4))
        bench.history.newestBolus = (two + 4 * 60) * 1000
        XCTAssertTrue(try bench.settle(tenNew(4), dayRaw: 240))
        // Records from a minute after the newest bolus in the app: minutes 5 to 9.
        XCTAssertEqual(bench.rows().count, 5)
        XCTAssertEqual(sum(bench.rows()), 0.5, accuracy: 1e-9)
        XCTAssertTrue(bench.openCommands().isEmpty)
        XCTAssertEqual(bench.store.state(bench.serial, BasalPeriodKeeper.statePeriod), "kept")
        XCTAssertTrue(bench.notices().isEmpty)
    }

    func testTheStartWritesFromTheLaterOfTheNewestBolusInTheAppAndTheTimeTheInsulinActs() throws {
        bench.thenWhole(tenNew(4))
        bench.history.newestBolus = (two + 2 * 60) * 1000
        // Ten minutes of insulin up to a quarter past two: from five past two, later than a minute after the newest bolus.
        bench.history.actsMs = 10 * 60_000
        XCTAssertTrue(try bench.settle(tenNew(4), dayRaw: 240))
        XCTAssertEqual(bench.rows().count, 5)
    }

    func testWhenTheAppCannotTellTheInsulinIsTakenToActFiveHours() throws {
        bench.thenWhole(tenNew(4))
        bench.history.actsMs = nil
        // Five hours ago is before every record: all ten go.
        XCTAssertTrue(try bench.settle(tenNew(4), dayRaw: 240))
        XCTAssertEqual(bench.rows().count, 10)
    }

    func testARecordOlderThanTheInsulinActsDoesNotGoToTheAppEvenWithNoBolusInTheApp() throws {
        bench.thenWhole(tenNew(4))
        bench.history.actsMs = 10 * 60_000
        XCTAssertTrue(try bench.settle(tenNew(4), dayRaw: 240))
        XCTAssertEqual(bench.rows().count, 5)
    }

    func testTenRecordsMovedInOneSpanNothingOfTheCopyTheWholeJournalIsReadTenRows() throws {
        bench.store.putState(bench.serial, BasalPeriodKeeper.statePeriod, "kept")
        bench.thenWhole(tenNew(3) + ten())
        XCTAssertTrue(try bench.settle(tenNew(3), dayRaw: 230))
        XCTAssertEqual(bench.rows().count, 10)
        XCTAssertEqual(sum(bench.rows()), 0.75, accuracy: 1e-9)
        XCTAssertEqual(bench.wholeReads, 1)
        XCTAssertEqual(bench.store.state(bench.serial, BasalPeriodKeeper.statePeriod), "kept")
    }

    func testFourteenRecordsMovedInOneSpanTheWholeJournalGivesFourteenRowsTheNextAnswerNone() throws {
        let new = stride(from: 13, through: 0, by: -1).map { at($0, 3) }
        bench.thenWhole(new + ten())
        XCTAssertTrue(try bench.settle(Array(new.prefix(10)), dayRaw: 242))
        XCTAssertEqual(bench.rows().count, 14)
        bench.clearWritten()
        XCTAssertTrue(try bench.settle(Array(new.prefix(10)), dayRaw: 242))
        XCTAssertTrue(bench.rows().isEmpty)
    }

    func testTheWholeJournalIsNotAnsweredNothingIsSettledTheNextHeartbeatReadsItAndSettles() throws {
        XCTAssertFalse(try bench.settle(tenNew(3), dayRaw: 230))
        XCTAssertTrue(bench.rows().isEmpty)
        bench.thenWhole(tenNew(3) + ten())
        XCTAssertTrue(try bench.settle(tenNew(3), dayRaw: 230))
        XCTAssertEqual(bench.rows().count, 10)
    }

    func testTenRecordsMovedTheJournalLastReadSixHoursAgoTheWholeJournalIsRead() throws {
        let late = benchNowMs + 6 * 3_600_000
        XCTAssertTrue(try bench.settle(ten(), dayRaw: 200, nowMs: late - 300_000))
        let new = stride(from: 9, through: 0, by: -1).map { bolusRecord(late / 1000 - 60 - $0 * 20, 3, 3) }
        bench.thenWhole(new + ten())
        XCTAssertTrue(try bench.settle(new, dayRaw: 230, nowMs: late))
        XCTAssertEqual(bench.rows().count, 10)
    }

    func testTheWholeJournalShowsNothingOfTheCellsEitherTheRecordsNewerThanTheAppGoToIt() throws {
        bench.thenWhole(tenNew(3) + ten(minutesBeforeTwo: 100, raw: 5))
        bench.history.newestBolus = (two - 60) * 1000
        XCTAssertTrue(try bench.settle(tenNew(3), dayRaw: 260))
        XCTAssertEqual(bench.rows().count, 10)
        XCTAssertEqual(sum(bench.rows()), 0.75, accuracy: 1e-9)
        bench.clearWritten()
        // The next answer lays over them.
        XCTAssertTrue(try bench.settle([at(11, 8)] + tenNew(3).prefix(9), dayRaw: 268))
        XCTAssertEqual(bench.rows().count, 1)
        XCTAssertEqual(try XCTUnwrap(bench.rows().first).amountUnits, 0.2, accuracy: 1e-9)
        XCTAssertTrue(bench.notices().isEmpty)
    }

    func testAnAnswerOfAnotherPictureTheWholeJournalLaysOverTheCellsAndIsSettled() throws {
        bench.ours(acceptedAt, units: 0.5, deliveredUnits: 0.5)
        bench.thenWhole([at(0, 20)] + ten())
        XCTAssertTrue(try bench.settle(ten(minutesBeforeTwo: 300, raw: 40), dayRaw: 220))
        XCTAssertEqual(bench.rows().count, 1)
        XCTAssertEqual(try XCTUnwrap(bench.rows().first).amountUnits, 0.5, accuracy: 1e-9)
    }

    func testAnAnswerOfAnotherPictureAndNoWholeJournalNothingIsSettledTheNextAnswerSettlesOurBolus() throws {
        bench.ours(acceptedAt, units: 0.5, deliveredUnits: 0.5)
        XCTAssertFalse(try bench.settle(ten(minutesBeforeTwo: 300, raw: 40), dayRaw: 220))
        XCTAssertTrue(bench.written.isEmpty)
        XCTAssertEqual(bench.openCommands().count, 1)
        XCTAssertTrue(try bench.settle([at(0, 20)] + ten().prefix(9), dayRaw: 220))
        XCTAssertEqual(bench.rows().count, 1)
        XCTAssertEqual(try XCTUnwrap(bench.rows().first).amountUnits, 0.5, accuracy: 1e-9)
    }

    func testAShorterAnswerThatLaysOverTheCopyOneNewRecord() throws {
        bench.ours(acceptedAt, units: 0.5, deliveredUnits: 0.5)
        XCTAssertTrue(try bench.settle([at(0, 20)] + ten().prefix(4), dayRaw: 220))
        XCTAssertEqual(bench.rows().count, 1)
        XCTAssertEqual(try XCTUnwrap(bench.rows().first).amountUnits, 0.5, accuracy: 1e-9)
    }

    func testTwoBolusesAlikeInOneMinuteTheNewOneIsNewNotTheCopysNewestAgain() throws {
        try bench.settle([at(0, 20)] + ten().prefix(9), dayRaw: 220)
        bench.clearWritten()
        bench.ours(acceptedAt + 20_000, units: 0.5, deliveredUnits: 0.5)
        XCTAssertTrue(try bench.settle([at(0, 20), at(0, 20)] + ten().prefix(8), dayRaw: 240))
        XCTAssertEqual(bench.rows().count, 1)
        XCTAssertEqual(try XCTUnwrap(bench.rows().first).amountUnits, 0.5, accuracy: 1e-9)
    }

    func testThePumpsJournalStartsOverWithOneRecordOursTheStartPairsIt() throws {
        bench.ours(acceptedAt, units: 0.5, deliveredUnits: 0.5)
        bench.thenWhole([at(0, 20)])
        XCTAssertTrue(try bench.settle([at(0, 20)], dayRaw: 220))
        XCTAssertEqual(bench.rows().count, 1)
        let row = try XCTUnwrap(bench.rows().first)
        XCTAssertEqual(row.amountUnits, 0.5, accuracy: 1e-9)
        XCTAssertEqual(row.timestampMs, acceptedAt)
        XCTAssertEqual(row.type, "SMB")
        XCTAssertTrue(bench.notices().isEmpty)
        XCTAssertTrue(bench.openCommands().isEmpty)
    }

    func testThePumpsJournalStartsOverWithTwoRecordsAndOurBolusOursPairedTheOtherWrittenAsItIs() throws {
        bench.ours(acceptedAt, units: 0.5, deliveredUnits: 0.5)
        bench.thenWhole([at(1, 12), at(0, 20)])
        XCTAssertTrue(try bench.settle([at(1, 12), at(0, 20)], dayRaw: 232))
        XCTAssertEqual(rounded(bench.rows().map { $0.amountUnits }), [0.5, 0.3])
        XCTAssertEqual(bench.rows().first?.timestampMs, acceptedAt)
        XCTAssertTrue(bench.notices().isEmpty)
    }

    func testAfterTheJournalStartedOverWithOneRecordTheNextAnswerLaysOverIt() throws {
        bench.thenWhole([at(0, 20)])
        try bench.settle([at(0, 20)], dayRaw: 220)
        bench.clearWritten()
        bench.ours(acceptedAt + 60_000, units: 0.3, deliveredUnits: 0.3)
        XCTAssertTrue(try bench.settle([at(1, 12), at(0, 20)], dayRaw: 232))
        XCTAssertEqual(bench.rows().count, 1)
        let row = try XCTUnwrap(bench.rows().first)
        XCTAssertEqual(row.amountUnits, 0.3, accuracy: 1e-9)
        XCTAssertEqual(row.type, "SMB")
    }

    func testNoNewRecordTheBolusFieldMovedByOurHalfUnitOursByWhatWeSawWithNoRecordNumberThePictureClosed() throws {
        bench.ours(acceptedAt, units: 0.5, deliveredUnits: 0.5)
        XCTAssertTrue(try bench.settle(ten(), dayRaw: 220))
        XCTAssertEqual(bench.rows().count, 1)
        let row = try XCTUnwrap(bench.rows().first)
        XCTAssertEqual(row.amountUnits, 0.5, accuracy: 1e-9)
        XCTAssertNil(row.pumpId)
        XCTAssertEqual(row.tempId, acceptedAt)
        XCTAssertTrue(bench.openCommands().isEmpty)
    }

    func testNoNewRecordAndNothingOfOurBolusSeenTheFieldDidNotMoveTheRowIsNothingTheUserIsTold() throws {
        bench.ours(acceptedAt, units: 0.5, deliveredUnits: 0.0, seen: false)
        XCTAssertTrue(try bench.settle(ten(), dayRaw: 200))
        XCTAssertEqual(bench.rows().count, 1)
        XCTAssertEqual(try XCTUnwrap(bench.rows().first).amountUnits, 0.0, accuracy: 1e-9)
        XCTAssertEqual(bench.notices().map { $0.kind }, [.oursNoRecord])
        XCTAssertTrue(bench.openCommands().isEmpty)
    }

    func testNoNewRecordAndNothingOfOurBolusSeenTheFieldMovedByItTheRowOfTheFieldNothingToTell() throws {
        bench.ours(acceptedAt, units: 0.5, deliveredUnits: 0.0, seen: false)
        XCTAssertTrue(try bench.settle(ten(), dayRaw: 220))
        XCTAssertEqual(bench.rows().count, 1)
        XCTAssertEqual(try XCTUnwrap(bench.rows().first).amountUnits, 0.5, accuracy: 1e-9)
        XCTAssertTrue(bench.notices().isEmpty)
    }

    func testASoundRecordOfSomebodyElseOffTheBolusFieldWrittenAsItIsALineTheLoopOpened() throws {
        XCTAssertTrue(try bench.settle([at(0, 19)] + ten().prefix(9), dayRaw: 220))
        XCTAssertEqual(bench.rows().count, 1)
        XCTAssertEqual(try XCTUnwrap(bench.rows().first).amountUnits, 0.475, accuracy: 1e-9)
        XCTAssertEqual(bench.notices().map { $0.kind }, [.journalMismatch])
        XCTAssertTrue(bench.written.contains(.openLoop))
    }

    func testASecondLineInOneDayTheUserIsToldItIsASeriousError() throws {
        XCTAssertTrue(try bench.settle([at(0, 19)] + ten().prefix(9), dayRaw: 220))
        bench.clearWritten()
        XCTAssertTrue(try bench.settle([at(1, 19), at(0, 19)] + ten().prefix(8), dayRaw: 240))
        XCTAssertEqual(bench.notices().map { $0.kind }, [.journalMismatchAgain])
        XCTAssertTrue(bench.written.contains(.openLoop))
    }
}

/// The two pictures of a span held against each other at the heartbeat: our pictures and the pump's
/// records, with the bolus field of the daily statistics as the judge. Each test is one answer of the
/// pump after the past of ten records of 0.2 U, the newest a minute before two.
final class JournalPictureCasesTests: XCTestCase {

    private let bench = JournalBench()
    private let acceptedAt = two * 1000 + 5_000

    override func setUpWithError() throws {
        try bench.past(ten(), dayRaw: 200)
    }

    private func rowsByTime() -> [HostWrite.Bolus] {
        bench.rows().sorted { $0.timestampMs < $1.timestampMs }
    }

    func testOurStoppedBolusItsRecordOneStepShortOfTheFieldPairedTheFieldMovesTheRecordTheUserIsTold() throws {
        bench.ours(acceptedAt, units: 1.0, deliveredUnits: 0.4, type: "NORMAL")
        XCTAssertTrue(try bench.settle([bolusRecord(two, 40, 15)] + ten().prefix(9), dayRaw: 216))
        XCTAssertEqual(bench.rows().count, 1)
        let row = try XCTUnwrap(bench.rows().first)
        XCTAssertEqual(row.amountUnits, 0.4, accuracy: 1e-9)
        XCTAssertEqual(row.tempId, acceptedAt)
        XCTAssertEqual(row.timestampMs, acceptedAt)
        XCTAssertNotNil(row.pumpId)
        XCTAssertEqual(bench.notices().map { $0.kind }, [.journalFault])
    }

    func testOurStoppedBolusItsRecordAgreesWithTheFieldAndNotWithWhatWeSawTheRecord() throws {
        bench.ours(acceptedAt, units: 1.0, deliveredUnits: 0.4, type: "NORMAL")
        XCTAssertTrue(try bench.settle([bolusRecord(two, 40, 15)] + ten().prefix(9), dayRaw: 215))
        XCTAssertEqual(bench.rows().count, 1)
        XCTAssertEqual(try XCTUnwrap(bench.rows().first).amountUnits, 0.375, accuracy: 1e-9)
        XCTAssertTrue(bench.notices().isEmpty)
    }

    func testOurBolusStoppedPastTheDriverItsRecordAStepAboveWhatWeSawPairedTheRowKeepsWhatWeSaw() throws {
        let account = BolusAccount(bench.store, bench.serial)
        let action = account.commandAccepted(acceptedAtMs: acceptedAt, units: 2.0, type: "NORMAL").action
        _ = account.finished(action, reportedUnits: 0.4, frames: 16, cancelPressed: false, cancelAccepted: false, completed: false)
        XCTAssertTrue(try bench.settle([bolusRecord(two, 80, 20)] + ten().prefix(9), dayRaw: 216))
        XCTAssertEqual(bench.rows().count, 1)
        let row = try XCTUnwrap(bench.rows().first)
        XCTAssertEqual(row.amountUnits, 0.4, accuracy: 1e-9)
        XCTAssertEqual(row.tempId, acceptedAt)
    }

    func testOurWholeBolusWhoseCompletionFrameWasLostTheRowIsItsRecordNotTheLastProgressFrame() throws {
        let account = BolusAccount(bench.store, bench.serial)
        let action = account.commandAccepted(acceptedAtMs: acceptedAt, units: 0.5, type: "NORMAL").action
        _ = account.finished(action, reportedUnits: 0.45, frames: 18, cancelPressed: false, cancelAccepted: false, completed: false)
        XCTAssertTrue(try bench.settle([at(0, 20)] + ten().prefix(9), dayRaw: 220))
        XCTAssertEqual(bench.rows().count, 1)
        XCTAssertEqual(try XCTUnwrap(bench.rows().first).amountUnits, 0.5, accuracy: 1e-9)
    }

    func testOurWholeBolusItsRecordAgreesTheFieldOneStepOffTheRowAsTheRecordSaysTheStepLeftOutTheLoopOpened() throws {
        bench.ours(acceptedAt, units: 0.5, deliveredUnits: 0.5)
        XCTAssertTrue(try bench.settle([at(0, 20)] + ten().prefix(9), dayRaw: 221))
        XCTAssertEqual(bench.rows().map { $0.amountUnits }, [0.5])
        XCTAssertEqual(bench.notices().count, 1)
        let notice = try XCTUnwrap(bench.notices().first)
        XCTAssertEqual(notice.kind, .journalMismatch)
        XCTAssertEqual(notice.units, 0.025, accuracy: 1e-9)
        XCTAssertTrue(bench.written.contains(.openLoop))
    }

    func testTwoOfOursOneRecordItPairsWithTheBolusItIsTheRecordOfTheOtherHasNoneAndTheFieldGivesItNothing() throws {
        bench.ours(acceptedAt, units: 0.3, deliveredUnits: 0.0, seen: false)
        bench.ours(acceptedAt + 20_000, units: 0.5, deliveredUnits: 0.5)
        XCTAssertTrue(try bench.settle([at(0, 20)] + ten().prefix(9), dayRaw: 220))
        let rows = rowsByTime()
        XCTAssertEqual(rows.map { $0.amountUnits }, [0.0, 0.5])
        XCTAssertNil(rows[0].pumpId)
        XCTAssertNotNil(rows[1].pumpId)
        XCTAssertEqual(bench.notices().map { $0.kind }, [.oursNoRecord])
        XCTAssertTrue(bench.openCommands().isEmpty)
    }

    func testOursWithNothingSeenOneSoundRecordOfSomebodyElseThatSumsTheRecordAsItIsOursGetsNothing() throws {
        bench.ours(acceptedAt, units: 1.0, deliveredUnits: 0.0, seen: false)
        XCTAssertTrue(try bench.settle([at(1, 80)] + ten().prefix(9), dayRaw: 280))
        let rows = rowsByTime()
        XCTAssertEqual(rows.map { $0.amountUnits }, [0.0, 2.0])
        XCTAssertNil(rows[0].pumpId)
        XCTAssertNotNil(rows[1].pumpId)
        XCTAssertFalse(bench.written.contains(.openLoop))
        XCTAssertFalse(bench.notices().contains { $0.kind == .journalMismatch })
    }

    func testOursStoppedAtNothingOneSoundRecordOfSomebodyElseThatSumsTheRecordAsItIsOursStaysAtNothing() throws {
        bench.ours(acceptedAt, units: 1.0, deliveredUnits: 0.0)
        XCTAssertTrue(try bench.settle([at(1, 80)] + ten().prefix(9), dayRaw: 280))
        XCTAssertEqual(rowsByTime().map { $0.amountUnits }, [0.0, 2.0])
        XCTAssertTrue(bench.notices().isEmpty)
        XCTAssertFalse(bench.written.contains(.openLoop))
    }

    func testTwoOfOursAndTwoSoundRecordsOfSomebodyElseNonePairTheRecordsSumTheRecordsAreTheTruth() throws {
        bench.ours(acceptedAt, units: 0.5, deliveredUnits: 0.0, seen: false)
        bench.ours(acceptedAt + 20_000, units: 0.7, deliveredUnits: 0.0, seen: false)
        XCTAssertTrue(try bench.settle([at(2, 40), at(1, 80)] + ten().prefix(8), dayRaw: 320))
        let foreign = bench.rows().filter { $0.pumpId != nil }
        XCTAssertEqual(foreign.map { $0.amountUnits }.sorted(), [1.0, 2.0])
        XCTAssertTrue(bench.rows().filter { $0.pumpId == nil }.allSatisfy { $0.amountUnits == 0.0 })
        XCTAssertFalse(bench.written.contains(.openLoop))
    }

    func testAFaultyRecordOfSomebodyElseItsAmountIsNotTakenTheFieldGivesItItStandsInTheMiddleOfItsWindow() throws {
        let nowMs = benchNowMs + 5 * 60_000
        XCTAssertTrue(try bench.settle([JournalBench.oldCell()] + ten().prefix(9), dayRaw: 212, nowMs: nowMs))
        XCTAssertEqual(bench.rows().count, 1)
        let row = try XCTUnwrap(bench.rows().first)
        XCTAssertEqual(row.amountUnits, 0.3, accuracy: 1e-9)
        // The last read was at the bench's now, this one five minutes later: the middle of the two.
        XCTAssertEqual(row.timestampMs, benchNowMs + 150_000)
        XCTAssertEqual(bench.notices().map { $0.kind }, [.journalFault])
    }

    func testTheFirstAnswerWithAPictureOfOursOpenAndNoRecordOfItThePictureIsClosedItsRowStaysAsWritten() throws {
        let fresh = JournalBench()
        fresh.ours(acceptedAt, units: 0.5, deliveredUnits: 0.5)
        // The row of our bolus, written when the pump accepted it, is the newest bolus in the app.
        fresh.history.newestBolus = acceptedAt
        fresh.thenWhole(ten())
        XCTAssertTrue(try fresh.settle(ten(), dayRaw: 200))
        XCTAssertTrue(fresh.rows().isEmpty)
        XCTAssertTrue(fresh.openCommands().isEmpty)
        XCTAssertTrue(fresh.traced().contains("bolus_start"))
    }
}

/// Faulty records through the real bolus journal. A record that asks and gives what our bolus did is
/// its record, whatever its stamp. One record left against our picture is our bolus by what we saw,
/// and the user is told when it looks faulty. Each test is one answer of the pump after the past of
/// ten records of 0.2 U, the newest a minute before two, and our bolus of 0.5 U accepted at two.
final class JournalFaultPicturesTests: XCTestCase {

    private let bench = JournalBench()
    private let acceptedAt = two * 1000 + 5_000

    override func setUpWithError() throws {
        try bench.past(ten(), dayRaw: 200)
    }

    private func assertOurs(_ units: Double, fault: Bool, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(bench.rows().count, 1, file: file, line: line)
        guard let row = bench.rows().first else { return }
        XCTAssertEqual(row.amountUnits, units, accuracy: 1e-9, file: file, line: line)
        XCTAssertEqual(row.timestampMs, acceptedAt, file: file, line: line)
        XCTAssertEqual(row.type, "SMB", file: file, line: line)
        XCTAssertEqual(bench.notices().map { $0.kind }, fault ? [.journalFault] : [], file: file, line: line)
        XCTAssertTrue(bench.openCommands().isEmpty, file: file, line: line)
    }

    private func oursWhole() {
        bench.ours(acceptedAt, units: 0.5, deliveredUnits: 0.5)
    }

    func testARowOfMoreThanTheReservoirHeldIsNotWrittenTheUserIsTold() throws {
        oursWhole()
        bench.status(reservoirUnits: 0.3)
        XCTAssertTrue(try bench.settle([at(0, 20)] + ten().prefix(9), dayRaw: 220))
        XCTAssertTrue(bench.rows().isEmpty)
        XCTAssertEqual(bench.notices().map { $0.kind }, [.implausibleRow])
    }

    func testAnOldRecordInOurCellOursHalfAUnitTheUserIsTold() throws {
        oursWhole()
        XCTAssertTrue(try bench.settle([JournalBench.oldCell()] + ten().prefix(9), dayRaw: 220))
        assertOurs(0.5, fault: true)
    }

    func testARecordWithNoDateTheSameAtEveryReadIsAFaultyCellOursTakesIt() throws {
        oursWhole()
        XCTAssertTrue(try bench.settle([JournalBench.undated(20)] + ten().prefix(9), dayRaw: 220))
        assertOurs(0.5, fault: true)
    }

    func testARecordOfTodayWithAnotherAmountAgainstOurPictureOursByWhatWeSawTheFieldAgrees() throws {
        oursWhole()
        XCTAssertTrue(try bench.settle([at(0, 12)] + ten().prefix(9), dayRaw: 220))
        assertOurs(0.5, fault: false)
    }

    func testARecordOfNothingDeliveredTheSameAtEveryReadIsAFaultyCellOursTakesIt() throws {
        oursWhole()
        XCTAssertTrue(try bench.settle([at(0, 0)] + ten().prefix(9), dayRaw: 220))
        assertOurs(0.5, fault: true)
    }

    func testAnOldRecordOverARecordWithNoDateLeftBeforeOursTheUserIsTold() throws {
        oursWhole()
        try bench.settle([JournalBench.undated(20)] + ten().prefix(9), dayRaw: 220)
        bench.clearWritten()
        let ourAt = acceptedAt + 60_000
        bench.ours(ourAt, units: 0.5, deliveredUnits: 0.5)
        XCTAssertTrue(try bench.settle([JournalBench.oldCell(), JournalBench.undated(20)] + ten().prefix(8), dayRaw: 240))
        XCTAssertEqual(bench.rows().count, 1)
        let row = try XCTUnwrap(bench.rows().first)
        XCTAssertEqual(row.amountUnits, 0.5, accuracy: 1e-9)
        XCTAssertEqual(row.timestampMs, ourAt)
        XCTAssertEqual(bench.notices().map { $0.kind }, [.journalFault])
    }

    func testTheFieldMovedMoreThanOurWholeBolusInTheCellOursUpToItsOrderTheRestLeftOutTheLoopOpened() throws {
        oursWhole()
        XCTAssertTrue(try bench.settle([JournalBench.oldCell()] + ten().prefix(9), dayRaw: 226))
        XCTAssertEqual(bench.rows().map { $0.amountUnits }, [0.5])
        let mismatch = try XCTUnwrap(bench.notices().first { $0.kind == .journalMismatch })
        XCTAssertEqual(mismatch.units, 0.15, accuracy: 1e-9)
        XCTAssertTrue(bench.written.contains(.openLoop))
    }

    func testTheFieldMovedOtherThanOurStoppedBolusReportedOursTakesTheMoveUpToWhatWeOrdered() throws {
        bench.ours(acceptedAt, units: 0.5, deliveredUnits: 0.45)
        XCTAssertTrue(try bench.settle([JournalBench.oldCell()] + ten().prefix(9), dayRaw: 219))
        assertOurs(0.475, fault: true)
    }

    func testTwoRecordsOfOtherAmountsAndOurOnePictureTheOlderIsOursByWhatWeSawTheOtherSomebodyElses() throws {
        oursWhole()
        XCTAssertTrue(try bench.settle([at(1, 12), at(0, 16)] + ten().prefix(8), dayRaw: 232))
        XCTAssertEqual(rounded(bench.rows().map { $0.amountUnits }), [0.5, 0.3])
        XCTAssertEqual(bench.rows().map { $0.type }, ["SMB", HostWrite.normal])
    }

    func testOurRecordRightAndAFaultyCellFromABolusOnThePumpOursAsRecordedTheCellTakesTheRest() throws {
        oursWhole()
        XCTAssertTrue(try bench.settle([JournalBench.oldCell(), at(0, 20)] + ten().prefix(8), dayRaw: 232))
        XCTAssertEqual(bench.rows().filter { $0.type == "SMB" }.map { $0.amountUnits }, [0.5])
        let foreign = bench.rows().filter { $0.type == HostWrite.normal }
        XCTAssertEqual(foreign.count, 1)
        XCTAssertEqual(try XCTUnwrap(foreign.first).amountUnits, 0.3, accuracy: 1e-9)
        XCTAssertEqual(bench.notices().map { $0.kind }, [.journalFault])
    }

    func testARecordStampedInTheFutureThatAsksAndGivesWhatOurBolusDidOursAtOurCommand() throws {
        oursWhole()
        XCTAssertTrue(try bench.settle([at(60, 20)] + ten().prefix(9), dayRaw: 220))
        assertOurs(0.5, fault: false)
    }

    func testARecordOfMoreThanTheReservoirHeldNextToOurRecordAFaultyCellThatTakesTheRest() throws {
        bench.status(reservoirUnits: 10.0)
        oursWhole()
        XCTAssertTrue(try bench.settle([at(1, 800), at(0, 20)] + ten().prefix(8), dayRaw: 232))
        XCTAssertEqual(rounded(bench.rows().map { $0.amountUnits }), [0.5, 0.3])
        XCTAssertEqual(bench.notices().map { $0.kind }, [.journalFault])
    }

    func testTheBolusFieldMovedByMoreThanTheReservoirHeldTheStatisticsAreNotUsed() throws {
        bench.status(reservoirUnits: 10.0)
        oursWhole()
        XCTAssertTrue(try bench.settle([at(0, 20)] + ten().prefix(9), dayRaw: 200 + 800))
        assertOurs(0.5, fault: false)
    }

    func testOurBolusInAFaultyCellTheStatisticsOutOfBoundsOursByWhatWeSawTheUserIsTold() throws {
        bench.status(reservoirUnits: 10.0)
        oursWhole()
        XCTAssertTrue(try bench.settle([JournalBench.oldCell()] + ten().prefix(9), dayRaw: 200 + 800))
        assertOurs(0.5, fault: true)
        XCTAssertTrue(bench.traced().contains("bolus_days_out_of_bounds"))
    }

    func testAnAnswerThatDeclaresRecordsAndHasNoneReadIsSilenceNothingIsSettledOurCommandWaits() throws {
        oursWhole()
        XCTAssertFalse(try bench.settle([], dayRaw: 220, recordCount: 128))
        XCTAssertTrue(bench.rows().isEmpty)
        XCTAssertEqual(bench.openCommands().count, 1)
    }

    func testAFaultyCellWithNoCommandOfOursARowOfTheFieldsMoveTheUserIsTold() throws {
        XCTAssertTrue(try bench.settle([JournalBench.oldCell()] + ten().prefix(9), dayRaw: 212))
        XCTAssertEqual(bench.rows().count, 1)
        let row = try XCTUnwrap(bench.rows().first)
        XCTAssertEqual(row.amountUnits, 0.3, accuracy: 1e-9)
        XCTAssertEqual(row.type, HostWrite.normal)
        XCTAssertEqual(bench.notices().map { $0.kind }, [.journalFault])
    }
}

/// The line drawn when the bolus records do not sum to the statistics, and the day check counted from it.
final class MismatchLineTests: XCTestCase {

    private let store = MemoryStore()
    private lazy var line = MismatchLine(store, "12345678")
    private let log = CollectingLog()

    /// Today 0.1 U at 14:03 and 14:05, 0.3 U at 14:07, and 0.2 U yesterday: the journal holds today whole.
    private var records: [BolusCells.Answered] { [bolusRecord(two - 20 * 3600, 8, 8), at(3, 4), at(5, 4), at(7, 12)] }

    private func lines(_ answered: [BolusCells.Answered]) -> [JournalLine] {
        answered.enumerated().compactMap { index, record -> JournalLine? in
            let atMs = record.clockSeconds * 1000
            guard let bolus = ApexBolusRecord.decode(record.frame) else { return nil }
            return JournalLine(
                JournalEntry(seq: index + 1, frame: record.frame, clockSeconds: record.clockSeconds, atMs: atMs), bolus,
                action: nil, faulty: false, candidate: false, units: bolus.totalDeliveredUnits, atMs: atMs
            )
        }
    }

    private func check(_ answered: [BolusCells.Answered], dayRaw: Int, mark: MismatchLine.Mark?) -> WholeJournalDays.Checked {
        WholeJournalDays(log, ApexTrace(log, TestPreferences(), TestTime()), ours: [:]).checkDays(
            lines(answered), open: [], newestFirst: JournalBench.days(bolusRaw: dayRaw).entries.map { $0.record },
            offsetMs: 0, fromMs: 0, line: mark
        )
    }

    private func today() -> Int {
        StatisticsDays.datesOf(JournalBench.days(bolusRaw: 24).entries.map { $0.record }).first.flatMap { $0 } ?? 0
    }

    func testTheDayShortByATenthWithNoLineIsLeftFromTheStartOfTheDay() {
        let checked = check(records, dayRaw: 24, mark: nil)
        XCTAssertEqual(checked.leftUnits, 0.1, accuracy: 1e-9)
        XCTAssertEqual(checked.leftFromMs, today() * 1000)
    }

    func testTheSameDayAfterALineDrawnAtItsFieldNothingBeforeTheLineCountsNothingIsLeft() {
        let checked = check(records, dayRaw: 24, mark: MismatchLine.Mark(atMs: benchNowMs, day: today(), fieldUnits: 0.6))
        XCTAssertEqual(checked.leftUnits, 0.0, accuracy: 1e-9)
        XCTAssertNil(checked.leftFromMs)
    }

    func testAfterTheLineARecordOfTwoTenthsAndTheFieldTwoTenthsAboveTheLineItSums() {
        let checked = check(records + [at(20, 8)], dayRaw: 32, mark: MismatchLine.Mark(atMs: benchNowMs, day: today(), fieldUnits: 0.6))
        XCTAssertEqual(checked.leftUnits, 0.0, accuracy: 1e-9)
    }

    func testAfterTheLineTheFieldATenthAboveWhatCameLeftFromTheLineOn() {
        let checked = check(records + [at(20, 8)], dayRaw: 36, mark: MismatchLine.Mark(atMs: benchNowMs, day: today(), fieldUnits: 0.6))
        XCTAssertEqual(checked.leftUnits, 0.1, accuracy: 1e-9)
        XCTAssertEqual(checked.leftFromMs, benchNowMs)
    }

    func testALineTellsTheUserAndOpensTheLoopTheSecondOneInADayIsASeriousErrorANewDayStartsAnew() throws {
        let days = JournalBench.days(bolusRaw: 24).entries.map { $0.record }
        let first = line.draw(fromMs: benchNowMs - 300_000, atMs: benchNowMs, units: -0.1, newestFirst: days)
        XCTAssertEqual(first, [
            .notice(HostWrite.Notice(.journalMismatch, units: 0.1, atMs: benchNowMs, fromMs: benchNowMs - 300_000)), .openLoop
        ])
        let mark = try XCTUnwrap(line.mark())
        XCTAssertEqual(mark.atMs, benchNowMs)
        XCTAssertEqual(mark.fieldUnits, 0.6, accuracy: 1e-9)
        let second = line.draw(fromMs: benchNowMs, atMs: benchNowMs + 60_000, units: 0.2, newestFirst: days)
        guard case let .notice(again)? = second.first else { return XCTFail("no notice") }
        XCTAssertEqual(again.kind, .journalMismatchAgain)
        let nextDay = [JournalBench.day(bolusRaw: 4, dayOfMonth: 4, index: 0).record]
        let third = line.draw(fromMs: benchNowMs, atMs: benchNowMs + 86_400_000, units: 0.2, newestFirst: nextDay)
        guard case let .notice(anew)? = third.first else { return XCTFail("no notice") }
        XCTAssertEqual(anew.kind, .journalMismatch)
    }
}

/// A record the pump cannot have written, by the bounds of the reconciliation, see `FaultyCell.implausible`.
final class RecordBoundsTests: XCTestCase {

    private let nowMs = two * 1000

    private func implausible(_ clockSeconds: Int, _ requestedRaw: Int, _ deliveredRaw: Int, reservoir: Double? = 200.0) -> Bool {
        guard let bolus = ApexBolusRecord.decode(bolusRecord(clockSeconds, requestedRaw, deliveredRaw).frame) else { return true }
        return FaultyCell.implausible(bolus, atMs: clockSeconds * 1000, reservoir: reservoir, nowMs: nowMs)
    }

    func testARecordStampedAMinutePastNowIsSoundOneStampedAnHourPastNowIsNot() {
        XCTAssertFalse(implausible(two + 60, 20, 20))
        XCTAssertTrue(implausible(two + 3600, 20, 20))
    }

    func testARecordOfMoreThanTheReservoirHeldIsNotSoundWithNoStatusSeenThereIsNoBound() {
        XCTAssertFalse(implausible(two - 60, 800, 800, reservoir: nil))
        XCTAssertTrue(implausible(two - 60, 800, 800, reservoir: 10.0))
        XCTAssertFalse(implausible(two - 60, 400, 400, reservoir: 10.0), "the reservoir itself is within bounds")
    }

    func testARecordThatDeliveredMoreThanItAskedForIsNotSound() {
        XCTAssertTrue(implausible(two - 60, 336, 400), "asked 8.4, delivered 10.0")
        XCTAssertTrue(implausible(two - 60, 80, 81), "one step above is out too")
        XCTAssertFalse(implausible(two - 60, 80, 80))
        XCTAssertFalse(implausible(two - 60, 80, 10), "a stopped bolus delivered less")
        XCTAssertFalse(implausible(two - 60, 0, 2), "asked 0, delivered 0.05: a cancel with no bolus running")
    }

    func testAnAskBetweenTwoStepsIsGivenRoundedUpToTheStepOneStepAboveItIsNotSound() {
        XCTAssertFalse(implausible(two - 60, 105, 106), "asked 2.625, delivered 2.65")
        XCTAssertFalse(implausible(two - 60, 193, 194), "asked 4.825, delivered 4.85")
        XCTAssertTrue(implausible(two - 60, 105, 107), "asked 2.625, delivered 2.675")
        XCTAssertTrue(implausible(two - 60, 30, 31), "below 1 U the step is 0.025: asked 0.75, delivered 0.775")
        let rounded = ApexBolusRecord(index: 0, clockSeconds: 0, rawRequested: 0, rawDelivered: 0, rawExtendedRequested: 105, rawExtendedDelivered: 106)
        XCTAssertFalse(rounded.deliveredAboveAsked, "the extended part the same way")
        let above = ApexBolusRecord(index: 0, clockSeconds: 0, rawRequested: 0, rawDelivered: 0, rawExtendedRequested: 104, rawExtendedDelivered: 106)
        XCTAssertTrue(above.deliveredAboveAsked, "an extended part one step above a whole ask")
    }

    func testARecordADayOldIsSoundThereIsNoBoundFromThePast() {
        XCTAssertFalse(implausible(two - 86_400, 20, 20, reservoir: 10.0))
    }
}

/// A pump whose bolus journal is empty answers with a count of 0: a state, and its first record is a new bolus.
final class EmptyJournalTests: XCTestCase {

    private let bench = JournalBench()

    func testThePumpSaysItsJournalIsEmptySoonAfterTheCellsWereLaidOverWaitedOut() throws {
        try bench.past(ten(), dayRaw: 80)
        bench.thenWhole([])
        XCTAssertFalse(try bench.settle([], dayRaw: 80, recordCount: 0))
        // The records that come back are not new.
        XCTAssertTrue(try bench.settle([at(1, 8)] + ten().prefix(9), dayRaw: 88))
        XCTAssertEqual(bench.rows().count, 1)
        XCTAssertEqual(try XCTUnwrap(bench.rows().first).amountUnits, 0.2, accuracy: 1e-9)
    }

    func testCellsLostFromTheBaseAnErrorOfTheDriver() throws {
        try bench.past(ten(), dayRaw: 80)
        // The answer is not laid over what is left, and the pump holds no fewer records.
        let cells = bench.store.cells(bench.serial).filter { $0.seq != nil }.sorted { ($0.seq ?? 0) < ($1.seq ?? 0) }
        bench.store.dropCells(bench.serial, cells.suffix(3).map { $0.id })
        bench.thenWhole([at(1, 8)] + ten(), recordCount: BolusCells.capacity)
        XCTAssertThrowsError(try bench.settle([at(1, 8)] + ten().prefix(9), dayRaw: 88)) { error in
            XCTAssertTrue(error is CodeFaultError)
        }
        XCTAssertTrue(bench.rows().isEmpty)
    }

    func testAnEmptyJournalIsSettledWithNothingAndTheFirstRecordAfterItIsWrittenAsABolus() throws {
        bench.thenWhole([])
        XCTAssertTrue(try bench.settle([], dayRaw: 0, recordCount: 0))
        XCTAssertTrue(bench.rows().isEmpty)
        XCTAssertTrue(try bench.settle([at(0, 12)], dayRaw: 12))
        XCTAssertEqual(bench.rows().count, 1)
        XCTAssertEqual(try XCTUnwrap(bench.rows().first).amountUnits, 0.3, accuracy: 1e-9)
    }
}
