import ApexCore
import Foundation
import LoopKit

/// An error of the kit with its text, for the app to show.
struct ApexKitError: LocalizedError {

    let text: String

    init(_ text: String) {
        self.text = text
    }

    var errorDescription: String? { text }
}

/// The driver's alerts and notices as alerts of the app, with their texts.
final class ApexAlerts: ApexNotifier {

    var issue: ((LoopKit.Alert) -> Void)?
    var retract: ((LoopKit.Alert.Identifier) -> Void)?

    /// The identifier of the alert that tells the bolus account is open.
    static let accountOpen = "accountOpen"

    static func identifier(_ name: String) -> LoopKit.Alert.Identifier {
        LoopKit.Alert.Identifier(managerIdentifier: ApexPumpManager.pluginIdentifier, alertIdentifier: name)
    }

    func post(_ alert: ApexAlert, detail: String, urgent: Bool) {
        show(alert.rawValue, title: Self.title(alert), body: detail, urgent: urgent)
    }

    func dismiss(_ alert: ApexAlert) {
        retract?(Self.identifier(alert.rawValue))
    }

    /// A notice of the bolus account. Each is its own alert, named by its kind and its moment.
    func notice(_ notice: HostWrite.Notice) {
        let time = DateFormatter.localizedString(from: ApexHostRows.date(notice.atMs), dateStyle: .none, timeStyle: .short)
        let units = String(format: "%.3f", notice.units)
        let body: String
        switch notice.kind {
        case .journalFault:
            body = "The pump did not write the record of one bolus near \(time). Its amount, \(units) U, was taken from the pump's daily statistics."
        case .journalFaultUnknown:
            body = "The pump did not write the record of one bolus near \(time), and its statistics do not tell the amount. Nothing was written for it."
        case .faultsShared:
            body = "One day has more than one bolus record the pump did not write. \(units) U of that day went to the first of them, near \(time)."
        case .oursNoRecord:
            body = "The bolus ordered at \(time) left no record on the pump. By the pump's statistics it delivered \(units) U."
        case .implausibleRow:
            body = "The pump reported a bolus of \(units) U near \(time), more than its reservoir held. Nothing was written for it."
        case .journalMismatch:
            body = "The bolus records of the pump do not sum to its statistics: \(units) U has no record. No insulin command goes until you have read this."
        case .journalMismatchAgain:
            body = "The bolus records did not sum to the statistics a second time in one day, by \(units) U. This is an error of the driver: please tell the developer."
        }
        show("\(notice.kind.rawValue)-\(notice.atMs)", title: "Apex: bolus account", body: body, urgent: false)
    }

    /// The bolus journal of the pump failed: the three numbers, see `HostWrite.JournalFailed`. Numbers that match need no alarm.
    func journalFailed(_ failed: HostWrite.JournalFailed) {
        let since = DateFormatter.localizedString(from: ApexHostRows.date(failed.fromMs), dateStyle: .short, timeStyle: .short)
        let ours = String(format: "%.3f", failed.oursUnits)
        let journal = String(format: "%.3f", failed.journalUnits)
        let statistics = failed.statisticsUnits.map { String(format: "%.3f U", $0) } ?? "unknown"
        let outcome = failed.match
            ? "The numbers match, the loop goes on. Check the boluses."
            : "The numbers do not match, IOB may be wrong. Check the treatments and correct them by hand if needed."
        show(
            "journalFailed-\(failed.atMs)", title: "Apex: the pump's bolus journal failed",
            body: "Records in it are lost or changed. Since \(since): boluses of the app \(ours) U, the pump's journal \(journal) U, " +
                "its statistics \(statistics). \(outcome) Send the log to the developer.",
            urgent: !failed.match
        )
    }

    /// The bolus account could not be settled: the app has no way to open its loop from a pump, so the
    /// kit takes no insulin command until the user has read this alert.
    func accountOpened() {
        show(
            Self.accountOpen, title: "Apex: bolus account not settled",
            body: "The driver could not settle the bolus account of the pump. It takes no bolus and no temporary basal until you confirm this alert. Check the pump's history first.",
            urgent: true
        )
    }

    private func show(_ name: String, title: String, body: String, urgent: Bool) {
        let content = LoopKit.Alert.Content(title: title, body: body, acknowledgeActionButtonLabel: "OK")
        issue?(LoopKit.Alert(
            identifier: Self.identifier(name), foregroundContent: content, backgroundContent: content, trigger: .immediate,
            interruptionLevel: urgent ? .critical : .timeSensitive
        ))
    }

    private static func title(_ alert: ApexAlert) -> String {
        switch alert {
        case .pumpNoAnswer: return "Apex: the pump does not answer"
        case .codeFault: return "Apex: error of the driver"
        case .startFailed: return "Apex: no start with the pump"
        case .unsupportedPump: return "Apex: this pump is not supported"
        case .limitsBelowHost: return "Apex: the pump's limits are too low"
        case .passwordRefused: return "Apex: the pump refused the password"
        case .pumpSettings: return "Apex: pump settings"
        case .pumpAlarm: return "Apex: pump alarm"
        case .versionUnread: return "Apex: the pump's version was not read"
        }
    }
}

/// The progress of our bolus, as the app's bolus screen reads it.
final class ApexBolusProgress: DoseProgressReporter {

    private final class Weak {
        weak var observer: DoseProgressObserver?

        init(_ observer: DoseProgressObserver) {
            self.observer = observer
        }
    }

    private let lock = NSLock()
    private var observers: [Weak] = []
    private var value = DoseProgress(deliveredUnits: 0.0, percentComplete: 0.0)
    private let queue: DispatchQueue

    init(reportingOn queue: DispatchQueue) {
        self.queue = queue
    }

    var progress: DoseProgress {
        lock.lock()
        defer { lock.unlock() }
        return value
    }

    func addObserver(_ observer: DoseProgressObserver) {
        lock.lock()
        observers.removeAll { $0.observer == nil }
        observers.append(Weak(observer))
        lock.unlock()
    }

    func removeObserver(_ observer: DoseProgressObserver) {
        lock.lock()
        observers.removeAll { $0.observer == nil || $0.observer === observer }
        lock.unlock()
    }

    /// The pump reported `delivered` U of the `ordered` U.
    func update(delivered: Double, ordered: Double) {
        lock.lock()
        value = DoseProgress(deliveredUnits: delivered, percentComplete: ordered > 0.0 ? min(delivered / ordered, 1.0) : 1.0)
        let told = observers.compactMap { $0.observer }
        lock.unlock()
        queue.async { told.forEach { $0.doseProgressReporterDidUpdate(self) } }
    }
}
