#if canImport(CoreBluetooth)
import ApexCore
import CoreBluetooth
import Foundation

/// The Bluetooth services and characteristics of the pump: data in, data out, and the password's.
public enum GattAttributes {

    public static let serviceNotify = CBUUID(string: "FFE0")
    public static let characteristicNotify = CBUUID(string: "FFE4")
    public static let serviceWrite = CBUUID(string: "FFE5")
    public static let characteristicWrite = CBUUID(string: "FFE9")
    public static let serviceAuth = CBUUID(string: "FFC0")
    public static let characteristicAuthWrite = CBUUID(string: "FFC1")
    public static let characteristicAuthNotify = CBUUID(string: "FFC2")
}

/// The Bluetooth link to the pump: connects, sets the link up, presents the Bluetooth password and
/// passes bytes both ways; it knows nothing of frames.
///
/// Setting up is a chain of steps, each started by the answer to the one before: the services, their
/// characteristics, the authorisation subscription, the password, the data subscription. Where the link
/// is in that chain is `LinkState`, and a step is taken only from the state before it, so an answer the
/// stack repeats starts nothing twice. A watchdog covers the whole setup.
///
/// Each attempt at a link is an `Attempt` of its own. The stack can still report on a link it has been
/// told to close, and a watchdog can fire after its link has ended: whatever does not belong to the
/// current attempt touches nothing.
///
/// Everything here runs on one queue, the one the stack answers on. A write comes from the driver's
/// queue: it is put on this queue and its caller waits for the stack's report.
///
/// The phone asks for the link and waits for the pump as long as it takes: an ask with no time limit
/// costs nothing, and the system brings the link up when the pump is in reach, also in the background.
/// A link that ends is asked for again, after the wait of `ApexBackoff`, for as long as a pump is paired.
public final class ApexBluetoothLink: NSObject, ApexLink, CBCentralManagerDelegate, CBPeripheralDelegate {

    /// Where the link is: from asking for it, through each setup step, to usable, and back to none.
    public enum LinkState: Equatable {
        case idle, connecting, linkUp, discovering, authorising, subscribing, ready
    }

    /// One attempt at a link, from asking for it to its end.
    private final class Attempt {
        let peripheral: CBPeripheral
        var write: CBCharacteristic?
        var notify: CBCharacteristic?
        var authWrite: CBCharacteristic?
        var authNotify: CBCharacteristic?
        /// Services whose characteristics have not come yet.
        var servicesLeft = 0
        /// Counts the watchdogs set on this attempt: a watchdog that is not the last one set does nothing.
        var watchdogCount = 0

        init(_ peripheral: CBPeripheral) {
            self.peripheral = peripheral
        }
    }

    /// How a link ended: what the wait before the next attempt is set from.
    private enum Ending {
        /// The driver let the link go or gave up on it; the stack answered all along.
        case letGo
        /// The stack said the link is gone: nothing of it is left on the radio.
        case stackDropped
        /// The setup did not finish in time, or the stack stopped answering on a usable link.
        case stackSilent
    }

    private let log: ApexLog
    private let preferences: ApexPreferences
    private let notifier: ApexNotifier
    private let trace: ApexTrace
    private let time: ApexTime

    /// The one queue of the link: the stack answers here, and everything of the link changes here.
    private let queue = DispatchQueue(label: "apex.bluetooth.link")
    private var central: CBCentralManager?
    private var current: Attempt?
    private lazy var backoff = ApexBackoff(now: { [time] in time.nowMs() })

    @Atomic private var linkState: LinkState = .idle
    @Atomic private var upAtMs = 0
    @Atomic private var lastHeardFromAt = 0
    @Atomic private var writeSucceeded = false

    /// The write waiting for the stack's report, nil when none. Changed on the link's queue only.
    private var writeDone: DispatchSemaphore?

    /// True while a pump is to be held: a link that ends is asked for again.
    private var wanted = false
    /// A new ask waits for the back-off: one is enough.
    private var retryWaiting = false

    /// Refusals of the Bluetooth password in a row, and the password refused: after
    /// `ApexConst.authMaxAttempts` the link is not asked for again until the password is changed.
    private var authFailures = 0
    private var authFailedFor: String?
    /// True once the user has been told that no password is entered, until one is.
    private var passwordMissingSaid = false

    public weak var listener: ApexLinkListener?

    /// Called on the link's queue when the pump refused the password of a pump being paired.
    public var onPasswordRefused: (() -> Void)?

