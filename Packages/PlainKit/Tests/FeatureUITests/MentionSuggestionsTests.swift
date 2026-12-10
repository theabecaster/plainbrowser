import Foundation
@testable import FeatureUI
import MessagesCore
import Testing

/// When the suggestions above a group's composer open and whom they offer
/// (docs/research/group-mentions-design.md §3.1, §3.2).
@Suite struct MentionSuggestionsTests {
    let ana = ChatPerson(id: UUID(), name: "Ana Martín", handle: "ana_m")
    let lucia = ChatPerson(id: UUID(), name: "Lucía", handle: "lucia")
    let ben = ChatPerson(id: UUID(), name: "ben", handle: "ben")
    let ana2 = ChatPerson(id: UUID(), name: "Ana Ruiz", handle: "anar")

    @Test func anAtAtAWordStartOpensThem() {
        #expect(MentionSuggestions.query(in: "@", caret: 1)?.text == "")
        #expect(MentionSuggestions.query(in: "hi @an", caret: 6) == .init(range: NSRange(location: 3, length: 3), text: "an"))
        #expect(MentionSuggestions.query(in: "(@an", caret: 4)?.text == "an")
        #expect(MentionSuggestions.query(in: "line\n@b", caret: 7)?.text == "b")
        // One space inside a name, never two, never first.
        #expect(MentionSuggestions.query(in: "@ana m", caret: 6)?.text == "ana m")
        #expect(MentionSuggestions.query(in: "@ana  m", caret: 7) == nil)
        #expect(MentionSuggestions.query(in: "@ a", caret: 3) == nil)
    }

    @Test func anAddressOrAPlainNameNeverOpensThem() {
        #expect(MentionSuggestions.query(in: "ana@mail", caret: 8) == nil)
        #expect(MentionSuggestions.query(in: "Ana said", caret: 3) == nil)
        #expect(MentionSuggestions.query(in: "@ana\nhi", caret: 7) == nil)
        // Past the length a name is typed to.
        let long = "@" + String(repeating: "a", count: 40)
        #expect(MentionSuggestions.query(in: long, caret: (long as NSString).length) == nil)
        // Inside a name already picked.
        #expect(MentionSuggestions.query(in: "@Ana", caret: 4, taken: [NSRange(location: 0, length: 4)]) == nil)
    }

    @Test func theFilterReadsEveryWordWithoutCaseOrAccents() {
        let people = [ana, lucia, ben, ana2]
        #expect(MentionSuggestions.filter(people, query: "").map(\.name) == people.map(\.name))
        #expect(MentionSuggestions.filter(people, query: "luc").map(\.name) == ["Lucía"])
        #expect(MentionSuggestions.filter(people, query: "MART").map(\.name) == ["Ana Martín"])
        #expect(MentionSuggestions.filter(people, query: "ana").map(\.name) == ["Ana Martín", "Ana Ruiz"])
        #expect(MentionSuggestions.filter(people, query: "ana r").map(\.name) == ["Ana Ruiz"])
        #expect(MentionSuggestions.filter(people, query: "ana_").map(\.name) == ["Ana Martín"])
        #expect(MentionSuggestions.filter(people, query: "zz").isEmpty)
    }

    @Test func whoWroteLastComesFirst() {
        let ordered = MentionSuggestions.ordered([ana, lucia, ben, ana2], recentWriters: [ben.id, ana2.id])
        #expect(ordered.map(\.name) == ["ben", "Ana Ruiz", "Ana Martín", "Lucía"])
    }

    @Test func aPickInsertsTheNameEveryReaderChecks() {
        #expect(MentionSuggestions.insertion(for: ana) == "Ana Martín")
        // A person with no name set: their bare username, as rule (c) compares it.
        let plain = ChatPerson(id: UUID(), name: "", handle: "plain.leo")
        #expect(MentionSuggestions.insertion(for: plain) == "leo")
        #expect(MessageMentions.wordsName("leo", name: nil, handle: "plain.leo"))
    }

    @Test func aMessageShowsItsPeoplesCurrentNamesAndEditsThem() {
        var message = ChatMessage(id: UUID(), sender: ben, isOwn: false, text: "Al, see you", date: Date())
        message.mentions = [ChatMention(person: ana.id, handle: ana.handle, range: NSRange(location: 0, length: 2), name: "Ana Martín", isMe: false)]
        #expect(message.shownText == "Ana Martín, see you")
        let edit = message.shownComposerText
        #expect(edit.text == "Ana Martín, see you" && edit.mentions == [ChatComposerMention(person: ana.id, range: NSRange(location: 0, length: 10))])
        // Words that did not name the person keep their words.
        message.mentions[0].name = nil
        #expect(message.shownText == "Al, see you")
    }
}
