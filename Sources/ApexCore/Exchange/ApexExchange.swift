import Foundation

/// Whoever applies what the pump says: the frames of every answer, and the link going up.
public protocol ApexFrameSink: AnyObject {

    /// True while the pump is delivering something the sink follows, a bolus.
    var deliveryRunning: Bool { get }

    func onFrame(_ frame: ApexResponseFrame)

    func onLinkUp()
}

/// One request and its answer at a time over the pump's link.
///
/// Holds the exchange lock, waits for the answer or the burst of answers, tells a late or
/// foreign answer from the awaited one, drops a link that answers nothing, and hands every
/// frame that is not a heartbeat to `frameSink`.
///
/// The caller's queue is held while it waits: the pump works by request and answer only, and one
/// exchange runs at a time. The link brings its frames on its own queue, see `onDataReceived`.
public final class ApexExchange: ApexLinkListener {

    private let log: ApexLog
    private let preferences: ApexPreferences
    private let link: ApexLink
    private let trace: ApexTrace
    private let time: ApexTime

    public weak var frameSink: ApexFrameSink?

    /// Called when the pump's heartbeat frame came, on the Bluetooth queue. Set once, by the driver.
    @Atomic public var onHeartbeat: (() -> Void)?

    /// Called when a new link is up and the sink knows it, on the Bluetooth queue. Set once, by the driver.
    @Atomic public var onLinkReady: (() -> Void)?

    public init(_ log: ApexLog, _ preferences: ApexPreferences, _ link: ApexLink, _ trace: ApexTrace, _ notifier: ApexNotifier, _ time: ApexTime) {
        self.log = log
        self.preferences = preferences
        self.link = link
        self.trace = trace
        self.time = time
        pumpDown = PumpDown(log, trace, dropLink: { [weak link] in link?.drop($0) }, tellUser: { [weak notifier] down in
            if down {
                notifier?.post(.pumpNoAnswer, detail: "the pump gives no usable answer", urgent: true)
            } else {
                notifier?.dismiss(.pumpNoAnswer)
            }
        })
        link.listener = self
    }

    /// True while the link to the pump is up.
    public var linked: Bool { link.isConnected }

    /// True while an exchange holds the link or a bolus is being delivered: the pump takes no other
    /// command then. Both clear on every way out, so the command queue cannot spin on a stuck flag.
    public var isBusy: Bool { exchangeRunning || frameSink?.deliveryRunning == true }

    private let parser = ApexResponseParser()

    /// Guards everything from here to `linkLost`: set by the exchange, read on the Bluetooth queue.
    private let waitLock = NSRecursiveLock()
    private var pendingMatch: ((ApexResponseFrame) -> Bool)?
    private var pendingLatch: DispatchSemaphore?
    /// The frame that answered the exchange in progress, handed from the Bluetooth queue to the waiter.
    private var pendingAnswer: ApexResponseFrame?
    /// Recognises the frames of the burst being waited for.
    private var pendingBurst: ((ApexResponseFrame) -> Bool)?
    /// The frames of the burst being read.
    private var burstCollected: [ApexResponseFrame] = []
    private var burstFrames = 0
    private var burstLastFrameAt = 0
    /// The connection a foreign answer was last reported for: said once, then counted.
    private var foreignReportedFor = -1

    /// Whether the heartbeat came over the answer of the exchange that waits: the acknowledgement it hid
    /// is taken as given, see `HeartbeatOverAnswer`.
    @Atomic private var heartbeatOverAnswer = false

    /// Set when a frame failed its CRC while a single answer was waited for: the answer came and
    /// came broken, as two answers spliced into one frame do. The wait ends at once and the request
    /// goes again, see `runExchange`; a silence is another thing and is not retried.
    @Atomic private var answerBroken = false

    /// Tells this exchange's answer from a late one, see `ApexAnswerGate`.
    private let answerGate = ApexAnswerGate()

    /// Set when the link dropped during a wait, so the wait fails rather than passes.
    @Atomic private var linkLost = false

    /// One exchange at a time, from the request until its answer: a second write while one is unanswered is refused.
    private let exchangeLock = NSRecursiveLock()
    @Atomic private var exchangeRunning = false

