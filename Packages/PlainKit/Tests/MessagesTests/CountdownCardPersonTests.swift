import CoreGraphics
import Foundation
import ImageIO
@testable import Messages
import MessagesCore
import PlainShared
import Testing

/// The countdown card's person (owner, 2026-12-15: "show the person who sent the message and the
/// message in smaller text ... in the middle of the countdown progress circle put the senders
/// plain profile image"): the words and the face follow Show Previews as a notification's preview
/// does, a hidden message has neither, and the card photo is a thumbnail that lives and leaves
/// with its record, per account.
@Suite(.timeLimit(.minutes(1))) struct CountdownCardPersonTests {
    typealias Core = CountdownEffectsCoreTests

    static let sender = "6F1C2A90-1D2E-4C3B-8A9F-0123456789AB"

    static func fold(isHidden: Bool = false, isMine: Bool = false, isGroup: Bool = false, photo: CountdownPhotoRef? = nil) -> CountdownFoldSnapshot {
        var f = Core.fold(senderName: "ana", isGroup: isGroup, isMine: isMine, isHidden: isHidden)
        f.senderAccountID = sender
        f.senderPhoto = photo
        return f
    }

    static func context(always: Bool, whenUnlocked: Bool) -> CountdownPhoneContext {
        var ctx = Core.context(showPreviewsAlways: always)
        ctx.showPreviewsWhenUnlocked = whenUnlocked
        return ctx
    }

    // MARK: Words and face, by Show Previews

    @Test func neverHasNoWordsAndNoFace() {
        let r = CountdownEffects.computeRecord(Self.fold(photo: .init(id: "abc")), Self.context(always: false, whenUnlocked: false), rev: 1)
        #expect(r.words == .redacted)
        #expect(r.label == nil && r.senderName == nil && r.goingNames.isEmpty)
        #expect(r.face == nil)
    }

    @Test func whenUnlockedWritesTheWordsMarkedPrivate() {
        let r = CountdownEffects.computeRecord(Self.fold(photo: .init(id: "abc")), Self.context(always: false, whenUnlocked: true), rev: 1)
        #expect(r.words == .full)
        #expect(r.label == "I'm on" && r.senderName == "ana")
        let face = r.face
        #expect(face?.sensitive == true)
        #expect(face?.photo?.id == "abc")
        #expect(face?.initial == "A")
        #expect(face?.wash == CountdownCardFace.wash(forAccount: Self.sender))
    }

    @Test func alwaysWritesTheWordsShownLocked() {
        let r = CountdownEffects.computeRecord(Self.fold(photo: .init(id: "abc")), Self.context(always: true, whenUnlocked: false), rev: 1)
        #expect(r.words == .full)
        #expect(r.face?.sensitive == false)
        #expect(r.face?.photo?.id == "abc")
    }

    @Test(arguments: [(false, false), (false, true), (true, false)])
    func aHiddenMessageNeverHasWordsOrFace(always: Bool, whenUnlocked: Bool) {
        let r = CountdownEffects.computeRecord(
            Self.fold(isHidden: true, photo: .init(id: "abc")), Self.context(always: always, whenUnlocked: whenUnlocked), rev: 1
        )
        #expect(r.words == .redacted)
        #expect(r.label == nil && r.senderName == nil && r.shortLabel == nil)
        #expect(r.face == nil)
    }

    @Test func ownCountdownHasOwnFaceAndNoSenderName() {
        let r = CountdownEffects.computeRecord(
            Self.fold(isMine: true, photo: .init(id: "mine")), Self.context(always: false, whenUnlocked: true), rev: 1
        )
        #expect(r.isMine)
        #expect(r.senderName == nil)
        #expect(r.face?.photo?.id == "mine")
        #expect(r.goingNames == ["Leo"])
    }

    @Test func noPhotoKeepsTheInitialAndWash() {
        let r = CountdownEffects.computeRecord(Self.fold(), Self.context(always: true, whenUnlocked: false), rev: 1)
        #expect(r.face?.photo == nil)
        #expect(r.face?.initial == "A")
        #expect(CountdownCardFace.initial(of: "") == "?")
    }

    @Test func groupNameOnlyForANamedGroup() {
        let named = CountdownEffects.computeRecord(Self.fold(isGroup: true), Self.context(always: true, whenUnlocked: false), rev: 1)
        #expect(named.face?.group == "Game night")
        let dm = CountdownEffects.computeRecord(Self.fold(), Self.context(always: true, whenUnlocked: false), rev: 1)
        #expect(dm.face?.group == nil)
        var unnamed = Self.fold(isGroup: true)
        unnamed.title = unnamed.senderName
        #expect(CountdownEffects.computeRecord(unnamed, Self.context(always: true, whenUnlocked: false), rev: 1).face?.group == nil)
    }

    /// A photo is the same photo by its id: a record read back (no source) matches the computed
    /// one, so the record is not rewritten on every pass; a new photo is a change.
    @Test func photoMatchesByIdOnly() {
        let ctx = Self.context(always: true, whenUnlocked: false)
        let computed = CountdownEffects.computeRecord(Self.fold(photo: .init(id: "abc", source: "/tmp/x.jpg")), ctx, rev: 1)
        let readBack = CountdownEffects.computeRecord(Self.fold(photo: .init(id: "abc")), ctx, rev: 2)
        #expect(computed.matchesIgnoringRev(readBack))
        let changed = CountdownEffects.computeRecord(Self.fold(photo: .init(id: "new")), ctx, rev: 2)
        #expect(!computed.matchesIgnoringRev(changed))
        let lockedOnly = CountdownEffects.computeRecord(Self.fold(photo: .init(id: "abc")), Self.context(always: false, whenUnlocked: true), rev: 2)
        #expect(!computed.matchesIgnoringRev(lockedOnly))
    }

    @Test func showPreviewsSettingIsCarriedFromTheSystem() {
        let s = CountdownNotificationSettings(authorizationAllowed: true, showPreviewsAlways: false, showPreviewsWhenUnlocked: true)
        #expect(s.showPreviewsWhenUnlocked && !s.showPreviewsAlways)
    }

    // MARK: The App Group record and photo

    static func content(tag: String, key: String, photo: CountdownPhotoRef?, sensitive: Bool = true, words: Bool = true) -> CountdownRecordContent {
        var c = CountdownRecordContent(
            rev: 1, accountTag: tag, key: key, conversationID: "c1", messageID: "m1",
            words: words ? .full : .redacted, label: words ? "I'm on" : nil, senderName: words ? "Ana" : nil,
            startServerMs: 1_000_000, selection: nil, buttons: true, serverMinusWallMs: 0, goingNames: [], isMine: false
        )
        if words { c.face = CountdownRecordFace(photo: photo, initial: "A", wash: 2, group: "Squad", sensitive: sensitive) }
        return c
    }

    static func folder() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appending(path: "plain-cd-person-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// A real JPEG, 320 px like a profile photo.
    static func sourcePhoto(in dir: URL, name: String) throws -> URL {
        let side = 320
        let ctx = try #require(CGContext(
            data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ))
        let shade = Double(name.unicodeScalars.reduce(0) { $0 + Int($1.value) } % 200) / 255
        ctx.setFillColor(CGColor(red: shade, green: 0.5, blue: 0.9, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: side, height: side))
        let image = try #require(ctx.makeImage())
        let url = dir.appending(path: name + ".jpg")
        let dest = try #require(CGImageDestinationCreateWithURL(url as CFURL, "public.jpeg" as CFString, 1, nil))
        CGImageDestinationAddImage(dest, image, nil)
        #expect(CGImageDestinationFinalize(dest))
        return url
    }

    /// The photo's ref as the engine gives it: its SHA-256 (hex) and its file.
    static func ref(_ url: URL) throws -> CountdownPhotoRef {
        CountdownPhotoRef(id: Crypto.sha256(try Data(contentsOf: url)).hex, source: url.path)
    }

    @Test func recordRoundTripsTheFace() async throws {
        let dir = try Self.folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = SystemCountdownRecordStore(url: dir.appending(path: "countdowns.json"))
        let written = Self.content(tag: "tagA", key: "k1", photo: .init(id: "abc"))
        try await store.write(revCounter: 1, records: ["k1": written])
        let read = await SystemCountdownRecordStore(url: dir.appending(path: "countdowns.json")).readAll()
        #expect(read.records["k1"] == written)
        #expect(read.records["k1"]?.face?.sensitive == true)
        let decoded = try JSONDecoder().decode([String: CountdownActivityRecord].self, from: Data(contentsOf: dir.appending(path: "countdowns.json")))
        #expect(decoded["k1"]?.face == CountdownCardFace(photo: "abc", initial: "A", wash: 2, group: "Squad", sensitive: true))
    }

    @Test func aRecordWithoutWordsCarriesNoFace() async throws {
        let dir = try Self.folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appending(path: "countdowns.json")
        var leaky = Self.content(tag: "tagA", key: "k1", photo: .init(id: "abc"))
        leaky.words = .redacted
        try await SystemCountdownRecordStore(url: url).write(revCounter: 1, records: ["k1": leaky])
        let decoded = try JSONDecoder().decode([String: CountdownActivityRecord].self, from: Data(contentsOf: url))
        #expect(decoded["k1"]?.face == nil)
        #expect(decoded["k1"]?.label == nil)
    }

    @Test func thumbnailIsMadeSmallAndReplacedWhenThePhotoChanges() async throws {
        let dir = try Self.folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = SystemCountdownRecordStore(url: dir.appending(path: "countdowns.json"))
        let photos = try #require(store.photosURL)
        let first = try Self.ref(Self.sourcePhoto(in: dir, name: "first"))
        try await store.write(revCounter: 1, records: ["k1": Self.content(tag: "tagA", key: "k1", photo: first)])
        let thumb = try #require(CountdownCardPhotos.url(in: photos, accountTag: "tagA", photo: first.id))
        #expect(FileManager.default.fileExists(atPath: thumb.path))
        let source = try #require(CGImageSourceCreateWithURL(thumb as CFURL, nil))
        let props = try #require(CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any])
        #expect(props[kCGImagePropertyPixelWidth] as? Int == 120)
        #expect(props[kCGImagePropertyPixelHeight] as? Int == 120)

        let second = try Self.ref(Self.sourcePhoto(in: dir, name: "second"))
        #expect(second.id != first.id)
        try await store.write(revCounter: 2, records: ["k1": Self.content(tag: "tagA", key: "k1", photo: second)])
        #expect(!FileManager.default.fileExists(atPath: thumb.path))
        #expect(FileManager.default.fileExists(atPath: try #require(CountdownCardPhotos.url(in: photos, accountTag: "tagA", photo: second.id)).path))
    }

    /// The file changed after its id was taken (one's own photo replaced): no thumbnail of the
    /// other picture is made under the old id; the card shows the initial.
    @Test func aPhotoWhoseBytesNoLongerMatchItsIdIsNotDrawn() async throws {
        let dir = try Self.folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = SystemCountdownRecordStore(url: dir.appending(path: "countdowns.json"))
        let photos = try #require(store.photosURL)
        let url = try Self.sourcePhoto(in: dir, name: "own")
        let stale = CountdownPhotoRef(id: Crypto.sha256(Data([1, 2, 3])).hex, source: url.path)
        try await store.write(revCounter: 1, records: ["k1": Self.content(tag: "tagA", key: "k1", photo: stale)])
        #expect(!FileManager.default.fileExists(atPath: try #require(CountdownCardPhotos.url(in: photos, accountTag: "tagA", photo: stale.id)).path))
    }

    @Test func thePhotoLeavesWithItsRecord() async throws {
        let dir = try Self.folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = SystemCountdownRecordStore(url: dir.appending(path: "countdowns.json"))
        let photos = try #require(store.photosURL)
        let one = try Self.ref(Self.sourcePhoto(in: dir, name: "one"))
        let two = try Self.ref(Self.sourcePhoto(in: dir, name: "two"))
        try await store.write(revCounter: 1, records: [
            "k1": Self.content(tag: "tagA", key: "k1", photo: one),
            "k2": Self.content(tag: "tagA", key: "k2", photo: two),
        ])
        try await store.write(revCounter: 2, records: ["k2": Self.content(tag: "tagA", key: "k2", photo: two)])
        #expect(!FileManager.default.fileExists(atPath: try #require(CountdownCardPhotos.url(in: photos, accountTag: "tagA", photo: one.id)).path))
        #expect(FileManager.default.fileExists(atPath: try #require(CountdownCardPhotos.url(in: photos, accountTag: "tagA", photo: two.id)).path))
        try await store.write(revCounter: 3, records: [:])
        #expect(!FileManager.default.fileExists(atPath: photos.path))
    }

    /// Sign Out (and account deletion, which signs out) removes the account's photos with its
    /// records and keeps the other account's.
    @Test func signOutRemovesOnlyThatAccountsPhotos() async throws {
        let dir = try Self.folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = SystemCountdownRecordStore(url: dir.appending(path: "countdowns.json"))
        let photos = try #require(store.photosURL)
        let one = try Self.ref(Self.sourcePhoto(in: dir, name: "one"))
        let two = try Self.ref(Self.sourcePhoto(in: dir, name: "two"))
        try await store.write(revCounter: 1, records: [
            "k1": Self.content(tag: "tagA", key: "k1", photo: one),
            "k2": Self.content(tag: "tagB", key: "k2", photo: two),
        ])
        #expect(FileManager.default.fileExists(atPath: try #require(CountdownCardPhotos.url(in: photos, accountTag: "tagA", photo: one.id)).path))
        try await store.removeRecordsForSignOut(signOutTag: "tagA", keepingAccountTag: "tagB")
        #expect(!FileManager.default.fileExists(atPath: photos.appending(path: "tagA").path))
        #expect(FileManager.default.fileExists(atPath: try #require(CountdownCardPhotos.url(in: photos, accountTag: "tagB", photo: two.id)).path))
        try await store.removeRecordsForSignOut(signOutTag: "tagB", keepingAccountTag: nil)
        #expect(!FileManager.default.fileExists(atPath: photos.appending(path: "tagB").path))
    }

    /// Show Previews turned to Never while a record has no fold to compute from (an unmatched
    /// pushed card waiting for a drain): its words and face leave at once.
    @Test func neverRedactsARecordKeptWithoutAFold() {
        var input = CountdownKeyInput(key: "k1", fold: nil)
        input.record = Self.content(tag: Core.account, key: "k1", photo: .init(id: "abc"), sensitive: false)
        input.liveCards = [Core.card(isPushed: true)]
        let ctx = Self.context(always: false, whenUnlocked: false)
        let work = CountdownEffects.cardStep(input, CountdownDesired(), ctx, Core.cfg)
        guard case .writeRecord(_, let content)? = work else {
            Issue.record("expected a record write, got \(String(describing: work))")
            return
        }
        #expect(content.words == .redacted && content.label == nil && content.senderName == nil && content.face == nil)
        // With previews on, the kept record is not rewritten.
        if case .writeRecord? = CountdownEffects.cardStep(input, CountdownDesired(), Self.context(always: false, whenUnlocked: true), Core.cfg) {
            Issue.record("a kept record was rewritten with previews on")
        }
    }

    /// The same through the runner: the redaction is written with no fold, the card is kept, and
    /// the next pass changes nothing.
    @Test func neverRedactionPersistsThroughTheRunnerAndSettles() async throws {
        let env = FakeCountdownEnvironment()
        env.notifications.setSettings(CountdownNotificationSettings(authorizationAllowed: true, showPreviewsAlways: false))
        let full = Self.content(tag: "acctA", key: "k1", photo: .init(id: "abc"), sensitive: false)
        try await env.recordStore.write(revCounter: 1, records: ["k1": full])
        env.activityKit.seedCard(CountdownCardSnapshot(
            id: "pushed-1", key: "k1", accountTag: "acctA", isPushed: true,
            content: CountdownCardContent(endServerMs: 10_600_000, zero: false, stamp: 10_060),
            appliedStamp: 10_060, staleWallMs: 10_600_000
        ))
        await env.runner.runPassAndWait()
        let after = try #require(env.recordStore.record(for: "k1"))
        #expect(after.words == .redacted && after.label == nil && after.senderName == nil && after.face == nil)
        #expect(!env.activityKit.liveSnapshot().isEmpty)
        let rev = after.rev
        await env.runner.runPassAndWait()
        #expect(env.recordStore.record(for: "k1")?.rev == rev)
    }

    /// No photo was ever written (no photos folder): Sign Out still completes.
    @Test func signOutWithNoPhotoFolderCompletes() async throws {
        let dir = try Self.folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appending(path: "countdowns.json")
        let store = SystemCountdownRecordStore(url: url)
        try await store.write(revCounter: 1, records: ["k1": Self.content(tag: "tagA", key: "k1", photo: nil)])
        #expect(!FileManager.default.fileExists(atPath: try #require(store.photosURL).path))
        try await store.removeRecordsForSignOut(signOutTag: "tagA", keepingAccountTag: nil)
        #expect(!FileManager.default.fileExists(atPath: url.path))
        // And with no records file either.
        try await store.removeRecordsForSignOut(signOutTag: "tagA", keepingAccountTag: nil)
    }

    /// A photo left behind with no record (a crash between files) still leaves at sign-out.
    @Test func signOutRemovesAnOrphanPhotoWithNoRecordsFile() async throws {
        let dir = try Self.folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = SystemCountdownRecordStore(url: dir.appending(path: "countdowns.json"))
        let photos = try #require(store.photosURL)
        let orphan = try #require(CountdownCardPhotos.url(in: photos, accountTag: "tagA", photo: "one"))
        try FileManager.default.createDirectory(at: orphan.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data([1]).write(to: orphan)
        try await store.removeRecordsForSignOut(signOutTag: "tagA", keepingAccountTag: nil)
        #expect(!FileManager.default.fileExists(atPath: orphan.path))
    }

    /// The widget looks only in the card's own account's folder, and no name leaves its folder.
    @Test func photoLookupIsPerAccountAndSafe() {
        let base = URL(fileURLWithPath: "/tmp/photos", isDirectory: true)
        #expect(CountdownCardPhotos.url(in: base, accountTag: "tagA", photo: "abc")?.path == "/tmp/photos/tagA/abc.jpg")
        #expect(CountdownCardPhotos.url(in: base, accountTag: "tagB", photo: "abc")?.path == "/tmp/photos/tagB/abc.jpg")
        #expect(CountdownCardPhotos.url(in: base, accountTag: nil, photo: "abc") == nil)
        #expect(CountdownCardPhotos.url(in: base, accountTag: "../tagA", photo: "abc") == nil)
        #expect(CountdownCardPhotos.url(in: base, accountTag: "tagA", photo: "../x") == nil)
        #expect(CountdownCardPhotos.url(in: base, accountTag: "tagA", photo: "") == nil)
        #expect(CountdownCardPhotos.isSafeName("Ab0_-9"))
    }

    /// The card's account match comes first: a record of another account is never read, so its
    /// face (and photo name) is never drawn.
    @Test func anotherAccountsRecordIsNeverRead() {
        let record = CountdownActivityRecord(
            key: "k1", conversationID: "c", messageID: "m", label: "x", sender: "Ana", start: 0, canAnswer: false, answer: nil,
            accountTag: "tagA", face: CountdownCardFace(photo: "one", initial: "A", wash: 0, group: nil, sensitive: false)
        )
        #expect(record.matches(cardAccountTag: "tagA"))
        #expect(!record.matches(cardAccountTag: "tagB"))
        #expect(!record.matches(cardAccountTag: nil))
    }

    @Test func aFaceOfTheWrongShapeIsDroppedNotFatal() throws {
        let json = #"{"k1":{"key":"k1","conversationID":"c","messageID":"m","start":0,"canAnswer":false,"face":{"photo":3}}}"#
        let decoded = try JSONDecoder().decode([String: CountdownActivityRecord].self, from: Data(json.utf8))
        #expect(decoded["k1"] != nil)
        #expect(decoded["k1"]?.face == nil)
    }

    @Test func washMatchesTheChat() {
        // `MessagesDesign.avatarTint`: (uuid.15 + uuid.14 + uuid.7) % 5.
        let id = UUID(uuidString: Self.sender)!.uuid
        #expect(CountdownCardFace.wash(forAccount: Self.sender) == (Int(id.15) + Int(id.14) + Int(id.7)) % 5)
        #expect(CountdownCardFace.wash(forAccount: "not-a-uuid") == 0)
    }
}
