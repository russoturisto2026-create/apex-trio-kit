/// Groups, modes, opcodes, object types and scales of the Apex protocol.
public enum ApexProtocol {

    /// Request group for control commands and targeted reads.
    public static let groupControl: UInt8 = 0x35

    /// Request group for whole histories.
    public static let groupQuery: UInt8 = 0x55

    /// Request mode, and answer frame id, of control commands.
    public static let modeControl: UInt8 = 0xA1

    /// Request mode, and answer frame id, of reads.
    public static let modeHistory: UInt8 = 0xA3

    /// Frame id of the heartbeat, `A5/<period>`: the one frame the pump sends by itself, every
    /// heartbeat period (`ControlOpcode.setHeartbeat`) minutes, whatever else goes on, its object
    /// byte the period. It answers nothing and carries no state; it is told from other frames by its size.
    ///
    /// The heartbeat is the driver's anchor. It comes on second 0 of the pump's clock, and is the
    /// only signal by which the pump's clock is checked and corrected. Its arrival says the pump
    /// is alive and its cycle runs, and that the pump has closed the past minute: its minute
    /// calculations, its journal writes, the temporary basal and basal windows that ended with it.
    /// The driver reconciles its copy of the pump only in answer to the heartbeat, and nothing
    /// else of the driver is on the air while it does.
    public static let modeHeartbeat: UInt8 = 0xA5

    /// The heartbeat frame is eight bytes, though it declares six.
    public static let heartbeatFrameSize = 8

    /// Second byte of `ControlOpcode.setHeartbeat`: the heartbeat runs.
    public static let heartbeatOn: UInt8 = 0x00

    /// Second byte of `ControlOpcode.setHeartbeat`: the heartbeat stops until it is turned on again. The driver never sends it.
    public static let heartbeatOff: UInt8 = 0x01

    /// The most frames an alias read answers with; such a read is complete by its frame count.
    public static let aliasAnswerFrames = 10

    /// Parameter of a periodic read: the latest records.
    public static let parameterLatest: UInt8 = 0x01

    /// Parameter of the bolus journal read with `groupQuery`: the last record alone.
    public static let parameterLastRecord: UInt8 = 0x00

    public enum ControlOpcode {

        public static let writeBasalProfile: UInt8 = 0x00
        public static let startTbr: UInt8 = 0x02
        public static let switchProfile: UInt8 = 0x04
        public static let cancelTbr: UInt8 = 0x05
        public static let bolus: UInt8 = 0x12

        /// Stop or start all delivery: payload 0x01 stops, 0x00 starts. The pump acknowledges with
        /// `a1/55`; the state is confirmed from Status V1.
        public static let setDelivery: UInt8 = 0x21
        public static let setClock: UInt8 = 0x31
        public static let writeSettings: UInt8 = 0x32

        /// The heartbeat: two bytes, the period in minutes and `heartbeatOn` or `heartbeatOff`.
        /// A new period rebuilds the grid from the last heartbeat,
        /// the next one coming at last heartbeat + period, past slots skipped; the same period
        /// changes nothing; off stops the heartbeat; on after a long stop counts from the command,
        /// on right after off changes nothing. The pump does not always answer a period of 2 and
        /// carries it out all the same. The object byte of the heartbeat frame is the period.
        public static let setHeartbeat: UInt8 = 0x33

        /// A new Bluetooth password. The pump drops the link after it.
        public static let setBtPassword: UInt8 = 0x35

        /// Sent with `groupQuery`; with `groupControl` the same opcode is `startTbr`.
        public static let cancelBolus: UInt8 = 0x02
    }

    public enum TbrPayload {

        public static let modeAbsolute: UInt8 = 0x01

        /// Minutes covered by one unit of the duration.
        public static let durationUnitMinutes = 15
    }

    /// Reads sent with `groupControl`; each is answered under the object of the same number.
    public enum ReadOpcode {

        public static let statusV1: UInt8 = 0x00
        public static let basalProfiles: UInt8 = 0x08
        public static let tbrActive: UInt8 = 0x0A
        public static let tbrFinished: UInt8 = 0x0B
        public static let statusV2: UInt8 = 0x0C
        public static let version: UInt8 = 0x31
    }

