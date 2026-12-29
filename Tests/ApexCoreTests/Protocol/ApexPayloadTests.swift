import XCTest
@testable import ApexCore

final class ApexPayloadTests: XCTestCase {

    func testTheDeliveryCommandIsStopOrStartInOneByte() {
        XCTAssertEqual(ApexProtocol.ControlOpcode.setDelivery, 0x21)
        XCTAssertEqual(ApexPayload.delivery(stopped: true), [0x01])
        XCTAssertEqual(ApexPayload.delivery(stopped: false), [0x00])
    }

    func testABolusIsItsAmountInPumpStepsLittleEndianAndAZero() {
        // 2.5 U is 100 steps of 0.025 U.
        XCTAssertEqual(ApexPayload.bolus(2.5), [100, 0, 0])
        // 10 U is 400 steps: 0x0190.
        XCTAssertEqual(ApexPayload.bolus(10.0), [0x90, 0x01, 0])
    }

    func testAnAbsoluteTemporaryBasalIsTheModeTheQuarterHoursAndTheRate() {
        // 1.2 U/h is 48 steps, for two quarter hours.
        XCTAssertEqual(ApexPayload.absoluteTbr(rate: 1.2, quarterHours: 2), [ApexProtocol.TbrPayload.modeAbsolute, 2, 48, 0])
    }

    func testABasalProfileIsEveryRateInTurn() {
        let rates = (0..<ApexProtocol.basalSlots).map { $0 == 1 ? 6.4 : 0.5 }
        let payload = ApexPayload.basalProfile(rates)
        XCTAssertEqual(payload.count, 2 * ApexProtocol.basalSlots)
        XCTAssertEqual(Array(payload[0..<4]), [20, 0, 0x00, 0x01])
    }
}

final class ApexProtocolTests: XCTestCase {

    func testADoseReadFromStepsIsTheSameAsTheOneAskedANeighbourStepIsNot() {
        // 40 steps of 0.025 U do not make exactly 1.0 in a Double.
        XCTAssertTrue(ApexProtocol.sameDose(40 * ApexProtocol.doseScale, 1.0))
        XCTAssertTrue(ApexProtocol.sameDose(0.1 + 0.2, 0.3))
        XCTAssertFalse(ApexProtocol.sameDose(1.025, 1.0))
        XCTAssertFalse(ApexProtocol.sameDose(0.975, 1.0))
    }

    func testADoseIsRoundedToThePumpsStep() {
        XCTAssertEqual(ApexProtocol.onStep(1.15), 46 * ApexProtocol.doseScale, accuracy: 1e-9)
        XCTAssertEqual(ApexProtocol.onStep(1.16), 46 * ApexProtocol.doseScale, accuracy: 1e-9)
        XCTAssertEqual(ApexProtocol.onStep(1.17), 47 * ApexProtocol.doseScale, accuracy: 1e-9)
    }

    func testAnOrderIsRoundedToWhatThePumpDials() {
        let orders: [(Double, Double)] = [
            (0.0, 0.0), (0.025, 0.025), (0.725, 0.725), (0.975, 0.975), (0.99, 1.0), (1.04, 1.05), (1.15, 1.15),
            (1.99, 2.0), (2.0, 2.0), (2.025, 2.0), (2.125, 2.1), (2.575, 2.6), (3.175, 3.2), (15.1, 15.1), (20.0, 20.0),
        ]
        for (asked, dialled) in orders { XCTAssertEqual(ApexProtocol.onDial(asked), dialled, "\(asked)") }
    }

    func testTheDialValuesAreTheOnesAnOrderIsRoundedTo() {
        let values = ApexProtocol.dialValues(raw: 0, to: 1200)
        XCTAssertEqual(values.count, 40 + 20 + 281)
        XCTAssertEqual(values.filter { $0 >= 0.95 && $0 <= 2.2 }.prefix(4), [0.95, 0.975, 1.0, 1.05])
        XCTAssertEqual(values.filter { $0 >= 1.9 && $0 <= 2.2 }, [1.9, 1.95, 2.0, 2.1, 2.2])
        XCTAssertEqual(values.last, 30.0)
        for value in values { XCTAssertEqual(ApexProtocol.onDial(value), value) }
    }

    func testEveryRateOnThePumpsStepComesBackExactly() {
        for steps in 0...1000 {
            let rate = ApexProtocol.rate(steps: steps)
            XCTAssertEqual(ApexProtocol.onStep(rate), rate, "step \(steps)")
        }
    }

    func testTheTemporaryBasalPayloadKeepsEveryStepOnThePumpsScale() {
        for steps in 0...1000 {
            let rate = ApexProtocol.onStep(ApexProtocol.rate(steps: steps))
            let payload = ApexPayload.absoluteTbr(rate: rate, quarterHours: 1)
            XCTAssertEqual(Int(payload[2]) | Int(payload[3]) << 8, steps, "step \(steps)")
        }
    }
}
