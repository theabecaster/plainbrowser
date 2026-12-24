import Foundation
@testable import Messages
import MessagesCore
import PlainShared
import Testing

/// The replace in place (lane countdown-replace-in-place) on the card with the sender's person
/// (lane countdown-card-person): the same Live Activity changes to the new countdown and keeps the
/// sender's photo, name and group, refreshed from the new message (its words, its end, no answer
/// carried over); the card photo is neither lost nor left behind by the replace.
@Suite(.timeLimit(.minutes(1))) struct CountdownReplaceOnCardTests {
    typealias Core = CountdownEffectsCoreTests
    typealias Person = CountdownCardPersonTests

    /// While the replaced countdown's pushed card waits to be moved, its record is the new one's:
    /// the new words and end, the same sender's face and group, and no answer from the old one.
    @Test func replaceKeepsThePhotoAndShowsTheNewWords() throws {
        let photo = CountdownPhotoRef(id: "photo-1", source: "/tmp/p.jpg")
        var old = Core.fold(key: "kA", label: "Leaving at 6", isGroup: true, endServerMs: Core.nowMs + 300_000,
                            state: .replaced, effectiveAnswer: .going, selectionAnswer: .going)
        old.senderPhoto = photo
        var new = Core.fold(key: "kB", label: "Leaving at 7", isGroup: true, endServerMs: Core.nowMs + 1_800_000,
                            effectiveAnswer: nil, selectionAnswer: nil)
        new.senderPhoto = photo
        var input = CountdownKeyInput(key: "kA", fold: old)
        input.recordFold = new
        let ctx = Core.context()

        let record: CountdownRecordContent? = try #require(CountdownEffects.recordContent(input, ctx, rev: 1))
        #expect(record?.key == "kB")
        #expect(record?.messageID == new.messageID)
        #expect(record?.label == "Leaving at 7")
        #expect(record?.shownEndServerMs == Core.nowMs + 1_800_000)
        #expect(record?.selection == nil)
        #expect(record?.face?.photo == photo)
        #expect(record?.face?.group == CountdownEffects.computeRecord(new, ctx, rev: 1).face?.group)
        #expect(record?.senderName == "Ana")
    }

    /// The card photo lives while any record names it: the waiting record and the new one name
    /// the same photo, so the replace keeps it, and it leaves with the last record.
    @Test func theReplaceNeitherLosesNorLeavesThePhoto() async throws {
        let dir = try Person.folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = SystemCountdownRecordStore(url: dir.appending(path: "countdowns.json"))
        let photos = try #require(store.photosURL)
        let photo = try Person.ref(Person.sourcePhoto(in: dir, name: "ana"))
        let thumb = try #require(CountdownCardPhotos.url(in: photos, accountTag: "tagA", photo: photo.id))

        var waiting = Person.content(tag: "tagA", key: "kB", photo: photo)
        waiting.shownEndServerMs = 2_000_000
        let new = Person.content(tag: "tagA", key: "kB", photo: photo)
        // A's card waits (A's record shows B), then the server moves it (A's record goes).
        try await store.write(revCounter: 1, records: ["kA": waiting, "kB": new])
        #expect(FileManager.default.fileExists(atPath: thumb.path))
        try await store.write(revCounter: 2, records: ["kB": new])
        #expect(FileManager.default.fileExists(atPath: thumb.path))
        // B ends: its photo leaves with it.
        try await store.write(revCounter: 3, records: [:])
        #expect(!FileManager.default.fileExists(atPath: thumb.path))
    }

    /// One record format for both lanes: a record with neither field, with the card's `face`
    /// only, with the replace's `end` only, or with both decodes; a field of the wrong shape is
    /// dropped, never a failed decode. Both fields are optional additions: no version step.
    @Test(arguments: [
        #"{"key":"k","conversationID":"c","messageID":"m","start":1,"canAnswer":true}"#,
        #"{"key":"k","conversationID":"c","messageID":"m","start":1,"canAnswer":true,"face":{"initial":"A","wash":2,"sensitive":true}}"#,
        #"{"key":"k","conversationID":"c","messageID":"m","start":1,"canAnswer":true,"end":1796401200}"#,
        #"{"key":"k","conversationID":"c","messageID":"m","start":1,"canAnswer":true,"end":1796401200,"face":{"photo":"p","initial":"A","wash":2,"group":"Squad","sensitive":false}}"#,
        #"{"key":"k","conversationID":"c","messageID":"m","start":1,"canAnswer":true,"end":"soon","face":7}"#,
    ])
    func aRecordFromEitherBranchStillDecodes(_ json: String) throws {
        let record = try JSONDecoder().decode(CountdownActivityRecord.self, from: Data(json.utf8))
        #expect(record.key == "k")
        #expect((record.end != nil) == json.contains(#""end":1796401200"#))
        #expect((record.face != nil) == json.contains(#""face":{"#))
        // And the app's own reader keeps both.
        let file = try JSONEncoder().encode(["k": record])
        let read = try #require(SystemCountdownRecordStore.decodeRecords(from: file))
        #expect(read["k"]?.shownEndServerMs == record.end.map { UInt64(($0 * 1_000).rounded()) })
    }
}