    /// Reads of the journals; each is answered under the object of the same number.
    public enum HistoryOpcode {

        /// With `groupQuery`.
        public static let bolusHistory: UInt8 = 0x01

        /// With `groupControl` and `parameterLatest`.
        public static let latestBolus: UInt8 = 0x21

        /// With `groupControl` and `parameterLatest`.
        public static let tbrHistory: UInt8 = 0x27

        /// Every day the pump holds; with `groupQuery`.
        public static let dailyStats: UInt8 = 0x06

        /// Every refill the pump holds; with `groupQuery`.
        public static let refillHistory: UInt8 = 0x04

        /// The newest days, ten at most, answered under this object; with `groupControl` and `parameterLatest`.
        public static let latestDailyStats: UInt8 = 0x26
    }

    /// Answers that come without a read of their own number.
    public enum ObjectType {

        public static let ack: UInt8 = 0x55
        public static let rejected: UInt8 = 0xA5
        public static let bolusProgress: UInt8 = 0xA0
        public static let extendedBolusProgress: UInt8 = 0xA1
        public static let bolusCompleted: UInt8 = 0xAA
    }

    /// One raw unit of a dose, U, or of a rate, U/h.
    public static let doseScale = 0.025

    /// Half a step, U: two doses closer than this are the same dose on the pump's scale.
    public static let halfStep = doseScale / 2

    /// The same dose or rate on the pump's scale.
    public static func sameDose(_ units: Double, _ otherUnits: Double) -> Bool {
        abs(units - otherUnits) < halfStep
    }

    /// `units` rounded to the pump's step, as the `Double` closest to the decimal the pump means.
    /// Divide by 40 rather than multiply by `doseScale`, for the reason in `rate(steps:)`: the
    /// multiplication leaves the binary artifact that makes a rate on the step look off it.
    public static func onStep(_ units: Double) -> Double {
        rate(steps: Rounding.nearest(units / doseScale))
    }

    /// The step the pump dials a dose or a rate in, in raw units: 0.025 below 1, 0.05 from 1, 0.1 from 2.
    /// An order between two steps is not given as ordered: the pump gives 2.05 U for 2.025 U.
    static func dialStep(raw: Int) -> Int {
        if raw < 40 { return 1 }
        return raw < 80 ? 2 : 4
    }

    /// What is ordered of the pump, a bolus, U, or a rate, U/h: `units` rounded to the nearest value the pump dials.
    /// For amounts already given use `onStep`: the pump counts them in steps of 0.025 U.
    public static func onDial(_ units: Double) -> Double {
        let step = dialStep(raw: Int((units / doseScale + rounding).rounded(.down)))
        return Double(Rounding.nearest(units / (Double(step) * doseScale)) * step) / 40.0
    }

    /// Every value the pump dials from `lowest` to `highest`, both in raw units.
    public static func dialValues(raw lowest: Int, to highest: Int) -> [Double] {
        (lowest...highest).filter { $0 % dialStep(raw: $0) == 0 }.map { Double($0) / 40.0 }
    }

    /// A rate in U/h from the pump's steps, as the `Double` closest to the decimal the pump means.
    ///
    /// Divide by 40 rather than multiply by `doseScale`: `41 * 0.025` lands one binary step above
    /// 1.025, at 1.0250000000000001, which the app reads as `Decimal` 1.0250000000000002048.
    /// Dividing the exact integer by 40 rounds once, to the 1.025 the pump means.
    public static func rate(steps: Int) -> Double {
        Double(steps) / 40.0
    }

    /// Slack for doses held as doubles, U: two sums of the same steps can differ by this much.
    public static let rounding = 1e-6

    /// One raw unit of the reservoir, U.
    public static let reservoirScale = 0.001

    /// One raw unit of the battery, V.
    public static let batteryVoltageScale = 0.01

    /// Half hour rates in a basal profile.
    public static let basalSlots = 48
    public static let basalSlotSeconds = 1800

    /// Basal profiles the pump stores.
    public static let profileCount = 8
}
