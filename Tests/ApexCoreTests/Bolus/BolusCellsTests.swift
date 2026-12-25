import XCTest
@testable import ApexCore

/// The store keeps what a block stored only when the block ran to its end.
final class MemoryStoreTests: XCTestCase {

    private let store = MemoryStore()
    private let serial = "12345678"

    private struct Stopped: Error {}

    func testABlockThatEndsKeepsEverythingABlockThatThrowsKeepsNothing() throws {
        try store.transaction {
            store.putState(serial, "a", "1")
            store.saveSnapshot(serial, .status, Snapshot(frames: [[1]], readAtMs: 1))
        }
        XCTAssertEqual(store.state(serial, "a"), "1")
        XCTAssertThrowsError(try store.transaction {
            store.putState(serial, "a", "2")
            store.putState(serial, "b", "1")
            store.saveSnapshot(serial, .status, Snapshot(frames: [[2]], readAtMs: 2))
            store.putCell(serial, BolusCell(action: Action(acceptedAtMs: 1, amount: 1.0, type: "NORMAL", journalTopSeq: 0)))
            throw Stopped()
        })
        XCTAssertEqual(store.state(serial, "a"), "1")
        XCTAssertNil(store.state(serial, "b"))
        XCTAssertEqual(store.snapshot(serial, .status)?.readAtMs, 1)
        XCTAssertEqual(store.cells(serial).count, 0)
    }

    func testOneCellPerRecordNumber() throws {
        var first = store.putCell(serial, BolusCell(seq: 5, bytes: [1]))
        XCTAssertNil(store.violation)
        store.putCell(serial, BolusCell(seq: 5, bytes: [2]))
        XCTAssertNotNil(store.violation)
        XCTAssertEqual(store.cells(serial).count, 1)
        first.units = 1.0
        store.putCell(serial, first)
        XCTAssertEqual(store.cells(serial).first?.units, 1.0)
    }

    func testASecondCellForOneRecordInsideABlockKeepsNothingOfTheBlock() {
        store.putCell(serial, BolusCell(seq: 5, bytes: [1]))
        XCTAssertThrowsError(try store.transaction {
            store.putState(serial, "a", "1")
            store.putCell(serial, BolusCell(seq: 5, bytes: [2]))
        })
        XCTAssertNil(store.state(serial, "a"))
        XCTAssertEqual(store.cells(serial).count, 1)
    }

    func testAPumpForgottenHasNothingKeptAnotherPumpKeepsItsOwn() {
        store.saveSnapshot(serial, .daily, Snapshot(frames: [[1]], readAtMs: 1))
        store.putCell(serial, BolusCell(seq: 3, bytes: [1]))
        store.putCell(serial, BolusCell(action: Action(acceptedAtMs: 1, amount: 0.5, type: "NORMAL", journalTopSeq: 3)))
        store.putState(serial, "recordsSeen.BOLUS", "3")
        store.saveClock(serial, ClockOffset(offsetMs: 0, writtenAtMs: 1, reason: "test"), bolusCount: 3)
        store.putState("87654321", "recordsSeen.BOLUS", "9")
        store.forgetPump(serial)
        XCTAssertNil(store.snapshot(serial, .daily))
        XCTAssertEqual(store.cells(serial).count, 0)
        XCTAssertNil(store.state(serial, "recordsSeen.BOLUS"))
        XCTAssertNil(store.clock(serial))
        XCTAssertEqual(store.clockLog(serial).count, 0)
        XCTAssertEqual(store.state("87654321", "recordsSeen.BOLUS"), "9")
    }
}

/// The key of a bolus row comes from the record itself: the same record gives the same key however it came.
final class BolusKeyTests: XCTestCase {

    private let serial = "12345678"
    private let tenOClock = 1_760_000_000 / 60 * 60 // a whole minute
    private var nowMs: Int { tenOClock * 1000 + 90_000 }

    /// `count` records a minute apart, newest first, the newest at ten o'clock; each a different dose.
    private func journalOf(_ count: Int) -> [BolusCells.Answered] {
        (0..<count).map { bolusRecord(tenOClock - $0 * 60, 20 + $0 % 7, 20 + $0 % 7) }
    }