    /// The pump taken as not working: no request goes to it until it comes back.
    private let pumpDown: PumpDown

    /// When the pump's last answer frame came, by the clock that only goes forward; the next request
    /// keeps `ApexConst.requestGapMs` from it. An exchange that got no answer counts from its end.
    @Atomic private var lastAnswerFrameMs = 0

    /// When the pump's last heartbeat came, by the clock that only goes forward; 0 until seen, or after
    /// the clock moved. See `keepClearOfHeartbeat`.
    @Atomic private var lastHeartbeatMs = 0

    /// The period of the heartbeat last set on the pump, milliseconds: the next heartbeat is waited for on it.
    @Atomic public var heartbeatPeriodMs = ApexConst.heartbeatPeriodDefault * 60_000

    @Atomic private var clockError: Int?

    /// How far behind the phone the pump's clock is, by its last heartbeat, see `ExchangeTiming.clockErrorOf`;
    /// nil until one came after the last clock write.
    public var clockErrorMs: Int? { clockError }

    /// One request and its answer; a failure leaves nothing behind for the next exchange.
    public func exchange(
        _ what: String,
        match: @escaping (ApexResponseFrame) -> Bool,
        burstOf: ((ApexResponseFrame) -> Bool)? = nil,
        burstFrameCap: Int = 0,
        sender: () -> ApexWrite
    ) -> Bool {
        runExchange(what, match: match, burstOf: burstOf, burstFrameCap: burstFrameCap, sender: sender).answered
    }

    /// One request answered by a burst: the frames `burstOf` recognised, in arrival order, or nil when it failed.
    public func exchangeForBurst(
        _ what: String,
        burstOf: @escaping (ApexResponseFrame) -> Bool,
        burstFrameCap: Int = 0,
        silenceDropsLink: Bool = true,
        sender: () -> ApexWrite
    ) -> [ApexResponseFrame]? {
        let done = runExchange(
            what, match: { burstOf($0) && $0.isLastRecord }, burstOf: burstOf, burstFrameCap: burstFrameCap,
            silenceDropsLink: silenceDropsLink, sender: sender
        )
        return done.answered ? done.frames : nil
    }

    /// Whether the exchange was answered, and by which frame when a single one answered it.
    /// `sent` false: the request surely did not leave the phone.
    private struct Exchanged {
        let answered: Bool
        let answer: ApexResponseFrame?
        var frames: [ApexResponseFrame] = []
        var sent = true
    }

