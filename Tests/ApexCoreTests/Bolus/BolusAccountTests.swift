import Foundation
import XCTest
@testable import ApexCore

/// The plain path: our picture of each bolus, its row at once, and the pairing of a record with it.
final class BolusAccountTests: XCTestCase {

    private let store = MemoryStore()
    private let serial = "12345678"
    private lazy var journal = BolusCells(store, serial)
    private lazy var account = BolusAccount(store, serial)
    /// The pump's clock stands at UTC in these tests: a key is the moment in seconds.
    private let offsetMs = 0
    private let tenOClock = 1_760_000_000 / 60 * 60 // a whole minute
    private var nowMs: Int { tenOClock * 1000 + 90_000 }

    /// The past of the pump: `count` records a minute apart, newest first as the pump answers, taken in on a first read.
    @discardableResult
    private func pastOf(_ count: Int) -> BolusCells.Added {
        journal.restart((1...count).map { bolusRecord(tenOClock - $0 * 60, 20, 20) }, offsetMs: offsetMs, nowMs: nowMs)
    }

    /// A short answer: `top` over the five records of the past.
    private func answerWith(_ top: BolusCells.Answered...) throws -> BolusCells.Added {
        let answer = top + (1...5).map { bolusRecord(tenOClock - $0 * 60, 20, 20) }
        return try XCTUnwrap(journal.take(answer, recordCount: answer.count, offsetMs: offsetMs, nowMs: nowMs))
    }

    private func accepted(_ afterTenMs: Int, _ units: Double, _ type: String = "NORMAL") -> Action {
        account.commandAccepted(acceptedAtMs: tenOClock * 1000 + afterTenMs, units: units, type: type).action
    }

    private func finished(_ action: Action, _ units: Double, frames: Int, pressed: Bool, cancelled: Bool, completed: Bool) -> Action {
        account.finished(action, reportedUnits: units, frames: frames, cancelPressed: pressed, cancelAccepted: cancelled, completed: completed)
    }

    private func pair(_ records: [JournalEntry]) -> [Action?] {
        var open = account.openActions()
        return account.pair(records, open: &open)
    }

    func testTheWholeJournalLaysOverTheCopyOfAShortAnswerAndAShortAnswerOverTheCopyOfTheWholeJournal() throws {
        pastOf(5)
        // The whole journal, under its own object byte: one record new over the five of the copy.
        let object = ApexProtocol.HistoryOpcode.bolusHistory
        let whole = [bolusRecord(tenOClock, 20, 20, objectType: object)] +
            (1...5).map { bolusRecord(tenOClock - $0 * 60, 20, 20, objectType: object) }
        let added = try XCTUnwrap(journal.take(whole, recordCount: whole.count, offsetMs: offsetMs, nowMs: nowMs))
        XCTAssertEqual(added.records.count, 1)
        XCTAssertEqual(journal.topSeq(), 6)
        // Then a short answer, one record newer, over the copy taken from the whole journal.
        let short = [bolusRecord(tenOClock + 60, 20, 20), bolusRecord(tenOClock, 20, 20)] + (1...4).map { bolusRecord(tenOClock - $0 * 60, 20, 20) }
        let again = try XCTUnwrap(journal.take(short, recordCount: 7, offsetMs: offsetMs, nowMs: nowMs))
        XCTAssertEqual(again.records.count, 1)
        XCTAssertEqual(journal.topSeq(), 7)
    }

    func testThePumpAcceptsOurBolusThePictureOpensWhereTheJournalStoodTheRowGoesAtOnceAtTheOrderedDose() {
        pastOf(3)
        let acceptedAt = tenOClock * 1000 + 17_000
        let accepted = account.commandAccepted(acceptedAtMs: acceptedAt, units: 1.0, type: "NORMAL")
        XCTAssertEqual(accepted.action.journalTopSeq, 3)
        XCTAssertEqual(accepted.row, HostWrite.EarlyBolus(tempId: acceptedAt, timestampMs: acceptedAt, amountUnits: 1.0, type: "NORMAL"))
        XCTAssertTrue(accepted.action.seenNothing)
        XCTAssertFalse(accepted.action.lastWordSeen)
    }

