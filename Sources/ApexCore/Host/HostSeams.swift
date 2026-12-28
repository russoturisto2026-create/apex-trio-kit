import Foundation

/// The clocks and the sleep the driver uses. The app gives the real ones; a test gives its own.
public protocol ApexTime: AnyObject {

    /// The phone's clock, UTC milliseconds.
    func nowMs() -> Int

    /// A clock that only goes forward, milliseconds: a phone clock corrected meanwhile must not end or stretch a wait.
    func uptimeMs() -> Int

    /// Hold the calling queue for `ms` milliseconds.
    func sleep(ms: Int)
}

/// The real clocks.
public final class SystemTime: ApexTime {

    public init() {}

    public func nowMs() -> Int {
        Int((Date().timeIntervalSince1970 * 1000.0).rounded(.down))
    }

    public func uptimeMs() -> Int {
        Int(ProcessInfo.processInfo.systemUptime * 1000.0)
    }

    public func sleep(ms: Int) {
        if ms > 0 { Thread.sleep(forTimeInterval: Double(ms) / 1000.0) }
    }
}

/// What the driver keeps as settings: what the user chose and what the driver itself remembers.
public protocol ApexPreferences: AnyObject {

    /// The serial number of the pump the user paired, eight digits; empty when none.
    var serialNumber: String { get }

    /// The heartbeat period the user chose, minutes; any value, see `ApexConst.heartbeatPeriod`.
    var heartbeatPeriod: Int { get }

    /// The alarm duration last written to the pump: the one setting the pump does not report back.
    var alarmDuration: Int { get set }

    /// Whether the trace lines are written.
    var traceEnabled: Bool { get }

    /// The moment the host app registered this pump, UTC milliseconds: no row is dated before it.
    var pumpRegisteredAtMs: Int { get }

    /// The Bluetooth password of the pump as the user gave it, six digits; empty when none was given.
    /// A pump with no password is entered as `000000`.
    var btPassword: String { get set }

    /// The other reading of the password after a change, tried once when the first is refused; empty when none.
    var btPasswordAlternate: String { get set }

    /// What the phone knows the paired pump by: the identifier the phone's Bluetooth gave it; empty when none.
    var pumpAddress: String { get }

    /// How the basal is recorded, see `ExactBasalMode`: "off" or "heartbeat".
    var exactBasal: String { get }

    /// Whether the reservoir and cannula changes of the pump are told to the app, see `RefillJournal`.
    var refillEvent: Bool { get }

    /// The most the user allows as one bolus, U, and as a basal rate, U/h, in the host app.
    var maxBolusUnits: Double { get }
    var maxBasalRate: Double { get }
}

/// What the driver tells the user about, apart from the notices of the account, see `NoticeKind`.
public enum ApexAlert: String, CaseIterable {

    /// The pump gives no usable answer and is taken as not working.
    case pumpNoAnswer
    /// The driver broke on an error of its own code; the reconciliation was not kept.
    case codeFault
    /// The link could not be set up, or the pump could not be started with.
    case startFailed
    /// The pump's protocol is older than the driver works with.
    case unsupportedPump
    /// The pump's own limits are below the limits of the host app.
    case limitsBelowHost
    /// The pump refused the Bluetooth password.
    case passwordRefused
    /// What came of a write of the pump's settings: the setup for the app, the limits, the password.
    case pumpSettings
    /// The pump has an alarm the user must clear on the pump, see `PumpAlarm`.
    case pumpAlarm
    /// The firmware version of the pump could not be read.
    case versionUnread
}

/// Where the driver's alerts go. The app shows them; the texts are the app's.
public protocol ApexNotifier: AnyObject {

    /// Show `alert`, with `detail` in plain words for the log or the text; `urgent` for one the user must see now.
    func post(_ alert: ApexAlert, detail: String, urgent: Bool)

    /// Take `alert` away.
    func dismiss(_ alert: ApexAlert)
}

/// The Bluetooth link to the pump, as the exchange needs it. The app's side implements it over
/// CoreBluetooth: one write at a time, confirmed by the stack before `write` returns.
public protocol ApexLink: AnyObject {

    /// True while the link to the pump is up and ready for a request.
    var isConnected: Bool { get }

    /// The phone's clock when the link came up, milliseconds; 0 when there is none.
    var linkUpAtMs: Int { get }

    /// Send one request. Returns when the stack confirmed the write, true, or refused it, false.
    func write(_ bytes: [UInt8]) -> Bool

    /// Ask for a link, for the reason given. With a link up or on its way this asks for nothing new.
    func connect(_ reason: String)

    /// Drop the link, for the reason given.
    func drop(_ reason: String)

    /// Whether the link was opened with the password the user holds now. A link held from before the
    /// password was taken out of the app is no link to work on.
    func checkPassword() -> Bool

    /// The password is being presented for a pump being paired, not for one already paired: pairing
    /// mode goes on, any recorded refusal is cleared, and the token identifying this pairing is
    /// returned. Only that token ends the mode, so a pairing left waiting in the background cannot
    /// turn off the mode of a pairing begun after it.
    @discardableResult func beginPairing() -> Int

    /// Pairing mode goes off, but only when `token` is still the current pairing.
    func endPairing(_ token: Int)

    /// The pump refused the Bluetooth password since the last connection attempt began.
    var passwordRefused: Bool { get }

    /// The pump's heartbeat frame came over the link.
    func noteHeartbeat()

    /// Who hears what the link brings. Set once, by the exchange.
    var listener: ApexLinkListener? { get set }
}

public extension ApexLink {

    /// A link with no pairing mode of its own: begins nothing and reports no refusal.
    @discardableResult func beginPairing() -> Int { 0 }
    func endPairing(_ token: Int) {}
    var passwordRefused: Bool { false }
}

/// What the link tells the exchange. Called on the Bluetooth queue.
public protocol ApexLinkListener: AnyObject {

    func onLinkUp()
    func onLinkDown()
    func onDataReceived(_ chunk: [UInt8])
}
