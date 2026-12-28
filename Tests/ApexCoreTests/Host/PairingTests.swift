import XCTest
@testable import ApexCore

final class PairingTests: XCTestCase {

    private func benchDriver(link: TestLink) -> ApexDriver {
        let preferences = TestPreferences()
        preferences.serialNumber = "12345678"
        let driver = ApexDriver(
            link: link, store: MemoryStore(), preferences: preferences,
            notifier: CollectingNotifier(), carrier: CollectingCarrier(), history: FakeHistory(),
            log: CollectingLog(), time: TestTime()
        )
        driver.pumpState.serialNumber = "12345678"
        return driver
    }

    func testAPairingRefusalIsReportedThroughTheCompletion() {
        let link = TestLink()
        link.isConnected = false
        link.refusePairing = true
        let driver = benchDriver(link: link)

        var answered: Bool?
        var refused: Bool?
        driver.pair { a, r in answered = a; refused = r }
        driver.queue.sync {}

        XCTAssertEqual(answered, false)
        XCTAssertEqual(refused, true)
        XCTAssertFalse(link.pairing)
    }

    func testASilentPairingIsNotARefusal() {
        let link = TestLink()
        link.isConnected = false
        let driver = benchDriver(link: link)

        var answered: Bool?
        var refused: Bool?
        driver.pair { a, r in answered = a; refused = r }
        driver.queue.sync {}

        XCTAssertEqual(answered, false)
        XCTAssertEqual(refused, false)
        XCTAssertFalse(link.pairing)
    }

    func testEndPairingClosesThePairingModeBeforeTheQueuedTurnRuns() {
        let link = TestLink()
        link.isConnected = false
        link.refusePairing = true
        let driver = benchDriver(link: link)

        var answered: Bool?
        var refused: Bool?
        driver.pair { a, r in answered = a; refused = r }
        XCTAssertTrue(link.pairing)
        driver.endPairing()
        XCTAssertFalse(link.pairing)

        driver.queue.sync {}
        XCTAssertEqual(answered, false)
        XCTAssertEqual(refused, false)
        XCTAssertFalse(link.pairing)
    }

    func testAnOldPairingDoesNotEndANewerPairing() {
        let link = TestLink()
        link.isConnected = false
        let driver = benchDriver(link: link)
        let queue = driver.queue

        queue.suspend()
        driver.pair { _, _ in }
        var pairingWhileNewerWaiting: Bool?
        queue.async { pairingWhileNewerWaiting = link.pairing }
        driver.pair { _, _ in }
        queue.resume()
        queue.sync {}

        XCTAssertEqual(pairingWhileNewerWaiting, true)
        XCTAssertFalse(link.pairing)
    }
}
