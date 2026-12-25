/// The pump's heartbeat found inside another frame, and how the stream is read around it.
///
/// The problem. The heartbeat is the one frame the pump sends on its own beat, and it does not wait
/// for the frame the pump is sending at that moment. When a heartbeat period command moves the
/// heartbeat onto a minute that has already passed, the pump sends the heartbeat at once, while it
/// is writing the answer to that command: what arrives is one notification of the answer's length,
/// the first two bytes of the answer and then the whole heartbeat frame over the rest. The answer
/// is lost, the heartbeat is sound. It happens on a command whose new period puts the next
/// heartbeat into the past. A heartbeat between two chunks
/// of one long answer is possible by the same token and is read the same way.
///
/// The rule. A heartbeat frame has a fixed form, eight bytes with its own CRC, so it is found by
/// its form anywhere in the stream, not only where the length byte of the frame before it says a
/// frame begins. It is taken out first; the bytes around it are read as the stream they were. Bytes
/// before it that are too few to be a frame head are the overwritten head of an answer and are
/// dropped: no frame can be made of them, and left in place they would spoil the next frame. A
/// head long enough to be a frame is kept: its tail comes in the next chunk.
///
/// The way out for the caller. The answer the heartbeat overwrote never comes. In every case seen it
/// was the acknowledgement of a control command, and the pump carried the command out: the exchange
/// takes a heartbeat found inside the answer of a control command as that acknowledgement. A read that
/// waits for a burst is not helped this way: its frames are records, and a lost one is lost.
public enum HeartbeatOverAnswer {

    /// The first bytes of every heartbeat frame: marker, declared length, count, frame id.
    private static let head: [UInt8] = [ApexResponseFrame.marker, 0x06, 0x00, ApexProtocol.modeHeartbeat]

    /// Where in `buffer` a whole, CRC valid heartbeat frame starts, looking from `from`; nil when there is none.
    public static func heartbeatAt(_ buffer: [UInt8], from: Int) -> Int? {
        let size = ApexProtocol.heartbeatFrameSize
        var at = from
        while at + size <= buffer.count {
            if isHeartbeat(buffer, at) { return at }
            at += 1
        }
        return nil
    }

    /// Whether the bytes before a heartbeat found at `at` are the overwritten head of an answer, to be dropped.
    public static func headIsLost(at: Int, headLength: Int) -> Bool {
        at < headLength
    }

    private static func isHeartbeat(_ buffer: [UInt8], _ at: Int) -> Bool {
        for index in head.indices where buffer[at + index] != head[index] { return false }
        return CrcUtil.isFrameValid(Array(buffer[at..<at + ApexProtocol.heartbeatFrameSize]))
    }
}
