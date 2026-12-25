import XCTest
@testable import ApexCore

final class FrameBoundsTests: XCTestCase {

    func testHasDoesNotCountTheCrcAsData() {
        // Eight bytes is the smallest valid frame: six header bytes and two CRC bytes.
        let frame = ApexResponseFrame(pumpFrame(object: 0x55))
        XCTAssertEqual(frame.raw.count, 8)
        XCTAssertTrue(frame.has(0), "object byte is data")
        XCTAssertTrue(frame.has(1), "index byte is data")
        XCTAssertFalse(frame.has(2), "offset 2 would read the first CRC byte")
        XCTAssertFalse(frame.has(1, 2), "two bytes starting at index would cross into the CRC")
    }

    func testNominalStatusV1StillHasItsLastField() {
        let frame = ApexResponseFrame(hexToBytes(Frames.statusV1))
        XCTAssertTrue(frame.has(88, 2), "the last Status V1 field must remain readable")
    }

    func testAStatusV1TruncatedByTwoBytesIsRejected() {
        var raw = hexToBytes(Frames.statusV1)
        raw.removeLast(2)
        let frame = ApexResponseFrame(raw)
        XCTAssertFalse(frame.has(88, 2))
    }
}
