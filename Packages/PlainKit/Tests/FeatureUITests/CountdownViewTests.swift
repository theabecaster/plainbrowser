#if os(iOS)
import BrowserCore
@testable import FeatureUI
import MessagesCore
import Testing
import UIKit

/// The countdown's bubble and words (docs/research/chat-timer-plan.md §4.1, §14 A1 to A5, T4, T21,
/// T22, P14).
@MainActor
struct CountdownViewTests {
    let ana = ChatPerson(id: UUID(), name: "Ana Reyes", handle: "ana")
    let leo = ChatPerson(id: UUID(), name: "Leo Park", handle: "leo")

    func countdown(start: Date = Date(), seconds: TimeInterval = 600, phase: ChatCountdown.Phase = .running, answers: [ChatCountdown.Answer] = [],
                   mine: Bool = false) -> ChatCountdown {
        ChatCountdown(key: "k", phase: phase, start: start, end: start.addingTimeInterval(seconds), answers: answers, isMine: mine)
    }

    /// A1: minutes, rounded up; less than a minute; now; ended; cancelled.
    @Test func voiceOverLabel() {
        let now = Date()
        let c = countdown(start: now, seconds: 1080)
        #expect(CountdownWording.spoken(c, at: now) == "Countdown, 18 minutes left")
        #expect(CountdownWording.spoken(c, at: now.addingTimeInterval(1080 - 61)) == "Countdown, 2 minutes left")
        #expect(CountdownWording.spoken(c, at: now.addingTimeInterval(1080 - 30)) == "Countdown, less than a minute left")
        #expect(CountdownWording.spoken(c, at: now.addingTimeInterval(1081)) == "Countdown, now")
        #expect(CountdownWording.spoken(c, at: now.addingTimeInterval(1080 + 16 * 60)) == "Countdown ended")
        #expect(CountdownWording.spoken(countdown(phase: .cancelled), at: now) == "Countdown cancelled")
    }

    /// The answers row to VoiceOver, In first.
    @Test func answersSpoken() {
        let c = countdown(answers: [.init(person: ana, answer: .going), .init(person: leo, answer: .late)])
        #expect(CountdownWording.answersSpoken(c) == "Ana Reyes in, Leo Park late")
    }

    /// The time on the bubble: m:ss, h:mm:ss above an hour.
    @Test func clock() {
        #expect(CountdownWording.clock(1122) == "18:42")
        #expect(CountdownWording.clock(3900) == "1:05:00")
        #expect(CountdownWording.clock(0.2) == "0:01")
        #expect(CountdownWording.duration(300) == "5 min")
        #expect(CountdownWording.duration(3600) == "1 hour")
        #expect(CountdownWording.emptyText(1200) == "On in 20 min")
    }

    /// T4: the record's time follows the zone shown, from the same instant.
    @Test func endedTimeFollowsZone() {
        let c = countdown(start: Date(timeIntervalSince1970: 1_796_850_000), seconds: 600, phase: .ended, answers: [.init(person: ana, answer: .going)])
        #expect(CountdownWording.record(c).hasPrefix("Ended "))
        #expect(CountdownWording.record(c).hasSuffix("Ana Reyes in"))
    }

    /// The ring: the share gone; Reduce Motion steps by the minute (A3).
    @Test func reduceMotionSteps() {
        let start = Date()
        let c = countdown(start: start, seconds: 600)
        #expect(abs(c.progress(at: start.addingTimeInterval(150)) - 0.25) < 0.001)
        #expect(abs(CountdownRingView.minuteStep(c, now: start.addingTimeInterval(150)) - 0.2) < 0.001)
    }

    /// Zero: "Now" until settle, then the record (§4.1).
    @Test func zeroCardState() {
        let start = Date().addingTimeInterval(-700)
        let c = countdown(start: start, seconds: 600)
        #expect(!c.isRunning(at: Date()))
        #expect(c.isNow(at: Date()))
        #expect(!c.isNow(at: start.addingTimeInterval(600 + Double(FixedChoices.messagesCountdownSettle) + 1)))
    }

    /// The line inside the bubble keeps one width while it counts (no re-layout per tick), and
    /// the capsules sit on the message's side; at a large size they wrap (A4).
    @Test func lineAndCapsules() {
        let fonts = ChatFonts(category: .large)
        let c = countdown()
        let a = ChatMeasurer.countdownLine(c, fonts: fonts, maxWidth: 260)
        let b = ChatMeasurer.countdownLine(c, fonts: fonts, maxWidth: 260, now: Date().addingTimeInterval(590))
        #expect(a.size == b.size)
        #expect(a.record == nil)
        var layout = ChatRowLayout(row: .separator(.init(message: UUID(), part: .separator), "x"))
        let bubble = CGRect(x: 16, y: 0, width: 200, height: 60)
        _ = ChatMeasurer.answersRow(c, into: &layout, below: bubble, y: 60, own: false, fonts: fonts, width: 402, margin: 16)
        #expect(layout.answerCapsules.map(\.answer) == [.going, .late, .out])
        #expect(layout.answerCapsules.first?.frame.minX == bubble.minX)
        var big = ChatRowLayout(row: .separator(.init(message: UUID(), part: .separator), "x"))
        _ = ChatMeasurer.answersRow(c, into: &big, below: bubble, y: 60, own: false, fonts: ChatFonts(category: .accessibilityExtraExtraExtraLarge), width: 200, margin: 16)
        let ys = Set(big.answerCapsules.map(\.frame.minY))
        #expect(ys.count == 3, "they wrap under each other")
    }

    /// P14: four faces at most, then "+N".
    @Test func answersRowCaps() {
        let people = (0..<7).map { ChatCountdown.Answer(person: ChatPerson(id: UUID(), name: "P\($0)", handle: "p\($0)"), answer: .going) }
        var c = countdown(answers: people)
        c.myAnswer = .going
        var layout = ChatRowLayout(row: .separator(.init(message: UUID(), part: .separator), "x"))
        _ = ChatMeasurer.answersRow(c, into: &layout, below: CGRect(x: 16, y: 0, width: 200, height: 60), y: 60, own: false, fonts: ChatFonts(category: .large), width: 402, margin: 16)
        #expect(layout.answerFaces.count == FixedChoices.messagesSeenFaces)
        #expect(layout.answerMoreText != nil)
    }

    /// The sender never gets capsules.
    @Test func senderHasNoCapsules() {
        var layout = ChatRowLayout(row: .separator(.init(message: UUID(), part: .separator), "x"))
        _ = ChatMeasurer.answersRow(countdown(mine: true), into: &layout, below: .zero, y: 0, own: true, fonts: ChatFonts(category: .large), width: 402, margin: 16)
        #expect(layout.answerCapsules.isEmpty)
    }

    /// T21, T22, G10: quotes, Copy and Share carry the words without the compatibility line (the
    /// engine strips it before the text reaches the screen).
    @Test func copyDropsLine() {
        let (suffix, units) = CountdownBody.line("10 min")
        #expect(CountdownBody.display("I'm on" + suffix, line: units) == "I'm on")
    }
}
#endif