    /// One request until it is answered. The Bluetooth module of the pump now and then swallows an
    /// answer, so a read is asked again when the pump is silent, when the answer fails its CRC, and
    /// when `valid` refuses the frame that came, see `askAgain` and `ReadAgain`. A command is never
    /// sent twice: a second send would be a second order.
    ///
    /// - Parameters:
    ///   - read: true for a read of one object; bursts are read again by their callers, see `ReadAgain.journal`
    ///   - valid: whether the single frame that answered a read can be used
    ///   - silenceDropsLink: false for a read the pump may leave unanswered at the link setup (the version):
    ///     its silence is not counted toward giving up the link, see `PumpDown.noteReachability`
    private func runExchange(
        _ what: String,
        match: @escaping (ApexResponseFrame) -> Bool,
        burstOf: ((ApexResponseFrame) -> Bool)?,
        burstFrameCap: Int,
        read: Bool = false,
        valid: (ApexResponseFrame) -> Bool = { _ in true },
        silenceDropsLink: Bool = true,
        sender: () -> ApexWrite
    ) -> Exchanged {
        let queuedAt = trace.now()
        exchangeLock.lock()
        exchangeRunning = true
        let startedAt = trace.now()
        defer {
            exchangeRunning = false
            exchangeLock.unlock()
        }
        if pumpDown.down {
            log.warn("Apex: \(what) not sent: the pump is taken as not working until its heartbeat or a new link")
            finished(what, ok: false, outcome: "pump_down", queuedAt: queuedAt, startedAt: startedAt)
            return Exchanged(answered: false, answer: nil, sent: false)
        }
        // A link held from before the password was taken out of the app is no link to work on.
        if !link.checkPassword() {
            link.drop("no password")
            finished(what, ok: false, outcome: "no_password", queuedAt: queuedAt, startedAt: startedAt)
            return Exchanged(answered: false, answer: nil, sent: false)
        }
        settleAfterConnecting()
        keepRequestsApart()
        keepClearOfHeartbeat()
        var asked = 0
        while true {
            asked += 1
            let latch = arm(match, burst: burstOf)
            let written = sender()
            if written != .done {
                log.error("Apex: could not send \(what)")
                abort()
                pumpDown.noteReachability(reached: false, why: "not_sent")
                finished(what, ok: false, outcome: "not_sent", queuedAt: queuedAt, startedAt: startedAt)
                return Exchanged(answered: false, answer: nil, sent: written != .notSent)
            }
            let answered = burstOf == nil ? awaitAnswer(latch, what) : awaitBurst(latch, what, burstFrameCap: burstFrameCap)
            waitLock.lock()
            let answer = pendingAnswer
            waitLock.unlock()
            let outcome: Ask
            if linkLost {
                outcome = .linkLost
            } else if answered && answer == nil && burstOf == nil {
                // A command acknowledged under the heartbeat has no frame: it is answered all the same.
                // A read whose answer the heartbeat lay over has none: it is a swallowed answer, asked again.
                outcome = read ? .underHeartbeat : .answered
            } else if answered && (burstOf != nil || answer.map(valid) == true) {
                outcome = .answered
            } else if answered {
                outcome = .unsound
            } else if answerBroken {
                outcome = .broken
            } else {
                outcome = .silent
            }
            if outcome == .answered {
                pumpDown.noteReachability(reached: true, why: outcome.word)
                finished(what, ok: true, outcome: outcome.word, queuedAt: queuedAt, startedAt: startedAt)
                waitLock.lock()
                let frames = burstCollected
                waitLock.unlock()
                return Exchanged(answered: true, answer: answer, frames: frames)
            }
            var dropped = false
            if let usable = Self.usableAnswer(outcome, silenceDropsLink: silenceDropsLink) {
                dropped = pumpDown.noteReachability(reached: usable, why: outcome.word)
            }
            if dropped || !Self.askAgain(outcome, asked: asked, read: read) {
                abort()
                finished(what, ok: false, outcome: outcome.word, queuedAt: queuedAt, startedAt: startedAt)
                return Exchanged(answered: false, answer: nil)
            }
            let seen = outcome == .unsound ? " (\(answer.map { ApexFrame.hex($0.raw) } ?? "nothing"))" : ""
            log.warn("Apex: \(outcome.text) \(what)\(seen); asked again, \(asked + 1) of \(ReadRule.reads)")
            trace.event(.exch, "asked_again", ["what": what, "why": outcome.word])
            abort()
            keepRequestsApart()
            keepClearOfHeartbeat()
        }
    }

    /// How one ask of an exchange ended: `word` for the trace, `text` for the log line of the next ask.
    enum Ask: Equatable {

        case answered, silent, broken, unsound, underHeartbeat, linkLost

        var word: String {
            switch self {
            case .answered: return "ok"
            case .silent: return "no_answer"
            case .broken: return "broken_answer"
            case .unsound: return "unsound_answer"
            case .underHeartbeat: return "answer_under_heartbeat"
            case .linkLost: return "link_lost"
            }
        }

        var text: String {
            switch self {
            case .answered: return "an answer to"
            case .silent: return "no answer to"
            case .broken: return "the answer failed its CRC, to"
            case .unsound: return "the answer could not be read, to"
            case .underHeartbeat: return "the heartbeat lay over the answer to"
            case .linkLost: return "the link was lost, waiting for"
            }
        }
    }

    /// Trace one finished exchange: `waitMs` it waited behind another, `ms` the pump took.
    private func finished(_ what: String, ok: Bool, outcome: String, queuedAt: Int, startedAt: Int) {
        if !ok { lastAnswerFrameMs = time.uptimeMs() }
        trace.countExchange(ok: ok)
        trace.event(.exch, "done", [
            "what": what, "ok": ok, "outcome": outcome, "waitMs": startedAt - queuedAt, "ms": trace.since(startedAt)
        ])
    }

