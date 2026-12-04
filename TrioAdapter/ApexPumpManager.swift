import ApexBluetooth
import ApexCore
import Foundation
import HealthKit
import LoopKit

/// The Apex TruCare III pump for a LoopKit app. It holds the driver (`ApexDriver`) with its Bluetooth
/// link and its store, and is the app's side of it: it gives the driver's rows to the app as pump
/// events, and the app's commands to the driver. The account of the insulin is the driver's alone.
final class ApexPumpManager: DeviceManager {

    static let pluginIdentifier = "ApexTruCare"
    var pluginIdentifier: String { Self.pluginIdentifier }
    let localizedTitle = "Apex TruCare III"

    let settings: ApexManagerSettings
    let log = ApexManagerLog()
    let rows: ApexHostRows
    let alerts = ApexAlerts()
    let store: MemoryStore
    let link: ApexBluetoothLink
    let driver: ApexDriver

    let pumpDelegate = WeakSynchronizedDelegate<PumpManagerDelegate>()
    let statusObservers = WeakSynchronizedSet<PumpManagerStatusObserver>()

    /// Our bolus, from the app's command to its end.
    enum BolusPhase {
        case none
        case initiating(DoseEntry)
        case running(DoseEntry)
        case canceling
    }

    let lock = NSLock()
    var bolusPhase = BolusPhase.none
    var bolusStarted: ((PumpManagerError?) -> Void)?
    var bolusProgress: ApexBolusProgress?
    var mustProvideBLEHeartbeat = false
    private var lastStatus: PumpManagerStatus?
    private var basalKind = ""
    private var basalSince = Date()
    private var lastReservoir = -1.0
    private var waitingEvents: [NewPumpEvent] = []
    private var started = false
    private var watch: DispatchSourceTimer?

    init(state: ApexManagerState) {
        settings = ApexManagerSettings(state)
        let time = SystemTime()
        store = ApexStoreFile.open(log)
        rows = ApexHostRows(settings, log)
        link = ApexBluetoothLink(log, settings, alerts, ApexTrace(log, settings, time), time)
        driver = ApexDriver(
            link: link, store: store, preferences: settings, notifier: alerts, carrier: rows, history: rows, log: log, time: time
        )
        wire()
        if state.onboarded { startDriver() }
    }

    convenience init?(rawState: RawStateValue) {
        guard let state = ApexManagerState(rawState: rawState) else { return nil }
        self.init(state: state)
    }

    var rawState: RawStateValue { settings.state.rawState }

    var isOnboarded: Bool { settings.state.onboarded }

    var debugDescription: String {
        let state = settings.state
        return "ApexPumpManager serial=\(state.serialNumber) onboarded=\(state.onboarded) link=\(link.state) rows=\(state.rows.count)"
    }

    private func wire() {
        settings.onChange = { [weak self] in
            guard let self else { return }
            pumpDelegate.notify { $0?.pumpManagerDidUpdateState(self) }
        }
        rows.emit = { [weak self] in self?.hand($0) }
        rows.onBolusAccepted = { [weak self] in self?.bolusAccepted() }
        rows.onNotice = { [weak self] in self?.alerts.notice($0) }
        rows.onOpenLoop = { [weak self] in
            self?.settings.update { $0.accountOpen = true }
            self?.alerts.accountOpened()
        }
        rows.scheduledRate = { [weak self] in self?.driver.pumpState.scheduledBasalRate ?? 0.0 }
        rows.insulinType = { [weak self] in self?.insulinType }
        alerts.issue = { [weak self] alert in
            self?.pumpDelegate.notify { delegate in
                Task { @MainActor in await delegate?.issueAlert(alert) }
            }
        }
        alerts.retract = { [weak self] identifier in
            self?.pumpDelegate.notify { delegate in
                Task { @MainActor in await delegate?.retractAlert(identifier: identifier) }
            }
        }
        log.onProblem = { [weak self] message in
            guard let self else { return }
            let serial = settings.state.serialNumber
            pumpDelegate.notify {
                $0?.deviceManager(self, logEventForDeviceIdentifier: serial, type: .error, message: message, completion: nil)
            }
        }
        driver.pumpState.onChange = { [weak self] in self?.pumpChanged($0) }
    }

    /// Start the driver, once: it asks for the link and holds it, and the watch over the heartbeat begins.
    func startDriver() {
        lock.lock()
        let first = !started
        started = true
        lock.unlock()
        if !first { return }
        driver.start()
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
        let period = DispatchTimeInterval.milliseconds(HeartbeatOverdue.checkMs)
        timer.schedule(deadline: .now() + period, repeating: period)
        timer.setEventHandler { [weak self] in self?.look() }
        timer.resume()
        watch = timer
    }

    /// Whether a pump is paired and its password given: only then is the pump asked for anything.
    var ready: Bool {
        let state = settings.state
        return state.onboarded && ApexFrame.isValidSerial(state.serialNumber) && ApexBtPassword.isValid(state.btPassword)
    }

    /// Looked at twice a minute, and when the app asks for fresh pump data.
    func look() {
        rows.settle()
        if ready && !link.isConnected && !link.isConnecting { link.connect("watch") }
        driver.checkHeartbeatOverdue(ready: ready)
        refreshStatus()
    }

