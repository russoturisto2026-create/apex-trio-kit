/// A bolus, from the command to the pump's last word on it: sent, followed by its progress
/// frames, stopped on the user's say-so, and given up on when the link to the pump is lost.
public final class ApexBolusDelivery {

    private let log: ApexLog
    private let time: ApexTime
    private let exchange: ApexExchange

    public init(_ log: ApexLog, _ time: ApexTime, _ exchange: ApexExchange) {
        self.log = log
        self.time = time
        self.exchange = exchange
    }

    /// What the pump has reported delivered of the running bolus, U.
    @Atomic private var bolusDelivered = 0.0
    /// Set once the pump reports the running bolus as finished.
    @Atomic private var bolusFinished = false
    @Atomic private var inProgress = false
    /// The pump accepted the user's cancel: only that ends the watch over the bolus, and only then is a
    /// shortfall what was wanted. A cancel the pump did not answer leaves the bolus watched; what it
    /// delivered comes from its record, and a shortfall is told.
    @Atomic private var bolusCancelAccepted = false
    /// The user asked to stop the running bolus, whether the pump accepted it or not.
    @Atomic private var bolusCancelPressed = false
    /// Progress frames of the running bolus so far: the pump's word that it took the command, when it gave no other.
    @Atomic private var progressFrames = 0
    /// The pump's heartbeat that came while the bolus runs, phone clock; 0 when none waits.
    @Atomic private var heartbeatAtMs = 0

    /// True between asking for a bolus and learning what became of it.
    public var bolusInProgress: Bool { inProgress }

    /// The pump's heartbeat came at `atMs`. While our bolus runs there is no reconciliation: true then,
    /// and the heartbeat is noted for the caller of `bolus`, which answers it once the bolus is settled.
    /// False when no bolus of ours runs, or it is over (its completion frame or its accepted cancel came):
    /// the heartbeat is then answered as usual, in its turn behind the bolus command.
    public func heartbeatCame(atMs: Int) -> Bool {
        if !inProgress || bolusFinished || bolusCancelAccepted { return false }
        heartbeatAtMs = atMs
        return true
    }

    /// The heartbeat noted while the command was sent and the bolus never started (refused, or not taken):
    /// `bolus` returned before handing it on. Taken once; nil when none waits.
    public func takeNotedHeartbeat() -> Int? {
        let noted = heartbeatAtMs
        if noted == 0 { return nil }
        heartbeatAtMs = 0
        return noted
    }

    /// Deliver a bolus and follow it to the end. `onAccepted` is called the moment the pump accepts it,
    /// before anything can have been delivered: from then on the app counts the bolus whatever fails
    /// after. A pump that answers the command with silence may have taken it all the same: its
    /// progress frames, which follow the acceptance within a second or two, say so, and then the
    /// bolus is followed as an accepted one. With no such frame nobody knows: `onAccepted` is called
    /// with `uncertain` true, so that the app counts the bolus, and it is followed no more. What is
    /// reported is what the pump last said; the pump's record is read by the caller. A heartbeat that comes meanwhile is handed to `onHeartbeat`, which
    /// only notes it: nothing is read of the pump while the bolus runs.
    ///
    /// "A bolus runs" is a state of the whole driver: nothing is asked of the pump in it, neither a
    /// reconciliation nor a journal. Four things end it: the completion frame, the accepted cancel, the
    /// lost link, or the time the bolus takes by its ordered dose, `durationMs` from the acceptance (see
    /// `BolusTiming`), and `BolusTiming.afterEndMs` more, when its frames were lost on the way. After a
    /// lost link the pump goes on: what it delivered comes from its record at the next reconciliation.
    public func bolus(
        units: Double,
        durationMs: Int,
        onAccepted: (_ atMs: Int, _ uncertain: Bool) -> Void,
        onProgress: (Double) -> Void,
        onHeartbeat: (Int) -> Void
    ) -> ApexBolusOutcome {
        bolusDelivered = 0.0
        bolusFinished = false
        bolusCancelAccepted = false
        bolusCancelPressed = false
        progressFrames = 0
        heartbeatAtMs = 0
        let payload = ApexPayload.bolus(units)
        inProgress = true
        defer { inProgress = false }

        let answer = exchange.sendControlAndWait(ApexProtocol.ControlOpcode.bolus, payload: payload)
        if answer == .refused { return .refused }
        if answer == .notSent { return .notSent }
        let acceptedAtMs = time.nowMs()
        // The time to a first progress frame is counted from the pump's acceptance.
        let acceptedAt = time.uptimeMs()
        let overBy = acceptedAt + durationMs + BolusTiming.afterEndMs
        if answer == .none {
            let until = acceptedAt + Self.firstProgressWaitMs
            while progressFrames == 0 && !bolusFinished && exchange.linked && time.uptimeMs() < until { time.sleep(ms: Self.bolusPollMs) }
            if progressFrames == 0 && !bolusFinished {
                log.warn("Apex: the pump did not answer the bolus command of \(units) U and shows no progress: it may deliver it, the reconciliation will tell")
                onAccepted(acceptedAtMs, true)
                return .uncertain(seen())
            }
            log.warn("Apex: the pump did not answer the bolus command but delivers: its progress frames came")
        }
        onAccepted(acceptedAtMs, false)
        var lastReported = -1.0
        while !bolusFinished && !bolusCancelAccepted {
            let delivered = bolusDelivered
            if delivered != lastReported {
                lastReported = delivered
                onProgress(delivered)
            }
            let heartbeat = heartbeatAtMs
            if heartbeat != 0 {
                heartbeatAtMs = 0
                onHeartbeat(heartbeat)
                continue
            }
            if !exchange.linked {
                log.warn("Apex: the link was lost during the bolus of \(units) U, it is left to the record")
                break
            }
            // No completion frame and no cancel: the bolus is over by its ordered dose, and its record written.
            if time.uptimeMs() >= overBy {
                log.warn("Apex: the bolus of \(units) U is over by its time, its completion frame did not come")
                break
            }
            time.sleep(ms: Self.bolusPollMs)
        }
        // The completion frame carries a little more than the last progress frame: reported once more.
        if bolusDelivered != lastReported { onProgress(bolusDelivered) }
        // A heartbeat noted just before the end, which the loop above did not get to: served here, before the record.
        let late = heartbeatAtMs
        if late != 0 {
            heartbeatAtMs = 0
            onHeartbeat(late)
        }
        return .delivered(seen())
    }

