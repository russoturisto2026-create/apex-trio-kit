import XCTest
@testable import ApexCore

final class ApexDeliveryCommandTests: XCTestCase {

    func testSuspendCancelsATemporaryBasalThenStopsAndConfirms() {
        let fake = DeliveryFake(deliveryStatus(tbrActive: true))
        fake.onSend = { stopped in
            if stopped { fake.status = deliveryStatus(suspended: true) }
        }
        let outcome = makeCommand(fake).suspend("12345678")
        XCTAssertNil(outcome.failure)
        XCTAssertTrue(outcome.suspended)
        XCTAssertTrue(outcome.enacted)
        XCTAssertEqual(fake.cancels, 1)
        XCTAssertEqual(fake.sent, [true])
    }

    func testResumeStartsAndConfirms() {
        let fake = DeliveryFake(deliveryStatus(suspended: true))
        fake.onSend = { stopped in
            if !stopped { fake.status = deliveryStatus() }
        }
        let outcome = makeCommand(fake).resume("12345678")
        XCTAssertNil(outcome.failure)
        XCTAssertFalse(outcome.suspended)
        XCTAssertTrue(outcome.enacted)
        XCTAssertEqual(fake.cancels, 0)
        XCTAssertEqual(fake.sent, [false])
    }

    func testARefusedStopIsReportedAndNotConfirmed() {
        let fake = DeliveryFake(deliveryStatus())
        fake.answer = .refused
        let outcome = makeCommand(fake).suspend("12345678")
        XCTAssertEqual(outcome.failure, .refusedByPump)
        XCTAssertFalse(outcome.enacted)
        XCTAssertEqual(fake.sent, [true])
    }

    func testAStopTheStatusDoesNotShowIsNotReportedAsDone() {
        let fake = DeliveryFake(deliveryStatus())
        fake.answer = .accepted
        let outcome = makeCommand(fake).suspend("12345678")
        XCTAssertEqual(outcome.failure, .deliveryNotConfirmed)
        XCTAssertFalse(outcome.enacted)
        XCTAssertEqual(fake.sent, [true])
    }

    func testAlreadyStoppedSendsNothing() {
        let fake = DeliveryFake(deliveryStatus(suspended: true))
        let outcome = makeCommand(fake).suspend("12345678")
        XCTAssertNil(outcome.failure)
        XCTAssertTrue(outcome.suspended)
        XCTAssertFalse(outcome.enacted)
        XCTAssertTrue(fake.sent.isEmpty)
        XCTAssertEqual(fake.cancels, 0)
    }

    func testALockedPumpSendsNothing() {
        let fake = DeliveryFake(deliveryStatus(locked: true))
        let outcome = makeCommand(fake).suspend("12345678")
        XCTAssertEqual(outcome.failure, .pumpLocked)
        XCTAssertTrue(fake.sent.isEmpty)
    }

    func testTheDriverSuspendsWith0x21AndConfirmsFromStatusWithoutWritingHistory() {
        let link = DeliveryLink()
        let carrier = CollectingCarrier()
        let driver = makeDriver(link, carrier: carrier)
        var outcome: ApexDeliveryCommand.Outcome?
        let done = expectation(description: "suspend completes")
        driver.suspendDelivery { outcome = $0; done.fulfill() }
        wait(for: [done], timeout: 2)

        XCTAssertNil(outcome?.failure)
        XCTAssertTrue(outcome?.suspended == true)
        XCTAssertTrue(outcome?.enacted == true)
        XCTAssertEqual(link.deliveryPayloads, [[0x01]])
        XCTAssertTrue(carrier.written.isEmpty)
    }

    func testTheDriverResumesWith0x21AndConfirmsFromStatus() {
        let link = DeliveryLink()
        link.suspended = true
        let driver = makeDriver(link)
        var outcome: ApexDeliveryCommand.Outcome?
        let done = expectation(description: "resume completes")
        driver.resumeDelivery { outcome = $0; done.fulfill() }
        wait(for: [done], timeout: 2)

        XCTAssertNil(outcome?.failure)
        XCTAssertFalse(outcome?.suspended == true)
        XCTAssertTrue(outcome?.enacted == true)
        XCTAssertEqual(link.deliveryPayloads, [[0x00]])
    }

