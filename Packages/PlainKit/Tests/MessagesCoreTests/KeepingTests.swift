import Foundation
@testable import MessagesCore
import Testing

/// How long rows wait for a device, and what follows from it (protocol §7 rules 1 and 6, §8 step 7).
@Suite struct KeepingTests {
    private let day = MessagesRules.dayMs, hour = MessagesRules.hourMs, week = MessagesRules.prekeyWindowMs
    private let now: UInt64 = 1_800_000_000_000

    @Test func theTwoLives() {
        #expect(Keeping.standard.prekeyWindows == 5)
        #expect(Keeping.standard.prekeyHardDeleteMs == 30 * day + hour)
        #expect(Keeping.standard.recipientMaxAgeMs == 61 * day)
        #expect(Keeping.long.prekeyWindows == 27)
        #expect(Keeping.long.prekeyHardDeleteMs == 182 * day + hour)
        #expect(Keeping.long.recipientMaxAgeMs == 213 * day)
        // A device away for a row's whole life has a key in each of its weeks.
        #expect(UInt64(Keeping.long.prekeyWindows - 1) * week >= Keeping.long.rowLifeMs)
    }

    /// A server's word outside the two lives counts as the nearer one.
    @Test(arguments: [(0, 30), (1, 30), (90, 90), (182, 182), (400, 182)] as [(UInt64, UInt64)]) func anyOtherWordIsHeldBetweenThem(said: UInt64, days: UInt64) {
        #expect(Keeping(rowLifeMs: said * day).rowLifeMs == days * day)
    }

    /// No record of an envelope ends before the last time any device would open it again.
    @Test func replayRecordsOutliveEveryAcceptance() {
        #expect(MessagesRules.replayRecordTTLMs >= Keeping.long.recipientMaxAgeMs)
        #expect(MessagesRules.replayRecordTTLMs >= Keeping.standard.recipientMaxAgeMs)
    }

    @Test func twentySevenWindowsInTenAtATime() {
        var ends = [UInt64]()
        var rounds = [Int]()
        while true {
            let starts = PrekeyRules.windowsToCreate(liveUntil: ends, nowMs: now, windows: 27).prefix(MessagesRules.maxPrekeyUpload)
            guard !starts.isEmpty else { break }
            rounds.append(starts.count)
            ends += starts.map { $0 + week }
        }
        #expect(rounds == [10, 10, 7])
        #expect(ends == (1...27).map { now + UInt64($0) * week })
        #expect(PrekeyRules.windowsToCreate(liveUntil: ends, nowMs: now + week, windows: 27) == [now + 27 * week])
        #expect(PrekeyRules.windowsToCreate(liveUntil: ends, nowMs: now, windows: 5).isEmpty)
    }

    @Test func aPromisedKeyStaysForALongRow() {
        let p = ID16(Data(repeating: 1, count: 16))!
        func goes(_ after: UInt64, _ keeping: Keeping, readToEnd: UInt64? = nil) -> Bool {
            !PrekeyRules.deletable(held: [(p, now)], retired: [], queueCommitted: 0, nowMs: now + after, keeping: keeping, readToEndMs: readToEnd).isEmpty
        }
        #expect(!goes(30 * day, .standard))
        #expect(goes(30 * day + hour, .standard))
        #expect(!goes(182 * day, .long))
        #expect(goes(182 * day + hour, .long))
        // Read to the end an hour past the window: nothing sealed to it can still come.
        #expect(!goes(8 * day, .long, readToEnd: now + hour - 1))
        #expect(goes(8 * day, .long, readToEnd: now + hour))
    }

    /// A removal learned out of band is final 30 days later, but not for rows that still wait unread.
    @Test func aRemovalWaitsForWhatIsUnread() {
        let learned = now, final = MessagesRules.pendingRemovalFinalMs
        func isFinal(_ keeping: Keeping, after days: UInt64, read: UInt64?) -> Bool {
            let clock = keeping.removalClockMs(nowMs: learned + days * day, queueReadMs: read)
            return clock >= learned && clock - learned >= final
        }
        for read in [nil, learned - 1, learned] {
            #expect(!isFinal(.standard, after: 29, read: read))
            #expect(isFinal(.standard, after: 30, read: read), "as without long keeping, whatever was read")
        }
        #expect(!isFinal(.long, after: 30, read: nil))
        #expect(!isFinal(.long, after: 181, read: learned - 1))
        #expect(isFinal(.long, after: 182, read: nil))
        #expect(!isFinal(.long, after: 29, read: learned + day))
        #expect(isFinal(.long, after: 30, read: learned), "read since: as strict as without")

        // Long keeping begins: what was final by then stays final, the rest waits.
        func clock(after days: UInt64, since begun: UInt64) -> UInt64 {
            Keeping.long.removalClockMs(nowMs: learned + days * day, queueReadMs: nil, longSinceMs: learned + begun * day)
        }
        #expect(clock(after: 40, since: 40) - learned >= final)
        #expect(clock(after: 90, since: 30) - learned >= final)
        #expect(clock(after: 90, since: 29) < learned + final)
        #expect(clock(after: 10, since: 40) == learned + 10 * day, "never ahead of now")
    }

    @Test func theUploadAsksAndTheAnswerMayBeSilent() throws {
        let sent = try JSONSerialization.jsonObject(with: Wire.encode(Wire.PrekeysRequest(prekeys: []))) as? [String: Any]
        #expect(sent?["keep_long"] as? Bool == true)
        #expect(try Wire.decode(Wire.PrekeysResponse.self, from: Data(#"{"windows_ahead":5}"#.utf8)).rowLifeS == nil)
        #expect(try Wire.decode(Wire.PrekeysResponse.self, from: Data(#"{"windows_ahead":27,"row_life_s":15724800}"#.utf8)).rowLifeS == 15_724_800)
    }
}
