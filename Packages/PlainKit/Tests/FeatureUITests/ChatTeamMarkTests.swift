import Foundation
import Testing
@testable import FeatureUI

/// A message's Plain Team mark is held by reference (`ChatMessage.team`, send-cost-team-mark,
/// 2026-12-16): messages compare and hash by what the mark says, never by which box holds it.
@Suite struct ChatTeamMarkTests {
    private let me = ChatPerson(id: UUID(), name: "Ana Ruiz", handle: "ana")
    private let date = Date(timeIntervalSince1970: 1_800_000_000)

    private func message(_ id: UUID, team: ChatTeamMark?) -> ChatMessage {
        var message = ChatMessage(id: id, sender: me, isOwn: false, text: "Where is Reader?", date: date)
        message.team = team
        return message
    }

    @Test func equalMarksInTwoBoxesAreEqual() {
        let id = UUID()
        let a = message(id, team: ChatTeamMark(byline: .ai, reportLine: "Plain 1.0", isLocal: false))
        let b = message(id, team: ChatTeamMark(byline: .ai, reportLine: "Plain 1.0", isLocal: false))
        #expect(a == b)
        #expect(a.hashValue == b.hashValue)
        #expect(a.team == b.team)
    }

    @Test func aChangedMarkIsNotEqual() {
        let id = UUID()
        let a = message(id, team: ChatTeamMark(byline: .ai, isLocal: false))
        let byline = message(id, team: ChatTeamMark(byline: .automatic, isLocal: false))
        let local = message(id, team: ChatTeamMark(byline: .ai, isLocal: true))
        let none = message(id, team: nil)
        #expect(a != byline)
        #expect(a != local)
        #expect(a != none)
        // A change through the property makes a new box: the copy it came from keeps its mark.
        var changed = a
        changed.team?.byline = .automatic
        #expect(changed.team?.byline == .automatic)
        #expect(a.team?.byline == .ai)
        #expect(changed != a)
    }

    @Test func noMarkStaysNil() {
        var plain = message(UUID(), team: nil)
        #expect(plain.team == nil)
        plain.team = ChatTeamMark(byline: nil, isLocal: false)
        #expect(plain.team != nil)
        plain.team = nil
        #expect(plain.team == nil)
    }
}
