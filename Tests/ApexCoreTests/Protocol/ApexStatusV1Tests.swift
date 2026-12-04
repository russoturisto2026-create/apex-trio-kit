import XCTest
@testable import ApexCore

/// Decodes Status V1 frames and asserts the values they carry.
final class ApexStatusV1Tests: XCTestCase {

    /// Where the lock byte sits in the raw frame, header included: data offset 13 plus four.
    private let lockedFrameOffset = 17

    /// Status V1 while an occlusion alarm is up and unacknowledged: code 8 in the first slot.
    private let occlusionActive =
        "AA6001A300AA0400000504000001050A000000000807CE10000064000000C800E0018C0048005C000000000000" +
        "00000000001A09040E0E0000001BA503000801000000000000000000000000000000000000280000000000" +
        "000000000000A986"

    /// The same pump four minutes earlier, nothing being raised.
    private let nothingActive =
        "AA6001A300AA0400000504000001050A000000000807C110000064000000C800E0018C0048005C000000000000" +
        "00000000001A09040E0A06000060A603000000000000000000000000000000000000000000280000000000" +
        "000000000000D2E8"

    private func decode(_ bytes: [UInt8]) throws -> ApexStatusV1 {
        try XCTUnwrap(ApexStatusV1.decode(singleFrame(bytes)))
    }

    private func decoded() throws -> ApexStatusV1 {
        try decode(hexToBytes(Frames.statusV1))
    }

    /// The same frame with the lock byte set or cleared, and its CRC made good again.
    private func withLock(_ hex: String, locked: Bool) -> [UInt8] {
        var frame = hexToBytes(hex)
        frame[lockedFrameOffset] = locked ? 1 : 0
        return crcMadeGood(frame)
    }

    private func withBars(_ bars: Int) throws -> ApexStatusV1 {
        var raw = hexToBytes(Frames.statusV1)
        raw[6] = UInt8(bars)
        return try XCTUnwrap(ApexStatusV1.decode(ApexResponseFrame(raw)))
    }

    func testTheClockEncoderIsTheExactInverseOfTheDecoder() {
        // They have to agree: a clock written from the phone that read back as a different time
        // would have the driver correcting it again on every connection, for ever.
        XCTAssertEqual(ApexStatusV1.encodeClock(utcKey(2026, 8, 21, 14, 37, 2)), [26, 8, 21, 14, 37, 2])
    }

    func testAClockWriteDecodesBackToTheTimeItSets() {
        // These six bytes set the pump's clock to 14:37:02.
        // Length counts the CRC too: six clock bytes plus the six byte header plus two.
        let body: [UInt8] = [ApexResponseFrame.marker, 0x0E, 0x01, 0xA3, 0x00, 0x00, 0x1A, 0x08, 0x15, 0x0E, 0x25, 0x02]
        let frame = singleFrame(withCrc(body))
        XCTAssertEqual(utcFields(ApexStatusV1.decodeClockSeconds(frame, 2)), [2026, 8, 21, 14, 37, 2])
    }

    func testReservoirMatchesThePumpDisplay() throws {
        // Raw 300725 is 300.725 U.
        XCTAssertEqual(try decoded().reservoirUnits, 300.725, accuracy: 1e-9)
    }

    func testScheduledBasalMatchesThePumpDisplay() throws {
        // Raw 24 is 0.600 U/h. The app stores rates as Decimal, so the Double must be the one
        // closest to 0.600, not the product's 0.6000000000000001.
        XCTAssertEqual(Decimal(try decoded().scheduledBasalRate), Decimal(string: "0.600")!)
    }

    func testATemporaryBasalRateIsTheExactDecimalThePumpMeans() throws {
        // Raw 41 is 1.025 U/h. The app stores rates as Decimal, so the Double must be the one
        // closest to 1.025, not the product's 1.0250000000000001.
        let status = try XCTUnwrap(ApexStatusV1.decode(TbrFrames.status(running: true, rateRaw: 41)))
        XCTAssertEqual(Decimal(status.tbrRate), Decimal(string: "1.025")!)
    }

    func testActiveProfileIndexIsDecoded() throws {
        XCTAssertEqual(try decoded().activeProfileIndex, 0)
    }

    func testPumpClockIsDecodedAsPlainBinaryBytes() throws {
        // Bytes 1A 08 0F 11 1B 22 are decimal 26 8 15 17 27 34, not BCD.
        XCTAssertEqual(utcFields(try decoded().clockSeconds), [2026, 8, 15, 17, 27, 34])
    }

    func testThePumpClockOfStatusV1IsPlainEvenWhenTheStampsAreInDigits() throws {
        ApexStamp.digits = true
        defer { ApexStamp.digits = false }
        XCTAssertEqual(utcFields(try decoded().clockSeconds), [2026, 8, 15, 17, 27, 34])
    }

