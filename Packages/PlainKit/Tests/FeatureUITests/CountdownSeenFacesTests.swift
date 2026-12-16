#if os(iOS)
import BrowserCore
import Foundation
import MessagesCore
import Testing
import UIKit
@testable import FeatureUI

/// One face per person under a message (fix-seen-face-twice; docs/state-rules.md, "Messages: who
/// has read a group message"): someone whose answer face shows under a countdown has no seen face
/// under it too; the list and VoiceOver still name everyone who saw it.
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
    private func layout(of message: ChatMessage, in messages: [ChatMessage], width: CGFloat = 402) -> ChatRowLayout? {
        let rows = ChatTimeline(messages: messages, isGroup: true, now: now).rows
        var cache = ChatMeasureCache()
        return ChatMeasurer.measure(rows, width: width, isGroup: true, fonts: fonts, cache: &cache, now: now).first { layout in
            if case .bubble(_, let bubble) = layout.row { bubble.message.id == message.id } else { false }
        }
    }

    /// The owner's report: the user's own countdown, Leo answered In and read it, Sam read it, a
    /// reaction on it. Leo's face is in the answers row only; Sam's in the seen strip.
    @Test func ownCountdownAnsweredAndRead() throws {
        let leo = crew[0], sam = crew[1]
        var games = message(from: me, countdown: countdown([(leo, .going)], mine: true), seenBy: [leo, sam])
        games.reactions = [ChatReaction(emoji: "👍", count: 1, isMine: false)]
        let row = try #require(layout(of: games, in: [games]))
        #expect(row.answerFaces.count == 1)
        #expect(row.seenPeople.map(\.id) == [sam.id], "Leo has one face, his answer")
        #expect(row.seenFaces.count == 1)
        #expect(row.seenMoreText == nil)
    }

    /// Someone else's countdown the user answered: its faces show, and the rule holds the same.
    @Test func receivedCountdownAnswered() throws {
        let ana = crew[0], leo = crew[1], sam = crew[2]
        let squads = message(from: ana, countdown: countdown([(leo, .late)], mine: false, myAnswer: .going), seenBy: [leo, sam])
        let row = try #require(layout(of: squads, in: [squads]))
        #expect(row.answerFaces.count == 1)
        #expect(row.seenPeople.map(\.id) == [sam.id])
    }

    /// The capsules show (a received countdown the user has not answered): nobody's answer face
    /// does, so everyone who saw it keeps their seen face.
    @Test func capsulesKeepEverySeenFace() throws {
        let ana = crew[0], leo = crew[1], sam = crew[2]
        let squads = message(from: ana, countdown: countdown([(leo, .going)], mine: false), seenBy: [leo, sam])
        let row = try #require(layout(of: squads, in: [squads]))
        #expect(!row.answerCapsules.isEmpty)
        #expect(row.answerFaces.isEmpty)
        #expect(row.seenPeople.map(\.id) == [leo.id, sam.id])
    }

    /// Someone who answered and read on: their seen face stands under the later message as usual,
    /// their answer face under the countdown.
    @Test func answeredAndReadOn() throws {
        let leo = crew[0], sam = crew[1]
        let games = message(from: me, countdown: countdown([(leo, .going)], mine: true), seenBy: [])
        let later = message(from: me, countdown: nil, seenBy: [leo, sam], text: "Bring snacks")
        let first = try #require(layout(of: games, in: [games, later]))
        let second = try #require(layout(of: later, in: [games, later]))
        #expect(first.answerFaces.count == 1)
        #expect(first.seen == nil)
        #expect(second.seenPeople.map(\.id) == [leo.id, sam.id])
    }

    /// More than four: the answers row shows four and "+N"; everyone who answered leaves the seen
    /// strip (the "+N" counts them), and "+N" there counts only who is left.
    @Test func moreThanFour() throws {
        let answered = Array(crew.prefix(5)), onlyRead = Array(crew.suffix(2))
        let games = message(from: me, countdown: countdown(answered.map { ($0, .going) }, mine: true), seenBy: answered + onlyRead)
        let row = try #require(layout(of: games, in: [games]))
        #expect(row.answerFaces.count == FixedChoices.messagesSeenFaces)
        #expect(row.answerMoreText != nil)
        #expect(row.seenPeople.map(\.id) == onlyRead.map(\.id))
        #expect(row.seenMoreText == nil)

        let many = message(from: me, countdown: countdown([(crew[0], .late)], mine: true), seenBy: crew)
        let manyRow = try #require(layout(of: many, in: [many]))
        #expect(manyRow.seenPeople.count == crew.count - 1)
        #expect(manyRow.seenFaces.count == FixedChoices.messagesSeenFaces)
        #expect(manyRow.seenMoreText == MessagesWording.seenMore(crew.count - 1 - FixedChoices.messagesSeenFaces))
    }

    /// A hidden (covered) message has no answers row: every seen face stays.
    @Test func hiddenMessageKeepsEveryFace() throws {
        let leo = crew[0], sam = crew[1]
        var games = message(from: me, countdown: countdown([(leo, .going)], mine: true), seenBy: [leo, sam])
        games.isHidden = true
        let covered = HiddenMessages.covered(games)
        let row = try #require(layout(of: covered, in: [covered]))
        #expect(row.answerFaces.isEmpty)
        #expect(row.seenPeople.map(\.id) == [leo.id, sam.id])
    }

    /// Read Receipts off: nobody's position comes in, so no seen faces; the answers still show.
    @Test func readReceiptsOff() throws {
        let leo = crew[0]
        let games = message(from: me, countdown: countdown([(leo, .going)], mine: true), seenBy: [])
        let row = try #require(layout(of: games, in: [games]))
        #expect(row.answerFaces.count == 1)
        #expect(row.seen == nil)
        #expect(row.seenPeople.isEmpty)
    }

    /// A settled countdown keeps its answers' faces, and the rule.
    @Test func settledCountdown() throws {
        let leo = crew[0], sam = crew[1]
        let games = message(from: me, countdown: countdown([(leo, .out)], mine: true, running: false), seenBy: [leo, sam])
        let row = try #require(layout(of: games, in: [games]))
        #expect(row.answerFaces.count == 1)
        #expect(row.seenPeople.map(\.id) == [sam.id])
    }

    /// The menu and VoiceOver: the strip's people are fewer, but the list names everyone who saw it.
    @Test func listNamesEveryone() throws {
        let leo = crew[0], sam = crew[1]
        let games = message(from: me, countdown: countdown([(leo, .going)], mine: true), seenBy: [leo, sam])
        let row = try #require(layout(of: games, in: [games]))
        let cell = ChatMessageCell(frame: CGRect(x: 0, y: 0, width: 402, height: row.height))
        cell.configure(row, fonts: fonts, pictures: ChatPictures())
        let label = cell.accessibilityLabel ?? ""
        #expect(label.contains(leo.name) && label.contains(sam.name), "VoiceOver names both")
        #expect(cell.seenViewIfLoaded?.people.map(\.id) == [sam.id])
    }

    /// Each answer has its own badge (In, Late, Can't), so an answer face never reads as a seen one.
    @Test func everyAnswerHasABadge() {
        let symbols = CountdownAnswer.allCases.map(CountdownFaceView.badgeSymbol)
        #expect(Set(symbols).count == CountdownAnswer.allCases.count)
        for symbol in symbols { #expect(UIImage(systemName: symbol) != nil, "\(symbol) exists") }
    }
}
#endif