    func testAPictureKeptBeforeTheSpeedWasKeptIsReadWithNoSpeed() throws {
        let old = "{\"id\":1,\"acceptedAtMs\":2,\"amount\":1.5,\"type\":\"SMB\",\"journalTopSeq\":3," +
            "\"frames\":0,\"cancelPressed\":false,\"cancelAccepted\":false,\"completed\":true}"
        let action = try JSONDecoder().decode(Action.self, from: Data(old.utf8))
        XCTAssertNil(action.slowSpeed)
        XCTAssertEqual(action, Action(id: 1, acceptedAtMs: 2, amount: 1.5, type: "SMB", journalTopSeq: 3, completed: true))
        let slow = Action(acceptedAtMs: 2, amount: 1.5, type: "SMB", journalTopSeq: 3, slowSpeed: true)
        XCTAssertEqual(try JSONDecoder().decode(Action.self, from: JSONEncoder().encode(slow)), slow)
    }

    func testTheCancelThePumpAcceptedIsTheEndOfTheBolus() {
        pastOf(3)
        let action = accepted(0, 1.0)
        XCTAssertTrue(account.waitsForItsEnd())
        _ = finished(action, 0.0, frames: 0, pressed: true, cancelled: false, completed: false)
        XCTAssertTrue(account.waitsForItsEnd(), "the pump did not accept the cancel")
        _ = finished(action, 0.0, frames: 0, pressed: true, cancelled: true, completed: false)
        XCTAssertFalse(account.waitsForItsEnd())
    }

    func testTheEndOfTheBolusIsKeptInThePicture() throws {
        pastOf(3)
        let action = accepted(0, 1.0)
        let running = account.progress(action, seenUnits: 0.3)
        XCTAssertEqual(account.openActions(), [action], "nothing is stored while the bolus runs")
        let ended = finished(running, 0.35, frames: 7, pressed: true, cancelled: true, completed: false)
        let kept = try XCTUnwrap(account.openActions().first)
        XCTAssertEqual(account.openActions().count, 1)
        XCTAssertEqual(kept, ended)
        XCTAssertEqual(try XCTUnwrap(kept.seenUnits), 0.35, accuracy: 1e-9)
        XCTAssertEqual(kept.frames, 7)
        XCTAssertTrue(kept.cancelPressed && kept.cancelAccepted && !kept.completed)
        XCTAssertTrue(kept.lastWordSeen)
    }

    func testCancelledWithAFrameSeenTheRowShowsTheLastFrameAtOnceNothingSeenOrAllGivenTheRowStays() throws {
        let stopped = accepted(0, 1.0)
        let shown = try XCTUnwrap(account.seenRow(finished(stopped, 0.4, frames: 3, pressed: true, cancelled: true, completed: false)))
        XCTAssertEqual(shown.amountUnits, 0.4, accuracy: 1e-9)
        XCTAssertEqual(shown.tempId, stopped.tempId)
        XCTAssertNil(shown.pumpId)
        let unanswered = accepted(1_000, 1.0)
        XCTAssertNil(account.seenRow(finished(unanswered, 0.4, frames: 3, pressed: true, cancelled: false, completed: false)), "a cancel the pump did not accept")
        let blind = accepted(2_000, 1.0)
        XCTAssertNil(account.seenRow(finished(blind, 0.0, frames: 0, pressed: true, cancelled: true, completed: false)), "no frame seen")
        let whole = accepted(3_000, 1.0)
        XCTAssertNil(account.seenRow(finished(whole, 1.0, frames: 20, pressed: false, cancelled: false, completed: true)))
        let noDose = accepted(4_000, 1.0)
        XCTAssertNil(account.seenRow(finished(noDose, 0.0, frames: 0, pressed: false, cancelled: false, completed: true)), "a completion with no dose in it")
    }

