import Foundation

/// Stop or start delivery, and prove it from Status V1. A command is sent once: the pump's
/// acknowledgement is not enough, the state after it is what counts. The host app calls this
/// only for a person's stop or start; the loop never calls it.
public final class ApexDeliveryCommand {

    public enum Action: Equatable {
        case suspend, resume
    }

    public struct Outcome: Equatable {
        public let failure: ApexMessage?
        /// The confirmed suspended state; nil when the initial status could not be read.
        public let suspended: Bool?
        public let enacted: Bool

        public init(failure: ApexMessage?, suspended: Bool?, enacted: Bool) {
            self.failure = failure
            self.suspended = suspended
            self.enacted = enacted
        }
    }

    private let log: ApexLog
    private let time: ApexTime
    private let trace: ApexTrace
    private let readStatus: () -> ApexPumpState.StatusCard?
    private let unsupported: () -> Bool
    private let cancelTemporaryBasal: (String) -> TbrCommand.Outcome
    private let sendDelivery: (Bool) -> ApexAnswer

    public init(
        _ log: ApexLog,
        _ time: ApexTime,
        _ trace: ApexTrace,
        readStatus: @escaping () -> ApexPumpState.StatusCard?,
        unsupported: @escaping () -> Bool,
        cancelTemporaryBasal: @escaping (String) -> TbrCommand.Outcome,
        sendDelivery: @escaping (Bool) -> ApexAnswer
    ) {
        self.log = log
        self.time = time
        self.trace = trace
        self.readStatus = readStatus
        self.unsupported = unsupported
        self.cancelTemporaryBasal = cancelTemporaryBasal
        self.sendDelivery = sendDelivery
    }

    public func suspend(_ serial: String) -> Outcome {
        guard let before = readStatus() else {
            return Outcome(failure: .notConnected, suspended: nil, enacted: false)
        }
        switch ApexDeliveryPlan.make(
            action: .suspend, status: before.status, unsupported: unsupported()
        ) {
        case .alreadyDone:
            log.info("Apex: delivery is already stopped")
            return Outcome(failure: nil, suspended: true, enacted: false)
        case let .refused(message):
            log.error("Apex: delivery stop refused: \(message.text)")
            return Outcome(failure: message, suspended: before.suspended, enacted: false)
        case .cancelTemporaryBasalThenStop:
            // A failed cancel is logged and the stop goes all the same: 0x21 stops all delivery;
            // the next reconciliation settles the temporary basal row from the status.
            let cancelled = cancelTemporaryBasal(serial)
            if let failure = cancelled.failure {
                log.warn("Apex: the temporary basal was not cancelled before the stop: \(failure.text); the stop goes all the same")
                trace.event(.state, "delivery_stop_tbr_not_cancelled", ["why": failure.text])
            }
            return stop(beforeSuspended: before.suspended)
        case .stop:
            return stop(beforeSuspended: before.suspended)
        case .start:
            return Outcome(failure: .deliveryNotConfirmed, suspended: before.suspended, enacted: false)
        }
    }

    public func resume(_ serial: String) -> Outcome {
        guard let before = readStatus() else {
            return Outcome(failure: .notConnected, suspended: nil, enacted: false)
        }
        switch ApexDeliveryPlan.make(
            action: .resume, status: before.status, unsupported: unsupported()
        ) {
        case .alreadyDone:
            log.info("Apex: delivery is already running")
            return Outcome(failure: nil, suspended: false, enacted: false)
        case let .refused(message):
            log.error("Apex: delivery start refused: \(message.text)")
            return Outcome(failure: message, suspended: before.suspended, enacted: false)
        case .start:
            return start(beforeSuspended: before.suspended)
        case .stop, .cancelTemporaryBasalThenStop:
            return Outcome(failure: .deliveryNotConfirmed, suspended: before.suspended, enacted: false)
        }
    }

    private func stop(beforeSuspended: Bool) -> Outcome {
        let sentAt = time.nowMs()
        let answer = sendDelivery(true)
        trace.event(.state, "delivery_stop_sent", ["answer": "\(answer)", "at": sentAt])
        if answer == .refused {
            return notDone(.refusedByPump, suspended: beforeSuspended, why: "the pump refused the stop")
        }
        guard let after = statusShows({ $0.suspended }) else {
            return notDone(
                .deliveryNotConfirmed, suspended: beforeSuspended,
                why: "the status does not show the pump stopped"
            )
        }
        if after.tbrActive {
            log.warn("Apex: the pump reports a temporary basal after the stop; the next reconciliation settles the row")
        }
        log.info("Apex: delivery stopped at \(sentAt)")
        return Outcome(failure: nil, suspended: true, enacted: true)
    }

    private func start(beforeSuspended: Bool) -> Outcome {
        let sentAt = time.nowMs()
        let answer = sendDelivery(false)
        trace.event(.state, "delivery_start_sent", ["answer": "\(answer)", "at": sentAt])
        if answer == .refused {
            return notDone(.refusedByPump, suspended: beforeSuspended, why: "the pump refused the start")
        }
        guard let after = statusShows({ !$0.suspended }) else {
            return notDone(
                .deliveryNotConfirmed, suspended: beforeSuspended,
                why: "the status does not show the pump started"
            )
        }
        if after.tbrActive {
            log.warn("Apex: the pump reports a temporary basal after the start; the next reconciliation settles it")
        }
        log.info("Apex: delivery started at \(sentAt)")
        return Outcome(failure: nil, suspended: false, enacted: true)
    }

    private func statusShows(_ check: (ApexStatusV1) -> Bool) -> ApexPumpState.StatusCard? {
        let awaited = AwaitResult.until(
            time,
            tries: ApexConst.effectPollAttempts,
            pauseMs: ApexConst.effectPollIntervalMs,
            silenceEnds: false,
            read: readStatus,
            took: { check($0.status) }
        )
        return awaited.took ? awaited.last : nil
    }

    private func notDone(_ message: ApexMessage, suspended: Bool, why: String) -> Outcome {
        log.error("Apex: delivery not changed: \(why)")
        trace.event(.state, "delivery_not_done", ["why": why])
        return Outcome(failure: message, suspended: suspended, enacted: false)
    }
}

enum ApexDeliveryPlan: Equatable {
    case alreadyDone
    case cancelTemporaryBasalThenStop
    case stop
    case start
    case refused(ApexMessage)

    static func make(
        action: ApexDeliveryCommand.Action,
        status: ApexStatusV1,
        unsupported: Bool
    ) -> ApexDeliveryPlan {
        if unsupported { return .refused(.pumpUnsupported) }
        if status.locked { return .refused(.pumpLocked) }
        if !status.activeAlarmCodes.isEmpty { return .refused(.pumpAlarm) }
        switch action {
        case .suspend:
            if status.suspended { return .alreadyDone }
            return status.tbrActive ? .cancelTemporaryBasalThenStop : .stop
        case .resume:
            if !status.suspended { return .alreadyDone }
            return .start
        }
    }
}
