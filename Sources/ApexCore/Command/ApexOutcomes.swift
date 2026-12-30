/// What became of a bolus command.
public enum ApexBolusOutcome: Equatable {

    /// The pump refused the command: nothing was delivered.
    case refused

    /// The command surely did not leave the phone: nothing was delivered, and no row is made.
    case notSent

    /// The pump did not answer and sent no progress frames: it may deliver the bolus all the same.
    /// Its row is made, and the reconciliation settles it.
    case uncertain(Delivered)

    /// The pump accepted the bolus and it was followed to its end.
    case delivered(Delivered)

    /// `reportedUnits` is from the completion frame when it came, else from the last progress frame.
    /// `cancelled`: the pump accepted the user's cancel. `completed`: the pump closed it with its completion
    /// frame. `frames`: the progress frames seen. `cancelPressed`: the user asked to stop it.
    public struct Delivered: Equatable {

        public let reportedUnits: Double
        public let cancelled: Bool
        public let completed: Bool
        public let frames: Int
        public let cancelPressed: Bool

        public init(reportedUnits: Double, cancelled: Bool = false, completed: Bool = false, frames: Int = 0, cancelPressed: Bool = false) {
            self.reportedUnits = reportedUnits
            self.cancelled = cancelled
            self.completed = completed
            self.frames = frames
            self.cancelPressed = cancelPressed
        }
    }
}

/// A clock write: the moment written, UTC milliseconds, and what went wrong, when something did.
public struct ApexClockWrite: Equatable {

    public let atMs: Int
    public let failure: String?

    public init(atMs: Int, failure: String?) {
        self.atMs = atMs
        self.failure = failure
    }
}

/// Why a command did not take.
public struct ApexFailure: Equatable, CustomStringConvertible {

    public let text: String

    public init(_ text: String) {
        self.text = text
    }

    public var description: String { text }
}

/// Waiting for the result of our own command. The pump's word on a command is only the beginning:
/// what counts is its state read after. The state follows the word by a moment, so it is read a few
/// times, until it shows that the command took.
///
/// This is not a fault, and not the rule of reading an object again (`ReadAgain`): every read here
/// may be sound, the pump is only not done yet. So each command has its own way of waiting: how many
/// reads, how far apart, and whether a read the pump does not answer ends the wait or not.
public enum AwaitResult {

    /// The last state read, `last`, nil when none was read; `took` true when it showed the command took.
    public struct Awaited<State> {
        public let last: State?
        public let took: Bool
    }

    /// Read with `read` up to `tries` times, `pauseMs` before each read, until `took` says the command
    /// took. A read that brings nothing ends the wait when `silenceEnds`, else the next read is made.
    public static func until<State>(
        _ time: ApexTime, tries: Int, pauseMs: Int, silenceEnds: Bool, read: () -> State?, took: (State) -> Bool
    ) -> Awaited<State> {
        var last: State?
        for _ in 0..<tries {
            if pauseMs > 0 { time.sleep(ms: pauseMs) }
            guard let got = read() else {
                if silenceEnds { return Awaited(last: last, took: false) }
                continue
            }
            last = got
            if took(got) { return Awaited(last: got, took: true) }
        }
        return Awaited(last: last, took: false)
    }
}

/// When a bolus of the ordered dose is over, by the delivery mechanics. Our
/// bolus runs as a state of the whole driver until its completion frame or its accepted cancel; when
/// neither comes, until this time from the pump's acceptance and `afterEndMs` more, see
/// `ApexBolusDelivery`. Nothing is asked of the pump in it.
///
/// The rule. The portions of a bolus go one a second at the normal bolus speed in the pump's
/// settings, one every 5 seconds at the slow speed: the first at 0.8 s after the acceptance (5.2 s at the
/// slow speed). A bolus has 150 portions at most. While the dose fits in 150 portions of 0.05 U, the pump
/// gives it so; when it does not fit, the first portions are 0.1 U:
/// - a dose B below 1.0 U: B / 0.025 portions of 0.025 U;
/// - from 1.0 to 7.5 U: B / 0.05 portions of 0.05 U;
/// - from 7.55 to 15 U: 150 portions, the first a = 20 x (B - 7.5) of 0.1 U, the other 150 - a of 0.05 U
///   (8 U: 10 x 0.1 + 140 x 0.05; 10 U: 50 x 0.1 + 100 x 0.05; 15 U: 150 x 0.1);
/// - above 15 U the dose does not fit in 150 portions of 0.1 U: the portions are 0.1 U from the start, no
///   0.15 U, B / 0.1 of them. Only the first 20 s of such a bolus were seen; its length was not measured.
public enum BolusTiming {

    /// From the pump's acceptance to the last portion of a bolus of `units`, milliseconds.
    public static func durationMs(units: Double, slowSpeed: Bool) -> Int {
        let rest = portions(units) - 1
        return slowSpeed ? slowFirstMs + rest * slowPortionMs : firstMs + rest * portionMs
    }

    /// How many portions a bolus of `units` goes in: `maxPortions` at most while the dose fits in them at 0.1 U.
    public static func portions(_ units: Double) -> Int {
        if units < 1.0 - ApexProtocol.halfStep { return Rounding.nearest(units / 0.025) }
        if units <= 7.5 + ApexProtocol.halfStep { return Rounding.nearest(units / 0.05) }
        if units <= 15.0 + ApexProtocol.halfStep { return maxPortions }
        return Rounding.nearest(units / 0.1)
    }

    /// With no completion frame, the state "a bolus runs" lasts this much past the last portion: the record is written by then.
    public static let afterEndMs = 5_000

    private static let firstMs = 800
    private static let portionMs = 1_000
    private static let slowFirstMs = 5_200
    private static let slowPortionMs = 5_000
    private static let maxPortions = 150
}
