import Foundation

/// What the driver asks of the pump: reads, control commands and the bolus, each carried by
/// `ApexExchange` one request and its answer at a time, and what the pump's frames say about
/// itself put into `ApexPumpState`. Times in the frames stay the pump's wall clock keys; the
/// account turns them into moments.
///
/// Callers get a definite outcome. Nothing is reported as successful on the strength of an
/// acknowledgement alone: a control operation is confirmed by reading the pump's own state back afterwards.
public final class ApexManager: ApexFrameSink {

    private let log: ApexLog
    private let preferences: ApexPreferences
    private let time: ApexTime
    private let pumpState: ApexPumpState
    private let trace: ApexTrace
    private let exchange: ApexExchange
    private let bolusDelivery: ApexBolusDelivery

    public init(
        _ log: ApexLog, _ preferences: ApexPreferences, _ time: ApexTime, _ pumpState: ApexPumpState,
        _ trace: ApexTrace, _ exchange: ApexExchange, _ bolusDelivery: ApexBolusDelivery
    ) {
        self.log = log
        self.preferences = preferences
        self.time = time
        self.pumpState = pumpState
        self.trace = trace
        self.exchange = exchange
        self.bolusDelivery = bolusDelivery
        exchange.frameSink = self
    }

    /// Profiles collected from the current read, keyed by pump profile index.
    private var collectedProfiles: [Int: [Double]] = [:]
    private let profilesLock = NSLock()

    /// True while the pump will not take another command, see `ApexExchange.isBusy`.
    public var isBusy: Bool { exchange.isBusy }

    public var deliveryRunning: Bool { bolusDelivery.bolusInProgress }

    /// True while the link to the pump is up.
    public var linked: Bool { exchange.linked }

    // Reads

    /// Three reads in a row brought nothing, `why`: the pump is taken as not working, see `ApexExchange.pumpNotWorking`.
    public func pumpNotWorking(_ why: String) {
        exchange.pumpNotWorking(why)
    }

    /// A heartbeat was reconciled in full, see `ApexExchange.pumpReconciled`.
    public func pumpReconciled() {
        exchange.pumpReconciled()
    }

    /// Read Status V1, what most of what the driver knows comes from. A frame that does not decode is asked for again.
    public func readStatus() -> ApexPumpState.StatusCard? {
        guard readObject(ApexProtocol.ReadOpcode.statusV1, decodes: { ApexStatusV1.decode($0) != nil }) != nil else { return nil }
        return pumpState.statusCard
    }

    /// One object, `opcode`, read as a single frame and asked again until `decodes` takes it, see
    /// `ApexExchange.sendAndWait`. Nil when no frame was taken. `silenceDropsLink` false for a read the pump
    /// may leave unanswered.
    private func readObject(
        _ opcode: UInt8, silenceDropsLink: Bool = true, decodes: (ApexResponseFrame) -> Bool = { _ in true }
    ) -> ApexResponseFrame? {
        exchange.sendAndWait(opcode, valid: decodes, silenceDropsLink: silenceDropsLink) {
            $0.frameId == ApexProtocol.modeHistory && $0.objectType == opcode
        }
    }

    /// Read the firmware version, which says whether the pump can be given a Bluetooth password. A version
    /// that cannot be read does not take the pump as not working: the driver works on without it, see
    /// `LinkSetup.run`, so its asks are not counted toward that.
    public func readVersion() -> ApexVersion? {
        guard readObject(ApexProtocol.ReadOpcode.version, silenceDropsLink: false, decodes: { ApexVersion.decode($0) != nil }) != nil else {
            return nil
        }
        return pumpState.version
    }

    /// Read Status V2, for the battery.
    public func readStatusV2() -> ApexStatusV2? {
        guard readObject(ApexProtocol.ReadOpcode.statusV2, decodes: { ApexStatusV2.decode($0) != nil }) != nil else { return nil }
        return pumpState.statusV2
    }