    func testTheDriverDoesNotReportStoppedWhenStatusDoesNotConfirm() {
        let link = DeliveryLink(confirmDelivery: false)
        let driver = makeDriver(link)
        var outcome: ApexDeliveryCommand.Outcome?
        let done = expectation(description: "suspend completes")
        driver.suspendDelivery { outcome = $0; done.fulfill() }
        wait(for: [done], timeout: 2)

        XCTAssertEqual(outcome?.failure, .deliveryNotConfirmed)
        XCTAssertFalse(outcome?.enacted == true)
        XCTAssertFalse(outcome?.suspended == true)
        XCTAssertEqual(link.deliveryPayloads, [[0x01]])
    }
}

private final class DeliveryFake {

    var status: ApexStatusV1
    var answer: ApexAnswer = .accepted
    private(set) var reads = 0
    private(set) var sent: [Bool] = []
    private(set) var cancels = 0
    var onSend: ((Bool) -> Void)?

    init(_ status: ApexStatusV1) {
        self.status = status
    }

    func readStatus() -> ApexPumpState.StatusCard {
        reads += 1
        return ApexPumpState.StatusCard(status: status, raw: [], readAtMs: 1_000, settings: nil)
    }

    func sendDelivery(stopped: Bool) -> ApexAnswer {
        sent.append(stopped)
        if answer == .accepted { onSend?(stopped) }
        return answer
    }

    func cancelTemporaryBasal(_ serial: String) -> TbrCommand.Outcome {
        cancels += 1
        return TbrCommand.Outcome(failure: nil)
    }
}

private func makeCommand(
    _ fake: DeliveryFake,
    unsupported: Bool = false
) -> ApexDeliveryCommand {
    let time = TestTime()
    let log = CollectingLog()
    let trace = ApexTrace(log, TestPreferences(), time)
    return ApexDeliveryCommand(
        log,
        time,
        trace,
        readStatus: { fake.readStatus() },
        unsupported: { unsupported },
        cancelTemporaryBasal: { fake.cancelTemporaryBasal($0) },
        sendDelivery: { fake.sendDelivery(stopped: $0) }
    )
}

private final class DeliveryLink: ApexLink {

    var isConnected = true
    var linkUpAtMs = 0
    weak var listener: ApexLinkListener?
    var suspended = false
    private let confirmDelivery: Bool
    private(set) var deliveryPayloads: [[UInt8]] = []

    init(confirmDelivery: Bool = true) {
        self.confirmDelivery = confirmDelivery
    }

    func write(_ bytes: [UInt8]) -> Bool {
        guard bytes.count > 5 else { return false }
        let opcode = bytes[4]
        if opcode == ApexProtocol.ReadOpcode.statusV1 {
            let frame = suspended ? Frames.suspendedStatusV1 : Frames.statusV1
            listener?.onDataReceived(hexToBytes(frame))
        } else if opcode == ApexProtocol.ControlOpcode.setDelivery {
            let payload = Array(bytes[ApexFrame.headerLength..<(bytes.count - ApexFrame.crcLength)])
            deliveryPayloads.append(payload)
            if confirmDelivery, let byte = payload.first {
                suspended = byte == 0x01
            }
            listener?.onDataReceived(hexToBytes(Frames.ack))
        }
        return true
    }

    func connect(_ reason: String) {}
    func drop(_ reason: String) { isConnected = false }
    func checkPassword() -> Bool { true }
    func noteHeartbeat() {}
}

private func makeDriver(_ link: DeliveryLink, carrier: CollectingCarrier = CollectingCarrier()) -> ApexDriver {
    ApexDriver(
        link: link,
        store: MemoryStore(),
        preferences: TestPreferences(),
        notifier: CollectingNotifier(),
        carrier: carrier,
        history: FakeHistory(),
        log: CollectingLog(),
        time: TestTime()
    )
}
