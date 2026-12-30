import Foundation

/// The last answers of the pump, as they came. Reports arrive on the Bluetooth queue and are read
/// on others, so each is held as one value put in place whole: a reader that needs two values of
/// one report takes the value once.
public final class ApexPumpState {

    /// One status report, whole: the status, when it arrived on the phone, and the settings carried in the same frame.
    public struct StatusCard: Equatable {

        public let status: ApexStatusV1
        /// The frame as the pump sent it, for the store.
        public let raw: [UInt8]
        /// Phone clock when the frame arrived, milliseconds.
        public let readAtMs: Int
        /// Nil until a frame long enough to carry them has arrived.
        public let settings: ApexSettings?

        public init(status: ApexStatusV1, raw: [UInt8], readAtMs: Int, settings: ApexSettings?) {
            self.status = status
            self.raw = raw
            self.readAtMs = readAtMs
            self.settings = settings
        }

        public var deliveredTodayUnits: Double { status.deliveredTodayUnits }
        public var reservoirUnits: Double { status.reservoirUnits }
        public var suspended: Bool { status.suspended }
        public var activeAlarmCodes: [Int] { status.activeAlarmCodes }
        public var tbrActive: Bool { status.tbrActive }
        public var tbrRate: Double { status.tbrActive ? status.tbrRate : 0.0 }
        public var tbrDurationMinutes: Int { status.tbrActive ? status.tbrDurationMinutes : 0 }
        public var tbrElapsedMinutes: Int { status.tbrActive ? status.tbrElapsedMinutes : 0 }
    }

    /// The pump's bolus and basal from `fromMs` to `atMs`, U, by its daily statistics, less what they held at
    /// `fromMs`, see `DayWindow`. A nil `fromMs` is the phone's midnight.
    public struct ReconcilePoint: Equatable {

        public let atMs: Int
        public let fromMs: Int?
        public let dayBolusUnits: Double?
        public let dayBasalUnits: Double?

        public init(atMs: Int, fromMs: Int?, dayBolusUnits: Double?, dayBasalUnits: Double?) {
            self.atMs = atMs
            self.fromMs = fromMs
            self.dayBolusUnits = dayBolusUnits
            self.dayBasalUnits = dayBasalUnits
        }
    }

    /// The basal profiles read from the pump.
    public struct Profiles: Equatable {

        public let rates: [[Double]]

        public init(rates: [[Double]]) {
            self.rates = rates
        }
    }

    /// What changed, for whoever watches the state: the pump screen and the app's status.
    public enum Change {
        case status, battery, connection, picture, reconcilePoint, version
    }

    /// Called after a value changed, on the queue that changed it. Set once, by the app's side.
    @Atomic public var onChange: ((Change) -> Void)?

    @Atomic private var card: StatusCard?
    @Atomic private var secondStatus: ApexStatusV2?
    @Atomic private var battery: Int?
    @Atomic private var connectionMs: Int = 0
    @Atomic private var picture: PictureSummary?
    @Atomic private var point: ReconcilePoint?
    @Atomic private var pumpVersion: ApexVersion?

    public init() {}

    /// The last status report, nil until one has arrived.
    public var statusCard: StatusCard? { card }

    /// The last Status V2 report, nil until one has arrived.
    public var statusV2: ApexStatusV2? { secondStatus }

    /// Phone clock when the pump's last heartbeat came, milliseconds; 0 until one came.
    @Atomic public var lastHeartbeatAtMs: Int = 0

    /// What the screen shows of the last picture read at a heartbeat; nil until one was read.
    public var lastPicture: PictureSummary? {
        get { picture }
        set {
            picture = newValue
            onChange?(.picture)
            guard let value = newValue else {
                point = nil
                onChange?(.reconcilePoint)
                return
            }
            guard value.reconciled else { return }
            let fromBolus = value.dayFrom?.bolusUnits ?? 0.0
            let fromBasal = value.dayFrom?.basalUnits ?? 0.0
            var dayBasal: Double?
            if let basal = value.dayBasalUnits, let tbr = value.dayTbrUnits { dayBasal = basal + tbr - fromBasal }
            point = ReconcilePoint(
                atMs: ApexClock.minuteStart(value.heartbeatAtMs),
                fromMs: value.dayFrom?.atMs,
                dayBolusUnits: value.dayBolusUnits.map { $0 - fromBolus },
                dayBasalUnits: dayBasal
            )
            onChange?(.reconcilePoint)
        }
    }

    /// The last moment today is compared at, the whole minute of a heartbeat: the heartbeat of minute M
    /// brings the pump up to M-1:59.999. A heartbeat whose reconciliation ended with nothing put off,
    /// the one moment every gap is laid side by side. A picture read while a bolus runs, ours or another's,
    /// or with the journal put off, has insulin in the pump's count that the app has no row for yet, so it
    /// is not one. Kept here and not by the screen, so the screen has one to show as soon as it opens.
    public var reconcilePoint: ReconcilePoint? { point }

    /// Phone time of the last answer that told the driver the pump's state, milliseconds.
    public var lastConnection: Int {
        get { connectionMs }
        set {
            connectionMs = newValue
            onChange?(.connection)
        }
    }