    /// Read the last temporary basal command the pump accepted. The answer stays the same after that
    /// temporary basal ends or is cancelled, until the next command. Every answer is a state of the
    /// pump: one with zeros or a short one, empty, is a pump that has had no command since a reset.
    ///
    /// - Returns: the answer, or nil when none came
    public func readLastTbrCommand() -> ApexLastTbrCommand? {
        guard let frame = readObject(ApexProtocol.ReadOpcode.tbrActive) else { return nil }
        let command = ApexTbrStatus.decode(frame)
        if command == nil { log.debug("Apex: no temporary basal command since the pump was reset") }
        return ApexLastTbrCommand(command: command, raw: frame.raw)
    }

    /// Read the last finished temporary basal: how and when it ended. Every answer is a state of the
    /// pump: one with zeros or a short one, empty, is a pump on which none has finished since a reset.
    ///
    /// - Returns: the answer, or nil when none arrived
    public func readFinishedTbr() -> ApexFinishedTbrAnswer? {
        guard let frame = readObject(ApexProtocol.ReadOpcode.tbrFinished) else { return nil }
        let finished = ApexFinishedTbr.decode(frame)
        if let finished {
            log.debug("Apex: last finished temporary basal \(finished.amountAsked) since key \(finished.startClockSeconds), \(finished.resultText) at key \(finished.endClockSeconds)")
        } else {
            log.debug("Apex: no temporary basal has finished since the pump was reset")
        }
        return ApexFinishedTbrAnswer(finished: finished)
    }

    /// Read the stored basal profiles; true when at least one came. The pump can send fewer than it
    /// declares, so the read ends when the pump goes quiet and what arrived is kept.
    public func readBasalProfiles() -> Bool {
        profilesLock.lock()
        collectedProfiles.removeAll()
        profilesLock.unlock()
        let isProfile: (ApexResponseFrame) -> Bool = {
            $0.frameId == ApexProtocol.modeHistory && $0.objectType == ApexProtocol.ReadOpcode.basalProfiles
        }
        // A burst is asked again here, not in the exchange: a silent read counts as one of the reads, see ReadAgain.
        let answered = ReadRule.untilAnswered { ask in
            exchange.exchange(
                "read \(hexByte(ApexProtocol.ReadOpcode.basalProfiles)), ask \(ask) of \(ReadRule.reads)",
                match: { [weak self] frame in
                    guard let self, isProfile(frame) else { return false }
                    self.profilesLock.lock()
                    defer { self.profilesLock.unlock() }
                    return self.collectedProfiles.count >= frame.recordCount && frame.recordCount > 0
                },
                burstOf: isProfile,
                sender: { exchange.sendRead(ApexProtocol.ReadOpcode.basalProfiles) }
            )
        }
        if !answered { return false }
        return publishProfiles()
    }

    /// Hand the profiles that came to the pump state; a profile not sent stays an empty slot, so an index keeps its slot.
    private func publishProfiles() -> Bool {
        profilesLock.lock()
        let profiles = collectedProfiles
        profilesLock.unlock()
        guard let highest = profiles.keys.max() else {
            log.error("Apex: the pump sent no basal profiles")
            return false
        }
        let count = max(highest + 1, ApexProtocol.profileCount)
        let empty = [Double](repeating: 0.0, count: ApexProtocol.basalSlots)
        pumpState.profiles = ApexPumpState.Profiles(rates: (0..<count).map { profiles[$0] ?? empty })
        pumpState.lastConnection = time.nowMs()
        log.debug("Apex: \(profiles.count) basal profile(s) read of \(count) slots")
        return true
    }

    // Basal profile

