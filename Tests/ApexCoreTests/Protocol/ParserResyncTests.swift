import XCTest
@testable import ApexCore

final class ParserResyncTests: XCTestCase {

    func testASevenByteFrameIsNotAFrame() {
        // A CRC-valid seven-byte frame: below the eight-byte minimum, so it must not be emitted.
        let seven = withCrc([0xAA, 0x07, 0x00, 0xA1, 0x55])
        XCTAssertEqual(seven.count, 7)
        XCTAssertTrue(CrcUtil.isFrameValid(seven))
        XCTAssertTrue(ApexResponseParser().feed(seven).isEmpty)
    }

    func testAnEightByteFrameIsAFrame() {
        let eight = pumpFrame(object: 0x55)
        XCTAssertEqual(ApexResponseParser().feed(eight).count, 1)
    }

    func testACorruptLengthWithinTheMaximumResyncsAtTheNextMarker() {
        var corrupt = hexToBytes(Frames.ack)
        corrupt[1] = 50 // plausible length, wrong frame: its CRC fails.
        let parser = ApexResponseParser()
        let frames = parser.feed(corrupt + hexToBytes(Frames.statusV1) + hexToBytes(Frames.ack))
        XCTAssertEqual(frames.map(\.frameId), [0xA3, 0xA1])
        XCTAssertEqual(parser.crcErrors, 1)
    }

    func testALengthAboveTheMaximumDropsOnlyTheMarker() {
        var corrupt = hexToBytes(Frames.ack)
        corrupt[1] = 0xFF
        let parser = ApexResponseParser()
        let frames = parser.feed(corrupt + hexToBytes(Frames.statusV1) + hexToBytes(Frames.ack))
        XCTAssertEqual(frames.map(\.frameId), [0xA3, 0xA1])
        XCTAssertEqual(parser.crcErrors, 0)
    }
}
