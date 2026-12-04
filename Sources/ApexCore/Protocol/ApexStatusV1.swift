/// The pump's main state report, Status V1.
public struct ApexStatusV1: Equatable {

    /// The active basal profile, 0 based.
    public let activeProfileIndex: Int
    /// When the pump built this report, as the pump's wall clock read on a UTC calendar, whole seconds:
    /// a key, not a moment. The account turns it into a moment through the stored clock offset. The
    /// report is rebuilt once a minute and on an event: a stop or a resume, a cancel of a temporary
    /// basal, a clock write; then this is that event to the second. A start of a temporary basal does
    /// not rebuild it. The pump stamps its records with this time, not with the moment of the command.
    public let clockSeconds: Int
    /// Insulin left in the reservoir, U.
    public let reservoirUnits: Double
    /// Insulin delivered today, basal and bolus, U, as of `clockSeconds`.
    public let deliveredTodayUnits: Double
    /// The last explicit stop, hour and minute, or nil when the pump has none since it started.
    public let lastStop: LastStop?
    /// Minutes the running temporary basal has been going, 0 while none runs.
    public let tbrElapsedMinutes: Int
    /// The rate the schedule calls for now, U/h; 0 while stopped.
    public let scheduledBasalRate: Double
    /// True while the pump is stopped and delivers nothing.
    public let suspended: Bool
    /// True while the pump is locked: it delivers and answers reads, and refuses every control command.
    public let locked: Bool
    public let tbrActive: Bool
    /// U/h, meaningful only when `tbrActive`.
    public let tbrRate: Double
    /// Meaningful only when `tbrActive`.
    public let tbrMode: Int
    /// Codes of the alarms the pump is raising, in slot order. Under any alarm the pump delivers
    /// nothing and takes no command, until the user clears it on the pump.
    public let activeAlarmCodes: [Int]
    /// Minutes the temporary basal was started for, meaningful only when `tbrActive`.
    public let tbrDurationMinutes: Int
    /// The battery indicator of the pump, in bars: 0 to 4.
    public let batteryBars: Int

    public init(
        activeProfileIndex: Int,
        clockSeconds: Int,
        reservoirUnits: Double,
        deliveredTodayUnits: Double,
        lastStop: LastStop?,
        tbrElapsedMinutes: Int,
        scheduledBasalRate: Double,
        suspended: Bool,
        locked: Bool,
        tbrActive: Bool,
        tbrRate: Double,
        tbrMode: Int,
        activeAlarmCodes: [Int],
        tbrDurationMinutes: Int,
        batteryBars: Int
    ) {
        self.activeProfileIndex = activeProfileIndex
        self.clockSeconds = clockSeconds
        self.reservoirUnits = reservoirUnits
        self.deliveredTodayUnits = deliveredTodayUnits
        self.lastStop = lastStop
        self.tbrElapsedMinutes = tbrElapsedMinutes
        self.scheduledBasalRate = scheduledBasalRate
        self.suspended = suspended
        self.locked = locked
        self.tbrActive = tbrActive
        self.tbrRate = tbrRate
        self.tbrMode = tbrMode
        self.activeAlarmCodes = activeAlarmCodes
        self.tbrDurationMinutes = tbrDurationMinutes
        self.batteryBars = batteryBars
    }

    /// The battery as a share of full: each bar is a quarter.
    public var batteryPercent: Int { min(max(batteryBars * Self.percentPerBar, 0), 100) }

    public struct LastStop: Equatable {

        public let hour: Int
        public let minute: Int

        public init(hour: Int, minute: Int) {
            self.hour = hour
            self.minute = minute
        }
    }

    enum Offset {

        static let batteryBars = 2
        static let activeProfile = 14
        static let clock = 46
        static let reservoir = 54
        static let deliveredToday = 18
        static let lastStop = 80
        static let tbrElapsed = 88
        static let tbrActive = 53
        static let alarmSlotFirst = 58
        static let alarmSlotSecond = 60
        static let scheduledBasal = 78
        static let tbrRate = 82
        static let tbrMode = 84
        static let tbrDuration = 86
        static let locked = 13
    }