    /// Put `rates` into the driver's profile slot and prove it took: the slot made active, the same
    /// rates read back.
    ///
    /// - Returns: nil on success, else what did not match
    public func writeBasalProfile(_ rates: [Double]) -> String? {
        guard rates.count == ApexProtocol.basalSlots else { return "expected \(ApexProtocol.basalSlots) rates" }
        guard let card = readStatus() else { return "pump did not report its status" }
        let target = ApexConst.driverProfileIndex
        if card.status.activeProfileIndex != target {
            log.debug("Apex: pump is on profile \(card.status.activeProfileIndex), selecting \(target) before writing")
            if !switchToProfile(target) {
                return "pump stayed on profile \(pumpState.activeProfileIndex.map(String.init) ?? "unknown") instead of \(target)"
            }
        }
        if exchange.sendControlAndWait(ApexProtocol.ControlOpcode.writeBasalProfile, payload: ApexPayload.basalProfile(rates)) != .accepted {
            return "pump did not acknowledge the basal profile"
        }
        // Read back, a few times: the stored profile follows the acknowledgement with a delay.
        var lastProblem = "pump did not return the basal profiles"
        let awaited = AwaitResult.until(
            time, tries: ApexConst.effectPollAttempts, pauseMs: ApexConst.effectPollIntervalMs, silenceEnds: false,
            read: { () -> [Double]? in
                if !readBasalProfiles() { return nil }
                guard let all = pumpState.profiles?.rates, target < all.count else {
                    lastProblem = "pump did not return profile \(target)"
                    return nil
                }
                return all[target]
            },
            took: { stored in
                let differing = ApexPumpState.differingSlots(wanted: rates, fromPump: stored)
                if !differing.isEmpty {
                    let shown = differing.prefix(5).map { "\(ApexPumpState.slotLabel($0)) wanted \(rates[$0]) got \(stored[$0])" }
                    lastProblem = "pump stored different rates: " + shown.joined(separator: ", ") + (differing.count > 5 ? ", ..." : "")
                    log.debug("Apex: read back does not match yet, \(lastProblem)")
                }
                return differing.isEmpty
            }
        )
        return awaited.took ? nil : lastProblem
    }

    /// Read the recent boluses, as the pump answers. An answer the pump spoilt is read again, see `ReadAgain`.
    public func readBolusHistory() -> ApexJournalAnswer<ApexBolusRecord>? {
        readRecords(
            "bolus history", objectType: ApexProtocol.HistoryOpcode.latestBolus,
            group: ApexProtocol.groupControl, opcode: ApexProtocol.HistoryOpcode.latestBolus, parameter: ApexProtocol.parameterLatest,
            burstFrameCap: ApexProtocol.aliasAnswerFrames,
            decode: ApexBolusRecord.decode, describe: Self.describeBolus
        )
    }

    /// Read every bolus record the pump holds, newest first. The records are the same as those of
    /// `readBolusHistory`, but the answer does not stop at ten: it is long, so it is asked only when
    /// the short answer does not lay over the records kept. Nil when no answer came, or fewer
    /// records came than the pump holds.
    public func readWholeBolusHistory() -> ApexJournalAnswer<ApexBolusRecord>? {
        guard let answer = readRecords(
            "whole bolus history", objectType: ApexProtocol.HistoryOpcode.bolusHistory,
            group: ApexProtocol.groupQuery, opcode: ApexProtocol.HistoryOpcode.bolusHistory, parameter: ApexFrame.noParameter,
            decode: ApexBolusRecord.decode, describe: Self.describeBolus
        ) else { return nil }
        if answer.cameWhole { return answer }
        // A frame lost on the way leaves a hole no one can see: the answer is taken as not read.
        log.warn("Apex: the whole bolus history brought \(answer.entries.count) records, the pump holds \(answer.recordCount): taken as not read")
        return nil
    }

    /// Read the pump's last bolus record alone: one frame, the newest record, the same as the first of
    /// `readBolusHistory`. Not asked by the account; kept as the reader of this object. Nil when no answer came.
    public func readLastBolusRecord() -> ApexJournalAnswer<ApexBolusRecord>? {
        readRecords(
            "last bolus record", objectType: ApexProtocol.HistoryOpcode.bolusHistory,
            group: ApexProtocol.groupQuery, opcode: ApexProtocol.HistoryOpcode.bolusHistory, parameter: ApexProtocol.parameterLastRecord,
            burstFrameCap: 1,
            decode: ApexBolusRecord.decode, describe: Self.describeBolus
        )
    }

