/// The payloads of the control commands, built from the amounts the driver wants.
public enum ApexPayload {

    /// A bolus of `units`.
    public static func bolus(_ units: Double) -> [UInt8] {
        uint16(raw(units)) + [0x00]
    }

    /// An absolute temporary basal of `rate` U/h for `quarterHours` quarter hours.
    public static func absoluteTbr(rate: Double, quarterHours: Int) -> [UInt8] {
        [ApexProtocol.TbrPayload.modeAbsolute, UInt8(truncatingIfNeeded: quarterHours)] + uint16(raw(rate))
    }

    /// The half hour rates of a basal profile, in order.
    public static func basalProfile(_ rates: [Double]) -> [UInt8] {
        rates.flatMap { uint16(raw($0)) }
    }

    /// The one byte of `ControlOpcode.setDelivery`: 0x01 stops delivery, 0x00 starts it.
    public static func delivery(stopped: Bool) -> [UInt8] {
        [stopped ? 0x01 : 0x00]
    }

    private static func raw(_ amount: Double) -> Int {
        Rounding.nearest(amount / ApexProtocol.doseScale)
    }

    private static func uint16(_ value: Int) -> [UInt8] {
        [UInt8(value & 0xFF), UInt8((value >> 8) & 0xFF)]
    }
}
