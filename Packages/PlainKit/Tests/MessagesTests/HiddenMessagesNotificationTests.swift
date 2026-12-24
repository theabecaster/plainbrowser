import Foundation
@testable import Messages
@testable import MessagesCore
import Testing

/// Hidden messages in notifications (docs/state-rules.md, "Messages: hidden messages"): a Hide
/// Media chat's row names the kind only and attaches no picture, checked again after the fetch;
/// an unsend in a chat with hidden messages removes its row without rebuilding it.
@Suite struct HiddenMessagesNotificationTests {
    typealias World = NotificationsTests.World
    typealias Pictures = NotificationPictureTests

    func plan(_ w: World, _ body: Data, notify: Notify = .normal) async throws -> NotificationPlan {
        let json = try #require(String(data: body, encoding: .utf8))
        guard case .show(let plan) = await w.decide(w.push(try w.seal(json, from: w.ana, in: w.dm, notify: notify), k: "m", conversation: w.dm)) else {
            throw CancellationError()
        }
        return plan
    }

    @Test func aHideMediaChatNamesTheKindAndAttachesNoPicture() async throws {
        let w = try World(dmHidesMedia: true)
        let photo = try await plan(w, BodyEncoder.media([Pictures.ref()], text: "the view\nfrom the top"))
        #expect(photo.body == "Photo" && photo.picture == nil)
        let photos = try await plan(w, BodyEncoder.media([Pictures.ref(), Pictures.ref(), Pictures.ref()], text: nil))
        #expect(photos.body == "Photo" && photos.picture == nil)
        let video = try await plan(w, BodyEncoder.media([Pictures.ref(type: "video/mp4", size: 5000)], text: "clip"))
        #expect(video.body == "Video")
        var file = Pictures.ref(type: "application/pdf")
        file["name"] = "Packing list.pdf"
        file["w"] = nil
        file["h"] = nil
        #expect(try await plan(w, BodyEncoder.file(file, text: "for you")).body == "File")
        let card = #"{"t":"card","url":"https://example.com/p/1","text":"look at this"}"#
        #expect(try await plan(w, Data(card.utf8)).body == "Link")
        // Text is not media: it says what it says.
        #expect(try await plan(w, Data(NotificationsTests.text("hello").utf8)).body == "hello")
    }

    @Test func aPictureFetchedBeforeHideMediaWentOnIsDropped() async throws {
        let w = try World()
        let p = try await plan(w, BodyEncoder.media([Pictures.ref()], text: nil))
        #expect(p.picture != nil)
        let processor = NotificationProcessor(secrets: w.secrets.view(as: .appExtension), files: w.files, fetch: { _ in nil })
        let opened = MessagesSessionFile.read(w.files.session)
        #expect(processor.stillShows(p, session: opened))
        try w.change(w.dm) { $0.hidesMedia = true }
        #expect(!processor.stillShows(p, session: opened))
    }

    @Test func aRowMadeBeforeHideMediaWentOnIsJudgedAgainOnEveryPath() async throws {
        let w = try World()
        var ref = Pictures.ref(type: "application/pdf")
        ref["name"] = "Packing list.pdf"
        ref["w"] = nil
        ref["h"] = nil
        let file = try await plan(w, BodyEncoder.file(ref, text: "for you"))
        let text = try await plan(w, Data(NotificationsTests.text("hello").utf8))
        let processor = NotificationProcessor(secrets: w.secrets.view(as: .appExtension), files: w.files, fetch: { _ in nil })
        let opened = MessagesSessionFile.read(w.files.session)
        #expect(file.picture == nil && processor.stillShows(file, session: opened))
        try w.change(w.dm) { $0.hidesMedia = true }
        // A file row with its caption, made before: dropped. Text stays; a row made for the
        // Hide Media chat (the kind only) stays too.
        #expect(!processor.stillShows(file, session: opened))
        #expect(processor.stillShows(text, session: opened))
        let kindOnly = try await plan(w, BodyEncoder.file(ref, text: "for you"))
        #expect(kindOnly.body == "File" && processor.stillShows(kindOnly, session: opened))
    }