    public init(_ log: ApexLog, _ preferences: ApexPreferences, _ notifier: ApexNotifier, _ trace: ApexTrace, _ time: ApexTime = SystemTime()) {
        self.log = log
        self.preferences = preferences
        self.notifier = notifier
        self.trace = trace
        self.time = time
        super.init()
    }

    // What the exchange asks

    public var isConnected: Bool { linkState == .ready }

    public var isConnecting: Bool { linkState != .idle && linkState != .ready }

    public var state: LinkState { linkState }

    public var linkUpAtMs: Int { upAtMs }

    /// How long the pump has been silent, milliseconds, -1 when nothing has arrived yet.
    public var quietForMs: Int { lastHeardFromAt == 0 ? -1 : time.nowMs() - lastHeardFromAt }

    public func noteHeartbeat() {
        lastHeardFromAt = time.nowMs()
    }

    /// Whether a Bluetooth password is entered: without one the driver does not work with the pump.
    public var isPasswordEntered: Bool { ApexBtPassword.isValid(preferences.btPassword) }

    /// Whether the driver may work with the pump: a password is entered. When none is, the user is told once.
    public func checkPassword() -> Bool {
        if isPasswordEntered {
            passwordMissingSaid = false
            return true
        }
        if !passwordMissingSaid {
            passwordMissingSaid = true
            log.error("Apex: no Bluetooth password is entered, not working with the pump")
            trace.event(.sess, "no_password")
            notifier.post(.passwordRefused, detail: "no Bluetooth password is entered", urgent: true)
        }
        return false
    }

    /// Hold the pump: ask for a link now, and again whenever it ends.
    public func connect(_ reason: String) {
        queue.async { [self] in
            wanted = true
            ask(reason)
        }
    }

    /// Let the pump go for good: the link is dropped and not asked for again until `connect`.
    public func release(_ reason: String) {
        queue.async { [self] in
            wanted = false
            end(reason, .letGo, nil)
        }
    }

    /// Drop the link, found dead or with no password; it is asked for again while a pump is held.
    public func drop(_ reason: String) {
        queue.async { [self] in end(reason, .letGo, nil) }
    }

    /// Write one payload and wait until the stack reports it done. One write at a time is the caller's
    /// to keep: every write goes through the exchange, which runs one at a time.
    ///
    /// - Returns: false when there is no usable link, or the write did not complete in time
    public func write(_ bytes: [UInt8]) -> Bool {
        let done = DispatchSemaphore(value: 0)
        var issued = false
        var attempt: Attempt?
        queue.sync {
            guard linkState == .ready, let link = current, let characteristic = link.write else { return }
            attempt = link
            let withResponse = characteristic.properties.contains(.write)
            writeSucceeded = false
            if withResponse {
                writeDone = done
                link.peripheral.writeValue(Data(bytes), for: characteristic, type: .withResponse)
            } else {
                // The stack gives no report for such a write: it is done when it is handed over.
                link.peripheral.writeValue(Data(bytes), for: characteristic, type: .withoutResponse)
                writeSucceeded = true
                done.signal()
            }
            issued = true
        }
        guard issued else {
            log.error("Apex: write attempted without a ready connection")
            return false
        }
        let startedAt = trace.now()
        if done.wait(timeout: .now() + .milliseconds(Self.writeTimeoutMs)) == .timedOut {
            log.error("Apex: write did not complete in time, ending the link")
            trace.event(.ble, "write", ["bytes": bytes.count, "ok": false, "why": "timeout"])
            // Its report may still come, and it names no write: on this link it would be taken for the next write's.
            queue.async { [self] in
                if writeDone === done { writeDone = nil }
                end("write timeout", .stackSilent, attempt)
            }
            return false
        }
        let ok = writeSucceeded
        trace.event(.ble, "write", ["bytes": bytes.count, "ok": ok, "ms": trace.since(startedAt)])
        return ok
    }

    // Bringing the link up

