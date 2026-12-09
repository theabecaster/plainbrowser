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
        #expect(ServerClock.parseDateHeader("Wed, 09 Dec 2026 21:43:37 GMT") == 1_796_852_617_000)
        #expect(ServerClock.parseDateHeader("yesterday") == nil)
    }
}