    @Test func aMessageHiddenWhileItsPushWasOpenedShowsNothing() async throws {
        let w = try World(dmHasHidden: true)
        let p = try await plan(w, Data(NotificationsTests.text("just between us").utf8))
        let processor = NotificationProcessor(secrets: w.secrets.view(as: .appExtension), files: w.files, fetch: { _ in nil })
        let opened = MessagesSessionFile.read(w.files.session)
        #expect(processor.stillShows(p, session: opened))
        // Another message hidden meanwhile changes nothing; this one being hidden drops the row.
        try w.change(w.dm) { $0.hiddenMessages.insert(ID16.random()) }
        #expect(processor.stillShows(p, session: opened))
        let id = try #require(p.messageID)
        try w.change(w.dm) { $0.hiddenMessages.insert(id) }
        #expect(!processor.stillShows(p, session: opened))
    }

    @Test func aMessageHiddenBeforeItsPushSaysOnlyThat() async throws {
        let w = try World()
        let id = Identifiers.makeClientID(nowMs: NotificationsTests.now)
        try w.change(w.dm) { $0.hiddenMessages.insert(id) }
        let sealed = try w.seal(NotificationsTests.text("just between us"), from: w.ana, in: w.dm, clientID: id)
        guard case .show(let p) = await w.decide(w.push(sealed, k: "m", conversation: w.dm)) else {
            Issue.record("a row shows")
            return
        }
        #expect(p.body == HiddenLines.message && p.picture == nil)
    }

    @Test func aRebuiltRowIsDroppedOnceTheChatHasHiddenMessages() async throws {
        let w = try World()
        var rebuilt = try await plan(w, Data(NotificationsTests.text("an older message").utf8))
        rebuilt.shownSeq = 41
        let processor = NotificationProcessor(secrets: w.secrets.view(as: .appExtension), files: w.files, fetch: { _ in nil })
        let opened = MessagesSessionFile.read(w.files.session)
        #expect(processor.stillShows(rebuilt, session: opened))
        try w.change(w.dm) { $0.hasHidden = true }
        #expect(!processor.stillShows(rebuilt, session: opened))
    }

    @Test func anUnsendInAChatWithHiddenMessagesRebuildsNothing() async throws {
        for world in [try World(dmHidesMedia: true), try World(dmHasHidden: true)] {
            let ref = PushRef.ref(pushSecret: world.pushSecret, conversation: world.dm)
            let body = #"{"t":"unsend","target":""# + ID16.random().uuidString + #"","target_seq":42,"previous":{"seq":41,"sender":""#
                + world.ana.id.uuidString + #"","text":"the secret"}}"#
            let sealed = try world.seal(body, from: world.ana, in: world.dm, notify: .retract, class: .control)
            #expect(await world.decide(world.push(sealed, k: "x", conversation: world.dm, rs: 40)) == .unsend(thread: ref, seq: 42, rebuild: nil))
        }
    }

