import XCTest
@testable import ApexCore

final class ApexDeliveryPlanTests: XCTestCase {

    func testSuspendingAnActivePumpPlansTheStop() {
        XCTAssertEqual(
            ApexDeliveryPlan.make(action: .suspend, status: deliveryStatus(), unsupported: false),
            .stop
        )
    }

    func testSuspendingASuspendedPumpDoesNothing() {
        XCTAssertEqual(
            ApexDeliveryPlan.make(action: .suspend, status: deliveryStatus(suspended: true), unsupported: false),
            .alreadyDone
        )
    }

    func testSuspendingWithATemporaryBasalCancelsItFirst() {
        XCTAssertEqual(
            ApexDeliveryPlan.make(action: .suspend, status: deliveryStatus(tbrActive: true), unsupported: false),
            .cancelTemporaryBasalThenStop
        )
    }

    func testResumingASuspendedPumpPlansTheStart() {
        XCTAssertEqual(
            ApexDeliveryPlan.make(action: .resume, status: deliveryStatus(suspended: true), unsupported: false),
            .start
        )
    }

    func testResumingAnActivePumpDoesNothing() {
        XCTAssertEqual(
            ApexDeliveryPlan.make(action: .resume, status: deliveryStatus(), unsupported: false),
            .alreadyDone
        )
    }

    func testALockedOrAlarmedOrUnsupportedPumpRefusesBothActions() {
        XCTAssertEqual(
            ApexDeliveryPlan.make(action: .suspend, status: deliveryStatus(locked: true), unsupported: false),
            .refused(.pumpLocked)
        )
        XCTAssertEqual(
            ApexDeliveryPlan.make(action: .resume, status: deliveryStatus(locked: true), unsupported: false),
            .refused(.pumpLocked)
        )
        XCTAssertEqual(
            ApexDeliveryPlan.make(action: .suspend, status: deliveryStatus(alarms: [7]), unsupported: false),
            .refused(.pumpAlarm)
        )
        XCTAssertEqual(
            ApexDeliveryPlan.make(action: .resume, status: deliveryStatus(alarms: [7]), unsupported: false),
            .refused(.pumpAlarm)
        )
        XCTAssertEqual(
            ApexDeliveryPlan.make(action: .suspend, status: deliveryStatus(), unsupported: true),
            .refused(.pumpUnsupported)
        )
        XCTAssertEqual(
            ApexDeliveryPlan.make(action: .resume, status: deliveryStatus(suspended: true), unsupported: true),
            .refused(.pumpUnsupported)
        )
    }
}