    /// Ask for a link when one may be asked for now; why not is said in the log. On the link's queue.
    private func ask(_ reason: String) {
        guard wanted, linkState == .idle else { return }
        if central == nil {
            // The stack answers with its state at once; the ask is made again from there.
            central = CBCentralManager(delegate: self, queue: queue)
            return
        }
        guard let central, central.state == .poweredOn else {
            log.debug("Apex: the phone's Bluetooth is not on, the link waits for it")
            return
        }
        guard ApexFrame.isValidSerial(preferences.serialNumber) else {
            log.error("Apex: serial number is not configured, cannot connect")
            return
        }
        guard checkPassword() else { return }
        let password = preferences.btPassword
        // A different password is a different question, with tries of its own.
        if password != authFailedFor {
            authFailures = 0
            authFailedFor = password
        }
        if authFailures >= ApexConst.authMaxAttempts {
            log.debug("Apex: the pump refused this Bluetooth password too many times, not trying again until it is changed")
            return
        }
        let waitMs = backoff.remainingMs
        if waitMs > 0 {
            askAgain(afterMs: waitMs)
            return
        }
        guard let identifier = UUID(uuidString: preferences.pumpAddress),
              let peripheral = central.retrievePeripherals(withIdentifiers: [identifier]).first else {
            log.error("Apex: the phone does not know the paired pump any more, it has to be paired again")
            trace.event(.sess, "refused", ["why": "no_address"])
            return
        }
        log.debug("Apex: connect, reason \(reason)")
        trace.sessionOpen(reason)
        let attempt = Attempt(peripheral)
        current = attempt
        linkState = .connecting
        peripheral.delegate = self
        trace.event(.ble, "connecting")
        central.connect(peripheral, options: nil)
    }

    private func askAgain(afterMs: Int) {
        if retryWaiting { return }
        retryWaiting = true
        queue.asyncAfter(deadline: .now() + .milliseconds(afterMs + 50)) { [self] in
            retryWaiting = false
            ask("again")
        }
    }

    /// Take the current attempt one step on, from `from` to `to`.
    ///
    /// - Returns: false when `attempt` is not the current one or is not at `from`: the step is not the caller's
    private func advance(_ attempt: Attempt, from: LinkState, to: LinkState) -> Bool {
        guard current === attempt, linkState == from else { return false }
        linkState = to
        return true
    }

    /// The attempt this peripheral's answers belong to, nil for a link already ended.
    private func mine(_ peripheral: CBPeripheral, _ what: String) -> Attempt? {
        if let attempt = current, attempt.peripheral === peripheral { return attempt }
        trace.event(.ble, "stale_callback", ["what": what])
        return nil
    }

    /// Give up on a setup that is going nowhere. The ask for the link itself has no time limit.
    private func armWatchdog(_ attempt: Attempt) {
        attempt.watchdogCount += 1
        let count = attempt.watchdogCount
        queue.asyncAfter(deadline: .now() + .milliseconds(Self.setupTimeoutMs)) { [self] in
            guard current === attempt, attempt.watchdogCount == count, linkState != .ready else { return }
            log.error("Apex: the link was not set up in \(Self.setupTimeoutMs)ms, gave up")
            trace.event(.ble, "connect_timeout", ["ms": Self.setupTimeoutMs])
            end("setup timeout", .stackSilent, attempt)
        }
    }

    /// End the link and report its end exactly once, whoever asked for it.
    ///
    /// - Parameter attempt: the attempt the caller belongs to, nil for whatever link there is: a watchdog
    ///   or a step of a link already ended ends nothing
    private func end(_ reason: String, _ ending: Ending, _ attempt: Attempt?) {
        guard let ended = current, attempt == nil || attempt === ended else { return }
        let wasReady = linkState == .ready
        let stackSilent = ending == .stackSilent
        current = nil
        linkState = .idle
        upAtMs = 0
        lastHeardFromAt = 0
        ended.watchdogCount += 1
        let wait = backoff.afterEnd(wasReady: wasReady && !stackSilent, stackAnswered: !stackSilent, released: ending != .stackDropped)
        if wait > 0 {
            trace.event(.ble, "backoff_set", ["why": reason, "answered": !stackSilent, "after": backoff.failures, "ms": wait])
        }
        if ending != .stackDropped { central?.cancelPeripheralConnection(ended.peripheral) }
        // Release a write that will never complete, so its caller fails at once.
        writeDone?.signal()
        writeDone = nil
        log.debug("Apex: the link ended, \(reason)")
        trace.sessionClose(reason)
        listener?.onLinkDown()
        if wanted { askAgain(afterMs: backoff.remainingMs) }
    }