    @Atomic public var serialNumber: String = ""

    /// Firmware and protocol versions, nil until read: shown on the screen, the protocol tells whether the
    /// driver works with the pump and whether it has Status V2, see `ApexVersion`, and they tell whether
    /// the pump can have a password.
    public var version: ApexVersion? {
        get { pumpVersion }
        set {
            // The form of the stamps is the pump's, for the whole link: set here, where the version comes.
            if let value = newValue { ApexStamp.digits = value.stampsInDigits }
            pumpVersion = newValue
            onChange?(.version)
        }
    }

    /// Whether the pump can have a Bluetooth password to change: its protocol is known and is the password protocol or newer.
    public var canChangePassword: Bool {
        version?.protocolAtLeast(ApexConst.passwordProtocolMajor, ApexConst.passwordProtocolMinor) == true
    }

    @Atomic public var profiles: Profiles?

    // Views of the last status report

    public var reservoirUnits: Double { statusCard?.status.reservoirUnits ?? 0.0 }
    public var scheduledBasalRate: Double { statusCard?.status.scheduledBasalRate ?? 0.0 }
    public var activeProfileIndex: Int? { statusCard?.status.activeProfileIndex }
    public var suspended: Bool { statusCard?.status.suspended ?? false }
    public var locked: Bool { statusCard?.status.locked ?? false }

    /// Why the pump takes no command: the driver does not work with it, it has an alarm, is stopped or is
    /// locked, the first of them that holds; nil when it takes one. An alarm can stop the pump, so it goes first.
    public var closedBy: ApexMessage? {
        if unsupported { return .pumpUnsupported }
        if !activeAlarmCodes.isEmpty { return .pumpAlarm }
        if suspended { return .pumpStopped }
        return locked ? .pumpLocked : nil
    }

    public var takesNoCommands: Bool { closedBy != nil }

    /// The pump's protocol is older than the driver works with, see `ApexVersion.supported`; false while the version is not known.
    public var unsupported: Bool { version.map { !$0.supported } ?? false }

    public var tbrActive: Bool { statusCard?.tbrActive ?? false }
    public var tbrRate: Double { statusCard?.tbrRate ?? 0.0 }
    public var activeAlarmCodes: [Int] { statusCard?.status.activeAlarmCodes ?? [] }
    public var settings: ApexSettings? { statusCard?.settings }

    // Views of the last Status V2 report

    /// By voltage from Status V2 when the pump has given it; else by the bars of the last Status V1; nil before any status.
    public var batteryPercent: Int? { battery }

    private func updateBattery() {
        battery = statusV2?.batteryPercent ?? statusCard?.status.batteryPercent
        onChange?(.battery)
    }

    /// True once a status report has arrived, so the driver knows the pump state.
    public var isInitialized: Bool { lastConnection > 0 }

    /// Put a status report in place of the last one, with `settings` from the same frame when it carried them.
    public func applyStatus(_ status: ApexStatusV1, raw: [UInt8], readAtMs: Int, settings: ApexSettings? = nil) {
        card = StatusCard(status: status, raw: raw, readAtMs: readAtMs, settings: settings ?? statusCard?.settings)
        onChange?(.status)
        updateBattery()
        lastConnection = readAtMs
    }

    public func applyStatusV2(_ status: ApexStatusV2) {
        secondStatus = status
        updateBattery()
    }

    /// Where the comparison of the day starts; kept for the life of the app, see `DayWindow`.
    public let dayWindow = DayWindow()

    /// Forget what was known of the pump: another pump, or this one paired afresh.
    public func reset() {
        serialNumber = ""
        lastHeartbeatAtMs = 0
        lastPicture = nil
        dayWindow.reset()
        card = nil
        secondStatus = nil
        onChange?(.status)
        updateBattery()
        profiles = nil
        lastConnection = 0
    }

    /// A basal schedule as the pump's 48 half hour rates, each sampled at the start of its slot.
    ///
    /// - Parameters:
    ///   - rateAtSecondsFromMidnight: the schedule's rate, U/h, at that many seconds from midnight
    ///   - roundToPumpStep: applied to every rate
    public static func buildBasalSlots(rateAtSecondsFromMidnight: (Int) -> Double, roundToPumpStep: (Double) -> Double) -> [Double] {
        (0..<ApexProtocol.basalSlots).map { slot in
            roundToPumpStep(rateAtSecondsFromMidnight(slot * ApexProtocol.basalSlotSeconds))
        }
    }

    /// The slots whose rates are not the same on the pump's scale.
    public static func differingSlots(wanted: [Double], fromPump: [Double]) -> [Int] {
        if wanted.count != fromPump.count { return Array(wanted.indices) }
        return wanted.indices.filter { !ApexProtocol.sameDose(wanted[$0], fromPump[$0]) }
    }

    /// A slot as a time of day, slot 40 is 20:00.
    public static func slotLabel(_ slot: Int) -> String {
        let minutes = slot * 30
        return "\(twoDigits(minutes / 60)):\(twoDigits(minutes % 60))"
    }
}
