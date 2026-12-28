import XCTest
@testable import ApexCore

/// The pump's alarm is an alert in the app while it stands.
final class PumpAlarmTests: XCTestCase {

    private let notifier = CollectingNotifier()
    private lazy var alarm = PumpAlarm(CollectingLog(), notifier)

    func testAnAlarmIsToldOnceAndTakenAwayWhenCleared() {
        alarm.seen([8])
        alarm.seen([8])
        XCTAssertEqual(notifier.posted, [.pumpAlarm])
        let before = notifier.dismissed.count
        alarm.seen([])
        XCTAssertEqual(notifier.dismissed.count, before + 1)
        XCTAssertEqual(notifier.posted, [.pumpAlarm])
    }

    func testAnotherAlarmIsToldAnew() {
        alarm.seen([3])
        alarm.seen([3, 13])
        XCTAssertEqual(notifier.posted, [.pumpAlarm, .pumpAlarm])
    }

    func testWithNoAlarmOnlyAnAlertOfARunBeforeIsTakenAwayOnce() {
        alarm.seen([])
        alarm.seen([])
        XCTAssertTrue(notifier.posted.isEmpty)
        XCTAssertEqual(notifier.dismissed, [.pumpAlarm])
    }

    func testTheAlarmsAreNamedAndAnUnknownOneIsToldByItsNumber() {
        XCTAssertEqual(PumpAlarm.names([11, 13, 77]), "motor error, reservoir empty, code 77")
    }
}
