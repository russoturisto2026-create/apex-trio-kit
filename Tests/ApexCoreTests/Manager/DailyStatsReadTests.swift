import XCTest
@testable import ApexCore

/// A link whose pump answers every request with the same frames, at once.
private final class AnsweringLink: ApexLink {

    let isConnected = true
    let linkUpAtMs = 0
    weak var listener: ApexLinkListener?
    private let answer: [[UInt8]]

    init(_ answer: [[UInt8]]) {
        self.answer = answer
    }

    func write(_ bytes: [UInt8]) -> Bool {
        for frame in answer { listener?.onDataReceived(frame) }
        return true
    }

    func connect(_ reason: String) {}
    func drop(_ reason: String) {}
    func checkPassword() -> Bool { true }
    func noteHeartbeat() {}
}

/// Today of the daily statistics is the record number 0, whatever came first.
final class DailyStatsReadTests: XCTestCase {

    /// The day `index` of ten, its fields in pump steps.
    private func day(_ index: Int, bolus: Int = 40, basal: Int = 4, tbr: Int = 100) -> [UInt8] {
        withCrc([
            ApexResponseFrame.marker, 0x12, 10, ApexProtocol.modeHistory, ApexProtocol.HistoryOpcode.latestDailyStats, UInt8(index),
            UInt8(bolus & 0xFF), UInt8(bolus >> 8), UInt8(basal & 0xFF), UInt8(basal >> 8), UInt8(tbr & 0xFF), UInt8(tbr >> 8),
            26, 12, UInt8(29 - index), 0
        ])
    }

    private func read(_ frames: [[UInt8]]) throws -> ApexJournalAnswer<ApexDailyRecord> {
        let driver = ApexDriver(
            link: AnsweringLink(frames), store: MemoryStore(), preferences: TestPreferences(), notifier: CollectingNotifier(),
            carrier: CollectingCarrier(), history: FakeHistory(), log: CollectingLog(), time: TestTime()
        )
        return try XCTUnwrap(driver.manager.readDailyStats())
    }

    /// A real log: the oldest day of the read before came late, ahead of today.
    func testTheRecord9ComesFirstTodayIsStillTheRecord0() throws {
        let today = day(0, bolus: 343, basal: 2, tbr: 41)
        let oldest = day(9, bolus: 309, basal: 40, tbr: 233)
        let answer = try read([oldest, today] + (1...8).map { day($0) } + [oldest])
        XCTAssertEqual(answer.entries.map { $0.record.index }, Array(0...9))
        XCTAssertEqual(answer.lost, 0)
        let first = try XCTUnwrap(answer.entries.first).record
        XCTAssertEqual(first.bolusUnits, 8.575, accuracy: 1e-9)
        XCTAssertEqual(first.basalUnits, 0.05, accuracy: 1e-9)
        XCTAssertEqual(first.tbrUnits, 1.025, accuracy: 1e-9)
    }

    func testNoRecord0InTheAnswerIsARecordMissing() throws {
        XCTAssertEqual(try read((1...9).map { day($0) }).lost, 1)
    }
}