    /// The keys of a fresh base that took `answer` as its first, whole journal, by stamp: what a lost base gives.
    private func keysOf(_ answer: [BolusCells.Answered]) -> [Int: Int] {
        let cells = BolusCells(MemoryStore(), serial)
        let added = cells.restart(answer, offsetMs: 0, nowMs: nowMs)
        let keys = cells.keys()
        var byStamp: [Int: Int] = [:]
        for record in added.records { byStamp[record.clockSeconds] = keys[record.seq] }
        return byStamp
    }

    func testOneRecordTenOrAWholeJournalGiveTheNewestRecordTheSameKey() {
        let whole = keysOf(journalOf(128))
        let ten = keysOf(journalOf(10))
        let one = keysOf(journalOf(1))
        let newest = tenOClock + 59
        XCTAssertNotNil(whole[newest])
        XCTAssertEqual(whole[newest], ten[newest])
        XCTAssertEqual(whole[newest], one[newest])
        // Every record of the ten has the key the whole journal gave it.
        for (stamp, key) in ten { XCTAssertEqual(whole[stamp], key) }
    }

    func testARecordLaidOverTheCellsLaterKeepsTheKeyItWouldHaveFromAWholeJournal() throws {
        let cells = BolusCells(MemoryStore(), serial)
        _ = cells.restart(Array(journalOf(10).dropFirst(1)), offsetMs: 0, nowMs: nowMs)
        let added = try XCTUnwrap(cells.take(journalOf(10), recordCount: 10, offsetMs: 0, nowMs: nowMs))
        XCTAssertEqual(added.records.count, 1)
        XCTAssertEqual(cells.keys()[added.records[0].seq], keysOf(journalOf(10))[tenOClock + 59])
    }

    func testTwoRecordsAlikeInOneMinuteDifferByTheirRepeatTheOlderIs0() throws {
        let cells = BolusCells(MemoryStore(), serial)
        let added = cells.restart([bolusRecord(tenOClock, 20, 20), bolusRecord(tenOClock, 20, 20)], offsetMs: 0, nowMs: nowMs)
        let keys = cells.keys()
        let older = try XCTUnwrap(keys[added.records[0].seq])
        let newer = try XCTUnwrap(keys[added.records[1].seq])
        XCTAssertEqual(newer - older, 1)
        XCTAssertEqual(older % 10, 0)
    }

    func testTheSecondsOfTheStampAreNotInTheKeyTheMinuteAndBothDosesAre() {
        func keyOf(_ answer: BolusCells.Answered) -> Int? {
            let cells = BolusCells(MemoryStore(), serial)
            let seq = cells.restart([answer], offsetMs: 0, nowMs: nowMs).records.last?.seq ?? -1
            return cells.keys()[seq]
        }
        let base = keyOf(bolusRecord(tenOClock, 40, 32, seconds: 59))
        XCTAssertNotNil(base)
        XCTAssertEqual(keyOf(bolusRecord(tenOClock, 40, 32, seconds: 3)), base)
        XCTAssertNotEqual(keyOf(bolusRecord(tenOClock + 60, 40, 32)), base)
        XCTAssertNotEqual(keyOf(bolusRecord(tenOClock, 41, 32)), base)
        XCTAssertNotEqual(keyOf(bolusRecord(tenOClock, 40, 33)), base)
    }

    func testANumberNoCellHoldsHasNoKey() {
        let cells = BolusCells(MemoryStore(), serial)
        _ = cells.restart(journalOf(3), offsetMs: 0, nowMs: nowMs)
        XCTAssertNil(cells.keys()[99])
    }
}

final class JournalOverlayTests: XCTestCase {

    /// A record identity standing for a bolus of `dose` in minute `minute`; the same pair twice is the same identity.
    private func id(_ minute: Int, _ dose: Int) -> [UInt8] {
        [UInt8(minute), UInt8(dose)]
    }

    private var kept: [[UInt8]] { [id(1, 5), id(2, 5), id(3, 11), id(4, 5), id(5, 10), id(6, 11)] }

    func testTheRecordsAboveTheOverlapAreNewAndOnlyThey() {
        // The copy, oldest first: six records. The answer, newest first: three new ones over the top five of the copy.
        let answer = [id(9, 11), id(8, 5), id(7, 11), id(6, 11), id(5, 10), id(4, 5), id(3, 11), id(2, 5)]
        XCTAssertEqual(JournalOverlay.newOnTop(answer, kept: kept), 3)
    }

