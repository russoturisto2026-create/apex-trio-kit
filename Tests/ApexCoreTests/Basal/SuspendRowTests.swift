import XCTest
@testable import ApexCore

/// A status as the pump sends it, with what these tests change: the reservoir, today's count, the rate, one alarm.
private func statusCard(
    atMs: Int, today: Double = 5.0, basal: Double = 1.0, alarm: UInt8 = 0, suspended: Bool = false, reservoir: Double = 100.0
) -> ApexPumpState.StatusCard {
    var raw = JournalBench.statusFrame(reservoirUnits: reservoir)
    func put(_ offset: Int, _ value: Int) {
        raw[ApexResponseFrame.dataBaseOffset + offset] = UInt8(value & 0xFF)
        raw[ApexResponseFrame.dataBaseOffset + offset + 1] = UInt8(value >> 8)
    }
    put(ApexStatusV1.Offset.deliveredToday, Int((today / ApexProtocol.doseScale).rounded()))
    put(ApexStatusV1.Offset.scheduledBasal, suspended ? 0xFFFF : Int((basal / ApexProtocol.doseScale).rounded()))
    put(ApexStatusV1.Offset.alarmSlotFirst, Int(alarm))
    return ApexPumpState.StatusCard(status: ApexStatusV1.decode(ApexResponseFrame(raw))!, raw: raw, readAtMs: atMs, settings: nil)
}

/// A pump that gives nothing is a suspension row in the app, from the mark of the heartbeat that saw it to the one
/// that saw it give again. Stopped on the buttons the status says so; under an alarm the count of today's insulin decides.
final class SuspendRowTests: XCTestCase {

    private let serial = "12345678"
    private let mark = 1_800_000_000_000
    private let log = CollectingLog()
    private let history = FakeHistory()
    private let carrier = CollectingCarrier()
    private lazy var row = SuspendRow(log, history, carrier, ApexTrace(log, TestPreferences(), TestTime()))

    private func card(suspended: Bool = false, alarm: UInt8 = 0, today: Double = 5.0, basal: Double = 1.0) -> ApexPumpState.StatusCard {
        statusCard(atMs: mark, today: today, basal: basal, alarm: alarm, suspended: suspended)
    }

    /// The status of the reconciliation before, a quarter of an hour before `mark`, with `today` U counted.
    private func before(_ today: Double) -> TbrReconciliation.Reconciled {
        TbrReconciliation.Reconciled(status: statusCard(atMs: 0, today: today).status, atMs: mark - 15 * 60_000)
    }

    private func suspension(pumpId: Int, startMs: Int, durationMs: Int) -> HostWrite {
        .tbr(HostWrite.Tbr(
            pumpId: pumpId, startMs: startMs, rate: 0.0, isAbsolute: true, durationMs: durationMs, type: HostWrite.suspension
        ))
    }

    func testAStoppedPumpOpensTheRowAndTheNextHeartbeatMakesItLonger() {
        row.onHeartbeat(serial, card(suspended: true), markMs: mark, before: nil)
        XCTAssertEqual(carrier.written, [suspension(pumpId: mark + 3, startMs: mark, durationMs: SuspendRow.lengthMs)])
        carrier.clear()
        history.suspension = SuspendRow.Open(pumpId: mark + 3, startMs: mark)
        row.onHeartbeat(serial, card(suspended: true), markMs: mark + 300_000, before: nil)
        XCTAssertEqual(carrier.written, [suspension(pumpId: mark + 3, startMs: mark, durationMs: 300_000 + SuspendRow.lengthMs)])
    }

    func testAnAlarmAndACountThatStoodOpenTheRow() {
        row.onHeartbeat(serial, card(alarm: 13, today: 9.625), markMs: mark, before: before(9.625))
        XCTAssertEqual(carrier.written, [suspension(pumpId: mark + 3, startMs: mark, durationMs: SuspendRow.lengthMs)])
    }

    func testLowInsulinAndACountThatMovedOpenNoRow() {
        row.onHeartbeat(serial, card(alarm: 3, today: 4.875), markMs: mark, before: before(4.75))
        XCTAssertTrue(carrier.written.isEmpty)
    }

    func testACountThatMovesUnderAnAlarmEndsTheRow() {
        history.suspension = SuspendRow.Open(pumpId: 1, startMs: mark - 60_000)
        row.onHeartbeat(serial, card(alarm: 3, today: 4.875), markMs: mark, before: before(4.75))
        XCTAssertEqual(carrier.written, [.stopTbr(HostWrite.StopTbr(endMs: mark))])
    }