    func testARecordPairsWithOurPictureByWhatWasOrderedAndWhatWasWrittenTheOldestPictureFirst() throws {
        pastOf(5)
        let first = finished(accepted(10_000, 0.5, "SMB"), 0.5, frames: 10, pressed: false, cancelled: false, completed: true)
        let second = finished(accepted(40_000, 0.8), 0.15, frames: 3, pressed: true, cancelled: true, completed: false)
        // The 0.8 U bolus was stopped at 0.15 U; its record comes over the 0.5 U one.
        let added = try answerWith(bolusRecord(tenOClock + 60, 32, 6), bolusRecord(tenOClock, 20, 20))
        var open = account.openActions()
        let pairs = account.pair(added.records, open: &open)
        XCTAssertEqual(pairs[0]?.id, first.id)
        XCTAssertEqual(pairs[1]?.id, second.id)
        XCTAssertTrue(open.isEmpty)
        let key = journal.keys()[added.records[1].seq]
        let row = account.row(
            try XCTUnwrap(ApexBolusRecord.decode(added.records[1].frame)), try XCTUnwrap(pairs[1]), key: key, notBeforeMs: 0
        )
        XCTAssertNotNil(key)
        XCTAssertEqual(row.pumpId, key)
        XCTAssertEqual(row.timestampMs, second.acceptedAtMs)
        XCTAssertEqual(row.amountUnits, 0.15, accuracy: 1e-9)
        XCTAssertEqual(row.type, "NORMAL")
        XCTAssertEqual(row.tempId, second.tempId)
    }

    func testARecordOneStepShortOfTheLastFrameOfAStoppedBolusPairsThreeStepsDoesNot() throws {
        pastOf(5)
        _ = finished(accepted(0, 1.0), 0.4, frames: 8, pressed: true, cancelled: true, completed: false)
        let far = pair(try answerWith(bolusRecord(tenOClock, 40, 13)).records)
        XCTAssertEqual(far.count, 1)
        XCTAssertNil(far[0], "0.325 against 0.4")
        let newest = try XCTUnwrap(try answerWith(bolusRecord(tenOClock + 60, 40, 15), bolusRecord(tenOClock, 40, 13)).records.last)
        let near = pair([newest])
        XCTAssertEqual(near.first??.id, account.openActions().first?.id, "0.375 against 0.4")
        XCTAssertNotNil(near.first ?? nil)
    }

    func testARecordOfAnotherDoseOrOneWithAnExtendedPartPairsWithNothing() throws {
        pastOf(5)
        _ = accepted(5_000, 0.4, "SMB")
        let other = pair(try answerWith(bolusRecord(tenOClock, 12, 12)).records)
        XCTAssertEqual(other.count, 1)
        XCTAssertNil(other[0])
        let extended = try answerWith(bolusRecord(tenOClock + 60, 16, 16, extendedRaw: 4), bolusRecord(tenOClock, 12, 12)).records
        let withPart = pair(Array(extended.prefix(1)))
        XCTAssertEqual(withPart.count, 1)
        XCTAssertNil(withPart[0])
    }

    func testARecordThatDeliveredNothingIsNobodysAFaultyCellItDoesNotPair() throws {
        pastOf(5)
        _ = accepted(0, 0.5, "SMB")
        let pairs = pair(try answerWith(bolusRecord(tenOClock, 20, 0)).records)
        XCTAssertEqual(pairs.count, 1)
        XCTAssertNil(pairs[0])
    }

    func testARecordOlderThanThePlaceOfOurPicturePairsWithNothing() {
        let added = pastOf(5)
        _ = accepted(0, 0.5, "SMB")
        let pairs = pair(Array(added.records.prefix(1)))
        XCTAssertEqual(pairs.count, 1)
        XCTAssertNil(pairs[0])
    }

    func testAnEqualRecordStampedMinutesBeforeOurBolusIsNotOursThoughItStandsAboveOurPlace() throws {
        pastOf(5)
        // Another's 0.2 U at 10:00 was not read before our 0.2 U at 10:05:41: both records stand above our place.
        let ours = accepted(341_000, 0.2, "SMB")
        let pairs = pair(try answerWith(bolusRecord(tenOClock + 300, 8, 8), bolusRecord(tenOClock, 8, 8)).records)
        XCTAssertNil(pairs[0], "the record of 10:00 is another's")
        XCTAssertEqual(pairs[1]?.id, ours.id)
    }

    func testOurBolusHasItsCellFromTheMomentThePumpAcceptedItWithNoRecordYet() throws {
        pastOf(3)
        let action = accepted(0, 0.5, "SMB")
        let cell = try XCTUnwrap(store.cells(serial).first { $0.action != nil })
        XCTAssertEqual(cell.id, action.id)
        XCTAssertNil(cell.seq)
        XCTAssertTrue(cell.inHost && cell.open)
    }
}