    func testARecordThatRepeatsAnOlderOneByStampAndDoseIsStillNewByItsPlace() {
        // The clock was put back an hour: the newest record has the same minute and dose as one an hour older.
        let copy = [id(60, 11), id(64, 11), id(68, 11), id(112, 5), id(115, 10), id(118, 5), id(122, 11), id(125, 5)]
        let answer = [id(68, 11), id(125, 5), id(122, 11), id(118, 5), id(115, 10), id(112, 5), id(68, 11), id(64, 11), id(60, 11)]
        XCTAssertEqual(JournalOverlay.newOnTop(answer, kept: copy), 1)
    }

    func testNothingNewWhenTheAnswerRepeatsTheTopOfTheCopy() {
        let answer = [id(6, 11), id(5, 10), id(4, 5), id(3, 11), id(2, 5), id(1, 5)]
        XCTAssertEqual(JournalOverlay.newOnTop(answer, kept: kept), 0)
    }

    func testAnEmptyJournalKeptEveryRecordOfTheAnswerIsNew() {
        XCTAssertEqual(JournalOverlay.newOnTop([id(2, 5), id(1, 5)], kept: []), 2)
    }

    func testAnAnswerThatDoesNotShowTheNewestRecordKeptIsNotLaidOverTheCopy() {
        // Ten new records since the last read: the answer of ten repeats nothing.
        let answer = stride(from: 16, through: 7, by: -1).map { id($0, 5) }
        XCTAssertNil(JournalOverlay.newOnTop(answer, kept: kept))
    }

    func testTheNewestRecordKeptAtTheBottomOfTheAnswerIsEnough() {
        // Nine new records over the newest one kept.
        let answer = stride(from: 15, through: 7, by: -1).map { id($0, 5) } + [id(6, 11)]
        XCTAssertEqual(JournalOverlay.newOnTop(answer, kept: kept), 9)
    }

    func testARecordBelowTheTopThatDiffersFromTheCopyLaysNothingOverIt() {
        // The newest record kept is there, the one under it is not what the copy holds: a bad answer.
        let answer = [id(7, 5), id(6, 11), id(5, 99), id(4, 5)]
        XCTAssertNil(JournalOverlay.newOnTop(answer, kept: kept))
    }

    func testAShortCopyIsRepeatedWhole() {
        // A pump with two records so far: the answer repeats both.
        XCTAssertEqual(JournalOverlay.newOnTop([id(3, 11), id(2, 5), id(1, 5)], kept: [id(1, 5), id(2, 5)]), 1)
    }
}

/// The driver's own bolus journal: a cell per record and per bolus of ours, filled by the reconciliation.
final class BolusCellsTests: XCTestCase {

    private let store = MemoryStore()
    private let serial = "12345678"
    private lazy var cells = BolusCells(store, serial)
    private let tenOClock = 1_760_000_000 / 60 * 60
    private var nowMs: Int { tenOClock * 1000 + 90_000 }
    private let hour = 3_600_000

    /// `count` records a minute apart before ten o'clock, newest first.
    private func past(_ count: Int) -> [BolusCells.Answered] {
        (1...count).map { bolusRecord(tenOClock - $0 * 60, 20, 20) }
    }

    /// `answer` of a pump that holds `recordCount` records, laid over the cells.
    private func take(_ answer: [BolusCells.Answered], recordCount: Int? = nil) -> BolusCells.Added? {
        cells.take(answer, recordCount: recordCount ?? answer.count, offsetMs: 0, nowMs: nowMs)
    }

    /// A record stamped in the minute of `utcMs` under the clock offset `offsetMs`.
    private func stamped(at utcMs: Int, offsetMs: Int) -> BolusCells.Answered {
        bolusRecord(floorDiv(utcMs + offsetMs, 1000) / 60 * 60, 20, 20)
    }