    /// The pump would not take the Bluetooth password, or asks for one: the link ends, and the user is told,
    /// since nothing improves by itself and only the pump shows the right one.
    private func refused(_ reason: String, _ attempt: Attempt) {
        end(reason, .letGo, attempt)
        if let told = onPasswordRefused {
            log.error("Apex: the pump refused the password entered for pairing")
            trace.event(.sess, "auth_rejected", ["pairing": true])
            wanted = false
            told()
            return
        }
        // After a password change, try the other reading once rather than give up: the pump can have
        // taken the payload literally, and the password cannot be read back.
        let alternate = preferences.btPasswordAlternate
        preferences.btPasswordAlternate = ""
        if !alternate.isEmpty && alternate != preferences.btPassword {
            log.warn("Apex: the pump refused the password its last change asked for, presenting the payload read literally instead")
            trace.event(.sess, "auth_alternate")
            preferences.btPassword = alternate
            return
        }
        authFailures += 1
        let givenUp = authFailures >= ApexConst.authMaxAttempts
        log.error("Apex: the pump refused the configured Bluetooth password, attempt \(authFailures)" + (givenUp ? ", not trying again until it is changed" : ""))
        trace.event(.sess, "auth_rejected", ["attempt": authFailures, "givenUp": givenUp])
        notifier.post(.passwordRefused, detail: givenUp ? "the pump refused the Bluetooth password too many times" : "the pump refused the Bluetooth password", urgent: true)
    }

    // The stack's answers: the phone's Bluetooth

    public func centralManagerDidUpdateState(_ central: CBCentralManager) {
        if central.state == .poweredOn {
            ask("bluetooth on")
            return
        }
        // The phone's Bluetooth going off ends the link at once: the stack reports nothing for it.
        if linkState != .idle {
            log.error("Apex: the phone's Bluetooth is going off, the link is gone")
            trace.event(.ble, "adapter_off", ["state": central.state.rawValue])
            end("bluetooth off", .stackDropped, nil)
        }
    }