    /// Three reads in a row brought nothing, `why`: the pump is taken as not working, see `PumpDown`.
    public func pumpNotWorking(_ why: String) {
        pumpDown.notWorking(why)
    }

    /// A heartbeat reconciled in full: the notice that the pump gives no usable answer goes, see `PumpDown`.
    public func pumpReconciled() {
        pumpDown.onReconciled()
    }

    /// Drop anything left over from a failed exchange.
    private func abort() {
        disarm()
        parser.reset()
    }

    public func sendRead(_ opcode: UInt8) -> ApexWrite {
        send(group: ApexProtocol.groupControl, mode: ApexProtocol.modeHistory, opcode: opcode, parameter: ApexFrame.noParameter)
    }

    /// A read of one object, asked again while the pump is silent, the answer fails its CRC, or
    /// `valid` refuses it, see `runExchange`.
    /// `silenceDropsLink` false for a read the pump may leave unanswered.
    ///
    /// - Returns: the frame `valid` took; nil when none did by the last ask: an answer that cannot be
    ///   read is not handed on as if it were one
    public func sendAndWait(
        _ opcode: UInt8,
        valid: (ApexResponseFrame) -> Bool = { _ in true },
        silenceDropsLink: Bool = true,
        match: @escaping (ApexResponseFrame) -> Bool
    ) -> ApexResponseFrame? {
        runExchange(
            "read \(hexByte(opcode))", match: match, burstOf: nil, burstFrameCap: 0, read: true, valid: valid,
            silenceDropsLink: silenceDropsLink, sender: { sendRead(opcode) }
        ).answer
    }

    /// Send a control command and wait for the pump to accept or refuse it.
    public func sendControlAndWait(_ opcode: UInt8, payload: [UInt8], group: UInt8 = ApexProtocol.groupControl) -> ApexAnswer {
        sendControlAndWait(opcode, group: group, makePayload: { payload })
    }

    /// A control command whose payload is made the moment the request goes, after any wait for the pump.
    public func sendControlAndWait(_ opcode: UInt8, group: UInt8 = ApexProtocol.groupControl, makePayload: () -> [UInt8]) -> ApexAnswer {
        let exchanged = runExchange(
            "control \(hexByte(opcode))",
            match: {
                $0.frameId == ApexProtocol.modeControl &&
                    ($0.objectType == ApexProtocol.ObjectType.ack || $0.objectType == ApexProtocol.ObjectType.rejected)
            },
            burstOf: nil, burstFrameCap: 0,
            sender: {
                send(group: group, mode: ApexProtocol.modeControl, opcode: opcode, parameter: ApexFrame.noParameter, payload: makePayload())
            }
        )
        if !exchanged.sent { return .notSent }
        guard let answer = exchanged.answer else {
            if !heartbeatOverAnswer { return .none }
            log.info("Apex: command \(hexByte(opcode)) acknowledged under the heartbeat")
            trace.event(.exch, "ack_under_heartbeat", ["opcode": hexByte(opcode)])
            return .accepted
        }
        if answer.objectType == ApexProtocol.ObjectType.rejected {
            log.error("Apex: pump refused command \(hexByte(opcode))")
            trace.event(.exch, "refused", ["opcode": hexByte(opcode)])
            return .refused
        }
        return .accepted
    }

    public func send(group: UInt8, mode: UInt8, opcode: UInt8, parameter: UInt8, payload: [UInt8] = []) -> ApexWrite {
        do {
            let identity = try ApexFrame.identityOf(preferences.serialNumber)
            let request = try ApexFrame.buildRequest(
                group: group, mode: mode, opcode: opcode, identity: identity, parameter: parameter, payload: payload
            )
            trace.countOut(request.count)
            return link.write(request)
        } catch {
            log.error("Apex: cannot build request, \(error)")
            return .notSent
        }
    }