    /// Codex code round 8: a row the extension built from the snapshot before a Hide and
    /// delivered after the app's sweep is not kept for good. It says what it was made with, so
    /// the next sweep (the extension's next run, Plain's return) judges it against the snapshot
    /// as it is then and takes it; no clock, no stored sweep.
    @Test func aRowBuiltBeforeAHideGoesAtTheNextSweep() async throws {
        let w = try World()
        let text = try await plan(w, Data(NotificationsTests.text("just between us").utf8))
        let photo = try await plan(w, BodyEncoder.media([Pictures.ref()], text: "the view"))
        let rows = [text, photo].enumerated().map { i, plan in
            NotificationRows.Shown(
                identifier: "row\(i)", conversation: plan.conversation,
                made: NotificationRows.Made(userInfo: [NotificationRows.Made.key: NotificationRows.Made(plan).userInfo])
            )
        }
        func sweep() throws -> Set<String> {
            let session = try #require(MessagesSessionFile.read(w.files.session))
            let snapshot = try #require(w.files.snapshot(secrets: w.secrets, session: session))
            let chats = Dictionary(uniqueKeysWithValues: snapshot.conversations.map { ($0.id, NotificationRows.Hiding($0)) })
            return Set(NotificationRows.revealing(rows, chats: chats))
        }
        #expect(try sweep().isEmpty)
        let id = try #require(text.messageID)
        try w.change(w.dm) { $0.hiddenMessages.insert(id) }
        #expect(try sweep() == ["row0"])
        try w.change(w.dm) { $0.hidesMedia = true }
        #expect(try sweep() == ["row0", "row1"])
    }

    /// A row says who sent its message only when it shows one: a reply to a reaction's row reads
    /// nothing, since its id names no message and a later one could be given the same.
    @Test func onlyAMessagesRowSaysWhatAReplyReads() async throws {
        let w = try World()
        let text = NotificationRows.Made(try await plan(w, Data(NotificationsTests.text("hello").utf8)))
        #expect(text.messageID != nil && text.sender == w.ana.id)
        let photo = NotificationRows.Made(try await plan(w, BodyEncoder.media([Pictures.ref()], text: nil)))
        #expect(photo.messageID != nil && photo.sender == w.ana.id)
        let body = #"{"t":"reaction","target":""# + ID16.random().uuidString + #"","target_author":""# + w.ana.id.uuidString
            + #"","emoji":"👍","remove":false}"#
        let reaction = NotificationRows.Made(try await plan(w, Data(body.utf8), notify: .quiet))
        #expect(reaction.messageID != nil && reaction.sender == nil)
    }

    /// Codex code round 10: signed in with no snapshot to read (the app took it away when it
    /// could not write one), the extension's sweep takes every row that shows a message, keeps a
    /// row that shows none, and the push itself shows only "New message".
    @Test func withNoSnapshotEveryMessageRowGoesAndThePushSaysNewMessage() async throws {
        let w = try World()
        let text = try await plan(w, Data(NotificationsTests.text("just between us").utf8))
        let rows = [
            NotificationRows.Shown(identifier: "text", conversation: text.conversation, made: NotificationRows.Made(text)),
            NotificationRows.Shown(identifier: "draft", conversation: text.conversation, made: NotificationRows.Made()),
            NotificationRows.Shown(identifier: "old", conversation: text.conversation, made: nil),
        ]
        let session = try #require(MessagesSessionFile.read(w.files.session))
        #expect(NotificationRows.revealing(rows, chats: NotificationRows.chats(in: w.files.snapshot(secrets: w.secrets, session: session)), complete: true).isEmpty)
        try FileManager.default.removeItem(at: w.files.trustSnapshot)
        let none = NotificationRows.chats(in: w.files.snapshot(secrets: w.secrets, session: session))
        #expect(none.isEmpty)
        #expect(Set(NotificationRows.revealing(rows, chats: none, complete: true)) == ["text", "old"])
        let sealed = try w.seal(NotificationsTests.text("another"), from: w.ana, in: w.dm)
        #expect(await w.decide(w.push(sealed, k: "m", conversation: w.dm)) == .show(.generic))
    }

    @Test func theSnapshotCarriesBothFlags() throws {
        let w = try World(dmHidesMedia: true, dmHasHidden: true)
        let session = try #require(MessagesSessionFile.read(w.files.session))
        let snapshot = try #require(w.files.snapshot(secrets: w.secrets, session: session))
        let dm = try #require(snapshot.conversation(w.dm))
        #expect(dm.hidesMedia && dm.hasHidden)
        let group = try #require(snapshot.conversation(w.group))
        #expect(!group.hidesMedia && !group.hasHidden)
    }
}