    func testNoTemporaryBasalIsRunningInThisFrame() throws {
        XCTAssertFalse(try decoded().tbrActive)
    }

    func testASuspendedPumpReportsNoBasalRateRatherThanANonsenseOne() throws {
        // A frame from a stopped pump: the scheduled basal field reads 0xFFFF,
        // which taken as a rate would be 1638 U/h.
        let suspended = try decode(hexToBytes(Frames.suspendedStatusV1))
        XCTAssertTrue(suspended.suspended)
        XCTAssertEqual(suspended.scheduledBasalRate, 0.0, accuracy: 1e-9)
        // The same pump moments later, running again.
        let running = try decode(hexToBytes(Frames.resumedStatusV1))
        XCTAssertFalse(running.suspended)
        XCTAssertEqual(running.scheduledBasalRate, 0.675, accuracy: 1e-9)
    }

    // The delivery counter and the last stop, the two fields the state check lives on

    func testDeliveredTodayIsReadFromTheSnapshot() throws {
        // Frame offsets 22..23 read C4 01 in both frames: raw 452, which is 11.300 U.
        XCTAssertEqual(try decode(hexToBytes(Frames.suspendedStatusV1)).deliveredTodayUnits, 11.3, accuracy: 1e-9)
        XCTAssertEqual(try decode(hexToBytes(Frames.resumedStatusV1)).deliveredTodayUnits, 11.3, accuracy: 1e-9)
    }

    func testTheLastStopIsTheHourAndMinuteThePumpShows() throws {
        XCTAssertEqual(try decode(hexToBytes(Frames.suspendedStatusV1)).lastStop, ApexStatusV1.LastStop(hour: 14, minute: 41))
    }

    func testNoStopAtAllReadsAsNoneRatherThanAsMidnight() throws {
        // Frame offsets 84..85 read 00 00 in a frame with nothing raised.
        XCTAssertNil(try decode(packedToBytes(nothingActive)).lastStop)
    }

    func testTheElapsedMinutesOfTheTemporaryBasalAreRead() throws {
        // 00 00 in the frames here, where nothing is running, and the running case is pinned by
        // the byte position: the two bytes after the duration field.
        XCTAssertEqual(try decode(hexToBytes(Frames.resumedStatusV1)).tbrElapsedMinutes, 0)
    }

    // The pump lock, which the driver would otherwise only discover by having a command refused

    func testAnUnlockedPumpIsReportedAsUnlocked() throws {
        // Every frame in this test is from an unlocked pump, so this is the value the field
        // carries rather than a default the decoder invented.
        XCTAssertFalse(try decoded().locked)
        XCTAssertFalse(try decode(hexToBytes(Frames.resumedStatusV1)).locked)
    }

    func testALockedPumpIsReportedAsLocked() throws {
        // The same frame with data offset 13 set to 01, as a locked pump reports it: reads go on
        // being answered and every control command is refused.
        XCTAssertTrue(try decode(withLock(Frames.resumedStatusV1, locked: true)).locked)
    }

    func testTheLockDoesNotDisturbTheRestOfTheFrame() throws {
        // It sits among the mirrored settings bytes, one before the active profile index, so a
        // reading that was one byte out would show up here.
        let locked = try decode(withLock(Frames.resumedStatusV1, locked: true))
        XCTAssertEqual(locked.activeProfileIndex, 0)
        XCTAssertEqual(locked.scheduledBasalRate, 0.675, accuracy: 1e-9)
        XCTAssertFalse(locked.suspended)
    }

    func testTheOcclusionAlarmStandsInTheFirstActiveAlarmSlot() throws {
        XCTAssertEqual(try decode(packedToBytes(occlusionActive)).activeAlarmCodes, [8])
    }

    func testAnEmptyPairOfSlotsIsNoAlarmAtAll() throws {
        XCTAssertTrue(try decode(packedToBytes(nothingActive)).activeAlarmCodes.isEmpty)
    }

    func testAnAlarmDoesNotShowAsAStopInTheStatus() throws {
        // The status of a pump under an occlusion alarm still reads "not stopped" and carries the
        // scheduled rate: the alarm is told by its code alone, never by the stop marker.
        let status = try decode(packedToBytes(occlusionActive))
        XCTAssertFalse(status.activeAlarmCodes.isEmpty)
        XCTAssertFalse(status.suspended)
        XCTAssertEqual(status.scheduledBasalRate, 1.0, accuracy: 1e-9)
    }

    func testTheBatteryBarsAreReadFromTheFrame() throws {
        XCTAssertEqual(try decoded().batteryBars, 4)
        XCTAssertEqual(try withBars(2).batteryBars, 2)
    }