    private func arm(_ match: @escaping (ApexResponseFrame) -> Bool, burst: ((ApexResponseFrame) -> Bool)?) -> DispatchSemaphore {
        let latch = DispatchSemaphore(value: 0)
        waitLock.lock()
        pendingMatch = match
        pendingLatch = latch
        pendingAnswer = nil
        heartbeatOverAnswer = false
        answerBroken = false
        pendingBurst = burst
        burstFrames = 0
        burstCollected.removeAll()
        burstLastFrameAt = 0
        linkLost = false
        answerGate.armed(singleAnswer: burst == nil)
        waitLock.unlock()
        return latch
    }

    private func disarm() {
        waitLock.lock()
        pendingMatch = nil
        pendingLatch = nil
        pendingBurst = nil
        answerGate.reset()
        waitLock.unlock()
    }

    private func awaitAnswer(_ latch: DispatchSemaphore, _ what: String) -> Bool {
        let released = latch.wait(timeout: .now() + .milliseconds(ApexConst.commandTimeoutMs)) == .success
        disarm()
        // A dropped link releases the wait as well, and that is a failure, not an answer.
        if released && linkLost {
            log.error("Apex: link lost while waiting for \(what)")
            return false
        }
        // So does an answer that failed its CRC: the caller asks again.
        if released && answerBroken { return false }
        if !released { log.error("Apex: no answer to \(what)") }
        return released
    }

    /// Whether a burst is complete by its frame count: only an answer of known size, `cap` above 0.
    /// `>=`, so that a frame past the cap cannot leave the wait open.
    static func burstCompleteByCount(frames: Int, cap: Int) -> Bool {
        cap > 0 && frames >= cap
    }

    /// Wait for an answer that comes as a burst, one frame per record, then for the line to go quiet
    /// before anyone speaks: the record count cannot say how many frames come, and the stack refuses a
    /// write while it is still delivering notifications.
    private func awaitBurst(_ latch: DispatchSemaphore, _ what: String, burstFrameCap: Int) -> Bool {
        // On the clock that only goes forward: a phone clock corrected meanwhile must not end or stretch the wait.
        let deadline = time.uptimeMs() + ApexConst.commandTimeoutMs
        var matched = false
        while time.uptimeMs() < deadline {
            if !matched && latch.wait(timeout: .now() + .milliseconds(Self.burstPollMs)) == .success {
                matched = true
            } else if matched {
                time.sleep(ms: Self.burstPollMs)
            }
            // A dropped link releases the wait as well, and that is a failure, not an answer.
            if matched && linkLost {
                disarm()
                log.error("Apex: link lost while waiting for \(what)")
                return false
            }
            // An answer that stops at its cap carries no last-record flag: reaching the cap is the flag.
            if !matched {
                waitLock.lock()
                let frames = burstFrames
                waitLock.unlock()
                if Self.burstCompleteByCount(frames: frames, cap: burstFrameCap) {
                    matched = true
                    trace.event(.exch, "burst_capped", ["what": what, "frames": frames])
                }
            }
            let silence = matched ? Self.burstSettleMs : Self.burstIdleMs
            waitLock.lock()
            let quiet = burstFrames > 0 && time.uptimeMs() - burstLastFrameAt >= silence
            waitLock.unlock()
            if quiet {
                disarm()
                return true
            }
        }
        disarm()
        // A burst that matched and never fell quiet is answered all the same.
        if matched { return true }
        log.error("Apex: no answer to \(what)")
        return false
    }

    /// A frame the pump sent unasked, bolus progress or completion, counts for the spacing of the next request like an answer.
    public func noteUnaskedFrame() {
        lastAnswerFrameMs = time.uptimeMs()
    }

    /// Wait out the gap since the pump's last answer frame, see `ApexConst.requestGapMs`.
    private func keepRequestsApart() {
        let wait = lastAnswerFrameMs + ApexConst.requestGapMs - time.uptimeMs()
        if wait > 0 { time.sleep(ms: wait) }
    }

