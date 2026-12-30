import XCTest
@testable import ApexCore

final class BolusCommandTests: XCTestCase {

    /// The 7 Dec 20:03 SMB: the completion frame was lost, the last progress was 0.075 U of 0.2 U,
    /// and the row was later settled at 0.2 U from the pump's record. A missing last word is not a shortfall.
    func testABolusWithoutItsLastWordIsNotReportedShort() {
        XCTAssertFalse(BolusCommand.reportsShort(ordered: 0.2, reported: 0.075, completed: false, cancelled: false))
    }

    func testACompletedBolusThatGaveLessIsReportedShort() {
        XCTAssertTrue(BolusCommand.reportsShort(ordered: 0.2, reported: 0.075, completed: true, cancelled: false))
    }

    func testAnAcceptedCancelIsNotReportedShort() {
        XCTAssertFalse(BolusCommand.reportsShort(ordered: 0.2, reported: 0.075, completed: false, cancelled: true))
    }

    func testACompletedBolusAtTheOrderIsNotShort() {
        XCTAssertFalse(BolusCommand.reportsShort(ordered: 0.2, reported: 0.2, completed: true, cancelled: false))
    }

    func testTheShortfallIsOneWholePumpStep() {
        XCTAssertFalse(BolusCommand.reportsShort(ordered: 0.2, reported: 0.18, completed: true, cancelled: false))
        XCTAssertTrue(BolusCommand.reportsShort(ordered: 0.2, reported: 0.175, completed: true, cancelled: false))
        XCTAssertTrue(BolusCommand.reportsShort(
            ordered: 8.0 / 40.0, reported: Double(7) * ApexProtocol.doseScale, completed: true, cancelled: false
        ))
        XCTAssertFalse(BolusCommand.reportsShort(
            ordered: 8.0 / 40.0, reported: Double(8) * ApexProtocol.doseScale, completed: true, cancelled: false
        ))
    }
}

/// What goes to the app, and whether a new bolus may go, by what the pump answered to the bolus command.
final class BolusAnswerTests: XCTestCase {

    private let link = AnsweringLink()
    private let store = MemoryStore()
    private let carrier = CollectingCarrier()
    private let preferences = TestPreferences()
    private lazy var driver = ApexDriver(
        link: link, store: store, preferences: preferences, notifier: CollectingNotifier(), carrier: carrier,
        history: FakeHistory(), log: CollectingLog(), time: TestTime()
    )

    private static let ack = withCrc([ApexResponseFrame.marker, 8, 0, ApexProtocol.modeControl, ApexProtocol.ObjectType.ack, 0])
    /// The completion frame of a bolus of 1.0 U.
    private static let completed = withCrc(
        [ApexResponseFrame.marker, 10, 0, ApexProtocol.modeControl, ApexProtocol.ObjectType.bolusCompleted, 0, 40, 0]
    )
    /// An answer nobody can read: the same to the driver as silence, but it does not make the test wait.
    private static let broken = Array(ack.dropLast()) + [ack[ack.count - 1] ^ 0xFF]

    private func deliver() -> BolusCommand.Result {
        driver.bolusCommand.deliver(asked: 1.0, type: HostWrite.normal, serial: preferences.serialNumber)
    }

    private func earlyRows() -> [HostWrite.EarlyBolus] {
        carrier.written.compactMap { write -> HostWrite.EarlyBolus? in
            if case let .earlyBolus(row) = write { return row }
            return nil
        }
    }

    func testNoAnswerTheRowGoesAtTheOrderedDoseAsUncertainAndNoNewBolusGoes() throws {
        link.onRequest = { link in
            link.listener?.onDataReceived(Self.broken)
            return .done
        }
        let result = deliver()
        XCTAssertFalse(result.success)
        XCTAssertEqual(result.failure, .deliveryUncertain)
        XCTAssertEqual(earlyRows().count, 1)
        let row = try XCTUnwrap(earlyRows().first)
        XCTAssertTrue(row.uncertain)
        XCTAssertEqual(row.amountUnits, 1.0, accuracy: 1e-9)
        XCTAssertEqual(deliver().failure, .bolusNotSettled)
        XCTAssertEqual(link.requests, 1, "the second bolus is not sent")
        XCTAssertEqual(earlyRows().count, 1)
    }

    func testAWriteThePhoneDidNotConfirmIsUncertainToo() {
        link.onRequest = { _ in .unconfirmed }
        XCTAssertEqual(deliver().failure, .deliveryUncertain)
        XCTAssertEqual(earlyRows().map { $0.uncertain }, [true])
    }

    func testACommandThatDidNotLeaveThePhoneMakesNoRowAndTheNextBolusGoes() {
        link.onRequest = { _ in .notSent }
        XCTAssertEqual(deliver().failure, .bolusFailed)
        XCTAssertEqual(deliver().failure, .bolusFailed)
        XCTAssertEqual(link.requests, 2)
        XCTAssertTrue(carrier.written.isEmpty)
    }

    func testNoAnswerButThePumpDeliversTheBolusIsAnAcceptedOne() {
        link.onRequest = { link in
            link.listener?.onDataReceived(Self.broken)
            link.listener?.onDataReceived(Self.completed)
            return .done
        }
        XCTAssertTrue(deliver().success)
        XCTAssertEqual(earlyRows().map { $0.uncertain }, [false])
    }

    func testTheEndWasSeenTheNextBolusGoesAtOnce() {
        link.onRequest = { link in
            link.listener?.onDataReceived(Self.ack + Self.completed)
            return .done
        }
        XCTAssertTrue(deliver().success)
        XCTAssertTrue(deliver().success)
        XCTAssertEqual(link.requests, 2)
        XCTAssertEqual(earlyRows().map { $0.uncertain }, [false, false])
    }

    func testTheLinkWasLostDuringTheBolusNoNewBolusGoes() {
        link.onRequest = { link in
            link.listener?.onDataReceived(Self.ack)
            link.isConnected = false
            return .done
        }
        _ = deliver()
        XCTAssertEqual(earlyRows().map { $0.uncertain }, [false])
        link.isConnected = true
        XCTAssertEqual(deliver().failure, .bolusNotSettled)
        XCTAssertEqual(link.requests, 1)
    }

    func testTheRowCarriesTheSpeedOfThePumpAtTheCommand() throws {
        link.onRequest = { link in
            link.listener?.onDataReceived(Self.ack + Self.completed)
            return .done
        }
        _ = deliver()
        let frame = singleFrame(hexToBytes(Frames.statusV1))
        let settings = try XCTUnwrap(ApexSettings.decode(frame, alarmDuration: preferences.alarmDuration))
        driver.pumpState.applyStatus(try XCTUnwrap(ApexStatusV1.decode(frame)), raw: frame.raw, readAtMs: 0, settings: settings)
        _ = deliver()
        XCTAssertEqual(earlyRows().map { $0.slowSpeed }, [nil, settings.lowBolusSpeed])
    }
}
