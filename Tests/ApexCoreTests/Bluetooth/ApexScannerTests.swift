import XCTest
@testable import ApexBluetooth

final class ApexScannerTests: XCTestCase {

    func testTheScannerFiltersByTheNotifyService() {
        XCTAssertEqual(ApexScanner.scanServices, [GattAttributes.serviceNotify])
    }

    func testTheScannerCanBeMadeWithAnInjectedClockOrNone() {
        _ = ApexScanner()
        _ = ApexScanner(nowMs: { 0 })
    }

    func testTheScanThrottleForwardsTheFirstAdvertisementAtOnce() {
        var throttle = ApexScanner.Throttle()
        let found = ApexScanner.Found(name: "Apex", address: "one")
        XCTAssertEqual(throttle.offer(found, nowMs: 1_000), found)
    }

    func testTheScanThrottleHoldsARepeatWithinTheWindow() {
        var throttle = ApexScanner.Throttle()
        let first = ApexScanner.Found(name: "Apex", address: "one")
        let again = ApexScanner.Found(name: "Apex again", address: "one")
        XCTAssertEqual(throttle.offer(first, nowMs: 1_000), first)
        XCTAssertNil(throttle.offer(again, nowMs: 1_100))
        XCTAssertNil(throttle.offer(again, nowMs: 1_249))
    }

    func testTheScanThrottleForwardsAfterTheWindow() {
        var throttle = ApexScanner.Throttle()
        let first = ApexScanner.Found(name: "Apex", address: "one")
        let held = ApexScanner.Found(name: "Apex held", address: "one")
        let latest = ApexScanner.Found(name: "Apex latest", address: "one")
        XCTAssertEqual(throttle.offer(first, nowMs: 1_000), first)
        XCTAssertNil(throttle.offer(held, nowMs: 1_100))
        XCTAssertEqual(throttle.offer(latest, nowMs: 1_250), latest)
    }

    func testTheScanThrottleForwardsEachPeripheralOnItsOwnWindow() {
        var throttle = ApexScanner.Throttle()
        let one = ApexScanner.Found(name: "Apex", address: "one")
        let two = ApexScanner.Found(name: "Apex", address: "two")
        XCTAssertEqual(throttle.offer(one, nowMs: 1_000), one)
        XCTAssertEqual(throttle.offer(two, nowMs: 1_100), two)
        XCTAssertNil(throttle.offer(one, nowMs: 1_100))
    }

    func testTheScanThrottleForwardsAtOnceAfterItIsCleared() {
        var throttle = ApexScanner.Throttle()
        let found = ApexScanner.Found(name: "Apex", address: "one")
        XCTAssertEqual(throttle.offer(found, nowMs: 1_000), found)
        throttle.reset()
        XCTAssertEqual(throttle.offer(found, nowMs: 1_010), found)
    }

    func testTheScanThrottleForwardsAfterTheClockGoesBackwards() {
        var throttle = ApexScanner.Throttle()
        let found = ApexScanner.Found(name: "Apex", address: "one")
        XCTAssertEqual(throttle.offer(found, nowMs: 1_000), found)
        XCTAssertEqual(throttle.offer(found, nowMs: 900), found)
        XCTAssertNil(throttle.offer(found, nowMs: 1_000))
        XCTAssertEqual(throttle.offer(found, nowMs: 1_150), found)
    }

    func testStoppingTheScannerClearsTheScanThrottle() {
        let scanner = ApexScanner()
        let found = ApexScanner.Found(name: "Apex", address: "one")
        XCTAssertEqual(scanner.throttle.offer(found, nowMs: 1_000), found)
        scanner.stop()
        scanner.queue.sync {}
        XCTAssertEqual(scanner.throttle.offer(found, nowMs: 1_010), found)
    }

    func testTheFoundPumpCarriesItsSignalOrNil() {
        let quiet = ApexScanner.Found(name: "Apex", address: "one")
        XCTAssertNil(quiet.signal)
        let strong = ApexScanner.Found(name: "Apex", address: "one", signal: -55)
        XCTAssertEqual(strong.signal, -55)
    }

    func testUnavailableRSSIIsReportedAsNoSignal() {
        XCTAssertNil(ApexScanner.signal(fromRSSI: 127))
        XCTAssertNil(ApexScanner.signal(fromRSSI: 0))
        XCTAssertEqual(ApexScanner.signal(fromRSSI: -55), -55)
    }
}