    /// The pump's heartbeat is the one frame we do not ask for, and it comes on its own beat, whatever
    /// runs. A request it meets may lose its answer, or the heartbeat itself is lost. So no request
    /// starts in the window around the next heartbeat: it waits until the heartbeat came, or the window
    /// is over. The heartbeat keeps the pump's clock: a write of the clock moves it, see `forgetHeartbeat`.
    private func keepClearOfHeartbeat() {
        let last = lastHeartbeatMs
        let now = time.uptimeMs()
        guard let untilMs = ExchangeTiming.heartbeatClearUntil(lastMs: last, nowMs: now, periodMs: heartbeatPeriodMs) else { return }
        trace.event(.exch, "heartbeat_wait", ["ms": untilMs - now])
        while lastHeartbeatMs == last && time.uptimeMs() < untilMs { time.sleep(ms: Self.heartbeatPollMs) }
    }

    /// The pump's clock was written: its heartbeat moves with it, and the next one is waited for anew.
    public func forgetHeartbeat() {
        lastHeartbeatMs = 0
        clockError = nil
    }

    /// Hold the first request of a link back until the pump listens, see `ApexConst.firstRequestSettleMs`;
    /// owed only by whoever talks first.
    private func settleAfterConnecting() {
        let owed = ExchangeTiming.settleDelayMs(linkUpAtMs: link.linkUpAtMs, now: time.nowMs())
        if owed <= 0 { return }
        log.debug("Apex: the link is \(owed)ms too young to be asked anything, waiting")
        trace.event(.exch, "settle", ["ms": owed])
        time.sleep(ms: owed)
    }

    public func onLinkDown() {
        parser.reset()
        // Release whatever waits, marked as a lost link rather than an answer.
        waitLock.lock()
        linkLost = true
        pendingLatch?.signal()
        waitLock.unlock()
        disarm()
    }

    public func onDataReceived(_ chunk: [UInt8]) {
        trace.countIn(chunk.count)
        let corruptBefore = parser.crcErrors
        let insideBefore = parser.heartbeatsInside
        for frame in parser.feed(chunk) {
            if let late = lateAnswer(frame) {
                log.warn("Apex: frame \(hexByte(frame.frameId)) object \(hexByte(frame.objectType)) is not this exchange's answer (\(late)), discarded")
                trace.event(.ble, "late_answer", ["frame": hexByte(frame.frameId), "object": hexByte(frame.objectType), "why": late])
                // Discarded but still counted: a stale answer nothing asked for is another client's.
                waitLock.lock()
                if pendingMatch == nil { noteIfForeign(frame) }
                waitLock.unlock()
                continue
            }
            if frame.frameId == ApexProtocol.modeHeartbeat && frame.raw.count == ApexProtocol.heartbeatFrameSize {
                // The heartbeat answers nothing; it is told by its size and noted as the pump being there.
                lastHeartbeatMs = time.uptimeMs()
                pumpDown.onHeartbeat()
                clockError = ExchangeTiming.clockErrorOf(heardAtMs: time.nowMs())
                link.noteHeartbeat()
                trace.event(.ble, "heartbeat", ["period": frame.objectType.map { Int($0) }])
                onHeartbeat?()
            } else {
                frameSink?.onFrame(frame)
            }
            waitLock.lock()
            if pendingBurst?(frame) == true {
                burstFrames += 1
                burstCollected.append(frame)
                burstLastFrameAt = time.uptimeMs()
                lastAnswerFrameMs = burstLastFrameAt
            }
            if pendingMatch?(frame) == true {
                lastAnswerFrameMs = time.uptimeMs()
                answerGate.answerAccepted()
                pendingAnswer = frame
                pendingLatch?.signal()
            } else if pendingMatch == nil {
                noteIfForeign(frame)
            }
            waitLock.unlock()
        }
        if parser.heartbeatsInside > insideBefore {
            log.info("Apex: the heartbeat came inside another frame and was taken out; the frame it lay over is lost")
            trace.event(.ble, "heartbeat_inside")
            // The frame it lay over is the acknowledgement of the command that waits: the pump carries the command out.
            waitLock.lock()
            if pendingMatch != nil && pendingBurst == nil && pendingAnswer == nil {
                heartbeatOverAnswer = true
                lastAnswerFrameMs = time.uptimeMs()
                answerGate.answerAccepted()
                pendingLatch?.signal()
            }
            waitLock.unlock()
        }
        // A frame that failed its CRC is an answer somebody waits for: the single answer waited for ends its wait, to be asked for again.
        if parser.crcErrors > corruptBefore {
            log.error("Apex: \(parser.crcErrors - corruptBefore) frame(s) failed their CRC and were dropped, \(parser.crcErrors) since this connection began")
            waitLock.lock()
            if pendingMatch != nil && pendingBurst == nil && pendingAnswer == nil {
                answerBroken = true
                lastAnswerFrameMs = time.uptimeMs()
                pendingLatch?.signal()
            }
            waitLock.unlock()
        }
    }