    /// Read the newest days of the daily statistics: insulin by kind, see `ApexDailyRecord`. Today is the record
    /// number 0, not the one that came first: a late record of the read before can come ahead of it. An answer
    /// without the record 0 has a record missing and is read again, see `ReadAgain`.
    public func readDailyStats() -> ApexJournalAnswer<ApexDailyRecord>? {
        readRecords(
            "daily statistics", objectType: ApexProtocol.HistoryOpcode.latestDailyStats,
            group: ApexProtocol.groupControl, opcode: ApexProtocol.HistoryOpcode.latestDailyStats, parameter: ApexProtocol.parameterLatest,
            burstFrameCap: ApexProtocol.aliasAnswerFrames,
            decode: ApexDailyRecord.decode,
            describe: { "day \($0.index) from key \($0.dayClockSeconds): bolus \($0.bolusUnits) basal \($0.basalUnits) temporary \($0.tbrUnits) U" }
        )?.byNumber()
    }

    /// Read the refill journal, newest first, see `ApexRefillRecord`.
    public func readRefills() -> ApexJournalAnswer<ApexRefillRecord>? {
        readRecords(
            "refill journal", objectType: ApexProtocol.HistoryOpcode.refillHistory,
            group: ApexProtocol.groupQuery, opcode: ApexProtocol.HistoryOpcode.refillHistory, parameter: ApexFrame.noParameter,
            decode: ApexRefillRecord.decode,
            describe: { "refill record \($0.index) kind \($0.kind) primed \($0.units) U at key \($0.clockSeconds)" }
        )
    }

    private static func describeBolus(_ record: ApexBolusRecord) -> String {
        "bolus record \(record.index), requested \(record.requestedUnits) delivered \(record.deliveredUnits)" +
            (record.carriesExtendedPart ? ", extended \(record.extendedRequestedUnits) delivered \(record.extendedDeliveredUnits)" : "")
    }

    /// One read answered by a burst of `objectType` records, each decoded with `decode` once and
    /// logged by `describe`; only frames of this read are taken, not another client's.
    ///
    /// - Parameter burstFrameCap: the most frames the answer can bring, for an answer that ends by its count
    /// - Returns: the records with their frames, in arrival order, or nil when the read failed
    private func readRecords<Record>(
        _ what: String,
        objectType: UInt8,
        group: UInt8,
        opcode: UInt8,
        parameter: UInt8,
        burstFrameCap: Int = 0,
        decode: (ApexResponseFrame) -> Record?,
        describe: (Record) -> String
    ) -> ApexJournalAnswer<Record>? {
        let isRecord: (ApexResponseFrame) -> Bool = { $0.frameId == ApexProtocol.modeHistory && $0.objectType == objectType }
        guard let frames = exchange.exchangeForBurst(what, burstOf: isRecord, burstFrameCap: burstFrameCap, sender: {
            exchange.send(group: group, mode: ApexProtocol.modeHistory, opcode: opcode, parameter: parameter)
        }) else { return nil }
        // The count of records is what the pump says it holds, read from the frames: a frame past it is no record.
        let count = frames.last?.recordCount ?? -1
        var decoded: [ApexRead<Record>] = []
        for frame in frames where frame.recordIndex < count {
            if let record = decode(frame) { decoded.append(ApexRead(frame, record)) }
        }
        for read in decoded { log.debug("Apex: \(describe(read.record))") }
        if count == 0 { log.debug("Apex: the \(what) holds no record") }
        // A frame that failed its CRC or did not decode leaves its place empty: the answer is not the pump's.
        let places = burstFrameCap > 0 ? min(burstFrameCap, count) : count
        let came = Set(decoded.map { $0.frame.recordIndex })
        let lost = places > 0 ? (0..<places).filter { !came.contains($0) }.count : 0
        if lost > 0 { log.warn("Apex: the \(what) came with \(lost) of \(places) records missing") }
        return ApexJournalAnswer(decoded, recordCount: count, lost: lost)
    }