    public func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        guard let attempt = mine(peripheral, "connected") else { return }
        guard advance(attempt, from: .connecting, to: .linkUp) else { return }
        upAtMs = time.nowMs()
        // The pump answered: the setup gets a window of its own from here.
        armWatchdog(attempt)
        log.debug("Apex: connected, discovering services")
        trace.event(.ble, "gatt_connected")
        guard advance(attempt, from: .linkUp, to: .discovering) else { return }
        peripheral.discoverServices([GattAttributes.serviceNotify, GattAttributes.serviceWrite, GattAttributes.serviceAuth])
    }

    public func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        guard let attempt = mine(peripheral, "connect failed") else { return }
        log.error("Apex: the link did not come up, \(Self.text(error))")
        end("connect failed", .stackDropped, attempt)
    }

    public func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        guard let attempt = mine(peripheral, "disconnected") else { return }
        log.debug("Apex: disconnected, \(Self.text(error))")
        trace.event(.ble, "gatt_disconnected", ["why": Self.text(error)])
        end("stack: \(Self.text(error))", .stackDropped, attempt)
    }

    // The stack's answers: the setup steps

    public func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        guard let attempt = mine(peripheral, "services"), linkState == .discovering else { return }
        if let error {
            log.error("Apex: service discovery failed, \(Self.text(error))")
            trace.event(.ble, "discovery_failed", ["why": Self.text(error)])
            end("discovery failed", .letGo, attempt)
            return
        }
        let services = peripheral.services ?? []
        attempt.servicesLeft = services.count
        if services.isEmpty {
            end("characteristics missing", .letGo, attempt)
            return
        }
        for service in services { peripheral.discoverCharacteristics(nil, for: service) }
    }

    public func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        guard let attempt = mine(peripheral, "characteristics"), linkState == .discovering else { return }
        if let error {
            log.error("Apex: characteristic discovery failed, \(Self.text(error))")
            end("discovery failed", .letGo, attempt)
            return
        }
        for characteristic in service.characteristics ?? [] {
            switch characteristic.uuid {
            case GattAttributes.characteristicNotify: attempt.notify = characteristic
            case GattAttributes.characteristicWrite: attempt.write = characteristic
            case GattAttributes.characteristicAuthWrite: attempt.authWrite = characteristic
            case GattAttributes.characteristicAuthNotify: attempt.authNotify = characteristic
            default: break
            }
        }
        attempt.servicesLeft -= 1
        if attempt.servicesLeft > 0 { return }
        guard advance(attempt, from: .discovering, to: .authorising) else { return }
        guard let notify = attempt.notify, attempt.write != nil else {
            log.error("Apex: expected characteristics not found")
            end("characteristics missing", .letGo, attempt)
            return
        }
        // A password is set: it goes first, the pump refuses the data subscription until it has it. With none set,
        // 000000, the authorisation service is not touched.
        if let authNotify = attempt.authNotify, attempt.authWrite != nil, preferences.btPassword != ApexBtPassword.none {
            log.debug("Apex: characteristics resolved, authorising")
            peripheral.setNotifyValue(true, for: authNotify)
            return
        }
        // No password set, or no authorisation service: the data subscription at once. A pump that has a
        // password after all refuses it, and the user is told.
        guard advance(attempt, from: .authorising, to: .subscribing) else { return }
        trace.event(.ble, attempt.authNotify != nil ? "auth_skipped" : "auth_absent")
        log.debug("Apex: characteristics resolved, subscribing")
        peripheral.setNotifyValue(true, for: notify)
    }

    public func peripheral(_ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic, error: Error?) {
        guard let attempt = mine(peripheral, "subscription") else { return }
        let isAuth = characteristic.uuid == GattAttributes.characteristicAuthNotify
        if let error {
            // The pump asking for a password, said by name.
            if !isAuth, (error as? CBATTError)?.code == .writeNotPermitted {
                log.error("Apex: the pump refused to enable notifications, it is asking for a Bluetooth password")
                trace.event(.ble, "auth", ["ok": false, "why": "not_permitted"])
                refused("password required", attempt)
                return
            }
            log.error("Apex: subscribing to notifications failed, \(Self.text(error))")
            end("subscribe failed", .letGo, attempt)
            return
        }
        if isAuth {
            guard linkState == .authorising else { return }
            writePassword(attempt)
            return
        }
        guard advance(attempt, from: .subscribing, to: .ready) else { return }
        attempt.watchdogCount += 1
        // A new link has had no heartbeat yet: its silence is counted from now.
        lastHeardFromAt = time.nowMs()
        // The stored password is the one just accepted: no second reading any more.
        preferences.btPasswordAlternate = ""
        authFailures = 0
        log.debug("Apex: ready")
        trace.event(.ble, "ready")
        trace.event(.sess, "ready")
        listener?.onLinkUp()
    }

    /// Present the Bluetooth password; the pump answers with a notification.
    private func writePassword(_ attempt: Attempt) {
        guard let characteristic = attempt.authWrite else {
            end("characteristics missing", .letGo, attempt)
            return
        }
        guard let value = try? ApexBtPassword.authValue(preferences.btPassword) else {
            log.error("Apex: the configured Bluetooth password is unusable")
            refused("password unusable", attempt)
            return
        }
        attempt.peripheral.writeValue(Data(value), for: characteristic, type: .withResponse)
    }

    public func peripheral(_ peripheral: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic, error: Error?) {
        guard let attempt = mine(peripheral, "write") else { return }
        // The password's outcome arrives as a notification: this write releases no exchange.
        if characteristic.uuid == GattAttributes.characteristicAuthWrite {
            if let error {
                log.error("Apex: could not send the Bluetooth password, \(Self.text(error))")
                trace.event(.ble, "auth", ["ok": false, "why": "write failed"])
                end("password write failed", .letGo, attempt)
            }
            return
        }
        if let error {
            log.error("Apex: characteristic write failed, \(Self.text(error))")
            trace.event(.ble, "send_error", ["why": Self.text(error)])
        }
        writeSucceeded = error == nil
        writeDone?.signal()
        writeDone = nil
    }

    public func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        guard let attempt = mine(peripheral, "notification"), let value = characteristic.value else { return }
        // One notification, by the characteristic that sent it: the password's answer is not a frame.
        if characteristic.uuid == GattAttributes.characteristicAuthNotify {
            authAnswered(attempt, Array(value))
            return
        }
        lastHeardFromAt = time.nowMs()
        listener?.onDataReceived(Array(value))
    }

    private func authAnswered(_ attempt: Attempt, _ value: [UInt8]) {
        guard value.first == ApexBtPassword.accepted else {
            log.error("Apex: the pump refused the Bluetooth password")
            trace.event(.ble, "auth", ["ok": false, "answer": value.first.map { Int($0) }])
            refused("password refused", attempt)
            return
        }
        guard advance(attempt, from: .authorising, to: .subscribing) else { return }
        trace.event(.ble, "auth", ["ok": true])
        guard let notify = attempt.notify else {
            end("characteristics missing", .letGo, attempt)
            return
        }
        log.debug("Apex: password accepted, subscribing")
        attempt.peripheral.setNotifyValue(true, for: notify)
    }

    private static func text(_ error: Error?) -> String {
        error.map { "\($0.localizedDescription)" } ?? "no error"
    }

    private static let writeTimeoutMs = 5_000
    /// How long the setup after the pump answered may take: long past any real setup.
    private static let setupTimeoutMs = 15_000
}

