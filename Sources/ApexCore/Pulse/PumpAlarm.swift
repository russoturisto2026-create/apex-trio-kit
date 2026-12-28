/// The pump's alarm, told in the app: an urgent alert while the status shows one, taken away when the user clears it
/// on the pump. Under an alarm the pump takes no bolus and no change until it is cleared on the pump itself; the
/// basal goes on under most alarms, see `SuspendRow`. The pump tells nothing of it by itself, so the status read is
/// where it is seen.
public final class PumpAlarm {

    private let log: ApexLog
    private let notifier: ApexNotifier

    /// The codes told last; nil before the first status: an alert of an app that ran before may still be shown.
    @Atomic private var told: [Int]?

    public init(_ log: ApexLog, _ notifier: ApexNotifier) {
        self.log = log
        self.notifier = notifier
    }

    /// The alarm codes the status shows now.
    public func seen(_ codes: [Int]) {
        let before = told
        if codes == before { return }
        told = codes
        notifier.dismiss(.pumpAlarm)
        if codes.isEmpty {
            if before != nil { log.info("Apex: the pump's alarm was cleared on the pump") }
            return
        }
        let names = Self.names(codes)
        log.error("Apex: the pump has an alarm: \(codes) (\(names))")
        notifier.post(
            .pumpAlarm, detail: "Pump alarm: \(names). No bolus and no change go through until the alarm is cleared on the pump.",
            urgent: true
        )
    }

    /// The pump is forgotten: its alert goes, and the next status read tells its alarms anew.
    public func forget() {
        told = nil
        notifier.dismiss(.pumpAlarm)
    }

    /// The alarms of `codes` by name, in their order.
    public static func names(_ codes: [Int]) -> String {
        codes.map { nameOf($0) }.joined(separator: ", ")
    }

    private static func nameOf(_ code: Int) -> String {
        switch code {
        case 1: return "low battery"
        case 2: return "time to measure glucose"
        case 3: return "low insulin"
        case 8: return "no delivery (occlusion)"
        case 11: return "motor error"
        case 13: return "reservoir empty"
        case 14: return "daily limit reached"
        default: return "code \(code)"
        }
    }
}