    /// What the pump showed of the bolus so far.
    private func seen() -> ApexBolusOutcome.Delivered {
        ApexBolusOutcome.Delivered(
            reportedUnits: bolusDelivered,
            cancelled: bolusCancelAccepted,
            completed: bolusFinished,
            frames: progressFrames,
            cancelPressed: bolusCancelPressed
        )
    }

    /// Stop the running bolus, keeping what it delivered. Sent only while a bolus runs: with none, the
    /// pump can write a record of its own. The watch ends only once the pump has accepted the cancel.
    public func stopBolus() {
        if !inProgress || bolusFinished || bolusCancelAccepted {
            log.warn("Apex: no bolus is running, or it is over: not sending a cancel")
            return
        }
        bolusCancelPressed = true
        let sent = exchange.sendControlAndWait(
            ApexProtocol.ControlOpcode.cancelBolus, payload: [0x00, 0x00], group: ApexProtocol.groupQuery
        ) == .accepted
        if sent {
            bolusCancelAccepted = true
        } else {
            // The bolus is still running as far as anyone knows, so do not pretend it was stopped.
            log.error("Apex: the pump did not accept the cancel, the bolus goes on being watched")
        }
    }

    /// A progress frame of the running bolus.
    public func onProgress(_ frame: ApexResponseFrame) {
        if !frame.has(2, 2) { return }
        if !inProgress {
            // Another client's bolus on the same pump.
            log.debug("Apex: bolus progress while no bolus of ours is running, ignored")
            return
        }
        let delivered = Double(frame.u16le(2)) * ApexProtocol.doseScale
        bolusDelivered = delivered
        progressFrames += 1
        exchange.noteUnaskedFrame()
        log.debug("Apex: bolus progress \(delivered) U")
    }

    /// The completion frame of the running bolus.
    public func onCompleted(_ frame: ApexResponseFrame) {
        if !inProgress {
            log.debug("Apex: bolus completion while no bolus of ours is running, ignored")
            return
        }
        if frame.has(2, 2) { bolusDelivered = Double(frame.u16le(2)) * ApexProtocol.doseScale }
        bolusFinished = true
        exchange.noteUnaskedFrame()
        log.debug("Apex: bolus finished at \(bolusDelivered) U")
    }

    /// How often the running bolus is looked at.
    private static let bolusPollMs = 500
    /// How long a command the pump did not answer waits for a first progress frame before it counts as uncertain.
    private static let firstProgressWaitMs = 5_000
}
