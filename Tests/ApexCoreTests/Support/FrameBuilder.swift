@testable import ApexCore

/// A pump frame with a real CRC. Its declared length is its total byte count.
func pumpFrame(object: UInt8) -> [UInt8] {
    let body: [UInt8] = [ApexResponseFrame.marker, 8, 0, 0xA3, object, 0]
    return withCrc(body)
}