    func testAJournalStartedAnewARecordStampedWhileTheClockStoodInAnotherZoneTakesThatZone() {
        let tenMs = tenOClock * 1000
        ApexClock.clockWritten(store, serial, offsetMs: 8 * hour, atMs: tenMs - 3 * hour, reason: "first write", bolusCount: 0)
        ApexClock.clockWritten(store, serial, offsetMs: 3 * hour, atMs: tenMs - 60 * 60_000, reason: "zone", bolusCount: 0)
        ApexClock.clockWritten(store, serial, offsetMs: 8 * hour, atMs: tenMs - 30 * 60_000, reason: "zone", bolusCount: 0)
        // Stamped forty minutes before ten, under the clock of three hours; then one five minutes before ten, under eight.
        let moscow = stamped(at: tenMs - 40 * 60_000, offsetMs: 3 * hour)
        let back = stamped(at: tenMs - 5 * 60_000, offsetMs: 8 * hour)
        let records = cells.restart([back, moscow], offsetMs: 8 * hour, nowMs: nowMs).records
        XCTAssertEqual(records[0].atMs, moscow.clockSeconds * 1000 - 3 * hour)
        XCTAssertEqual(records[1].atMs, back.clockSeconds * 1000 - 8 * hour)
    }

    func testAJournalStartedAnewARecordStampedUnderAClockAnHourAheadStandsBeforeTheRecordAfterIt() {
        let tenMs = tenOClock * 1000
        ApexClock.clockWritten(store, serial, offsetMs: 8 * hour, atMs: tenMs - 4 * hour, reason: "first write", bolusCount: 0)
        ApexClock.clockWritten(store, serial, offsetMs: 9 * hour, atMs: tenMs - 3 * hour, reason: "zone", bolusCount: 0)
        ApexClock.clockWritten(store, serial, offsetMs: 8 * hour, atMs: tenMs - 2 * hour, reason: "zone", bolusCount: 0)
        // Stamped two and a half hours before ten under the clock of nine hours; its stamp read under eight
        // falls an hour later, inside the last span. The record after it, a hundred minutes before ten, under eight.
        let ahead = stamped(at: tenMs - 150 * 60_000, offsetMs: 9 * hour)
        let after = stamped(at: tenMs - 100 * 60_000, offsetMs: 8 * hour)
        let records = cells.restart([after, ahead], offsetMs: 8 * hour, nowMs: nowMs).records
        XCTAssertEqual(records[0].atMs, ahead.clockSeconds * 1000 - 9 * hour)
        XCTAssertEqual(records[1].atMs, after.clockSeconds * 1000 - 8 * hour)
    }

    func testAJournalTakenWholeEachRecordStandsAtItsOwnStamp() {
        let old = stamped(at: tenOClock * 1000 - 20 * hour, offsetMs: 0)
        let below = stamped(at: tenOClock * 1000 - 10 * 60_000, offsetMs: 0)
        let records = cells.restart([old, below], offsetMs: 0, nowMs: nowMs).records
        XCTAssertEqual(records[0].atMs, below.clockSeconds * 1000)
        XCTAssertEqual(records[1].atMs, old.clockSeconds * 1000)
    }

    func testEachNewRecordGetsACellWithItsNumberItsBytesAndTheOffsetItWasStampedIn() {
        _ = cells.restart(past(3), offsetMs: hour, nowMs: nowMs)
        let kept = store.cells(serial)
        XCTAssertEqual(kept.map { $0.seq }, [1, 2, 3])
        XCTAssertTrue(kept.allSatisfy { $0.offsetMs == hour && $0.open && !$0.inHost })
        XCTAssertEqual(kept.first?.bytes, past(3).last?.frame.raw)
    }

    func testARecordThatDeliveredNothingTheSameAtEveryReadGetsItsCell() throws {
        _ = cells.restart(past(3), offsetMs: 0, nowMs: nowMs)
        // The pump holds it so: asked 0.5 U, delivered 0. A flicker never comes here, it is read again, see BrokenRecord.
        let held = [bolusRecord(tenOClock, 20, 0)] + past(3)
        XCTAssertEqual(try XCTUnwrap(take(held)).records.map { $0.seq }, [4])
        let next = try XCTUnwrap(take([bolusRecord(tenOClock + 60, 20, 20)] + held))
        XCTAssertEqual(next.records.map { $0.seq }, [5])
    }

    func testARecordWithNoDateTheSameAtEveryReadGetsItsCell() throws {
        _ = cells.restart(past(3), offsetMs: 0, nowMs: nowMs)
        // The pump holds it so: the amounts there, the month and the day zero.
        var bytes = bolusRecord(tenOClock, 20, 20).frame.raw
        bytes[7] = 0
        bytes[8] = 0
        let held = [BolusCells.Answered(ApexResponseFrame(bytes), 0)] + past(3)
        XCTAssertEqual(try XCTUnwrap(take(held)).records.map { $0.seq }, [4])
        let next = try XCTUnwrap(take([bolusRecord(tenOClock + 60, 20, 20)] + held))
        XCTAssertEqual(next.records.map { $0.seq }, [5])
    }

