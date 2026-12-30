/// Carries what the account hands out into the host app's history, see `HostWrite`.
public protocol HostCarrier: AnyObject {

    func carry(_ write: HostWrite, serial: String)
}

/// What the account asks of the host app's own history. The app's side of the driver answers from
/// what the app holds; nothing here asks the pump.
public protocol HostHistory: AnyObject {

    /// How long insulin acts by the app's settings, milliseconds; nil when the app cannot tell.
    func insulinActsMs() -> Int?

    /// The moment of the newest bolus the app holds from `fromMs` on, from whatever source, but a row
    /// that waits for its record (written under a temporary number); nil when it holds none.
    func newestBolusMs(fromMs: Int) -> Int?

    /// The bolus rows of this pump the app holds from `fromMs` on: the moment of each by its key, see `BolusKey`.
    func pumpRowsMs(serial: String, fromMs: Int) -> [Int: Int]

    /// The basal the app's rows ordered from `startMs` to `endMs`, U; nil when the app cannot tell.
    func basalBetween(startMs: Int, endMs: Int) -> Double?

    /// The temporary basal rows of this pump that run at `fromMs` or start from it up to `toMs`.
    func tbrRows(serial: String, fromMs: Int, toMs: Int) -> [BasalPeriodRows.Row]

    /// Put a temporary basal row under its id: a new one, or the one of that id placed again.
    func placeTbr(_ row: BasalPeriodRows.Place, serial: String)

    /// Take the temporary basal row of `pumpId` out.
    func removeTbr(pumpId: Int, serial: String)

    /// The pump runs a temporary basal of ours from `startAtMs`: a row with the rate and the minutes.
    /// `type` is the row's type by name, see `HostWrite.normal`. True when the row was new.
    func tbrStarted(serial: String, startAtMs: Int, rate: Double, minutes: Int, type: String) -> Bool

    /// The pump ended its temporary basal at `endAtMs`: the running row is cut there. True when a row was cut.
    func tbrStopped(serial: String, endAtMs: Int) -> Bool

    /// The suspension row of this pump that runs in the app at `atMs`, see `SuspendRow`; nil when none does.
    func openSuspension(serial: String, atMs: Int) -> SuspendRow.Open?

    /// Whether the app holds a change of the kind of `refill` at its time or later.
    func holdsRefill(_ refill: HostWrite.Refill) -> Bool

    /// The phone's midnight before `atMs`, UTC milliseconds.
    func midnightMs(before atMs: Int) -> Int
}

/// The words the driver gives back with a command that was not done. The text is plain English for
/// the log; the app shows its own text for each case.
public enum ApexMessage: String, Equatable {

    case notConnected = "the pump is not connected"
    case refusedByPump = "the pump refused the command"
    case tbrNotConfirmed = "the pump did not confirm the temporary basal"
    case tbrStillRunning = "the temporary basal is still running"
    case tbrNotSettled = "the temporary basal state could not be read, the command was not sent"
    case tbrTooShort = "the temporary basal is shorter than the pump's step"
    case bolusZero = "a bolus of nothing was asked"
    case bolusFailed = "the bolus was not started"
    case bolusShort = "the pump delivered less than ordered"
    case bolusWithCarbs = "a bolus with carbs is not taken"
    case deliveryUncertain = "the bolus may have been delivered, the pump did not confirm it"
    case bolusNotSettled = "the last bolus is not settled yet, no new bolus goes before it"
    case pumpStopped = "the pump is stopped"
    case pumpAlarm = "the pump has an active alarm"
    case pumpLocked = "the pump's keypad is locked"
    case pumpUnsupported = "the pump's protocol is not supported"
    case deliveryNotConfirmed = "the pump did not confirm the delivery change"
    case noReconciliation = "the pump was not reconciled yet, no command goes before it"
    case extendedAllowed = "extended boluses are allowed on the pump; set the pump up for the app first"
    case passwordUnsupported = "this pump cannot be given a password"
    case setupAlready = "the pump is already set up"
    case setupFailed = "the pump was not set up"
    case passwordChangeFailed = "the password was not changed"

    public var text: String { rawValue }
}
