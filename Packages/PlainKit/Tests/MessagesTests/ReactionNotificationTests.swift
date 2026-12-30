import Foundation
@testable import Messages
@testable import MessagesCore
import Testing

/// Reaction rows (notifications spec §8 "Reaction quotes").
@Suite struct ReactionNotificationTests {
    typealias World = NotificationsTests.World
    static let me = ID16(Data(repeating: 1, count: 16))!
    static let ana = ID16(Data(repeating: 2, count: 16))!

    static func reaction(_ emoji: String = "❤️", author: ID16 = me, remove: Bool = false) -> Body {
        .reaction(target: .random(), targetAuthor: author, emoji: emoji, remove: remove)
    }

    static func text(_ target: ReactionTarget?, author: ID16 = me) -> String? {
        NotificationComposer.reactionText(reaction(author: author), me: me, target: target)
    }

    static func target(_ json: Data) throws -> ReactionTarget? { ReactionTarget(try Body.parse(json)) }

    static func ref(_ type: String = "image/jpeg") -> [String: Any] { NotificationPictureTests.ref(type: type) }

    @Test func textTargetsAreQuotedAndClipped() throws {
        #expect(Self.text(.quote("see you at 8")) == "Reacted ❤️ to \u{201C}see you at 8\u{201D}")
        // The first line only; a bidi control never reaches the row.
        #expect(Self.text(.quote("  see you\u{202E} at 8 \nand bring snacks")) == "Reacted ❤️ to \u{201C}see you at 8\u{201D}")
        let long = String(repeating: "a", count: NotificationChoices.reactionQuoteScalars + 20)
        let cut = String(repeating: "a", count: NotificationChoices.reactionQuoteScalars)
        #expect(Self.text(.quote(long)) == "Reacted ❤️ to \u{201C}\(cut)…\u{201D}")
        // Never empty quotes.
        #expect(Self.text(.quote(" \n\u{200E}\n ")) == "Reacted ❤️ to your message")
        let thumbs = NotificationComposer.reactionText(Self.reaction("👍🏽"), me: Self.me, target: .quote("ok"))
        #expect(thumbs == "Reacted 👍🏽 to \u{201C}ok\u{201D}")
    }

    @Test func otherTargetsNameWhatTheyWere() throws {
        #expect(Self.text(.photo) == "Reacted ❤️ to your photo")
        #expect(Self.text(.photos) == "Reacted ❤️ to your photos")
        #expect(Self.text(.video) == "Reacted ❤️ to your video")
        #expect(Self.text(.videos) == "Reacted ❤️ to your videos")
        #expect(Self.text(.photosAndVideos) == "Reacted ❤️ to your photos and videos")
        #expect(Self.text(.link) == "Reacted ❤️ to your link")

        // A caption first, as the message's own row reads.
        #expect(try Self.target(BodyEncoder.media([Self.ref()], text: nil)) == .photo)
        #expect(try Self.target(BodyEncoder.media([Self.ref(), Self.ref()], text: nil)) == .photos)
        #expect(try Self.target(BodyEncoder.media([Self.ref("video/mp4")], text: nil)) == .video)
        #expect(try Self.target(BodyEncoder.media([Self.ref("video/mp4"), Self.ref("video/mp4")], text: nil)) == .videos)
        #expect(try Self.target(BodyEncoder.media([Self.ref(), Self.ref("video/mp4")], text: nil)) == .photosAndVideos)
        #expect(try Self.target(BodyEncoder.media([Self.ref()], text: "the view\nfrom the top")) == .quote("the view"))
        #expect(try Self.target(BodyEncoder.card(.init(url: "https://example.com/p/1"), text: nil)) == .link)
        #expect(try Self.target(BodyEncoder.card(.init(url: "https://example.com/p/1"), text: "look")) == .quote("look"))
        let file = BodyEncoder.file([
            "id": ID16.random().uuidString, "key": Base64URL.encode(Crypto.random32()), "sha256": Base64URL.encode(Crypto.random32()),
            "size": 100, "type": "application/pdf", "name": "Packing list.pdf", "expires_at": 1,
        ], text: nil)
        #expect(try Self.target(file) == .quote("Packing list.pdf"))
        #expect(Self.text(try Self.target(file)) == "Reacted ❤️ to \u{201C}Packing list.pdf\u{201D}")
        #expect(ReactionTarget(.text(text: "hi", mentions: [])) == .quote("hi"))
        #expect(ReactionTarget(Self.reaction()) == nil)
    }

    @Test func fallbacksNeverClaimWhatTheyCannotKnow() {
        #expect(Self.text(nil) == "Reacted ❤️ to your message")
        // Never "your", whatever it holds.
        #expect(Self.text(.quote("Ana's words"), author: Self.ana) == "Reacted ❤️ to a message")
        #expect(Self.text(nil, author: Self.ana) == "Reacted ❤️ to a message")
        #expect(NotificationComposer.reactionText(Self.reaction(remove: true), me: Self.me, target: .quote("x")) == nil)
        #expect(NotificationComposer.reactionText(.text(text: "hi", mentions: []), me: Self.me, target: nil) == nil)
    }

    @Test func extensionRowsInADMAndAGroup() async throws {
        let w = try World()
        func body(author: ID16, remove: Bool = false) -> String {
            #"{"t":"reaction","target":""# + ID16.random().uuidString + #"","target_author":""# + author.uuidString
                + #"","emoji":"❤️","remove":\#(remove)}"#
        }
        func decide(_ json: String, in c: ID16) async throws -> NotificationDecision {
            await w.decide(w.push(try w.seal(json, from: w.ana, in: c, notify: .quiet), k: "m", conversation: c), sound: true)
        }
        guard case .show(let dm) = try await decide(body(author: w.me.id), in: w.dm) else { throw CancellationError() }
        #expect(dm.title == "Ana" && dm.body == "Reacted ❤️ to your message" && !dm.sound && dm.passive)
        guard case .show(let group) = try await decide(body(author: w.me.id), in: w.group) else { throw CancellationError() }
        #expect(group.title == "Trip" && group.body == "Ana: Reacted ❤️ to your message" && !group.sound && group.passive)
        // Ben's message, pushed as if it were mine.
        guard case .show(let other) = try await decide(body(author: w.ben.id), in: w.group) else { throw CancellationError() }
        #expect(other.body == "Ana: Reacted ❤️ to a message" && !other.sound && other.passive)
        // The generic row a non-filtered push must show.
        #expect(try await decide(body(author: w.me.id, remove: true), in: w.dm) == .show(.generic))
    }
}