    /// Make `index` the active profile and confirm it from the status, which follows the acknowledgement with a delay.
    public func switchToProfile(_ index: Int) -> Bool {
        if exchange.sendControlAndWait(ApexProtocol.ControlOpcode.switchProfile, payload: [UInt8(truncatingIfNeeded: index)]) != .accepted {
            log.error("Apex: no acknowledgement for selecting profile \(index)")
            return false
        }
        let awaited = AwaitResult.until(
            time, tries: ApexConst.effectPollAttempts, pauseMs: ApexConst.effectPollIntervalMs, silenceEnds: false,
            read: { readStatus() },
            took: { card in
                let took = card.status.activeProfileIndex == index
                if !took { log.debug("Apex: waiting for profile \(index), pump reports \(card.status.activeProfileIndex)") }
                return took
            }
        )
        if awaited.took { log.debug("Apex: profile \(index) active") }
        return awaited.took
    }

    // Clock

    /// Put the phone's time in `offsetMs` into the pump, as a key in seconds, see `ApexStatusV1.encodeClock`;
    /// done when the pump acknowledges it. The time is taken when the request goes, after any wait for
    /// the pump, and sent at the start of a whole second: the pump's clock then starts that second with
    /// the phone's, not seconds behind it.
    ///
    /// - Returns: the moment written, and what did not happen, when something did not
    public func writeClock(offsetMs: Int) -> ApexClockWrite {
        var secondMs = 0
        let answer = exchange.sendControlAndWait(ApexProtocol.ControlOpcode.setClock, makePayload: {
            let nowMs = time.nowMs()
            secondMs = (floorDiv(nowMs, 1000) + 1) * 1000
            time.sleep(ms: secondMs - nowMs)
            return ApexStatusV1.encodeClock(ApexClock.clockSecondsOf(secondMs, offsetMs))
        })
        switch answer {
        case .refused: return ApexClockWrite(atMs: secondMs, failure: "the pump refused the clock")
        case .none: return ApexClockWrite(atMs: secondMs, failure: "the pump did not acknowledge the clock")
        case .accepted:
            exchange.forgetHeartbeat()
            return ApexClockWrite(atMs: secondMs, failure: nil)
        }
    }

    /// How far behind the phone the pump's clock is, by its last heartbeat after the last clock write; nil when none came.
    public func pumpClockErrorMs() -> Int? {
        exchange.clockErrorMs
    }

    // Settings

    /// Replace the pump's Bluetooth password; the acknowledgement is all the confirmation there is. The
    /// caller stores the new value before the link, which the pump drops after a change, comes back.
    ///
    /// - Returns: nil on success, else what went wrong
    public func setBtPassword(_ value: Int) -> ApexFailure? {
        guard let payload = try? ApexBtPassword.changePayload(value) else { return ApexFailure("out of range") }
        switch exchange.sendControlAndWait(ApexProtocol.ControlOpcode.setBtPassword, payload: payload) {
        case .refused: return ApexFailure("the pump refused the new password")
        case .none: return ApexFailure("the pump did not acknowledge the new password")
        case .accepted: return nil
        }
    }