    func testARateTooLowToMoveTheCountLeavesTheRowAsItIs() {
        row.onHeartbeat(serial, card(alarm: 3, basal: 0.1), markMs: mark, before: before(5.0))
        XCTAssertTrue(carrier.written.isEmpty)
        history.suspension = SuspendRow.Open(pumpId: 1, startMs: mark - 600_000)
        row.onHeartbeat(serial, card(alarm: 3, basal: 0.1), markMs: mark, before: before(5.0))
        XCTAssertEqual(carrier.written, [suspension(pumpId: 1, startMs: mark - 600_000, durationMs: 600_000 + SuspendRow.lengthMs)])
    }

    func testAnAlarmAtTheFirstHeartbeatOrOverMidnightCannotTell() {
        row.onHeartbeat(serial, card(alarm: 13, today: 0.1), markMs: mark, before: nil)
        row.onHeartbeat(serial, card(alarm: 13, today: 0.1), markMs: mark, before: before(9.6))
        XCTAssertTrue(carrier.written.isEmpty)
    }

    func testAPumpThatGivesAgainEndsItsRowAndTouchesNoOther() {
        row.onHeartbeat(serial, card(), markMs: mark, before: before(4.75))
        XCTAssertTrue(carrier.written.isEmpty)
        history.suspension = SuspendRow.Open(pumpId: 1, startMs: mark - 60_000)
        row.onHeartbeat(serial, card(), markMs: mark, before: before(4.75))
        XCTAssertEqual(carrier.written, [.stopTbr(HostWrite.StopTbr(endMs: mark))])
    }
}

/// The whole reconciliation holds a status against the one before it, not against itself.
final class ReconciliationBeforeTests: XCTestCase {

    private let serial = "12345678"
    private let start = JournalBench.two * 1000
    private let store = MemoryStore()
    private let log = CollectingLog()
    private let history = FakeHistory()
    private let carrier = CollectingCarrier()
    private let preferences = TestPreferences()
    private let time = TestTime()

    private lazy var driver = ApexDriver(
        link: NoLink(), store: store, preferences: preferences, notifier: CollectingNotifier(), carrier: carrier,
        history: history, log: log, time: time
    )

    private lazy var reconciliation = Reconciliation(
        log, store,
        BolusReconciliation(log, store, readWhole: { _ in nil }, carrier, history, preferences, reservoirNow: { nil }, driver.trace),
        driver.tbrReconciliation, BasalPeriodKeeper(log, preferences, store, history, driver.trace),
        SuspendRow(log, history, carrier, driver.trace),
        RunningBolus(log, driver.manager, driver.bolusDelivery, driver.trace, time), carrier, preferences, driver.trace
    )

    /// The heartbeat `minutes` after the start, with `card` read two seconds after it; no bolus since the one before.
    private func heartbeat(_ minutes: Int, today: Double, alarm: UInt8 = 0, reservoir: Double = 100.0) throws {
        let atMs = start + minutes * 60_000
        let picture = PumpPicture(
            heartbeatAtMs: atMs, status: statusCard(atMs: atMs + 2_000, today: today, alarm: alarm, reservoir: reservoir),
            boluses: nil, bolusGate: BolusGate.Decision(false, "test"),
            days: JournalRead(JournalBench.days(bolusRaw: 0), repeatedBroken: false),
            tbr: nil, tbrGate: TbrGate.Decision(false, "test"), readAtMs: atMs + 4_000
        )
        XCTAssertTrue(try reconciliation.run(serial, picture, offsetMs: 0).succeeded)
    }

    private var suspensions: Int {
        carrier.written.filter { write in
            if case let .tbr(row) = write { return row.type == HostWrite.suspension }
            return false
        }.count
    }

    func testACountThatStoodSinceTheHeartbeatBeforeUnderAnAlarmIsASuspension() throws {
        try heartbeat(0, today: 5.0)
        try heartbeat(5, today: 5.0, alarm: 13)
        XCTAssertEqual(suspensions, 1)
    }

    func testACountThatMovedSinceTheHeartbeatBeforeUnderAnAlarmIsNone() throws {
        try heartbeat(0, today: 5.0)
        try heartbeat(5, today: 5.075, alarm: 3)
        XCTAssertEqual(suspensions, 0)
    }

    func testAReservoirThatGrewSinceTheHeartbeatBeforeStartsTheWatch() throws {
        preferences.refillEvent = true
        try heartbeat(0, today: 5.0, reservoir: 10.0)
        XCTAssertNil(store.state(serial, RefillJournal.watchKey))
        try heartbeat(5, today: 5.075, reservoir: 290.0)
        XCTAssertEqual(store.state(serial, RefillJournal.watchKey), "\(start);\(start + 5 * 60_000)")
    }
}