    /// The pump is let go for good: the link is dropped and what the driver kept of the pump is forgotten.
    func forgetPump() {
        watch?.cancel()
        watch = nil
        link.release("pump removed")
        store.forgetPump(settings.state.serialNumber)
        settings.update { state in
            state.onboarded = false
            state.rows = []
            state.runningTbr = nil
        }
    }

    /// Tell the app the pump is being removed, then run `completion`.
    func notifyDelegateOfDeactivation(completion: @escaping () -> Void) {
        pumpDelegate.notify { [weak self] delegate in
            guard let self else {
                completion()
                return
            }
            Task {
                await delegate?.pumpManagerWantsDeletion(self)
                completion()
            }
        }
    }

    // What the driver tells

    private func pumpChanged(_ change: ApexPumpState.Change) {
        switch change {
        case .status:
            rows.settle()
            reportReservoir()
            refreshStatus()
        case .battery, .version:
            refreshStatus()
        case .reconcilePoint:
            fireHeartbeat()
        case .connection, .picture:
            break
        }
    }

    /// Pump events for the app. Without a delegate yet they wait for it: a row the driver wrote is not lost.
    private func hand(_ events: [NewPumpEvent]) {
        if events.isEmpty { return }
        lock.lock()
        let noDelegate = pumpDelegate.delegate == nil
        if noDelegate { waitingEvents.append(contentsOf: events) }
        lock.unlock()
        if noDelegate { return }
        let sync = lastSync
        pumpDelegate.notify { [weak self] delegate in
            guard let self, let delegate else { return }
            delegate.pumpManager(self, hasNewPumpEvents: events, lastReconciliation: sync, replacePendingEvents: false) { error in
                if let error { self.log.error("Apex: the app did not store \(events.count) pump events, \(error.localizedDescription)") }
            }
        }
        refreshStatus()
    }

    func delegateWasSet() {
        lock.lock()
        let waiting = waitingEvents
        waitingEvents = []
        lock.unlock()
        hand(waiting)
    }

    private func reportReservoir() {
        guard driver.pumpState.isInitialized else { return }
        let units = driver.pumpState.reservoirUnits
        lock.lock()
        let same = abs(units - lastReservoir) < ApexProtocol.rounding
        lastReservoir = units
        lock.unlock()
        if same { return }
        pumpDelegate.notify { [weak self] delegate in
            guard let self else { return }
            delegate?.pumpManager(self, didReadReservoirValue: units, at: Date()) { _ in }
        }
    }

    private func fireHeartbeat() {
        lock.lock()
        let wanted = mustProvideBLEHeartbeat
        lock.unlock()
        if !wanted { return }
        pumpDelegate.notify { [weak self] delegate in
            guard let self else { return }
            delegate?.pumpManagerBLEHeartbeatDidFire(self)
        }
    }

    // The status the app shows

    var insulinType: InsulinType? { settings.state.insulinType.flatMap { InsulinType(rawValue: $0) } }

    var lastSync: Date? {
        let at = driver.pumpState.lastConnection
        return at > 0 ? ApexHostRows.date(at) : nil
    }

    var status: PumpManagerStatus {
        let pump = driver.pumpState
        let temp = rows.runningDose()
        let kind = pump.suspended ? "suspended" : (temp != nil ? "temp" : "active")
        lock.lock()
        if kind != basalKind {
            basalKind = kind
            basalSince = Date()
        }
        let since = basalSince
        let phase = bolusPhase
        lock.unlock()
        let basal: PumpManagerStatus.BasalDeliveryState
        if pump.suspended {
            basal = .suspended(since)
        } else if let temp {
            basal = .tempBasal(temp)
        } else {
            basal = .active(since)
        }
        let bolus: PumpManagerStatus.BolusState
        switch phase {
        case .none: bolus = .noBolus
        case .initiating: bolus = .initiating
        case let .running(dose): bolus = .inProgress(dose)
        case .canceling: bolus = .canceling
        }
        let device = HKDevice(
            name: localizedTitle, manufacturer: "Apex", model: "TruCare III", hardwareVersion: nil,
            firmwareVersion: pump.version?.firmwareText, softwareVersion: nil, localIdentifier: settings.state.serialNumber,
            udiDeviceIdentifier: nil
        )
        return PumpManagerStatus(
            timeZone: TimeZone.current, device: device, pumpBatteryChargeRemaining: pump.batteryPercent.map { Double($0) / 100.0 },
            basalDeliveryState: basal, bolusState: bolus, insulinType: insulinType
        )
    }

    /// Tell the app the status when it is not the one told last.
    func refreshStatus() {
        let now = status
        lock.lock()
        let before = lastStatus
        lastStatus = now
        lock.unlock()
        guard let before else { return }
        if before == now { return }
        pumpDelegate.notify { [weak self] delegate in
            guard let self else { return }
            delegate?.pumpManager(self, didUpdate: now, oldStatus: before)
        }
        statusObservers.forEach { [weak self] observer in
            guard let self else { return }
            observer.pumpManager(self, didUpdate: now, oldStatus: before)
        }
    }

    // Alerts of the app

    func acknowledgeAlert(alertIdentifier: LoopKit.Alert.AlertIdentifier) async throws {
        if alertIdentifier == ApexAlerts.accountOpen {
            settings.update { $0.accountOpen = false }
            log.info("Apex: the user read the alert of the bolus account, insulin commands go again")
        }
    }

    func getSoundBaseURL() -> URL? { nil }

    func getSounds() -> [LoopKit.Alert.Sound] { [] }
}
