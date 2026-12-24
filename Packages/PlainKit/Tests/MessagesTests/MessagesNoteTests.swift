import Foundation
@testable import Messages
import MessagesCore
import Testing

/// A note with a link or a shared text (review M7): the link stays whole, the note gives way.
struct MessagesNoteTests {
    private let link = "http://example.com/a/very/long/path?with=query&and=more"

    @Test func aShortNoteGoesWithTheLinkWhole() {
        let joined = MessagesNote.join("  Look  ", link)
        #expect(joined.text == "Look\n" + link)
        #expect(!joined.noteCut)
    }

    @Test func aLongNoteIsCutAndTheLinkStays() {
        let note = String(repeating: "a", count: MessagesRules.maxTextScalars)
        let joined = MessagesNote.join(note, link)
        #expect(joined.noteCut)
        #expect(joined.text.hasSuffix("\n" + link))
        #expect(joined.text.unicodeScalars.count == MessagesRules.maxTextScalars)
    }

    @Test func theCutNeverSplitsACharacter() {
        // A family emoji is 7 scalars: the cut lands before it, not inside it.
        let family = "👨‍👩‍👧‍👦"
        #expect(family.unicodeScalars.count == 7)
        let note = String(repeating: "b", count: 10) + family
        let cut = MessagesNote.prefix(note, scalars: 13)
        #expect(cut == String(repeating: "b", count: 10))
        #expect(MessagesNote.prefix(note, scalars: 17) == note)
    }

    @Test func theRoomBesideALinkLeavesTheNewLine() {
        #expect(MessagesNote.room(beside: link) == MessagesRules.maxTextScalars - link.unicodeScalars.count - 1)
        #expect(MessagesNote.room(beside: "") == MessagesRules.maxTextScalars)
    }

    @Test func noNoteIsTheTailAlone() {
        let joined = MessagesNote.join("   ", link)
        #expect(joined.text == link)
        #expect(!joined.noteCut)
    }
}
