import XCTest
@testable import ApexCore

final class ApexResponseParserTests: XCTestCase {

    private let ack = hexToBytes(Frames.ack)
    private let statusV1 = hexToBytes(Frames.statusV1)

    func testAWholeFrameInOneChunkIsReturned() {
        let frames = ApexResponseParser().feed(ack)
        XCTAssertEqual(frames.count, 1)
        XCTAssertEqual(frames[0].frameId, 0xA1)
        XCTAssertEqual(frames[0].objectType, 0x55)
    }

    func testAFrameSplitAcrossChunksIsReassembled() {
        let parser = ApexResponseParser()
        XCTAssertTrue(parser.feed(Array(statusV1[0..<20])).isEmpty)
        XCTAssertTrue(parser.feed(Array(statusV1[20..<60])).isEmpty)
        let frames = parser.feed(Array(statusV1[60...]))
        XCTAssertEqual(frames.count, 1)
        XCTAssertEqual(frames[0].raw.count, 96)
    }

    func testTwoFramesInOneChunkAreBothReturned() {
        let frames = ApexResponseParser().feed(ack + statusV1)
        XCTAssertEqual(frames.count, 2)
        XCTAssertEqual(frames[0].frameId, 0xA1)
        XCTAssertEqual(frames[1].frameId, 0xA3)
    }

    func testBytesBeforeTheMarkerAreDiscarded() {
        let frames = ApexResponseParser().feed([0x00, 0x11, 0x22] + ack)
        XCTAssertEqual(frames.count, 1)
    }

    func testACorruptedFrameIsDroppedAndCounted() {
        var corrupted = ack
        corrupted[6] = 0x01
        let parser = ApexResponseParser()
        XCTAssertTrue(parser.feed(corrupted).isEmpty)
        XCTAssertEqual(parser.crcErrors, 1)
    }

    func testAFrameFollowingACorruptedOneIsStillParsed() {
        var corrupted = ack
        corrupted[6] = 0x01
        let frames = ApexResponseParser().feed(corrupted + statusV1)
        XCTAssertEqual(frames.count, 1)
        XCTAssertEqual(frames[0].frameId, 0xA3)
    }

    func testFrameIdA5AddsTwoBytesToTheDeclaredLength() {
        // The length rule is expected = buffer[1] + (2 if buffer[3] == 0xA5 else 0).
        // Build a synthetic 0xA5 frame whose declared length is two less than its real size.
        let body: [UInt8] = [ApexResponseFrame.marker, 0x0A, 0x01, 0xA5, 0x00, 0x00, 0x01, 0x02, 0x03, 0x04]
        let frame = withCrc(body)
        XCTAssertEqual(frame.count, 12)
        XCTAssertEqual(frame[ApexResponseFrame.lengthOffset], 0x0A)
        let frames = ApexResponseParser().feed(frame)
        XCTAssertEqual(frames.count, 1)
        XCTAssertEqual(frames[0].raw.count, 12)
    }

    func testARecordBurstOnlyCountsAsFinishedOnItsLastFrame() {
        // Frames from a ten record bolus history, the first and the last of the burst.
        let first = singleFrame(hexToBytes("AA 16 0A A3 21 00 1A 08 14 10 0C 3B 50 00 12 00 28 00 00 00 93 80"))
        let last = singleFrame(hexToBytes("AA 16 0A A3 21 09 1A 08 0F 0D 27 3B 2E 00 2E 00 00 00 00 00 EB 75"))
        XCTAssertEqual(first.recordCount, 10)
        XCTAssertFalse(first.isLastRecord)
        XCTAssertTrue(last.isLastRecord)
    }

    func testASingleRecordAnswerIsFinishedAtOnce() {
        let status = singleFrame(statusV1)
        XCTAssertEqual(status.recordCount, 1)
        XCTAssertTrue(status.isLastRecord)
    }

