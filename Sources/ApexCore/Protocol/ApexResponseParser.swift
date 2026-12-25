import Foundation

/// Puts response frames back together from the chunks Bluetooth notifications deliver: one frame
/// can come in several chunks, and one chunk can carry several frames. Frames with id 0xA5 are two
/// bytes longer than their length byte says. The heartbeat is found by its form before the stream
/// is cut by length, because it can lie inside another frame, see `HeartbeatOverAnswer`.
public final class ApexResponseParser {

    private var buffer: [UInt8] = []

    /// Guards the state: `feed` runs on the Bluetooth callback queue, `reset` on the queue of the exchange.
    private let lock = NSLock()

    private var crcErrorCount = 0
    private var heartbeatsInsideCount = 0

    public init() {}

    /// Frames dropped for a wrong CRC.
    public var crcErrors: Int {
        lock.lock()
        defer { lock.unlock() }
        return crcErrorCount
    }

    /// Heartbeats taken out of the middle of the stream, see `HeartbeatOverAnswer`.
    public var heartbeatsInside: Int {
        lock.lock()
        defer { lock.unlock() }
        return heartbeatsInsideCount
    }

    /// Every complete, CRC valid frame now available, in arrival order.
    public func feed(_ chunk: [UInt8]) -> [ApexResponseFrame] {
        lock.lock()
        defer { lock.unlock() }
        return feedLocked(chunk)
    }

    private func feedLocked(_ chunk: [UInt8]) -> [ApexResponseFrame] {
        var frames: [ApexResponseFrame] = []
        buffer.append(contentsOf: chunk)

        while true {
            dropUntilMarker()
            if buffer.count < Self.minFrameLength { break }

            let expected = expectedLength()
            if expected < Self.minFrameLength || expected > Self.maxFrameLength {
                // Not a plausible frame: drop the marker and look for the next one.
                buffer.removeFirst()
                continue
            }
            if buffer.count < expected {
                // Not whole yet: a heartbeat inside the waiting bytes is taken out, the rest keeps waiting.
                if takeHeartbeatInside(&frames, within: expected) { continue }
                break
            }

            let raw = Array(buffer[0..<expected])
            if CrcUtil.isFrameValid(raw) {
                buffer.removeFirst(expected)
                frames.append(ApexResponseFrame(raw))
                continue
            }
            // Wrong CRC: a heartbeat written over this frame is taken out; otherwise only the marker
            // is dropped, so that a wrong length byte cannot swallow the frames that follow it.
            if takeHeartbeatInside(&frames, within: expected) { continue }
            buffer.removeFirst()
            crcErrorCount += 1
        }
        return frames
    }

    /// A heartbeat frame lying inside the first `within` bytes of the buffer, but not at its start,
    /// is added to `frames` and removed. The bytes before it are dropped when they cannot be a frame
    /// head. Returns whether a heartbeat was taken out.
    private func takeHeartbeatInside(_ frames: inout [ApexResponseFrame], within: Int) -> Bool {
        guard let at = HeartbeatOverAnswer.heartbeatAt(buffer, from: 1), at < within else { return false }
        let size = ApexProtocol.heartbeatFrameSize
        frames.append(ApexResponseFrame(Array(buffer[at..<at + size])))
        buffer.removeSubrange(at..<at + size)
        if HeartbeatOverAnswer.headIsLost(at: at, headLength: Self.headLength) { buffer.removeFirst(at) }
        heartbeatsInsideCount += 1
        return true
    }

    /// Drop any partial frame, after a disconnect or a failed exchange.
    public func reset() {
        lock.lock()
        defer { lock.unlock() }
        buffer.removeAll()
    }

    private func dropUntilMarker() {
        let firstMarker = buffer.firstIndex(of: ApexResponseFrame.marker) ?? buffer.count
        if firstMarker > 0 { buffer.removeFirst(firstMarker) }
    }

    private func expectedLength() -> Int {
        let declared = Int(buffer[ApexResponseFrame.lengthOffset])
        let frameId = buffer[ApexResponseFrame.frameIdOffset]
        return declared + (frameId == Self.frameIdWithExtraLength ? Self.extraLength : 0)
    }

    /// The head of a frame, up to its data: fewer bytes than this before a heartbeat are an overwritten head.
    private static let headLength = 6

    /// The shortest frame: its head and two CRC bytes.
    private static let minFrameLength = headLength + ApexResponseFrame.crcBytes

    /// A declared length beyond this is no frame at all: the largest known frame, a basal profile, is 104 bytes, and
    /// the 255 bytes the length byte can claim would make the parser wait for a frame that never comes.
    private static let maxFrameLength = 128
    private static let frameIdWithExtraLength: UInt8 = 0xA5
    private static let extraLength = 2
}
