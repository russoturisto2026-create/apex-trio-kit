import ApexCore
import Foundation
import HealthKit
import LoopKit

/// The app's commands, given to the driver. Each runs in its turn on the driver's one queue.
extension ApexPumpManager: PumpManager {

    // What the pump can do

    static var onboardingMaximumBasalScheduleEntryCount: Int { ApexProtocol.basalSlots }

    /// The values the pump dials, see `ApexProtocol.onDial`: up to 25 U/h and 30 U.
    static var onboardingSupportedBasalRates: [Double] { ApexProtocol.dialValues(raw: 0, to: 1000) }
    static var onboardingSupportedBolusVolumes: [Double] { ApexProtocol.dialValues(raw: 1, to: 1200) }
    static var onboardingSupportedMaximumBolusVolumes: [Double] { onboardingSupportedBolusVolumes }

    var supportedBasalRates: [Double] { Self.onboardingSupportedBasalRates }
    var supportedBolusVolumes: [Double] { Self.onboardingSupportedBolusVolumes }
    var supportedMaximumBolusVolumes: [Double] { Self.onboardingSupportedBolusVolumes }
    var maximumBasalScheduleEntryCount: Int { ApexProtocol.basalSlots }
    var minimumBasalScheduleEntryDuration: TimeInterval { TimeInterval(ApexProtocol.basalSlotSeconds) }
    var pumpRecordsBasalProfileStartEvents: Bool { false }
    var pumpReservoirCapacity: Double { 300.0 }

    func roundToSupportedBolusVolume(units: Double) -> Double { ApexProtocol.onDial(units) }

    func roundToSupportedBasalRate(unitsPerHour: Double) -> Double { ApexProtocol.onDial(unitsPerHour) }

    // The app's delegate and observers

    var delegateQueue: DispatchQueue! {
        get { pumpDelegate.queue }
        set { pumpDelegate.queue = newValue }
    }

    var pumpManagerDelegate: PumpManagerDelegate? {
        get { pumpDelegate.delegate }
        set {
            pumpDelegate.delegate = newValue
            if newValue != nil { delegateWasSet() }
        }
    }

    func addStatusObserver(_ observer: PumpManagerStatusObserver, queue: DispatchQueue) {
        statusObservers.insert(observer, queue: queue)
    }

    func removeStatusObserver(_ observer: PumpManagerStatusObserver) {
        statusObservers.removeElement(observer)
    }

    /// The pump's heartbeat brings the data: nothing is read here. The link and the heartbeat are looked at.
    func ensureCurrentPumpData(completion: ((Date?) -> Void)?) {
        look()
        completion?(lastSync)
    }

    func setMustProvideBLEHeartbeat(_ mustProvideBLEHeartbeat: Bool) {
        lock.lock()
        self.mustProvideBLEHeartbeat = mustProvideBLEHeartbeat
        lock.unlock()
    }

    // Bolus

    func estimatedDuration(toBolus units: Double) -> TimeInterval {
        let slow = driver.pumpState.settings?.lowBolusSpeed ?? false
        return Double(BolusTiming.durationMs(units: units, slowSpeed: slow)) / 1000.0
    }

    func createBolusProgressReporter(reportingOn dispatchQueue: DispatchQueue) -> DoseProgressReporter? {
        lock.lock()
        defer { lock.unlock() }
        if case .none = bolusPhase { return nil }
        if bolusProgress == nil { bolusProgress = ApexBolusProgress(reportingOn: dispatchQueue) }
        return bolusProgress
    }

    /// The app is answered when the pump accepted the bolus, or when it is known that it did not. When the pump gave
    /// no answer the app is told so: the delivery is uncertain.
    func enactBolus(units: Double, activationType: BolusActivationType, completion: @escaping (PumpManagerError?) -> Void) {
        if let closed = closedForInsulin() {
            completion(closed)
            return
        }
        let start = Date()
        let dose = DoseEntry(
            type: .bolus, startDate: start, endDate: start.addingTimeInterval(estimatedDuration(toBolus: units)), value: units,
            unit: .units, insulinType: insulinType, automatic: activationType.isAutomatic, isMutable: true
        )
        lock.lock()
        guard case .none = bolusPhase else {
            lock.unlock()
            completion(.deviceState(ApexKitError("a bolus of ours runs already")))
            return
        }
        bolusPhase = .initiating(dose)
        bolusStarted = completion
        bolusProgress = nil
        lock.unlock()
        refreshStatus()
        let type = activationType.isAutomatic ? ApexHostRows.smb : HostWrite.normal
        driver.deliverBolus(
            units: units, type: type,
            onProgress: { [weak self] delivered in self?.progress(delivered, of: units) },
            completion: { [weak self] result in self?.bolusEnded(result) }
        )
    }

    /// The pump accepted our bolus: the app's command is answered, and the bolus runs.
    func bolusAccepted() {
        lock.lock()
        let answer = bolusStarted
        bolusStarted = nil
        if case let .initiating(dose) = bolusPhase { bolusPhase = .running(dose) }
        lock.unlock()
        answer?(nil)
        refreshStatus()
    }

