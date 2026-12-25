/// Laying an answer of the pump over the copy of its journal. Records are known by their place: the
/// pump writes them one after another and returns them newest first, whatever their stamps say.
/// The records of the answer above the place where it repeats the copy, record for record, are new;
/// nothing else is.
public enum JournalOverlay {

    /// `newOnTop` for records as the pump gave them: `answer` newest first, `kept` the bytes of the copy, oldest first.
    public static func newOfFrames(_ answer: [ApexResponseFrame], kept: [[UInt8]], atLeast: Int = 0) -> Int? {
        newOnTop(answer.map { $0.recordIdentity() }, kept: kept.map { ApexResponseFrame($0).recordIdentity() }, atLeast: atLeast)
    }

    /// How many of `answer`'s records, newest first, are new above `kept`, the copy oldest first: the
    /// fewest that leave the rest repeating the top of the copy record for record. The newest record
    /// of the copy must be among them: an answer that does not show it is not laid over the copy.
    ///
    /// A copy with no record is an empty journal kept: every record of the answer is new.
    ///
    /// - Parameters:
    ///   - answer: identities of the answer's records, newest first, see `ApexResponseFrame.recordIdentity`
    ///   - kept: identities of the copy, oldest first
    ///   - atLeast: how many are new by the count the pump names: two boluses of one minute and dose look the same
    /// - Returns: the count of new records, or nil when the answer cannot be laid over the copy
    public static func newOnTop(_ answer: [[UInt8]], kept: [[UInt8]], atLeast: Int = 0) -> Int? {
        if kept.isEmpty { return answer.count }
        let top = Array(kept.reversed())
        for newCount in stride(from: atLeast, to: answer.count, by: 1) {
            let overlap = min(answer.count - newCount, top.count)
            if (0..<overlap).allSatisfy({ top[$0] == answer[newCount + $0] }) { return newCount }
        }
        return nil
    }
}