    func testEachBarOfTheBatteryIsAQuarter() throws {
        XCTAssertEqual(try (0...4).map { try withBars($0).batteryPercent }, [0, 25, 50, 75, 100])
    }

    func testMoreBarsThanTheIndicatorHasGiveAFullBatteryNotMore() throws {
        XCTAssertEqual(try withBars(7).batteryPercent, 100)
    }

    func testAFrameTooShortForTheReportIsNotDecoded() {
        XCTAssertNil(ApexStatusV1.decode(singleFrame(hexToBytes(Frames.ack))))
    }
}

/// The temporary basal as Status V1 tells it: whether one runs, at what rate, for how long, and how
/// many minutes of it are gone. Whole frames, as a pump sent them.
final class ApexStatusV1TbrTests: XCTestCase {

    private func decode(_ hex: String) throws -> ApexStatusV1 {
        try XCTUnwrap(ApexStatusV1.decode(singleFrame(packedToBytes(hex))))
    }

    private func key(_ hour: Int, _ minute: Int, _ second: Int = 0) -> Int {
        utcKey(2025, 1, 21, hour, minute, second)
    }

    /// The minute the running temporary basal began in: the minute of the status clock less the minutes gone.
    private func startMinute(_ status: ApexStatusV1) -> Int {
        status.clockSeconds - status.clockSeconds % 60 - status.tbrElapsedMinutes * 60
    }

    private let oneMinuteIntoZero =
        "aa6001a300aa03000000060100010d04000000002c01d003000064000000a000f80200000000000000000000000000000000" +
        "1901150f3600000106f90000000000000000000000000000000000000000000024000e17000000001e000100a501"

    func testOneMinuteIntoATemporaryBasalOfZeroForHalfAnHour() throws {
        let status = try decode(oneMinuteIntoZero)
        XCTAssertTrue(status.tbrActive)
        XCTAssertEqual(status.tbrRate, 0.0, accuracy: 1e-9)
        XCTAssertEqual(status.tbrDurationMinutes, 30)
        XCTAssertEqual(status.tbrElapsedMinutes, 1)
        XCTAssertEqual(status.clockSeconds, key(15, 54))
        XCTAssertEqual(status.deliveredTodayUnits, 24.4, accuracy: 1e-9)
        XCTAssertEqual(startMinute(status), key(15, 53))
    }

    func testTheLastMinuteOfItStillShowsItRunningWithAllItsMinutesGone() throws {
        let status = try decode(
            "aa6001a300aa03000000060100010d04000000002c01d003000064000000a000f80200000000000000000000000000000000" +
            "190115101700000106f90000000000000000000000000000000000000000000024000e17000000001e001e00ce69"
        )
        XCTAssertTrue(status.tbrActive)
        XCTAssertEqual(status.tbrElapsedMinutes, 30)
        XCTAssertEqual(startMinute(status), key(15, 53))
    }

    func testARateAskedAsARateReadsWithNoMinuteGoneRightAfterTheOrder() throws {
        let status = try decode(
            "aa6001a300aa03010000060100010d04000001002c01fe03000064000000a000f80200000000000000000000000000000000" +
            "190115122a00000156f4000000000000000000000000000000000000000000001d000e17580001001e00000031c8"
        )
        XCTAssertTrue(status.tbrActive)
        XCTAssertEqual(status.tbrRate, 2.2, accuracy: 1e-9)
        XCTAssertEqual(status.tbrDurationMinutes, 30)
        XCTAssertEqual(status.tbrElapsedMinutes, 0)
        XCTAssertEqual(startMinute(status), key(18, 42))
    }

    func testATemporaryBasalAskedAsAPercentageShowsTheRateItComesTo() throws {
        // 110 % of a basal of 0.725 U/h, in whole steps of the pump.
        let status = try decode(
            "aa6001a300aa03010000060100010d04000001002c01f903000064000000a000f80200000000000000000000000000000000" +
            "1901151220000001ecf4000000000000000000000000000000000000000000001d000e171f0000001e0001006a0f"
        )
        XCTAssertTrue(status.tbrActive)
        XCTAssertEqual(status.tbrRate, 0.775, accuracy: 1e-9)
        XCTAssertEqual(status.scheduledBasalRate, 0.725, accuracy: 1e-9)
        XCTAssertEqual(status.tbrElapsedMinutes, 1)
        // Ordered in the last second of the minute before: one minute gone at the first second of the next.
        XCTAssertEqual(startMinute(status), key(18, 31))
    }

    func testAWholeFrameWithThreeBarsGivesThreeQuarters() throws {
        let status = try decode(oneMinuteIntoZero)
        XCTAssertEqual(status.batteryBars, 3)
        XCTAssertEqual(status.batteryPercent, 75)
    }
}
