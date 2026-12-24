import Foundation
@testable import MessagesCore
import Testing

/// Server time on a phone (docs/research/chat-timer-plan.md §14 G2, T2, T3).
@Suite struct CountdownClockTests {
    /// T2: a phone whose wall clock is 5 minutes fast still reads server time.
    @Test func serverNowFromSample() {
        var clock = ServerClock()
        clock.observe(.init(serverMs: 1_000_000, continuousNs: 50_000_000_000, boot: 7))
        let wallFast: UInt64 = 1_000_000 + 300_000
        #expect(clock.now(continuousNs: 50_000_000_000 + 2_000_000_000, boot: 7, wallMs: wallFast + 2_000) == 1_002_000)
        // The Live Activity's end on that phone's wall clock: 5 minutes later than the server's.
        #expect(clock.wallTime(ofServer: 1_600_000, continuousNs: 50_000_000_000, boot: 7, wallMs: wallFast) == 1_900_000)
    }

    /// T3: the wall clock jumping changes nothing; only the continuous clock moves server now.
    @Test func wallClockJumpIgnored() {
        var clock = ServerClock()
        clock.observe(.init(serverMs: 1_000_000, continuousNs: 10_000_000_000, boot: 1))
        let a = clock.now(continuousNs: 11_000_000_000, boot: 1, wallMs: 9_999_999)
        let b = clock.now(continuousNs: 11_000_000_000, boot: 1, wallMs: 1)
        #expect(a == 1_001_000 && b == 1_001_000)
    }

    /// G2: a slower response that started earlier never replaces a fresher sample; a new boot does.
    @Test func newestSampleWins() {
        var clock = ServerClock()
        clock.observe(.init(serverMs: 2_000_000, continuousNs: 20_000_000_000, boot: 1))
        clock.observe(.init(serverMs: 1_000_000, continuousNs: 19_000_000_000, boot: 1))
        #expect(clock.sample?.serverMs == 2_000_000)
        clock.observe(.init(serverMs: 5_000_000, continuousNs: 1_000_000_000, boot: 2))
        #expect(clock.sample?.boot == 2)
    }

    /// G2: after a reboot, before a new sample, the wall clock.
    @Test func otherBootFallsBackToWall() {
        let clock = ServerClock(sample: .init(serverMs: 1_000_000, continuousNs: 10_000_000_000, boot: 1))
        #expect(clock.now(continuousNs: 1_000_000_000, boot: 2, wallMs: 4_242) == 4_242)
    }

    @Test func parsesDateHeader() {
        let validCases: [(header: String, expectedMs: UInt64)] = [
            ("Thu, 01 Jan 1970 00:00:01 GMT", 1_000),
            ("Tue, 29 Feb 2000 00:00:00 GMT", 951_782_400_000),
            ("Sat, 31 Dec 2016 23:59:59 GMT", 1_483_228_799_000),
            ("Wed, 09 Dec 2026 21:43:37 GMT", 1_796_852_617_000),
            ("Tue, 19 Jan 2038 03:14:07 GMT", 2_147_483_647_000),
            ("Sun, 28 Feb 2100 23:59:59 GMT", 4_107_542_399_000),
            ("Mon, 01 Mar 2100 00:00:00 GMT", 4_107_542_400_000),
        ]
        for entry in validCases {
            let parsed = ServerClock.parseDateHeader(entry.header)
            #expect(parsed == entry.expectedMs, "header=\(entry.header)")
        }

        // Bridged NSString also parses cleanly.
        let bridged = NSString(string: "Wed, 09 Dec 2026 21:43:37 GMT") as String
        let bridgedParsed = ServerClock.parseDateHeader(bridged)
        #expect(bridgedParsed == 1_796_852_617_000)
    }

    @Test func rejectsInvalidDateHeaders() {
        let invalidCases: [String] = [
            "",
            "yesterday",
            "Wed, 09 dec 2026 21:43:37 GMT",
            "Wed, 09 Dec 2026 24:00:00 GMT",
            "Wednesday, 09-Dec-26 21:43:37 GMT",
            "Wed Dec  9 21:43:37 2026",
            // Dates at or before Unix epoch (<= 0) are rejected.
            "Thu, 01 Jan 1970 00:00:00 GMT",
            "Wed, 31 Dec 1969 23:59:59 GMT",
        ]
        for header in invalidCases {
            let parsed = ServerClock.parseDateHeader(header)
            #expect(parsed == nil, "expected nil for \(header)")
        }
    }

    /// Documents Foundation `Date.HTTPFormatStyle`'s current normalization of Feb 30 to Mar 2
    /// (in a non-leap year), so a Foundation behavior change would be noticed.
    @Test func feb30NormalizesToMar2() {
        let feb30 = ServerClock.parseDateHeader("Mon, 30 Feb 2026 12:00:00 GMT")
        let mar2 = ServerClock.parseDateHeader("Mon, 02 Mar 2026 12:00:00 GMT")
        #expect(feb30 == 1_772_452_800_000)
        #expect(feb30 == mar2)
    }

    @Test func parseDateHeaderMatchesDateFormatterDifferential() {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "GMT")
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss 'GMT'"

        // 1970-01-01 00:00:01 GMT through 2200-12-31 23:59:59 GMT.
        var rng = SeededRNG(0x5EED_C10C_2026)
        for _ in 0..<2_000 {
            let sec = UInt64.random(in: 1...7_289_654_399, using: &rng)
            let header = formatter.string(from: Date(timeIntervalSince1970: Double(sec)))
            let reference: UInt64?
            if let d = formatter.date(from: header), d.timeIntervalSince1970 > 0 {
                reference = UInt64(d.timeIntervalSince1970 * 1000)
            } else {
                reference = nil
            }
            let parsed = ServerClock.parseDateHeader(header)
            #expect(parsed == reference, "header=\(header)")
            #expect(parsed == sec * 1_000, "header=\(header)")
        }
    }

    /// Cost pin: `ServerClock.parseDateHeader` runs on every HTTP response (`Transport.swift`,
    /// `API.swift`, `MessagesEngine+Receive.swift`). Budget: 200,000 valid parses in under 1.0 s
    /// wall time (one `DateFormatter` per call took 26 s and a shared one 7 s on a test Mac).
    @Test func parseDateHeaderCostPin() throws {
        let headers = [
            "Tue, 29 Feb 2000 00:00:00 GMT",
            "Wed, 09 Dec 2026 21:43:37 GMT",
            "Tue, 19 Jan 2038 03:14:07 GMT",
            "Mon, 01 Mar 2100 00:00:00 GMT",
        ]
        try #require(headers.count == 4)
        let iterations = 200_000
        let budget: Duration = .seconds(1)
        let start = ContinuousClock.now
        var parsedCount = 0
        var checksum: UInt64 = 0
        for i in 0..<iterations {
            if let ms = ServerClock.parseDateHeader(headers[i & 3]) {
                parsedCount += 1
                checksum &+= ms
            }
        }
        let elapsed = ContinuousClock.now - start
        #expect(parsedCount == iterations)
        #expect(checksum > 0)
        #expect(elapsed < budget)
    }
}
