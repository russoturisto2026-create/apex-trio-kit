/// What a notice to the user is about. Every notice is posted and kept in the treatment history.
public enum NoticeKind: String, Equatable {

    /// The pump did not write one bolus record; the amount was taken from the bolus field of the daily statistics.
    case journalFault
    /// The pump did not write one bolus record, and the daily statistics do not tell its amount: nothing was written.
    case journalFaultUnknown
    /// When the journal is read whole, one day has more than one faulty record: what its bolus field leaves went to the first of them.
    case faultsShared
    /// Our bolus left no record: by the move of the statistics the pump delivered what is written, nothing as a rule.
    case oursNoRecord
    /// The pump reported a bolus of more than its reservoir held: nothing was written.
    case implausibleRow
    /// The bolus records did not sum to the statistics and no record could take the rest: a line is drawn, the loop opened.
    case journalMismatch
    /// A second line in one day: a serious error of the driver, the user is asked to tell the developer.
    case journalMismatchAgain
}

/// What the account asks the host app to put into its history. The account knows nothing of the
/// app; it hands these out and the app's side of the driver carries them.
public enum HostWrite: Equatable {

    case bolus(Bolus)
    case earlyBolus(EarlyBolus)
    case tbr(Tbr)
    case stopTbr(StopTbr)
    case notice(Notice)
    case refill(Refill)
    case journalFailed(JournalFailed)
    /// The loop opened: the bolus account could not be settled, see `MismatchLine` and `JournalFailure`.
    case openLoop

    /// The type of an ordinary bolus row and of an ordinary temporary basal row.
    public static let normal = "NORMAL"

    /// The type of the temporary basal row of a pump that gives nothing, see `SuspendRow`.
    public static let suspension = "PUMP_SUSPEND"

    /// One bolus row, final. `type` is the bolus type by name: NORMAL, SMB or PRIMING. `pumpId` is the
    /// key of the pump's record; nil for a bolus of ours that has none. `tempId` names the row written
    /// when the pump accepted our bolus, see `EarlyBolus`: that row is set to this one; nil for a bolus of
    /// somebody else. `slowSpeed`: the bolus speed of the pump when we ordered the bolus; nil when it is not
    /// known, as for a bolus of somebody else.
    public struct Bolus: Equatable {

        public var pumpId: Int?
        public var timestampMs: Int
        public var amountUnits: Double
        public var type: String
        public var tempId: Int?
        public var slowSpeed: Bool?

        public init(
            pumpId: Int?, timestampMs: Int, amountUnits: Double, type: String, tempId: Int? = nil, slowSpeed: Bool? = nil
        ) {
            self.pumpId = pumpId
            self.timestampMs = timestampMs
            self.amountUnits = amountUnits
            self.type = type
            self.tempId = tempId
            self.slowSpeed = slowSpeed
        }
    }

    /// The row of our bolus written the moment the pump accepted it, at the ordered dose, under the temporary number `tempId`.
    /// `uncertain`: the pump did not answer, the bolus may have been delivered; the row is written all the same, and
    /// the `Bolus` with this `tempId` settles it. `slowSpeed` as in `Bolus`.
    public struct EarlyBolus: Equatable {

        public var tempId: Int
        public var timestampMs: Int
        public var amountUnits: Double
        public var type: String
        public var uncertain: Bool
        public var slowSpeed: Bool?

        public init(
            tempId: Int, timestampMs: Int, amountUnits: Double, type: String, uncertain: Bool = false, slowSpeed: Bool? = nil
        ) {
            self.tempId = tempId
            self.timestampMs = timestampMs
            self.amountUnits = amountUnits
            self.type = type
            self.uncertain = uncertain
            self.slowSpeed = slowSpeed
        }
    }

    /// One temporary basal row, or a change of one with the same `pumpId`. `rate` is U/h when
    /// `isAbsolute`, else percent. `type` is the temporary basal type by name, `normal` or `suspension`.
    public struct Tbr: Equatable {

        public var pumpId: Int
        public var startMs: Int
        public var rate: Double
        public var isAbsolute: Bool
        public var durationMs: Int
        public var type: String

        public init(pumpId: Int, startMs: Int, rate: Double, isAbsolute: Bool, durationMs: Int, type: String) {
            self.pumpId = pumpId
            self.startMs = startMs
            self.rate = rate
            self.isAbsolute = isAbsolute
            self.durationMs = durationMs
            self.type = type
        }
    }

    /// The running temporary basal row ends at `endMs`; the moment also names the end, so that it is written once.
    public struct StopTbr: Equatable {

        public var endMs: Int

        public init(endMs: Int) {
            self.endMs = endMs
        }
    }

    /// Something the user should be told: what it is about, and what the text shows: `units` and the moment `atMs`.
    public struct Notice: Equatable {

        public var kind: NoticeKind
        public var units: Double
        public var atMs: Int
        public var fromMs: Int

        public init(_ kind: NoticeKind, units: Double = 0.0, atMs: Int = 0, fromMs: Int = 0) {
            self.kind = kind
            self.units = units
            self.atMs = atMs
            self.fromMs = fromMs
        }
    }

    /// A refill the pump recorded at `atMs`, `units` primed: a filled cannula when `cannula`, else a new reservoir
    /// with its tubing. The same one is handed out again at every read of the journal: the app writes it only when
    /// it is later than the last change of its kind.
    public struct Refill: Equatable {

        public var atMs: Int
        public var cannula: Bool
        public var units: Double

        public init(atMs: Int, cannula: Bool, units: Double) {
            self.atMs = atMs
            self.cannula = cannula
            self.units = units
        }
    }

    /// The bolus journal of the pump failed, see `JournalFailure`: our boluses, the pump's journal and its statistics
    /// from `fromMs` to `atMs`, U; `statisticsUnits` nil when they do not tell. `match`: the three are the same.
    public struct JournalFailed: Equatable {

        public var oursUnits: Double
        public var journalUnits: Double
        public var statisticsUnits: Double?
        public var fromMs: Int
        public var atMs: Int
        public var match: Bool

        public init(oursUnits: Double, journalUnits: Double, statisticsUnits: Double?, fromMs: Int, atMs: Int, match: Bool) {
            self.oursUnits = oursUnits
            self.journalUnits = journalUnits
            self.statisticsUnits = statisticsUnits
            self.fromMs = fromMs
            self.atMs = atMs
            self.match = match
        }
    }

    /// The bolus row this write is, or nil for any other write.
    public var bolusRow: Bolus? {
        if case let .bolus(row) = self { return row }
        return nil
    }
}
