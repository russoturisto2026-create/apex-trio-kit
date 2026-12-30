import Foundation

/// How many times one object of the pump is read, whatever the object. Only reads: a command is never
/// sent twice. What makes a read worth reading again is in `ReadAgain`.
public enum ReadRule {

    /// How many times one object is read in all before the driver stops trying.
    public static let reads = 3

    /// True when a single object is read again after `asked` reads: the last one brought nothing sound, `fault`, and reads are left.
    public static func asksAgain(fault: Bool, asked: Int) -> Bool {
        fault && asked < reads
    }

    /// True when one of `reads` asks, `ask` given the number of the ask from 1, was answered: for an answer
    /// of several frames with no records to judge.
    public static func untilAnswered(_ ask: (Int) -> Bool) -> Bool {
        for number in 1...reads where ask(number) { return true }
        return false
    }
}

/// How the pump answered a control command. `none`: the command went, or may have gone, and no answer came:
/// the pump may have taken it. `notSent`: it surely did not leave the phone.
public enum ApexAnswer: Equatable {
    case accepted, refused, none, notSent
}

/// Tells the answer to the exchange in front of us from a late one. Answers carry no identity, but
/// the pump never answers one request twice: a second frame matching a single-answer exchange that
/// already has its answer is not ours. Bursts, many frames to one request, are exempt.
public final class ApexAnswerGate {

    private let lock = NSLock()
    /// True while the armed exchange expects exactly one frame as its answer.
    private var singleAnswer = false
    /// True once that one answer has arrived.
    private var answered = false

    public init() {}

    /// A new exchange is waiting. `singleAnswer` is false for the burst reads, which are exempt.
    public func armed(singleAnswer: Bool) {
        lock.lock()
        defer { lock.unlock() }
        self.singleAnswer = singleAnswer
        answered = false
    }

    /// The exchange is over, one way or the other, or a new link came up: nothing is owed any more.
    public func reset() {
        lock.lock()
        defer { lock.unlock() }
        singleAnswer = false
        answered = false
    }

    /// True when a frame that matches the armed exchange is a second answer to it.
    ///
    /// - Parameter matches: whether the exchange's own matcher accepted the frame
    public func isSecondAnswer(matches: Bool) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return singleAnswer && answered && matches
    }

    /// The armed exchange has its answer.
    public func answerAccepted() {
        lock.lock()
        defer { lock.unlock() }
        answered = true
    }
}

/// The arithmetic of when a request may go: the pump's heartbeat, its clock, and the first moments of a link.
public enum ExchangeTiming {

    /// How far behind the phone the pump's clock is, milliseconds, by a heartbeat heard at `heardAtMs`:
    /// the heartbeat comes on second 0 of the pump's clock, `ApexConst.heartbeatLatencyMs` before it
    /// is heard. Negative when the pump's clock is ahead. Within half a minute either way.
    public static func clockErrorOf(heardAtMs: Int) -> Int {
        let intoMinute = floorMod(heardAtMs - ApexConst.heartbeatLatencyMs, 60_000)
        return intoMinute < 30_000 ? intoMinute : intoMinute - 60_000
    }

    /// Until when a request now must wait for the heartbeat, or nil when it is not near. The pump
    /// beats on its own clock, one period after another to within a second a day: the next one is
    /// due a whole number of periods after `lastMs`, and one that did not come keeps the beat.
    ///
    /// - Parameters:
    ///   - lastMs: when the last heartbeat came, 0 when none came since the link or the clock write
    ///   - periodMs: the period of the heartbeat last set on the pump
    public static func heartbeatClearUntil(lastMs: Int, nowMs: Int, periodMs: Int) -> Int? {
        if lastMs == 0 { return nil }
        var dueMs = lastMs + periodMs
        while dueMs + ApexConst.heartbeatClearAfterMs < nowMs { dueMs += periodMs }
        return nowMs < dueMs - ApexConst.heartbeatClearBeforeMs ? nil : dueMs + ApexConst.heartbeatClearAfterMs
    }

    /// How much of the settle window is still owed, milliseconds, never more than the window itself
    /// (a corrected phone clock can put the link's start in the future). Apart from the sleep so a
    /// test can check it.
    ///
    /// - Parameter linkUpAtMs: when the link came up, 0 when there is none
    public static func settleDelayMs(linkUpAtMs: Int, now: Int) -> Int {
        if linkUpAtMs == 0 { return 0 }
        return min(max(ApexConst.firstRequestSettleMs - (now - linkUpAtMs), 0), ApexConst.firstRequestSettleMs)
    }
}