    /// Write the whole settings block `wanted`, built from what the pump last reported, and prove it
    /// from the status, see `ApexSettings.mirroredFieldsMatch`.
    ///
    /// - Returns: nil on success, else what did not match
    public func writeSettings(_ wanted: ApexSettings) -> ApexFailure? {
        switch exchange.sendControlAndWait(ApexProtocol.ControlOpcode.writeSettings, payload: wanted.toPayload()) {
        case .refused: return ApexFailure("the pump refused the settings")
        case .none: return ApexFailure("the pump did not acknowledge the settings")
        case .accepted: break
        }
        // Remembered only once accepted: a refused write sets nothing.
        preferences.alarmDuration = wanted.alarmDuration
        var lastProblem = "the pump did not report its settings back"
        let awaited = AwaitResult.until(
            time, tries: ApexConst.effectPollAttempts, pauseMs: ApexConst.effectPollIntervalMs, silenceEnds: false,
            read: { readStatus()?.settings },
            took: { stored in
                let match = wanted.mirroredFieldsMatch(stored)
                if !match {
                    lastProblem = "the pump stored different settings"
                    log.debug("Apex: settings read back does not match yet, wanted \(wanted) got \(stored)")
                }
                return match
            }
        )
        return awaited.took ? nil : ApexFailure(lastProblem)
    }

    /// The period the user chose last went to the pump on this link, minutes; nil when it did not yet.
    @Atomic private var heartbeatPeriodSent: Int?

    /// The period of the heartbeat the user chose, minutes, one of `ApexConst.heartbeatPeriods`.
    public func heartbeatPeriodMinutes() -> Int {
        ApexConst.heartbeatPeriod(preferences.heartbeatPeriod)
    }

    /// True when the period the user chose did not go to the pump on this link yet: at the link, or after the user changed it.
    public func heartbeatPeriodDue() -> Bool {
        heartbeatPeriodSent != heartbeatPeriodMinutes()
    }

    /// Put the pump's heartbeat on the period the user chose, and turned on: a pump left with the
    /// heartbeat off, or on another period, by another client comes back to it. Sent
    /// once per link and again when the user changed the period. The same period changes nothing on
    /// the pump, so this is safe to send on every link.
    public func ensureHeartbeatPeriod() {
        if !heartbeatPeriodDue() || !exchange.linked { return }
        let minutes = heartbeatPeriodMinutes()
        if setHeartbeatPeriod(minutes) != .none { heartbeatPeriodSent = minutes }
    }

    /// Stop or start delivery: the pump's answer only; `ApexDeliveryCommand` confirms the state.
    public func setDelivery(stopped: Bool) -> ApexAnswer {
        exchange.sendControlAndWait(
            ApexProtocol.ControlOpcode.setDelivery,
            payload: ApexPayload.delivery(stopped: stopped)
        )
    }

    /// Set the heartbeat period, minutes, with the heartbeat on. The pump rebuilds the grid from its
    /// last heartbeat; see `HeartbeatGrid`. It does not always answer this command and carries it
    /// out all the same, so the answer is reported, not judged.
    @discardableResult
    public func setHeartbeatPeriod(_ minutes: Int) -> ApexAnswer {
        let answer = exchange.sendControlAndWait(
            ApexProtocol.ControlOpcode.setHeartbeat, payload: [UInt8(truncatingIfNeeded: minutes), ApexProtocol.heartbeatOn]
        )
        trace.event(.sess, "heartbeat_period", ["minutes": minutes, "answer": "\(answer)"])
        // The pump carries it out even unanswered: the next heartbeat is waited for on the new period.
        exchange.heartbeatPeriodMs = minutes * ApexClock.minuteMs
        if answer != .accepted {
            log.warn("Apex: the heartbeat period \(minutes) min was " + (answer == .refused ? "refused" : "not answered; the pump may carry it out all the same"))
        }
        return answer
    }

    // The link

    public func onLinkUp() {
        heartbeatPeriodSent = nil
        profilesLock.lock()
        collectedProfiles.removeAll()
        profilesLock.unlock()
        // A different pump inherits nothing of what was read from the last one.
        let serial = preferences.serialNumber
        if !pumpState.serialNumber.isEmpty && pumpState.serialNumber != serial {
            log.debug("Apex: a different pump answered, forgetting what was known of the last one")
            trace.event(.sess, "pump_changed", ["was": pumpState.serialNumber, "now": serial])
            pumpState.reset()
        }
        pumpState.serialNumber = serial
    }

