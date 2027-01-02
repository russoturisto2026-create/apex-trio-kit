import XCTest
@testable import ApexCore

/// Bytes written as hex, separated by spaces or line breaks.
func hexToBytes(_ hex: String) -> [UInt8] {
    hex.split(whereSeparator: { $0 == " " || $0 == "\n" || $0 == "\t" || $0 == "\r" })
        .map { UInt8($0, radix: 16)! }
}

/// Bytes written as hex with nothing between them, the way the driver's log prints a frame.
func packedToBytes(_ hex: String) -> [UInt8] {
    let digits = Array(hex)
    return stride(from: 0, to: digits.count, by: 2).map { UInt8(String(digits[$0...$0 + 1]), radix: 16)! }
}

/// The bytes as upper case hex, a space between.
func hexText(_ bytes: [UInt8]) -> String {
    bytes.map { byte -> String in
        let digits = String(byte, radix: 16, uppercase: true)
        return digits.count < 2 ? "0" + digits : digits
    }.joined(separator: " ")
}

/// The body with its CRC appended.
func withCrc(_ body: [UInt8]) -> [UInt8] {
    body + CrcUtil.crc16ModbusLeBytes(body)
}

/// A Status V1 of a pump for the delivery command tests.
func deliveryStatus(
    suspended: Bool = false,
    tbrActive: Bool = false,
    locked: Bool = false,
    alarms: [Int] = []
) -> ApexStatusV1 {
    ApexStatusV1(
        activeProfileIndex: 0,
        clockSeconds: 0,
        reservoirUnits: 100.0,
        deliveredTodayUnits: 0.0,
        lastStop: nil,
        tbrElapsedMinutes: tbrActive ? 5 : 0,
        scheduledBasalRate: suspended ? 0.0 : 1.0,
        suspended: suspended,
        locked: locked,
        tbrActive: tbrActive,
        tbrRate: tbrActive ? 1.2 : 0.0,
        tbrMode: 1,
        activeAlarmCodes: alarms,
        tbrDurationMinutes: tbrActive ? 30 : 0,
        batteryBars: 4
    )
}

/// The frame with its last two bytes made the CRC of the rest.
func crcMadeGood(_ frame: [UInt8]) -> [UInt8] {
    withCrc(Array(frame[0..<frame.count - 2]))
}

/// A wall clock key: the fields as whole seconds on a UTC calendar.
func utcKey(_ year: Int, _ month: Int, _ day: Int, _ hour: Int = 0, _ minute: Int = 0, _ second: Int = 0) -> Int {
    UtcClock.seconds(year: year, month: month, day: day, hour: hour, minute: minute, second: second)
}

/// Year, month (1...12), day, hour, minute, second of a wall clock key.
func utcFields(_ seconds: Int) -> [Int] {
    let fields = UtcClock.fields(seconds)
    return [fields.year, fields.month, fields.day, fields.hour, fields.minute, fields.second]
}

/// The one frame the parser makes of the bytes.
func singleFrame(_ bytes: [UInt8], file: StaticString = #filePath, line: UInt = #line) -> ApexResponseFrame {
    let frames = ApexResponseParser().feed(bytes)
    XCTAssertEqual(frames.count, 1, file: file, line: line)
    // A frame of zeros when nothing came, so that the test fails on its checks and does not stop the run.
    return frames.first ?? ApexResponseFrame([UInt8](repeating: 0, count: 6))
}

/// Frames quoted in several tests.
enum Frames {

    /// The acknowledgement of a profile switch.
    static let ack = "AA 0A 00 A1 55 AA 00 00 EC 39"

    /// A Status V1 response at pump time 17:27:34: 300.725 U in the reservoir, 0.600 U/h scheduled basal.
    static let statusV1 = """
        AA 60 01 A3 00 AA 04 00 01 02 00 00 00 01 14 04
        01 00 00 00 2C 01 D0 00 00 00 64 00 00 00 A0 00
        90 01 00 00 00 00 00 00 00 00 00 00 00 00 00 00
        00 00 1A 08 0F 11 1B 22 00 00 B5 96 04 00 00 00
        00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00
        00 00 18 00 00 00 00 00 00 00 00 00 00 00 13 B0
        """

    /// Status V1 of a suspended pump, with every setting away from its default.
    static let suspendedStatusV1 = """
        AA 60 01 A3 00 AA 03 01 01 04 04 01 01 01 23 0A
        00 00 00 01 58 02 C4 01 00 00 FA 00 00 00 64 00
        F0 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00
        00 00 1A 08 15 0E 29 37 01 00 A7 00 03 00 00 00
        00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00
        00 00 FF FF 0E 29 00 00 00 00 00 00 00 00 B0 0F
        """

    /// The same pump after delivery was resumed.
    static let resumedStatusV1 = """
        AA 60 01 A3 00 AA 03 01 01 04 04 01 01 01 23 0A
        00 00 00 01 58 02 C4 01 00 00 FA 00 00 00 64 00
        F0 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00
        00 00 1A 08 15 0E 2A 12 01 00 A7 00 03 00 00 00
        00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00
        00 00 1B 00 0E 29 00 00 00 00 00 00 00 00 19 7F
        """

    /// Object 0x0A, the last temporary basal command: 4.000 U/h started 2026-08-20 15:31:00,
    /// nothing delivered yet, count byte 0.
    static let runningTbr = """
        AA 1C 00 A3 0A 00 1A 08 14 0F 1F 00 00 1A 08 14
        0F 1F 00 01 04 00 A0 00 00 00 74 6D
        """
}

/// Bolus record frames as the pump answers them, for the tests of the account.
enum BolusRecordFrames {

    /// A bolus record frame stamped at `minuteKey` (a UTC minute in seconds), with raw doses and the
    /// seconds byte the pump puts there, under `objectType`: the newest-records read by default, or
    /// the whole journal. The CRC bytes are left zero, as the decoder does not read them.
    static func frame(
        minuteKey: Int,
        requestedRaw: Int,
        deliveredRaw: Int,
        extendedRaw: Int = 0,
        seconds: Int = 59,
        objectType: UInt8 = ApexProtocol.HistoryOpcode.latestBolus
    ) -> ApexResponseFrame {
        let clock = UtcClock.fields(minuteKey)
        var raw = [UInt8](repeating: 0, count: 22)
        raw[0] = ApexResponseFrame.marker
        raw[1] = 0x16
        raw[2] = 0x7F
        raw[3] = 0xA3
        raw[4] = objectType
        raw[5] = 0
        raw[6] = UInt8(clock.year - 2000)
        raw[7] = UInt8(clock.month)
        raw[8] = UInt8(clock.day)
        raw[9] = UInt8(clock.hour)
        raw[10] = UInt8(clock.minute)
        raw[11] = UInt8(seconds)
        raw[12] = UInt8(requestedRaw & 0xFF); raw[13] = UInt8((requestedRaw >> 8) & 0xFF)
        raw[14] = UInt8(deliveredRaw & 0xFF); raw[15] = UInt8((deliveredRaw >> 8) & 0xFF)
        raw[16] = UInt8(extendedRaw & 0xFF); raw[17] = UInt8((extendedRaw >> 8) & 0xFF)
        raw[18] = UInt8(extendedRaw & 0xFF); raw[19] = UInt8((extendedRaw >> 8) & 0xFF)
        return ApexResponseFrame(raw)
    }
}