    func testTheRecordOfOurBolusMovesIntoItsCellARecordOfSomebodyElseIsFilledInItsOwn() throws {
        _ = cells.restart(past(2), offsetMs: 0, nowMs: nowMs)
        let action = BolusAccount(store, serial).commandAccepted(acceptedAtMs: tenOClock * 1000 + 5_000, units: 0.5, type: "SMB").action
        let answer = [bolusRecord(tenOClock + 60, 40, 40), bolusRecord(tenOClock, 20, 20)] + past(2)
        let added = try XCTUnwrap(take(answer))
        let ours = added.records[0]
        let foreign = added.records[1]
        cells.settled([
            BolusCells.Filled(seq: ours.seq, actionId: action.id, units: 0.5, atMs: action.acceptedAtMs, faulty: false, inHost: true),
            BolusCells.Filled(seq: foreign.seq, actionId: nil, units: 1.0, atMs: foreign.atMs, faulty: false, inHost: true)
        ])
        let kept = store.cells(serial)
        XCTAssertEqual(kept.count, 4)
        let mine = try XCTUnwrap(kept.first { $0.id == action.id })
        XCTAssertEqual(mine.seq, ours.seq)
        XCTAssertEqual(mine.bytes, ours.frame.raw)
        XCTAssertEqual(mine.units, 0.5)
        XCTAssertFalse(mine.open)
        XCTAssertEqual(kept.first { $0.seq == foreign.seq }?.units, 1.0)
        // The record still lays the next answer over: it sits in our cell now.
        XCTAssertEqual(try XCTUnwrap(take(answer)).records.count, 0)
    }

    func testTheCellsKeepAsManyRecordsAsThePumpsJournalHolds() throws {
        _ = cells.restart(past(5), offsetMs: 0, nowMs: nowMs)
        let action = BolusAccount(store, serial).commandAccepted(acceptedAtMs: tenOClock * 1000, units: 0.5, type: "SMB").action
        cells.settled([BolusCells.Filled(seq: nil, actionId: action.id, units: 0.0, atMs: action.acceptedAtMs, faulty: false, inHost: true)])
        cells.prune(capacity: 3)
        // Records 1 and 2 are three or more below the newest, 5; our cell with no record stands after 5 and stays.
        XCTAssertEqual(store.cells(serial).map { $0.seq }, [3, 4, 5, nil])
        _ = try XCTUnwrap(take([bolusRecord(tenOClock + 60, 20, 20), bolusRecord(tenOClock, 20, 20)] + past(5), recordCount: BolusCells.capacity))
        cells.prune(capacity: 3)
        // Our cell stands after 5, the place its record would have had: it goes with 5.
        XCTAssertEqual(store.cells(serial).map { $0.seq }, [5, nil, 6, 7])
        _ = try XCTUnwrap(take(
            [bolusRecord(tenOClock + 120, 20, 20), bolusRecord(tenOClock + 60, 20, 20), bolusRecord(tenOClock, 20, 20)] + past(5),
            recordCount: BolusCells.capacity
        ))
        cells.prune(capacity: 3)
        XCTAssertEqual(store.cells(serial).map { $0.seq }, [6, 7, 8])
    }

    func testAJournalStartedAnewIsLaidOverWithoutTheRecordsBeforeIt() throws {
        _ = cells.restart(past(5), offsetMs: 0, nowMs: nowMs)
        _ = cells.restart([bolusRecord(tenOClock + 600, 20, 20)], offsetMs: 0, nowMs: nowMs)
        XCTAssertEqual(cells.keptFrames()?.count, 1)
        let added = try XCTUnwrap(take([bolusRecord(tenOClock + 660, 20, 20), bolusRecord(tenOClock + 600, 20, 20)]))
        XCTAssertEqual(added.records.count, 1)
    }

    func testNothingIsKeptBeforeTheFirstAnswer() {
        XCTAssertNil(cells.keptFrames())
        XCTAssertNil(cells.readAtMs())
    }
}
