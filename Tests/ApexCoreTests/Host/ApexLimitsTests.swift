import XCTest
@testable import ApexCore

/// The app's limits go to the pump when they differ from the pump's, but never a limit the app has not told yet.
final class ApexLimitsTests: XCTestCase {

    /// The alerts of a heartbeat with the app's limits at `bolus` and `basal`; the pump holds 6.0 U and 2.5 U/h.
    /// The link is down: a write that was tried fails, and the user is told of it.
    private func alerts(bolus: Double, basal: Double) throws -> [ApexAlert] {
        let preferences = TestPreferences()
        preferences.maxBolusUnits = bolus
        preferences.maxBasalRate = basal
        let notifier = CollectingNotifier()
        let driver = ApexDriver(
            link: NoLink(), store: MemoryStore(), preferences: preferences, notifier: notifier, carrier: CollectingCarrier(),
            history: FakeHistory(), log: CollectingLog(), time: TestTime()
        )
        let frame = singleFrame(hexToBytes(Frames.suspendedStatusV1))
        let card = ApexPumpState.StatusCard(
            status: try XCTUnwrap(ApexStatusV1.decode(frame)), raw: frame.raw, readAtMs: 0,
            settings: try XCTUnwrap(ApexSettings.decode(frame, alarmDuration: preferences.alarmDuration))
        )
        driver.limits.onHeartbeat(preferences.serialNumber, card)
        return notifier.posted
    }

    func testTheSameLimitsAreNotWritten() throws {
        XCTAssertEqual(try alerts(bolus: 6.0, basal: 2.5), [])
    }

    func testAChangedLimitIsWritten() throws {
        XCTAssertEqual(try alerts(bolus: 8.0, basal: 2.5), [.pumpSettings])
    }

    func testALimitOfZeroIsNotWritten() throws {
        XCTAssertEqual(try alerts(bolus: 0.0, basal: 0.0), [])
        XCTAssertEqual(try alerts(bolus: 0.0, basal: 3.0), [])
        XCTAssertEqual(try alerts(bolus: 8.0, basal: 0.0), [])
    }
}
