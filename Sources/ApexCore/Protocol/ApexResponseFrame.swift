/// A complete, CRC checked frame from the pump. Its accessors take offsets counted from
/// `dataBaseOffset`, the object byte. A decoder checks with `has` before it reads.
public struct ApexResponseFrame: Equatable, Hashable, CustomStringConvertible {

    public let raw: [UInt8]

    public init(_ raw: [UInt8]) {
        self.raw = raw
    }

    /// Echoes the mode of the request.
    public var frameId: UInt8 { raw[Self.frameIdOffset] }

    /// Or nil for a frame too short to have one.
    public var objectType: UInt8? { raw.count > Self.objectOffset ? raw[Self.objectOffset] : nil }

    /// How many records the answer declares, 0 when there are none.
    public var recordCount: Int { Int(raw[Self.countOffset]) }

    public var recordIndex: Int { Int(raw[Self.indexOffset]) }

    /// True when this frame closes its answer as far as `recordCount` can say. A shortcut only: an
    /// answer can stop before its count, so whoever waits for a burst finishes without it too.
    public var isLastRecord: Bool { recordCount == 0 || recordIndex >= recordCount - 1 }

    /// What makes a journal record the same record in two answers: its bytes without the record count,
    /// the object byte (the newest-records read and the whole journal name the same record under
    /// different objects), the position in the answer, the seconds byte of the stamp (the record's
    /// place in its minute, or a value the pump may rewrite) and the CRC. Two answers that repeat a
    /// record agree on this.
    public func recordIdentity() -> [UInt8] {
        let end = max(raw.count - Self.crcBytes, 0)
        var id = Array(raw[0..<end])
        for offset in [Self.countOffset, Self.objectOffset, Self.indexOffset, Self.stampSecondsOffset] where offset < id.count {
            id[offset] = 0
        }
        return id
    }

    public func byteAt(_ responseDataOffset: Int) -> Int {
        Int(raw[Self.dataBaseOffset + responseDataOffset])
    }

    public func u16le(_ responseDataOffset: Int) -> Int {
        let base = Self.dataBaseOffset + responseDataOffset
        return Int(raw[base]) | (Int(raw[base + 1]) << 8)
    }

    public func u24le(_ responseDataOffset: Int) -> Int {
        let base = Self.dataBaseOffset + responseDataOffset
        return Int(raw[base]) | (Int(raw[base + 1]) << 8) | (Int(raw[base + 2]) << 16)
    }

    public func has(_ responseDataOffset: Int, _ byteCount: Int = 1) -> Bool {
        Self.dataBaseOffset + responseDataOffset + byteCount <= raw.count - Self.crcBytes
    }

    public var description: String {
        let object = objectType.map { "0x" + Self.hexByte($0) } ?? "none"
        return "ApexResponseFrame(frameId=0x\(Self.hexByte(frameId)), object=\(object), size=\(raw.count))"
    }

    private static func hexByte(_ byte: UInt8) -> String {
        let digits = String(byte, radix: 16, uppercase: true)
        return digits.count < 2 ? "0" + digits : digits
    }

    public static let marker: UInt8 = 0xAA
    public static let lengthOffset = 1
    public static let countOffset = 2
    public static let frameIdOffset = 3
    public static let objectOffset = 4
    public static let indexOffset = 5
    public static let dataBaseOffset = 4

    /// Every journal record carries its stamp at frame bytes 6..11; the seconds byte is the last of them.
    public static let stampSecondsOffset = 11

    /// The frame ends with a two byte CRC.
    public static let crcBytes = 2
}
