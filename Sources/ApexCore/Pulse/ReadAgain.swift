/// One journal as read at a heartbeat: the answer, and whether it came with the same broken-looking
/// record at every read, see `ReadAgain`. The statistics use it: the basal waits, the screen tells it.
public struct JournalRead<Record> {

    public let answer: ApexJournalAnswer<Record>
    public let repeatedBroken: Bool

    public init(_ answer: ApexJournalAnswer<Record>, repeatedBroken: Bool) {
        self.answer = answer
        self.repeatedBroken = repeatedBroken
    }
}

/// One rule for reading an object of the pump again, whatever the object.
///
/// The problem. One read does not always bring what the pump holds. The Bluetooth module of the pump
/// now and then swallows an answer; an answer can fail its CRC; a frame can come that does not decode;
/// the heartbeat can lie over the answer; an answer of several frames can come with no record at all;
/// a cell of a journal can come broken once, and show its record at the next read. A number taken from
/// such a read becomes a row in the host app, or a read that is simply dropped leaves the account a
/// heartbeat behind.
///
/// When it applies. Every read of every object, and only reads: a command is never sent twice, a second
/// send would be a second order. Single objects (Status V1, Status V2, the last finished temporary basal)
/// are asked again inside the exchange, see `ReadRule.asksAgain`. Answers of several frames (the bolus
/// journal, the daily statistics, the basal profiles) are read again here, see `journal` and
/// `ReadRule.untilAnswered`. Waiting for our own command to take is not this rule: the answer is sound
/// there, the pump is only not done yet, see `AwaitResult`.
///
/// The way out. One number of reads for every object, `ReadRule.reads`. A read is made again when it
/// brought nothing sound: no answer, a CRC that fails, a frame that does not decode or is refused, the
/// heartbeat over the answer, an answer with no record, an answer with a place whose record did not come,
/// an answer whose records are out of order or came twice (a late record of the read before stands on top),
/// a record that looks broken or that the pump cannot have written, see `BrokenRecord`. Then:
/// - a sound answer is taken at once;
/// - each broken record came sound at an earlier read, by its number in the journal, and the records sound
///   in both reads are the same: the answer is taken with those records, see `patched`;
/// - all reads answered and the same, byte for byte, with a broken-looking record: such a record does
///   not flicker, it is what the pump holds, handed on marked, for the reconciliation to judge;
/// - the answers kept changing, or not every read was answered, or a record was missing or out of order
///   every time: the object is not read this time, and the next heartbeat reads it again. An
///   answer with a record missing is never taken: the daily statistics without today would make yesterday
///   the day the next heartbeat counts from. Nor is one out of order: its first record may not be the newest. The daily statistics
///   come by their numbers, see `ApexManager.readDailyStats`.
///
/// An answer whose count of records is 0 is an empty journal: a state of the pump, taken at once. An
/// answer whose count says there are records, and none of them could be read, brings nothing.
///
/// Three reads in a row that brought nothing at all (no answer, or an answer with no record read) are a pump
/// that does not work, whatever was read: a fourth read would not help, and no command may go to such a
/// pump. The pump is taken as not working, see `PumpDown`: what runs now ends as not done, a bolus or
/// a temporary basal as a command not carried out.
public enum ReadAgain {

