// The scanner exists only where CoreBluetooth does.
#if canImport(CoreBluetooth)
import XCTest
@testable import ApexBluetooth

final class ApexScannerTests: XCTestCase {

    func testTheScannerFiltersByTheNotifyService() {
        XCTAssertEqual(ApexScanner.scanServices, [GattAttributes.serviceNotify])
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
#endif