    /// Count an answer nothing was waiting for: another client on the same pump. Answers carry no
    /// identity, so this counts rather than filters. Bolus progress frames come unasked and do not count.
    /// Called with `waitLock` held.
    private func noteIfForeign(_ frame: ApexResponseFrame) {
        let isReply: Bool
        switch frame.frameId {
        case ApexProtocol.modeHistory: isReply = true
        case ApexProtocol.modeControl:
            isReply = frame.objectType == ApexProtocol.ObjectType.ack || frame.objectType == ApexProtocol.ObjectType.rejected
        default: isReply = false
        }
        if !isReply { return }
        trace.countForeign()
        // Detailed once per connection, then only counted.
        if foreignReportedFor != trace.sessionId {
            foreignReportedFor = trace.sessionId
            log.warn("Apex: an answer arrived that nothing asked for, frame \(hexByte(frame.frameId)) object \(hexByte(frame.objectType)) - another client is on this link")
            trace.event(.ble, "foreign_answer", ["frame": hexByte(frame.frameId), "object": hexByte(frame.objectType)])
        }
    }

    /// Why this frame is not the answer to the exchange in front of us, or nil when it may be; a frame refused here is not applied.
    private func lateAnswer(_ frame: ApexResponseFrame) -> String? {
        // Asks the matcher again what onDataReceived will ask it: every matcher is a pure predicate of the frame.
        waitLock.lock()
        let second = answerGate.isSecondAnswer(matches: pendingMatch?(frame) == true)
        waitLock.unlock()
        return second ? "second answer to one request" : nil
    }

    public func onLinkUp() {
        pumpDown.onLinkUp()
        parser.reset()
        // Nothing owed on the last link is owed on this one.
        answerGate.reset()
        frameSink?.onLinkUp()
        onLinkReady?()
    }

    /// How an ask that did not end answered counts toward taking the pump as not working, see `PumpDown`:
    /// true when it still shows the pump is there (the heartbeat lay over the answer), false when nothing
    /// usable came (no answer, or an answer that cannot be read), nil when it does not count: the link was
    /// lost, or `silenceDropsLink` is false, a read the pump may leave unanswered.
    static func usableAnswer(_ outcome: Ask, silenceDropsLink: Bool) -> Bool? {
        if outcome == .linkLost { return nil }
        if outcome == .underHeartbeat { return true }
        if !silenceDropsLink { return nil }
        return false
    }

    /// Whether a request is asked again after `asked` asks ended with `outcome`, by the one rule of
    /// reading again, see `ReadRule`: only a `read` that brought nothing sound. A command is never
    /// sent twice, not even when its answer came broken: the pump may have carried it out.
    static func askAgain(_ outcome: Ask, asked: Int, read: Bool) -> Bool {
        let fault = outcome == .silent || outcome == .broken || outcome == .unsound || outcome == .underHeartbeat
        return read && ReadRule.asksAgain(fault: fault, asked: asked)
    }

    /// How often a request held for the heartbeat looks whether it came.
    private static let heartbeatPollMs = 50
    /// How often to look at a burst that is still arriving, milliseconds.
    private static let burstPollMs = 100
    /// How long a burst may be quiet before it is finished, well clear of the gaps inside one.
    private static let burstIdleMs = 500
    /// How long the line stays quiet after a complete burst, so the stack has finished with its notifications before the next write.
    private static let burstSettleMs = 200
}