    func testAnAnswerCarryingRecordCountZeroIsFinishedAtOnce() {
        // A temporary basal frame: the pump sends count 0 for this object.
        let frame = singleFrame(hexToBytes(Frames.runningTbr))
        XCTAssertEqual(frame.recordCount, 0)
        XCTAssertTrue(frame.isLastRecord)
    }

    func testAHeartbeatWrittenOverTheHeadOfAnAnswerIsTakenOutAndTheHeadIsDropped() {
        // One notification of the acknowledgement's length, two bytes of
        // it and the whole heartbeat of the new period over the rest.
        let parser = ApexResponseParser()
        let frames = parser.feed(hexToBytes("AA 0A AA 06 00 A5 02 00 81 52"))
        XCTAssertEqual(frames.count, 1)
        XCTAssertEqual(frames[0].frameId, ApexProtocol.modeHeartbeat)
        XCTAssertEqual(frames[0].objectType, 0x02)
        XCTAssertEqual(frames[0].raw.count, 8)
        XCTAssertEqual(parser.crcErrors, 0)
        XCTAssertEqual(parser.heartbeatsInside, 1)
        // Nothing of the head is left to spoil the next frame.
        XCTAssertEqual(parser.feed(statusV1).count, 1)
    }

    func testAHeartbeatBehindAHeadThatClaimsALongFrameDoesNotWaitForThatFrame() {
        // The head says 138 bytes; without this rule the
        // parser would swallow the next frames until it had them.
        let parser = ApexResponseParser()
        let frames = parser.feed(hexToBytes("AA 8A AA 06 00 A5 02 00 81 52"))
        XCTAssertEqual(frames.count, 1)
        XCTAssertEqual(frames[0].frameId, ApexProtocol.modeHeartbeat)
        let next = parser.feed(statusV1)
        XCTAssertEqual(next.count, 1)
        XCTAssertEqual(next[0].frameId, 0xA3)
        XCTAssertEqual(parser.crcErrors, 0)
    }

    func testAHeartbeatRightAfterTheHeadOfAnAnswerKeepsTheHeadAndTheAnswerIsGlued() {
        let heartbeat = hexToBytes("AA 06 00 A5 03 00 80 C2")
        for headLength in [6, 7] {
            let parser = ApexResponseParser()
            let first = parser.feed(Array(statusV1[0..<headLength]) + heartbeat)
            XCTAssertEqual(first.map { $0.frameId }, [ApexProtocol.modeHeartbeat])
            XCTAssertEqual(parser.feed(Array(statusV1[headLength...])).map { $0.raw }, [statusV1])
        }
    }

    func testAHeartbeatBetweenTwoChunksOfOneAnswerIsTakenOutAndTheAnswerIsGlued() {
        let heartbeat = hexToBytes("AA 06 00 A5 03 00 80 C2")
        let parser = ApexResponseParser()
        XCTAssertTrue(parser.feed(Array(statusV1[0..<60])).isEmpty)
        let first = parser.feed(heartbeat)
        XCTAssertEqual(first.count, 1)
        XCTAssertEqual(first[0].frameId, ApexProtocol.modeHeartbeat)
        let second = parser.feed(Array(statusV1[60...]))
        XCTAssertEqual(second.count, 1)
        XCTAssertEqual(second[0].raw.count, 96)
        XCTAssertEqual(parser.crcErrors, 0)
    }

    func testAHeartbeatOnItsOwnIsReadAsBefore() {
        let frames = ApexResponseParser().feed(hexToBytes("AA 06 00 A5 03 00 80 C2"))
        XCTAssertEqual(frames.count, 1)
        XCTAssertEqual(frames[0].raw.count, 8)
    }

    func testResetDropsAPartialFrame() {
        let parser = ApexResponseParser()
        _ = parser.feed(Array(statusV1[0..<20]))
        parser.reset()
        XCTAssertTrue(parser.feed(Array(statusV1[20...])).isEmpty)
    }
}