    private func progress(_ delivered: Double, of units: Double) {
        lock.lock()
        let reporter = bolusProgress
        lock.unlock()
        reporter?.update(delivered: delivered, ordered: units)
    }

    private func bolusEnded(_ result: BolusCommand.Result) {
        lock.lock()
        let answer = bolusStarted
        bolusStarted = nil
        bolusPhase = .none
        bolusProgress = nil
        lock.unlock()
        // Not answered yet: the pump never accepted the bolus, or it ended with no first row.
        if result.success {
            answer?(nil)
        } else {
            answer?(Self.error(result.failure, otherwise: "the bolus was not delivered"))
        }
        refreshStatus()
    }

    /// Stop our bolus. What the pump delivered is in the row the driver writes when the bolus ends.
    func cancelBolus(completion: @escaping (PumpManagerResult<DoseEntry?>) -> Void) {
        lock.lock()
        if case .running = bolusPhase { bolusPhase = .canceling }
        lock.unlock()
        driver.stopBolus()
        refreshStatus()
        completion(.success(nil))
    }

    // Temporary basal

    /// A length of nothing is the app's way to ask for the cancel.
    func enactTempBasal(unitsPerHour: Double, for duration: TimeInterval, completion: @escaping (PumpManagerError?) -> Void) {
        if duration < 1.0 {
            driver.cancelTempBasal { [weak self] outcome in self?.tempBasalAnswered(outcome, completion) }
            return
        }
        if let closed = closedForInsulin() {
            completion(closed)
            return
        }
        let minutes = Int((duration / 60.0).rounded())
        driver.setTempBasal(rate: unitsPerHour, minutes: minutes) { [weak self] outcome in self?.tempBasalAnswered(outcome, completion) }
    }

    private func tempBasalAnswered(_ outcome: TbrCommand.Outcome, _ completion: (PumpManagerError?) -> Void) {
        completion(outcome.failure.map { Self.error($0, otherwise: "") })
        refreshStatus()
    }

    /// The driver does not stop and start the pump: the pump has no command for it that the driver uses.
    func suspendDelivery(completion: @escaping (Error?) -> Void) {
        completion(ApexKitError("The Apex driver cannot suspend the pump. Stop the pump on the pump itself."))
    }

    func resumeDelivery(completion: @escaping (Error?) -> Void) {
        completion(ApexKitError("The Apex driver cannot resume the pump. Start the pump on the pump itself."))
    }

    // Basal schedule and limits

    func syncBasalRateSchedule(
        items scheduleItems: [RepeatingScheduleValue<Double>], completion: @escaping (Result<BasalRateSchedule, Error>) -> Void
    ) {
        guard let schedule = BasalRateSchedule(dailyItems: scheduleItems, timeZone: TimeZone.current) else {
            completion(.failure(ApexKitError("the basal schedule is empty")))
            return
        }
        let sorted = scheduleItems.sorted { $0.startTime < $1.startTime }
        let rates = ApexPumpState.buildBasalSlots(
            rateAtSecondsFromMidnight: { seconds in
                (sorted.last { Int($0.startTime) <= seconds } ?? sorted[0]).value
            },
            roundToPumpStep: ApexProtocol.onDial
        )
        driver.setBasalSchedule(rates) { mismatch in
            if let mismatch {
                completion(.failure(ApexKitError("the basal schedule was not written to the pump: \(mismatch)")))
            } else {
                completion(.success(schedule))
            }
        }
    }

    /// The limits are kept; the driver writes them to the pump at its next heartbeat, see `ApexLimits`.
    func syncDeliveryLimits(limits deliveryLimits: DeliveryLimits, completion: @escaping (Result<DeliveryLimits, Error>) -> Void) {
        settings.update { state in
            if let bolus = deliveryLimits.maximumBolus { state.maxBolusUnits = bolus.doubleValue(for: .internationalUnit()) }
            if let basal = deliveryLimits.maximumBasalRate { state.maxBasalRate = basal.doubleValue(for: .internationalUnitsPerHour) }
        }
        completion(.success(deliveryLimits))
    }

    // Helpers

    /// Why no insulin command goes now by the kit's own state, or nil when one may.
    private func closedForInsulin() -> PumpManagerError? {
        if !isOnboarded { return .configuration(ApexKitError("no pump is paired")) }
        if settings.state.accountOpen {
            return .deviceState(ApexKitError("the bolus account of the pump is not settled; read the alert of the Apex driver first"))
        }
        return nil
    }

    private static func error(_ failure: ApexMessage?, otherwise text: String) -> PumpManagerError {
        let error = ApexKitError(failure?.text ?? text)
        if failure == .notConnected { return .connection(error) }
        if failure == .deliveryUncertain { return .uncertainDelivery }
        return .deviceState(error)
    }
}