    /// One answer of several frames, `what`, read by `read` again while it brings nothing sound, see the
    /// rules above. `brokenIn` gives the broken-looking records of an answer, empty when all look sound.
    /// Nil when it is not read this time.
    public static func journal<Record>(
        _ log: ApexLog,
        what: String,
        read: () -> ApexJournalAnswer<Record>?,
        notWorking: (String) -> Void,
        brokenIn: (ApexJournalAnswer<Record>) -> [ApexRead<Record>]
    ) -> JournalRead<Record>? {
        let reads = ReadRule.reads
        var earlier: [ApexJournalAnswer<Record>] = []
        var last: ApexJournalAnswer<Record>?
        var sameRun = 0
        var answered = 0
        var holed = 0
        for attempt in 1...reads {
            guard let answer = read() else {
                log.warn("Apex: the \(what) read \(attempt) of \(reads) got no answer")
                continue
            }
            if answer.empty {
                log.info("Apex: the \(what) holds no record, read \(attempt) of \(reads)")
                return JournalRead(answer, repeatedBroken: false)
            }
            if answer.entries.isEmpty {
                log.warn("Apex: the \(what) read \(attempt) of \(reads) got no record it could read, taken as silence")
                continue
            }
            if answer.lost > 0 {
                log.warn("Apex: the \(what) read \(attempt) of \(reads) came with \(answer.lost) record(s) missing, read again")
                holed += 1
                continue
            }
            if !answer.inOrder {
                log.warn("Apex: the \(what) read \(attempt) of \(reads) came out of order, records \(answer.entries.map { $0.frame.recordIndex }), read again")
                holed += 1
                continue
            }
            answered += 1
            let broken = brokenIn(answer)
            if broken.isEmpty { return JournalRead(answer, repeatedBroken: false) }
            for record in broken {
                log.warn("Apex: the \(what) answer has a record that looks broken at position \(record.frame.recordIndex), read \(attempt) of \(reads): \(ApexFrame.hex(record.frame.raw))")
            }
            if let whole = patched(answer, earlier: earlier, brokenIn: brokenIn) {
                log.info("Apex: the \(what) records broken at read \(attempt) came sound at an earlier read, taken from it")
                return JournalRead(whole, repeatedBroken: false)
            }
            if let before = last, BrokenRecord.sameAnswer(before, answer) {
                sameRun += 1
            } else {
                sameRun = 1
            }
            if sameRun >= reads {
                log.warn("Apex: the \(what) answer came the same \(sameRun) times, the broken-looking record is what the pump holds")
                return JournalRead(answer, repeatedBroken: true)
            }
            earlier.append(answer)
            last = answer
        }
        if last == nil && holed > 0 {
            log.error("Apex: the \(what) came with records missing or out of order and no read came whole, it is not read this time")
            return nil
        }
        if last == nil {
            log.warn("Apex: no answer to the read of the \(what), it is not read this time")
            notWorking("\(reads) reads of the \(what) brought nothing")
            return nil
        }
        if answered < reads {
            log.error("Apex: the \(what) answers came broken and not every read was answered, it is not read this time")
            return nil
        }
        log.error("Apex: the \(what) answers kept changing and none came sound, it is not read this time")
        return nil
    }

    /// `answer` with each broken record taken from the newest of `earlier` reads where the record of the
    /// same number came sound. Only reads that hold the same records as `answer` where both are sound: a new
    /// record between the reads moves the numbers. Nil when a broken record came sound at no such read.
    private static func patched<Record>(
        _ answer: ApexJournalAnswer<Record>,
        earlier: [ApexJournalAnswer<Record>],
        brokenIn: (ApexJournalAnswer<Record>) -> [ApexRead<Record>]
    ) -> ApexJournalAnswer<Record>? {
        let brokenHere = Set(brokenIn(answer).map { $0.frame.recordIndex })
        let sources = earlier.reversed().filter { sameWhereSound($0, brokenA: brokenIn($0), answer, brokenB: brokenHere) }
        var taken: [Int: ApexRead<Record>] = [:]
        for at in brokenHere {
            var found: ApexRead<Record>?
            for source in sources {
                let brokenThere = brokenIn(source).map { $0.frame.recordIndex }
                if brokenThere.contains(at) { continue }
                if let entry = source.entries.first(where: { $0.frame.recordIndex == at }) {
                    found = entry
                    break
                }
            }
            guard let found else { return nil }
            taken[at] = found
        }
        return ApexJournalAnswer(answer.entries.map { taken[$0.frame.recordIndex] ?? $0 }, recordCount: answer.recordCount, lost: answer.lost)
    }

    /// `a` and `b` hold the same numbers, and the same bytes at every number sound in both.
    private static func sameWhereSound<Record>(
        _ a: ApexJournalAnswer<Record>, brokenA: [ApexRead<Record>], _ b: ApexJournalAnswer<Record>, brokenB: Set<Int>
    ) -> Bool {
        let skip = brokenB.union(brokenA.map { $0.frame.recordIndex })
        let numbersA = a.entries.map { $0.frame.recordIndex }
        if a.recordCount != b.recordCount || numbersA != b.entries.map({ $0.frame.recordIndex }) { return false }
        return zip(a.entries, b.entries).allSatisfy { x, y in skip.contains(x.frame.recordIndex) || x.frame.raw == y.frame.raw }
    }
}