/// Finding the pump, and nothing else.
///
/// Separate from `ApexBluetoothLink`, which is about talking to a pump already chosen: this one only
/// reports what is advertising nearby, and it is the screen that decides which of those is the pump
/// the user meant. The advertised name is preferred over the device's own, which can come from the
/// system's memory of an earlier time.
public final class ApexScanner: NSObject, CBCentralManagerDelegate {

    /// One device heard: its name, what the phone knows it by (stored as the pump's address), and
    /// the signal of the advertisement, nil when the phone reports none.
    public struct Found: Equatable {
        public let name: String
        public let address: String
        /// The advertisement's signal, dBm; nil when the phone reported none (CoreBluetooth's
        /// 127 means unavailable, not a strength).
        public let signal: Int?

        public init(name: String, address: String, signal: Int? = nil) {
            self.name = name
            self.address = address
            self.signal = signal
        }
    }

    /// The services a scan looks for: only a peripheral offering the notify service is looked for.
    public static let scanServices: [CBUUID] = [GattAttributes.serviceNotify]

    /// How often one peripheral is passed on, milliseconds: advertisements arrive far faster than the
    /// screen can use them, and each pass is a hop to the main queue. The first advertisement of a
    /// peripheral always passes at once, so the pairing screen does not wait.
    struct Throttle {
        private var seen: [String: Int] = [:]
        private let windowMs: Int

        init(windowMs: Int = 250) {
            self.windowMs = windowMs
        }

        /// The advertisement to pass on, or nothing when this peripheral was passed on within the
        /// window: held advertisements are dropped, and the next pass carries the first
        /// advertisement after the window.
        mutating func offer(_ found: Found, nowMs: Int) -> Found? {
            let key = found.address
            if let lastForwardedMs = seen[key] {
                let elapsed = nowMs - lastForwardedMs
                if elapsed >= 0 && elapsed < windowMs { return nil }
            }
            seen[key] = nowMs
            return found
        }

        mutating func reset() {
            seen.removeAll()
        }
    }

    let queue = DispatchQueue(label: "apex.bluetooth.scan")
    private var central: CBCentralManager?
    private var onFound: ((Found) -> Void)?
    private var scanning = false
    var throttle = Throttle()
    private let nowMs: () -> Int

    public init(nowMs: @escaping () -> Int = { Int((Date().timeIntervalSince1970 * 1000.0).rounded(.down)) }) {
        self.nowMs = nowMs
        super.init()
    }

    /// Start to listen; `onFound` is called on the main queue for every device heard that has a name.
    public func start(onFound: @escaping (Found) -> Void) {
        queue.async { [self] in
            self.onFound = onFound
            scanning = true
            if central == nil {
                central = CBCentralManager(delegate: self, queue: queue)
            } else {
                scanIfOn()
            }
        }
    }

    public func stop() {
        queue.async { [self] in
            scanning = false
            onFound = nil
            throttle.reset()
            if central?.state == .poweredOn { central?.stopScan() }
        }
    }

    private func scanIfOn() {
        guard scanning, let central, central.state == .poweredOn else { return }
        central.scanForPeripherals(withServices: Self.scanServices, options: nil)
    }

    public func centralManagerDidUpdateState(_ central: CBCentralManager) {
        scanIfOn()
    }

    public func centralManager(
        _ central: CBCentralManager, didDiscover peripheral: CBPeripheral, advertisementData: [String: Any], rssi RSSI: NSNumber
    ) {
        guard let name = (advertisementData[CBAdvertisementDataLocalNameKey] as? String) ?? peripheral.name else { return }
        let found = Found(
            name: name.trimmingCharacters(in: .whitespacesAndNewlines),
            address: peripheral.identifier.uuidString,
            signal: Self.signal(fromRSSI: RSSI.intValue)
        )
        guard let forward = throttle.offer(found, nowMs: nowMs()) else { return }
        let tell = onFound
        DispatchQueue.main.async { tell?(forward) }
    }

    static func signal(fromRSSI rssi: Int) -> Int? {
        rssi == 127 || rssi == 0 ? nil : rssi
    }
}
#endif
