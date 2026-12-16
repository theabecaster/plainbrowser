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
    private func layout(of message: ChatMessage, in messages: [ChatMessage], width: CGFloat = 402, group: Bool = true, fonts: ChatFonts? = nil) -> ChatRowLayout? {
        let rows = ChatTimeline(messages: messages, isGroup: group, now: now).rows
        var cache = ChatMeasureCache()
        return ChatMeasurer.measure(rows, width: width, isGroup: group, fonts: fonts ?? self.fonts, cache: &cache, now: now).first { layout in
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

    /// The capsules show (a received group countdown the user has not answered): those who
    /// already answered show under them, in words and faces; nobody twice, the rest keep their
    /// seen faces (fix-answers-followup).
    @Test func capsulesThenTheOthersAnswers() throws {
        let ana = crew[0], leo = crew[1], sam = crew[2]
        let squads = message(from: ana, countdown: countdown([(leo, .going)], mine: false), seenBy: [leo, sam])
        let row = try #require(layout(of: squads, in: [squads]))
        #expect(!row.answerCapsules.isEmpty)
        #expect(row.answerTexts.map(\.text) == ["In"])
        #expect(row.answerFaces.map(\.person.id) == [leo.id])
        let capsulesBottom = try #require(row.answerCapsules.map(\.frame.maxY).max())
        #expect(row.answerFaces[0].frame.minY >= capsulesBottom + 8, "under the capsules, clear of their taps")
        #expect(row.seenPeople.map(\.id) == [sam.id], "Leo once, Sam's seen face stays")
        // A DM: the sender never answers their own, so the capsules stand alone.
        let dm = try #require(layout(of: squads, in: [squads], group: false))
        #expect(dm.answerFaces.isEmpty && dm.answerTexts.isEmpty)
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
        #expect(row.answerTexts.map(\.text) == ["In", "+1"])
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

    /// The menu and VoiceOver: the strip's people are fewer, but the list names everyone who saw it.
    @Test func listNamesEveryone() throws {
        let leo = crew[0], sam = crew[1]
        let games = message(from: me, countdown: countdown([(leo, .going)], mine: true), seenBy: [leo, sam])
        let row = try #require(layout(of: games, in: [games]))
        let cell = ChatMessageCell(frame: CGRect(x: 0, y: 0, width: 402, height: row.height))
        cell.configure(row, fonts: fonts, pictures: ChatPictures())
        let seen = try #require(MessagesWording.seenBy([leo, sam]))
        #expect((cell.accessibilityLabel ?? "").contains(seen), "VoiceOver says both saw it")
        #expect(cell.seenViewIfLoaded?.people.map(\.id) == [sam.id], "one face in the strip")
        #expect(cell.seenViewIfLoaded?.listed.map(\.id) == [leo.id, sam.id], "both in the list")
    }

    /// Covered in place (before its covered layout is measured): the answers row goes, so those
    /// who answered get their seen face back at once, in the answers row's place.
    @Test func coveredInPlaceBringsBackEveryFace() throws {
        let leo = crew[0], sam = crew[1]
        let games = message(from: me, countdown: countdown([(leo, .going)], mine: true), seenBy: [leo, sam])
        let row = try #require(layout(of: games, in: [games]))
        let answers = try #require(row.answers)
        let covered = row.coveredInPlace()
        #expect(covered.answerFaces.isEmpty)
        #expect(covered.seenPeople.map(\.id) == [leo.id, sam.id])
        #expect(covered.seenFaces.count == 2)
        #expect(covered.seen?.minY == answers.minY)
        #expect(covered.height == row.height, "the same place and size")

        // Everyone who saw it answered: no strip until covered, then all of them.
        let all = message(from: me, countdown: countdown([(leo, .going), (sam, .late)], mine: true), seenBy: [leo, sam])
        let allRow = try #require(layout(of: all, in: [all]))
        #expect(allRow.seen == nil)
        #expect(allRow.coveredInPlace().seenPeople.map(\.id) == [leo.id, sam.id])
    }

    /// A measure cache across the change: someone answers, and the cached row drops their face.
    @Test func answeringChangesTheCachedRow() throws {
        let leo = crew[0], sam = crew[1]
        var games = message(from: me, countdown: countdown([(leo, .going)], mine: true), seenBy: [leo, sam])
        var cache = ChatMeasureCache()
        func measure() -> ChatRowLayout? {
            ChatMeasurer.measure(ChatTimeline(messages: [games], isGroup: true, now: now).rows, width: 402, isGroup: true, fonts: fonts, cache: &cache, now: now)
                .first { if case .bubble = $0.row { true } else { false } }
        }
        #expect(measure()?.seenPeople.map(\.id) == [sam.id])
        games.countdown?.answers.append(.init(person: sam, answer: .going))
        let after = try #require(measure())
        #expect(after.seen == nil)
        #expect(after.answerFaces.count == 2)
    }

    /// A held answer face (a copy flies to it) stays hidden through a reconfigure, shows at the
    /// release, and a reused cell holds nothing.
    @Test func heldAnswerFaceWaitsForItsCopy() throws {
        let leo = crew[0], sam = crew[1]
        let games = message(from: me, countdown: countdown([(leo, .going), (sam, .going)], mine: true), seenBy: [])
        let row = try #require(layout(of: games, in: [games]))
        let cell = ChatMessageCell(frame: CGRect(x: 0, y: 0, width: 402, height: row.height))
        cell.configure(row, fonts: fonts, pictures: ChatPictures())
        func face(_ person: ChatPerson) -> CountdownFaceView? {
            func all(_ view: UIView) -> [CountdownFaceView] { view.subviews.flatMap { ($0 as? CountdownFaceView).map { [$0] } ?? all($0) } }
            return all(cell).first { $0.person == person.id }
        }
        cell.holdAnswerFaces([sam.id])
        #expect(face(sam)?.isHidden == true)
        #expect(face(leo)?.isHidden == false)
        cell.configure(row, fonts: fonts, pictures: ChatPictures())
        #expect(face(sam)?.isHidden == true, "a reconfigure keeps it waiting")
        cell.releaseAnswerFaces()
        #expect(face(sam)?.isHidden == false)
        cell.holdAnswerFaces([sam.id])
        cell.prepareForReuse()
        cell.configure(row, fonts: fonts, pictures: ChatPictures())
        #expect(face(sam)?.isHidden == false, "a reused cell holds nothing")
    }

    /// A DM: one line in words in Read's place, no face. The user's own countdown says the other
    /// person's answer by first name; theirs says the user's own.
    @Test func directMessageSaysTheAnswerInWords() throws {
        let gab = ChatPerson(id: UUID(), name: "Gabriela Ruiz", handle: "gab")
        for (answer, words) in [(CountdownAnswer.going, "Gabriela is in"), (.late, "Gabriela is late"), (.out, "Gabriela can't")] {
            let own = message(from: me, countdown: countdown([(gab, answer)], mine: true), seenBy: [])
            let row = try #require(layout(of: own, in: [own], group: false))
            #expect(row.answerTexts.map(\.text) == [words])
            #expect(row.answerFaces.isEmpty, "no face in a DM")
            #expect(row.answerLine)
            #expect(row.footerText == nil, "the answer takes Read's place")
        }
        for (answer, words) in [(CountdownAnswer.going, "You're in"), (.late, "You're late"), (.out, "You can't")] {
            let theirs = message(from: gab, countdown: countdown([(me, answer)], mine: false, myAnswer: answer), seenBy: [])
            let row = try #require(layout(of: theirs, in: [theirs], group: false))
            #expect(row.answerTexts.map(\.text) == [words])
            #expect(row.answerFaces.isEmpty)
        }
        // Nobody answered yet: Read shows as before.
        let waiting = message(from: me, countdown: countdown([], mine: true), seenBy: [])
        let row = try #require(layout(of: waiting, in: [waiting], group: false))
        #expect(row.answerTexts.isEmpty)
        #expect(row.footerText == MessagesWording.delivery(.read))
    }

    /// A group: each answer's word, then its faces, In then Late then Can't.
    @Test func groupSaysEachAnswerBeforeItsFaces() throws {
        let ana = crew[0], leo = crew[1], sam = crew[2]
        let games = message(from: me, countdown: countdown([(ana, .going), (leo, .late), (sam, .out)], mine: true), seenBy: [])
        let row = try #require(layout(of: games, in: [games]))
        #expect(row.answerTexts.map(\.text) == ["In", "Late", "Can't"])
        #expect(row.answerFaces.map(\.person.id) == [ana.id, leo.id, sam.id])
        // On one line, each word before its own face.
        let words = row.answerTexts.map(\.frame), faces = row.answerFaces.map(\.frame)
        for i in 0..<3 { #expect(words[i].maxX <= faces[i].minX) }
        #expect(Set(faces.map(\.minY)).count == 1, "one line")
        // At the largest text they go one a line, never cut.
        let big = try #require(layout(of: games, in: [games], width: 320, fonts: ChatFonts(category: .accessibilityExtraExtraExtraLarge)))
        #expect(Set(big.answerFaces.map(\.frame.minY)).count == 3, "one a line")
        #expect(big.answerTexts.allSatisfy { $0.frame.minX >= 0 && $0.frame.maxX <= 320 })
    }

    /// Cancelled or replaced: no answers at all. Ended: the record alone, no faces beside it.
    @Test func settledShowsNoAnswersRow() throws {
        let leo = crew[0], sam = crew[1]
        for phase in [ChatCountdown.Phase.cancelled, .replaced, .ended] {
            let start = now.addingTimeInterval(-7200)
            let c = ChatCountdown(key: "k", phase: phase, start: start, end: start.addingTimeInterval(600), answers: [.init(person: leo, answer: .going)], isMine: true)
            let games = message(from: me, countdown: c, seenBy: [leo, sam])
            for group in [true, false] {
                let row = try #require(layout(of: games, in: [games], group: group))
                #expect(row.answerFaces.isEmpty && row.answerTexts.isEmpty && row.answers == nil, "\(phase)")
                if group { #expect(row.seenPeople.map(\.id) == [leo.id, sam.id], "nobody's answer shows, so the faces stay") }
            }
        }
    }
    /// VoiceOver: everyone else by name, the user's own apart, each once; a settled one says its
    /// record; a cancelled one no answers.
    @Test func voiceOverSaysEachAnswerOnce() throws {
        let ana = crew[0], leo = crew[1]
        var c = countdown([(ana, .going), (me, .going), (leo, .late)], mine: false, myAnswer: .going)
        c.answers[1].isMe = true
        #expect(CountdownWording.answersSpoken(c) == "\(ana.name) in, \(leo.name) late")
        let squads = message(from: ana, countdown: c, seenBy: [])
        let row = try #require(layout(of: squads, in: [squads]))
        let cell = ChatMessageCell(frame: CGRect(x: 0, y: 0, width: 402, height: row.height))
        cell.configure(row, fonts: fonts, pictures: ChatPictures())
        let label = cell.accessibilityLabel ?? ""
        #expect(!label.contains(me.name), "the user is never named")
        #expect(label.components(separatedBy: CountdownWording.yourAnswer(.going)).count == 2, "their answer once")

        let start = now.addingTimeInterval(-7200)
        let ended = ChatCountdown(key: "k", phase: .ended, start: start, end: start.addingTimeInterval(600), answers: [.init(person: ana, answer: .going)], isMine: true)
        let old = message(from: me, countdown: ended, seenBy: [])
        let endedRow = try #require(layout(of: old, in: [old]))
        let endedCell = ChatMessageCell(frame: CGRect(x: 0, y: 0, width: 402, height: endedRow.height))
        endedCell.configure(endedRow, fonts: fonts, pictures: ChatPictures())
        let spoken = endedCell.accessibilityLabel ?? ""
        #expect(spoken.contains("Countdown ended, \(ana.name) in"), "ended, and who was in")
        #expect((endedCell.accessibilityLabel ?? "").components(separatedBy: ana.name).count == 2, "Ana once")
    }

    /// The largest text on a narrow column: one answer with many faces never runs past the
    /// column; fewer faces show and "+N" counts the rest.
    @Test func aWidePieceFitsTheColumn() throws {
        let games = message(from: me, countdown: countdown(crew.map { ($0, .out) }, mine: true), seenBy: [])
        let row = try #require(layout(of: games, in: [games], width: 320, fonts: ChatFonts(category: .accessibilityExtraExtraExtraLarge)))
        let shown = row.answerFaces.count
        #expect(shown >= 1)
        #expect(row.answerTexts.last?.text == MessagesWording.seenMore(crew.count - shown))
        for f in row.answerFaces.map(\.frame) + row.answerTexts.map(\.frame) { #expect(f.minX >= 0 && f.maxX <= 320) }
    }

    /// A row measured while it ran, shown again after it settled, knows it is stale.
    @Test func theMeasuredPhaseIsKept() throws {
        let leo = crew[0]
        let games = message(from: me, countdown: countdown([(leo, .going)], mine: true), seenBy: [])
        let row = try #require(layout(of: games, in: [games]))
        #expect(row.countdownPhase == .running)
        #expect(ChatMeasureCache.CountdownPhase.of(row.row, at: now.addingTimeInterval(7200)) != row.countdownPhase)
    }
    /// The answers as a row's last part: the row holds the whole 44 pt Answers target, so the
    /// conversation's last row takes taps on all of it (answers-polish).
    @Test func theRowHoldsTheAnswersTarget() throws {
        let gab = ChatPerson(id: UUID(), name: "Gabriela Ruiz", handle: "gab")
        let dm = message(from: me, countdown: countdown([(gab, .going)], mine: true), seenBy: [])
        let line = try #require(layout(of: dm, in: [dm], group: false))
        let answers = try #require(line.answers)
        #expect(line.height >= answers.maxY + max(0, (44 - answers.height) / 2))
        let ana = crew[0], leo = crew[1]
        let squads = message(from: ana, countdown: countdown([(leo, .going)], mine: false), seenBy: [])
        let row = try #require(layout(of: squads, in: [squads]))
        let faces = try #require(row.answers)
        #expect(row.height >= faces.maxY + 2 * max(0, (44 - faces.height) / 2), "under the capsules it grows downward only")
    }
}
#endif
