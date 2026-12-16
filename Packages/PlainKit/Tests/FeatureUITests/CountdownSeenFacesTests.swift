#if os(iOS)
import BrowserCore
import Foundation
import MessagesCore
import Testing
import UIKit
@testable import FeatureUI

/// A countdown's answers are its reactions (answers-as-reactions, owner 2026-12-15): 👍 In, ⏳ Late,
/// 👎 Can't as chips on the bubble; no row of words or faces under it. The small faces mean only
/// "seen", everybody who read it, whether they answered or not, so nobody shows twice and no
/// answer looks like a read receipt.
@MainActor
@Suite struct CountdownSeenFacesTests {
    private let fonts = ChatFonts(category: .large)
    private let me = ChatPerson(id: UUID(), name: "Abe", handle: "abe")
    private let crew = (0..<7).map { ChatPerson(id: UUID(), name: "Person \($0)", handle: "p\($0)") }
    private let now = MessagesFixtureModel.referenceNow

    private func countdown(_ answers: [(ChatPerson, CountdownAnswer)], mine: Bool, myAnswer: CountdownAnswer? = nil, running: Bool = true) -> ChatCountdown {
        let start = running ? now.addingTimeInterval(-60) : now.addingTimeInterval(-7200)
        return ChatCountdown(
            key: "k", phase: running ? .running : .ended, start: start, end: start.addingTimeInterval(3600),
            answers: answers.map { .init(person: $0.0, answer: $0.1) }, myAnswer: myAnswer, isMine: mine
        )
    }

    private func message(from sender: ChatPerson, countdown: ChatCountdown?, seenBy: [ChatPerson], text: String = "Games?") -> ChatMessage {
        var m = ChatMessage(id: UUID(), sender: sender, isOwn: sender.id == me.id, text: text, date: now, delivery: sender.id == me.id ? .read : nil)
        m.countdown = countdown
        m.seenBy = seenBy
        return m
    }

    /// The row of `message` among `messages`, measured as the conversation measures it.
    private func layout(of message: ChatMessage, in messages: [ChatMessage], width: CGFloat = 402, group: Bool = true, fonts: ChatFonts? = nil,
                        now: Date? = nil) -> ChatRowLayout? {
        let at = now ?? self.now
        let rows = ChatTimeline(messages: messages, isGroup: group, now: at).rows
        var cache = ChatMeasureCache()
        return ChatMeasurer.measure(rows, width: width, isGroup: group, fonts: fonts ?? self.fonts, cache: &cache, now: at).first { layout in
            if case .bubble(_, let bubble) = layout.row { bubble.message.id == message.id } else { false }
        }
    }

    private func reacted(_ m: ChatMessage, _ chips: [(String, Int)]) -> ChatMessage {
        var m = m
        m.reactions = chips.map { ChatReaction(emoji: $0.0, count: $0.1, isMine: false) }
        return m
    }

    /// The owner's first case: the user's own countdown in a group, Leo answered In (his 👍) and
    /// read it, Sam read it. One chip, and both faces only as "seen".
    @Test func ownCountdownInAGroup() throws {
        let leo = crew[0], sam = crew[1]
        let games = reacted(message(from: me, countdown: countdown([(leo, .going)], mine: true), seenBy: [leo, sam]), [("👍", 1)])
        let row = try #require(layout(of: games, in: [games]))
        #expect(row.reactionText == "👍")
        #expect(row.seenFaces.count == 2, "everybody who read it")
        #expect(row.seenPeople.map(\.id) == [leo.id, sam.id])
        #expect(row.answerCapsules.isEmpty)
        #expect(row.answers == nil, "no row of answers under the bubble")
    }

    /// The owner's second case: a DM, the user's own countdown that Ana answered, then a message
    /// she read: her 👍 on the countdown, Read under the newest, no face anywhere.
    @Test func oneToOneWithAMessageAfter() throws {
        let ana = crew[0]
        let games = reacted(message(from: me, countdown: countdown([(ana, .going)], mine: true), seenBy: []), [("👍", 1)])
        let after = message(from: me, countdown: nil, seenBy: [], text: "On my way")
        let first = try #require(layout(of: games, in: [games, after], group: false))
        let second = try #require(layout(of: after, in: [games, after], group: false))
        #expect(first.reactionText == "👍")
        #expect(first.seen == nil && second.seen == nil, "no faces in a DM")
        #expect(first.answers == nil)
        #expect(second.footerText == MessagesWording.delivery(.read), "Read stays a read receipt")
    }

    /// A received countdown the user has not answered: the capsules; others' answers are chips.
    @Test func receivedUnanswered() throws {
        let ana = crew[0], leo = crew[1], sam = crew[2]
        let squads = reacted(message(from: ana, countdown: countdown([(leo, .going), (sam, .late)], mine: false), seenBy: [leo, sam]), [("👍", 1), ("⏳", 1)])
        let row = try #require(layout(of: squads, in: [squads]))
        #expect(row.answerCapsules.map(\.answer) == [.going, .late, .out])
        #expect(row.reactionText == "👍  ⏳")
        #expect(row.seenPeople.map(\.id) == [leo.id, sam.id])
    }

