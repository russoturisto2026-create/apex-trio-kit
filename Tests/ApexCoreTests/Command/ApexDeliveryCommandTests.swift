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
        XCTAssertEqual(outcome.suspended, true)
        XCTAssertTrue(outcome.enacted)
        XCTAssertEqual(fake.cancels, 1)
        XCTAssertEqual(fake.sent, [true])
    }

    func testAFailedTemporaryBasalCancelStillSendsTheStopAndConfirms() {
        let fake = DeliveryFake(deliveryStatus(tbrActive: true))
        fake.cancelFailure = .tbrNotConfirmed
        fake.onSend = { stopped in
            if stopped { fake.status = deliveryStatus(suspended: true) }
        }
        let outcome = makeCommand(fake).suspend("12345678")
        XCTAssertNil(outcome.failure)
        XCTAssertEqual(outcome.suspended, true)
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
        XCTAssertEqual(outcome.suspended, false)
        XCTAssertTrue(outcome.enacted)
        XCTAssertEqual(fake.cancels, 0)
        XCTAssertEqual(fake.sent, [false])
    }

    func testAFailedStatusReadDoesNotClaimARunningOrStoppedState() {
        let fake = DeliveryFake(deliveryStatus())
        fake.missingStatus = true
        let suspended = makeCommand(fake).suspend("12345678")
        XCTAssertEqual(suspended.failure, .notConnected)
        XCTAssertNil(suspended.suspended)
        XCTAssertFalse(suspended.enacted)
        XCTAssertTrue(fake.sent.isEmpty)

        let resumed = makeCommand(fake).resume("12345678")
        XCTAssertEqual(resumed.failure, .notConnected)
        XCTAssertNil(resumed.suspended)
        XCTAssertFalse(resumed.enacted)
        XCTAssertTrue(fake.sent.isEmpty)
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
        XCTAssertEqual(outcome.suspended, true)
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
        XCTAssertNotEqual(outcome?.suspended, true)
        XCTAssertEqual(link.deliveryPayloads, [[0x01]])
    }

    func testTheDriverCancelsAnActiveTemporaryBasalBeforeStopping() {
        let link = DeliveryLink()
        link.tbrActive = true
        let driver = makeDriver(link)
        var outcome: ApexDeliveryCommand.Outcome?
        let done = expectation(description: "suspend completes")
        driver.suspendDelivery { outcome = $0; done.fulfill() }
        wait(for: [done], timeout: 2)

        XCTAssertNil(outcome?.failure)
        XCTAssertEqual(outcome?.suspended, true)
        XCTAssertTrue(outcome?.enacted == true)
        XCTAssertTrue(link.cancelledTbr)
        XCTAssertEqual(link.deliveryPayloads, [[0x01]])
    }

    func testADisconnectedDriverDoesNotClaimRunningOrStopped() {
        let link = DeliveryLink()
        link.isConnected = false
        let driver = makeDriver(link)
        var outcome: ApexDeliveryCommand.Outcome?
        let done = expectation(description: "suspend completes")
        driver.suspendDelivery { outcome = $0; done.fulfill() }
        wait(for: [done], timeout: 2)

        XCTAssertEqual(outcome?.failure, .notConnected)
        XCTAssertFalse(outcome?.enacted == true)
        XCTAssertNil(outcome?.suspended)
        XCTAssertTrue(link.deliveryPayloads.isEmpty)
    }
}

private final class DeliveryFake {

    var status: ApexStatusV1
    var answer: ApexAnswer = .accepted
    var cancelFailure: ApexMessage?
    var missingStatus = false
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
        return TbrCommand.Outcome(failure: cancelFailure)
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
        readStatus: { fake.missingStatus ? nil : fake.readStatus() },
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
    var tbrActive = false
    private let confirmDelivery: Bool
    private(set) var deliveryPayloads: [[UInt8]] = []
    private(set) var cancelledTbr = false

    init(confirmDelivery: Bool = true) {
        self.confirmDelivery = confirmDelivery
    }

    private func statusFrame() -> [UInt8] {
        var raw = hexToBytes(Frames.statusV1)
        let base = ApexResponseFrame.dataBaseOffset

        func put(_ offset: Int, _ bytes: [UInt8]) {
            raw.replaceSubrange((base + offset)..<(base + offset + bytes.count), with: bytes)
        }

        put(ApexStatusV1.Offset.scheduledBasal, suspended ? [0xFF, 0xFF] : [40, 0])
        raw[base + ApexStatusV1.Offset.tbrActive] = tbrActive ? 1 : 0
        put(ApexStatusV1.Offset.tbrRate, tbrActive ? [48, 0] : [0, 0])
        put(ApexStatusV1.Offset.tbrDuration, tbrActive ? [30, 0] : [0, 0])
        put(ApexStatusV1.Offset.tbrElapsed, tbrActive ? [5, 0] : [0, 0])
        return crcMadeGood(raw)
    }

    func write(_ bytes: [UInt8]) -> Bool {
        guard bytes.count > 5 else { return false }
        let opcode = bytes[4]
        if opcode == ApexProtocol.ReadOpcode.statusV1 {
            listener?.onDataReceived(statusFrame())
        } else if opcode == ApexProtocol.ControlOpcode.cancelTbr {
            cancelledTbr = true
            tbrActive = false
            listener?.onDataReceived(hexToBytes(Frames.ack))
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