    private static let suspendedMarker = 0xFFFF
    private static let percentPerBar = 25

    /// The report, or nil when the frame is too short for it.
    public static func decode(_ frame: ApexResponseFrame) -> ApexStatusV1? {
        if !frame.has(Offset.scheduledBasal, 2) { return nil }
        if !frame.has(Offset.tbrElapsed, 2) { return nil }

        let rawBasal = frame.u16le(Offset.scheduledBasal)
        let suspended = rawBasal == suspendedMarker

        let stopHour = frame.byteAt(Offset.lastStop)
        let stopMinute = frame.byteAt(Offset.lastStop + 1)
        // Reads 00 00 after a restart and before the first stop: no stop, not midnight.
        let noStop = (stopHour == 0 && stopMinute == 0) || stopHour > 23 || stopMinute > 59
        return ApexStatusV1(
            activeProfileIndex: frame.byteAt(Offset.activeProfile),
            clockSeconds: decodeClockSeconds(frame, Offset.clock),
            reservoirUnits: Double(frame.u24le(Offset.reservoir)) * ApexProtocol.reservoirScale,
            deliveredTodayUnits: Double(frame.u16le(Offset.deliveredToday)) * ApexProtocol.doseScale,
            lastStop: noStop ? nil : LastStop(hour: stopHour, minute: stopMinute),
            tbrElapsedMinutes: frame.u16le(Offset.tbrElapsed),
            scheduledBasalRate: suspended ? 0.0 : ApexProtocol.rate(steps: Int(rawBasal)),
            suspended: suspended,
            locked: frame.byteAt(Offset.locked) != 0,
            tbrActive: frame.byteAt(Offset.tbrActive) != 0,
            tbrRate: ApexProtocol.rate(steps: Int(frame.u16le(Offset.tbrRate))),
            tbrMode: frame.byteAt(Offset.tbrMode),
            activeAlarmCodes: decodeAlarmSlots(frame),
            tbrDurationMinutes: frame.u16le(Offset.tbrDuration),
            batteryBars: frame.byteAt(Offset.batteryBars)
        )
    }

    private static func decodeAlarmSlots(_ frame: ApexResponseFrame) -> [Int] {
        [Offset.alarmSlotFirst, Offset.alarmSlotSecond]
            .filter { frame.has($0, 2) }
            .map { frame.byteAt($0) }
            .filter { $0 != 0 }
    }

    /// The six clock bytes of a wall clock key, the inverse of `decodeClockSeconds`.
    public static func encodeClock(_ clockSeconds: Int) -> [UInt8] {
        let fields = UtcClock.fields(clockSeconds)
        return [
            UInt8(truncatingIfNeeded: fields.year - 2000),
            UInt8(truncatingIfNeeded: fields.month),
            UInt8(truncatingIfNeeded: fields.day),
            UInt8(truncatingIfNeeded: fields.hour),
            UInt8(truncatingIfNeeded: fields.minute),
            UInt8(truncatingIfNeeded: fields.second)
        ]
    }

    /// The six clock bytes read as whole seconds on a UTC calendar: the pump's wall clock as a key.
    /// The account turns it into a moment through the stored offset; here it stays what the pump wrote.
    public static func decodeClockSeconds(_ frame: ApexResponseFrame, _ responseDataOffset: Int) -> Int {
        UtcClock.seconds(
            year: 2000 + frame.byteAt(responseDataOffset),
            month: frame.byteAt(responseDataOffset + 1),
            day: frame.byteAt(responseDataOffset + 2),
            hour: frame.byteAt(responseDataOffset + 3),
            minute: frame.byteAt(responseDataOffset + 4),
            second: frame.byteAt(responseDataOffset + 5)
        )
    }
}
