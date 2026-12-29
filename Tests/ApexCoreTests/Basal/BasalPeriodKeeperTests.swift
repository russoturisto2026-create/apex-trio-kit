import XCTest
@testable import ApexCore

/// Whether a heartbeat closes the period of the exact basal record, and what is written then.
final class BasalPeriodKeeperTests: XCTestCase {

    private let serial = "12345678"
    /// 2026-11-03 00:00 UTC as the day's key; the heartbeats at 10:05 and 10:10 of that day, phone clock.
    private let today = JournalBench.two - 14 * 3_600
    private var tenOhFive: Int { today * 1000 + 10 * 3_600_000 + 5 * 60_000 }
    private var tenTen: Int { tenOhFive + 5 * 60_000 }

    private let log = CollectingLog()
    private let store = MemoryStore()
    private let history = FakeHistory()
    private let preferences = TestPreferences()
    private lazy var keeper = BasalPeriodKeeper(log, preferences, store, history, ApexTrace(log, preferences, TestTime()))

    override func setUp() {
        super.setUp()
        preferences.exactBasal = ExactBasalMode.heartbeat.rawValue
    }

    private func day(_ basalRaw: Int) -> ApexRead<ApexDailyRecord> {
        JournalBench.day(bolusRaw: 40, dayOfMonth: 3, index: 0, basalRaw: basalRaw)
    }

    /// The period begun at 10:05 with 400 steps of basal.
    private func begun() {
        store.putState(serial, BasalPeriodKeeper.statePeriod, BasalPeriod.Mark(atMs: tenOhFive, day: day(400).record).encode())
    }

    private func closesAt(_ basalRaw: Int, broken: Bool = false) -> Bool {
        let now = Delivered(days: [day(basalRaw).record], broken: broken)
        return keeper.closesAt(serial, heartbeatAtMs: tenTen, now: now, readAtMs: tenTen + 5_000, settings: nil)
    }

    /// The heartbeat of 10:10 with `basalRaw` steps of basal today.
    private func heartbeat(_ basalRaw: Int) throws {
        let raw = JournalBench.statusFrame(reservoirUnits: 100.0)
        let status = try XCTUnwrap(ApexStatusV1.decode(ApexResponseFrame(raw)))
        keeper.onHeartbeat(serial, PumpPicture(
            heartbeatAtMs: tenTen, status: ApexPumpState.StatusCard(status: status, raw: raw, readAtMs: tenTen, settings: nil),
            boluses: nil, bolusGate: BolusGate.Decision(false, "test"),
            days: JournalRead(ApexJournalAnswer([day(basalRaw)], recordCount: 1), repeatedBroken: false),
            tbr: nil, tbrGate: TbrGate.Decision(false, "test"), readAtMs: tenTen + 5_000
        ))
    }

    func testThePeriodBegunAtTheLastHeartbeatClosesAtThisOne() throws {
        begun()
        XCTAssertTrue(closesAt(404))
        try heartbeat(404)
        XCTAssertFalse(history.placed.isEmpty)
    }

    func testNothingClosesWithTheModeOffOrBrokenStatisticsOrNoPeriod() {
        XCTAssertFalse(closesAt(404))
        begun()
        XCTAssertFalse(closesAt(404, broken: true))
        preferences.exactBasal = ExactBasalMode.off.rawValue
        XCTAssertFalse(closesAt(404))
    }

    func testMoreThanThePumpCanDeliverWritesNoRowAndThePeriodBeginsAnewFromToday() throws {
        begun()
        XCTAssertFalse(closesAt(400 + 1614))
        try heartbeat(400 + 1614)
        XCTAssertTrue(history.placed.isEmpty)
        XCTAssertTrue(history.removed.isEmpty)
        let mark = try XCTUnwrap(BasalPeriod.Mark.decode(store.state(serial, BasalPeriodKeeper.statePeriod)))
        XCTAssertEqual(mark.atMs, tenTen)
        XCTAssertEqual(mark.day.basalUnits, Double(400 + 1614) * 0.025, accuracy: 1e-9)
    }
}