    /// Answered by the user, and after the end: chips only; nothing under the bubble but seen faces.
    @Test func answeredAndEnded() throws {
        let ana = crew[0], leo = crew[1]
        let answered = reacted(message(from: ana, countdown: countdown([(me, .going)], mine: false, myAnswer: .going), seenBy: [leo]), [("👍", 1)])
        let a = try #require(layout(of: answered, in: [answered]))
        #expect(a.answerCapsules.isEmpty && a.answers == nil)
        #expect(a.seenPeople.map(\.id) == [leo.id])
        let ended = reacted(message(from: ana, countdown: countdown([(leo, .going)], mine: false, running: false), seenBy: [leo]), [("👍", 1)])
        let e = try #require(layout(of: ended, in: [ended]))
        #expect(e.answers == nil)
        #expect(e.countdownRecord?.contains("in") == true, "the record says who was in")
        #expect(e.reactionText == "👍")
    }

    /// A hidden (covered) message keeps its seen faces, as any message.
    @Test func hiddenMessageKeepsItsFaces() throws {
        let leo = crew[0], sam = crew[1]
        var games = message(from: me, countdown: countdown([(leo, .going)], mine: true), seenBy: [leo, sam])
        games.isHidden = true
        let covered = HiddenMessages.covered(games)
        let row = try #require(layout(of: covered, in: [covered]))
        #expect(row.seenPeople.map(\.id) == [leo.id, sam.id])
    }

    /// Read Receipts off: no faces; the answers are still the chips.
    @Test func readReceiptsOff() throws {
        let leo = crew[0]
        let games = reacted(message(from: me, countdown: countdown([(leo, .going)], mine: true), seenBy: []), [("👍", 1)])
        let row = try #require(layout(of: games, in: [games]))
        #expect(row.seen == nil)
        #expect(row.reactionText == "👍")
    }

    /// VoiceOver: "Ana Reyes: In", never "thumbs up"; the user's own once, apart; settled, who was in.
    @Test func voiceOverSaysTheAnswers() throws {
        let ana = crew[0], leo = crew[1]
        // Running by the cell's clock (it reads `Date()`).
        let started = Date().addingTimeInterval(-60)
        let c = ChatCountdown(
            key: "k", phase: .running, start: started, end: started.addingTimeInterval(3600),
            answers: [.init(person: ana, answer: .going), .init(person: me, answer: .going, isMe: true), .init(person: leo, answer: .late)],
            myAnswer: .going, isMine: false
        )
        #expect(CountdownWording.answersByName(c) == "\(ana.name): In, \(leo.name): Late")
        let squads = reacted(message(from: ana, countdown: c, seenBy: []), [("👍", 2), ("⏳", 1)])
        let row = try #require(layout(of: squads, in: [squads], now: Date()))
        let cell = ChatMessageCell(frame: CGRect(x: 0, y: 0, width: 402, height: row.height))
        cell.configure(row, fonts: fonts, pictures: ChatPictures())
        let label = cell.accessibilityLabel ?? ""
        #expect(label.contains("\(ana.name): In") && label.contains("\(leo.name): Late"))
        #expect(!label.contains(me.name), "the user is never named")
        #expect(label.components(separatedBy: CountdownWording.yourAnswer(.going)).count == 2, "their answer once")

        let start = now.addingTimeInterval(-7200)
        let ended = ChatCountdown(key: "k", phase: .ended, start: start, end: start.addingTimeInterval(600), answers: [.init(person: ana, answer: .going)], isMine: true)
        let old = message(from: me, countdown: ended, seenBy: [])
        let endedRow = try #require(layout(of: old, in: [old]))
        let endedCell = ChatMessageCell(frame: CGRect(x: 0, y: 0, width: 402, height: endedRow.height))
        endedCell.configure(endedRow, fonts: fonts, pictures: ChatPictures())
        #expect((endedCell.accessibilityLabel ?? "").contains("Countdown ended, \(ana.name) in"))
    }

    /// A row measured while it ran, shown again after it settled, knows it is stale.
    @Test func theMeasuredPhaseIsKept() throws {
        let leo = crew[0]
        let games = message(from: me, countdown: countdown([(leo, .going)], mine: true), seenBy: [])
        let row = try #require(layout(of: games, in: [games]))
        #expect(row.countdownPhase == .running)
        #expect(ChatMeasureCache.CountdownPhase.of(row.row, at: now.addingTimeInterval(7200)) != row.countdownPhase)
    }
    /// The chip leaves the countdown's line free (4 pt at least) and never sticks out past the
    /// bubble's outer edge, own or received, at the default and the largest text.
    @Test func theChipKeepsClearOfTheTimeAndTheEdge() throws {
        let ana = crew[0], leo = crew[1], sam = crew[2]
        for fonts in [ChatFonts(category: .large), ChatFonts(category: .accessibilityExtraExtraExtraLarge)] {
            let chips = [("👍", 2), ("⏳", 1), ("👎", 1)]
            let own = reacted(message(from: me, countdown: countdown([(ana, .going), (leo, .going), (sam, .late)], mine: true), seenBy: [], text: "I'm on"), chips)
            let theirs = reacted(message(from: ana, countdown: countdown([(leo, .going), (sam, .late)], mine: false, myAnswer: .out), seenBy: [], text: "Go"), chips)
            for (m, isOwn) in [(own, true), (theirs, false)] {
                let row = try #require(layout(of: m, in: [m], fonts: fonts))
                let chip = try #require(row.reactions), bubble = try #require(row.bubble), line = try #require(row.countdownLine)
                #expect(chip.minY >= line.maxY + 4, "the time stays free")
                if isOwn { #expect(chip.maxX <= bubble.maxX + 0.5, "grows inwards") } else { #expect(chip.minX >= bubble.minX - 0.5, "grows inwards") }
            }
        }
    }
}
#endif