    public func onFrame(_ frame: ApexResponseFrame) {
        if frame.frameId == ApexProtocol.modeControl {
            switch frame.objectType {
            case ApexProtocol.ObjectType.rejected: log.error("Apex: pump refused the command")
            case ApexProtocol.ObjectType.bolusProgress: bolusDelivery.onProgress(frame)
            case ApexProtocol.ObjectType.bolusCompleted: bolusDelivery.onCompleted(frame)
            case ApexProtocol.ObjectType.extendedBolusProgress:
                // Started elsewhere: the driver never asks for an extended bolus.
                let delivered = frame.has(2, 2) ? Double(frame.u16le(2)) * ApexProtocol.doseScale : 0.0
                log.debug("Apex: extended bolus progress \(delivered) U, not ours")
            default: log.debug("Apex: control answer, object \(hexByte(frame.objectType))")
            }
            return
        }
        if frame.frameId != ApexProtocol.modeHistory {
            log.debug("Apex: unhandled frame \(frame)")
            return
        }
        switch frame.objectType {
        case ApexProtocol.ReadOpcode.statusV1: handleStatusV1(frame)
        case ApexProtocol.ReadOpcode.basalProfiles: handleBasalProfile(frame)
        case ApexProtocol.ReadOpcode.version:
            if let version = ApexVersion.decode(frame) {
                pumpState.version = version
                log.debug("Apex: firmware \(version.firmwareText), protocol \(version.protocolText)")
            } else {
                log.error("Apex: handshake answer too short, size \(frame.raw.count)")
            }
        case ApexProtocol.ReadOpcode.statusV2:
            if let status = ApexStatusV2.decode(frame) {
                pumpState.applyStatusV2(status)
                log.debug("Apex: battery \(status.batteryVolts) V, pump reckons \(status.activeInsulinUnits) U on board")
            }
        // Journal records, the daily statistics and the temporary basal marks are decoded once, by the read that asked for them.
        case ApexProtocol.HistoryOpcode.latestBolus,
             ApexProtocol.HistoryOpcode.bolusHistory,
             ApexProtocol.HistoryOpcode.latestDailyStats,
             ApexProtocol.HistoryOpcode.refillHistory,
             ApexProtocol.ReadOpcode.tbrActive,
             ApexProtocol.HistoryOpcode.tbrHistory,
             ApexProtocol.ReadOpcode.tbrFinished:
            break
        default: log.debug("Apex: unhandled object in \(frame)")
        }
    }

    private func handleStatusV1(_ frame: ApexResponseFrame) {
        guard let status = ApexStatusV1.decode(frame) else {
            log.error("Apex: Status V1 frame too short, size \(frame.raw.count)")
            return
        }
        let settings = ApexSettings.decode(frame, alarmDuration: preferences.alarmDuration)
        if settings == nil { log.error("Apex: Status V1 too short for the settings block") }
        pumpState.applyStatus(status, raw: frame.raw, readAtMs: time.nowMs(), settings: settings)
        log.debug(
            (status.suspended ? "Apex: THE PUMP IS SUSPENDED, " : "Apex: ") +
                "status profile=\(status.activeProfileIndex) reservoir=\(status.reservoirUnits) " +
                "basal=\(status.scheduledBasalRate) tbr=\(status.tbrActive) " +
                "tbrRate=\(status.tbrRate) tbrMode=\(status.tbrMode) tbrFor=\(status.tbrDurationMinutes)"
        )
    }

    private func handleBasalProfile(_ frame: ApexResponseFrame) {
        guard let profile = ApexBasalProfile.decode(frame) else {
            log.error("Apex: malformed basal profile frame, size \(frame.raw.count)")
            return
        }
        profilesLock.lock()
        collectedProfiles[profile.index] = profile.rates
        profilesLock.unlock()
        // Kept by readBasalProfiles, which knows when the answer is over.
        log.debug("Apex: profile \(profile.index) of \(frame.recordCount), \(profile.dailyUnits) U/day")
    }
}
