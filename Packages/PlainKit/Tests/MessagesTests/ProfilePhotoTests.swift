import CoreGraphics
import Foundation
import ImageIO
@testable import Messages
import MessagesCore
import PlainSQLite
import Testing
import UniformTypeIdentifiers

/// Profile photos between friends (protocol §9 `profile`, docs/decisions.md "Messages: profile
/// photos"): sealed attachments the server can't read, kept by friends, sent again to new members
/// and new phones, and outliving the server's 30 days.
@Suite(.serialized) struct ProfilePhotoTests {
    let server = FakeServer()
    let clock = TestClock()
    static let base = URL(string: "https://fake.invalid")!
    let root = FileManager.default.temporaryDirectory.appending(path: "plain-photo-tests-\(UUID().uuidString)")

    /// A JPEG of one color, the stored size.
    static func photo(red: CGFloat, green: CGFloat = 0.4, blue: CGFloat = 0.2) -> Data {
        let side = 320
        let context = CGContext(
            data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        )!
        context.setFillColor(CGColor(srgbRed: red, green: green, blue: blue, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: side, height: side))
        context.setFillColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1))
        context.fillEllipse(in: CGRect(x: 100, y: 100, width: 120, height: 120))
        let out = NSMutableData()
        let destination = CGImageDestinationCreateWithData(out, UTType.jpeg.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(destination, context.makeImage()!, [kCGImageDestinationLossyCompressionQuality: 0.8] as CFDictionary)
        _ = CGImageDestinationFinalize(destination)
        return out as Data
    }

    private func device(_ secrets: InMemorySecretStore = InMemorySecretStore(), shared: MessagesSharedFiles? = nil) async -> TestDevice {
        let clock = clock
        return await TestDevice.make(
            transport: server, baseURL: Self.base, secret: "x", secrets: secrets, directory: root.appending(path: UUID().uuidString),
            sleep: { _ in try? await Task.sleep(for: .milliseconds(5)) }, now: { clock.now }, shared: shared
        )
    }

    private func online(_ d: TestDevice) async throws {
        await d.engine.setActive(true)
        try await eventually("connected", seconds: 30) { await d.probe.connection == .connected }
    }

    private func signUp(_ name: String, shared: MessagesSharedFiles? = nil) async throws -> TestDevice {
        let d = await device(shared: shared)
        try await d.signUp(name: name, handle: name)
        try await online(d)
        return d
    }

    /// Another phone of the account (the account key came through iCloud Keychain), online.
    private func phone(of first: TestDevice, name: String) async throws -> TestDevice {
        let secrets = InMemorySecretStore()
        let account = try #require(ID16(uuidString: await first.accountID))
        try secrets.store(try #require(try first.secrets.accountKey(account)), account: account)
        let d = await device(secrets)
        try await d.engine.signInForDevelopment(name: name)
        try await eventually("ready", seconds: 30) { await d.probe.account.isReady }
        try await online(d)
        return d
    }

    private func dm(_ a: TestDevice, with handle: String) async throws -> String {
        let friend = try await a.engine.lookUp(handle: handle)
        return try await a.engine.openConversation(withAccount: friend.id)
    }

    /// The photo `d` shows for `account`, as bytes.
    private func photo(_ d: TestDevice, of account: String) async -> Data? {
        guard let file = await d.probe.photos[account] else { return nil }
        return try? Data(contentsOf: file.url)
    }

    private func reconnect(_ devices: TestDevice...) async throws {
        await server.dropStreams()
        for d in devices { try await eventually("reconnected", seconds: 30) { await d.probe.connection == .connected } }
    }

    private func stop(_ devices: TestDevice...) async {
        for d in devices {
            await d.engine.setActive(false)
            await d.probe.stop()
        }
        try? FileManager.default.removeItem(at: root)
    }

    /// A photo set on Ana's phone shows on Ben's phone and on Ben's second phone, which came
    /// later; Ana's own second phone shows it too. The server only ever holds ciphertext.
    @Test func aPhotoReachesFriendsAndTheirNewPhones() async throws {
        await server.useClock(clock)
        let ana = try await signUp("ana")
        let ben = try await signUp("ben")
        let anaID = await ana.accountID
        let jpeg = Self.photo(red: 0.9)
        try await ana.engine.setProfile(MessagesProfile(name: "Ana", photoJPEG: jpeg))
        // The probe hears of the photo through the engine's events, after the save returns.
        try await eventually("ana shows her photo") { await photo(ana, of: anaID) == jpeg }
        let chat = try await dm(ana, with: "ben")
        _ = await ana.send("hi", in: chat)
        try await eventually("ben has Ana's photo", seconds: 30) { await photo(ben, of: anaID) == jpeg }

        // Ben's second phone: Ana's phone sends the profile again, under the same attachment.
        let uploads = await server.attachments.count
        let ben2 = try await phone(of: ben, name: "ben")
        try await eventually("ben2 has Ana's photo", seconds: 30) { await photo(ben2, of: anaID) == jpeg }
        #expect(await server.attachments.count == uploads)

        // Ana's own second phone takes it from the account's profile.
        let ana2 = try await phone(of: ana, name: "ana")
        try await eventually("ana2 shows her own photo", seconds: 30) { await photo(ana2, of: anaID) == jpeg }

        // The server never saw the photo: not in an upload, not in an envelope.
        for bytes in await server.uploadedBytes { #expect(bytes.range(of: jpeg.prefix(64)) == nil) }
        for bytes in await server.ciphertexts { #expect(bytes.range(of: jpeg.prefix(64)) == nil) }
        await stop(ana, ana2, ben, ben2)
    }

    /// A new photo replaces the old one on Ben's phone; Remove takes it away there.
    @Test func changeAndRemoveReachFriends() async throws {
        await server.useClock(clock)
        let ana = try await signUp("ana")
        let ben = try await signUp("ben")
        let anaID = await ana.accountID
        let first = Self.photo(red: 0.9), second = Self.photo(red: 0.1, green: 0.8)
        try await ana.engine.setProfile(MessagesProfile(name: "Ana", photoJPEG: first))
        let chat = try await dm(ana, with: "ben")
        _ = await ana.send("hi", in: chat)
        try await eventually("ben has the first photo", seconds: 30) { await photo(ben, of: anaID) == first }

        try await ana.engine.setProfile(MessagesProfile(name: "Ana", photoJPEG: second))
        try await eventually("ben has the second photo", seconds: 30) { await photo(ben, of: anaID) == second }

        try await ana.engine.setProfile(MessagesProfile(name: "Ana", photoJPEG: nil))
        try await eventually("ben shows the initial", seconds: 30) { await ben.probe.photos[anaID] == nil }
        #expect(await name(ben, of: anaID) == "Ana")
        await stop(ana, ben)
    }

    /// Someone added to a group gets Ana's photo, also once the server deleted the copy the
    /// group had: Ana uploads a fresh one. Ben keeps the photo he fetched.
    @Test func aNewMemberGetsThePhotoAfterTheServersCopyIsGone() async throws {
        await server.useClock(clock)
        // The server's 30 days, shortened to an hour so the clock need not age every prekey.
        await server.setAttachmentLife(3_600)
        let ana = try await signUp("ana")
        let ben = try await signUp("ben")
        let cy = try await signUp("cy")
        let anaID = await ana.accountID, benID = await ben.accountID, cyID = await cy.accountID
        let jpeg = Self.photo(red: 0.7, blue: 0.9)
        try await ana.engine.setProfile(MessagesProfile(name: "Ana", photoJPEG: jpeg))
        let group = try await ana.engine.createGroup(name: "Trip", memberAccountIDs: [benID])
        do {
            try await eventually("ben has Ana's photo", seconds: 30) { await photo(ben, of: anaID) == jpeg }
        } catch {
            print("DUMP \(await dump(ana, ben))")
            throw error
        }
        let first = try #require(await server.attachments.keys.first)

        clock.advance(2 * 3_600)
        try await ana.engine.changeGroup(conversationID: group, change: .add([cyID]))
        try await eventually("cy has Ana's photo", seconds: 30) { await photo(cy, of: anaID) == jpeg }
        #expect(await server.attachments.count == 2)
        #expect(await photo(ben, of: anaID) == jpeg)
        #expect(await server.attachments[first]?.expiresAt ?? .max < clock.now)
        await stop(ana, ben, cy)
    }

    /// A ref within the margin of the server's deletion goes up again at a connect (at most every
    /// few hours), so whoever reads it later still finds it; the friend's photo stays the same.
    @Test func aPhotoIsSentAgainBeforeItExpires() async throws {
        await server.useClock(clock)
        // Two days: inside the 7-day margin from the start.
        await server.setAttachmentLife(2 * 86_400)
        let ana = try await signUp("ana")
        let ben = try await signUp("ben")
        let anaID = await ana.accountID
        let jpeg = Self.photo(red: 0.3)
        try await ana.engine.setProfile(MessagesProfile(name: "Ana", photoJPEG: jpeg))
        let chat = try await dm(ana, with: "ben")
        _ = await ana.send("hi", in: chat)
        try await eventually("ben has Ana's photo", seconds: 30) { await photo(ben, of: anaID) == jpeg }
        let shown = await ben.probe.photos[anaID]
        #expect(await server.attachments.count == 1)

        // A quick reconnect does not look again; one after the check's interval does.
        try await reconnect(ana, ben)
        #expect(await server.attachments.count == 1)
        clock.advance(7 * 3_600)
        try await reconnect(ana, ben)
        try await eventually("a fresh copy went up", seconds: 30) { await server.attachments.count == 2 }
        try await eventually("ben fetched it", seconds: 30) { await server.downloads.count == 2 }
        #expect(await ben.probe.photos[anaID] == shown)
        await stop(ana, ben)
    }

    /// A request not yet accepted refuses attachments: the name goes alone, and the photo
    /// follows once the friend answers.
    @Test func aPhotoHeldByARequestFollowsTheAnswer() async throws {
        await server.useClock(clock)
        let ana = try await signUp("ana")
        let ben = try await signUp("ben")
        let anaID = await ana.accountID
        let jpeg = Self.photo(red: 0.5, green: 0.1)
        try await ana.engine.setProfile(MessagesProfile(name: "Ana", photoJPEG: jpeg))
        await server.refuse("POST /v1/attachments", times: 100, status: 403, code: "request_pending")
        let chat = try await dm(ana, with: "ben")
        _ = await ana.send("hi", in: chat)
        try await eventually("ben knows the name", seconds: 30) { await name(ben, of: anaID) == "Ana" }
        #expect(await ben.probe.photos[anaID] == nil)

        // Ben answers: the request is accepted, and the photo follows.
        await server.refuse("POST /v1/attachments", times: 0, status: 403, code: "request_pending")
        _ = await ben.send("hello", in: chat)
        try await eventually("ben has Ana's photo", seconds: 30) { await photo(ben, of: anaID) == jpeg }
        await stop(ana, ben)
    }

    /// Removed on the account's other phone, with no name set: friends drop the photo too
    /// (review: that phone never sent the photo itself).
    @Test func aRemoveOnTheOtherPhoneReachesFriends() async throws {
        await server.useClock(clock)
        let ana = try await signUp("ana")
        let ben = try await signUp("ben")
        let anaID = await ana.accountID
        let jpeg = Self.photo(red: 0.6, blue: 0.6)
        try await ana.engine.setProfile(MessagesProfile(name: "", photoJPEG: jpeg))
        let chat = try await dm(ana, with: "ben")
        _ = await ana.send("hi", in: chat)
        try await eventually("ben has Ana's photo", seconds: 30) { await photo(ben, of: anaID) == jpeg }
        let ana2 = try await phone(of: ana, name: "ana")
        try await eventually("ana2 shows it", seconds: 30) { await photo(ana2, of: anaID) == jpeg }
        try await eventually("ana2 has the chat", seconds: 30) { await ana2.probe.conversations.contains { $0.id == chat } }
        try await ana2.engine.setProfile(MessagesProfile(name: "", photoJPEG: nil))
        try await eventually("ben shows the initial", seconds: 30) { await ben.probe.photos[anaID] == nil }
        await stop(ana, ana2, ben)
    }

    /// A photo set before photos went to friends (an update): the first check sends it to the
    /// conversations that heard only the name.
    @Test func anUpdateSendsAPhotoSetBefore() async throws {
        await server.useClock(clock)
        let ana = try await signUp("ana")
        let ben = try await signUp("ben")
        let anaID = await ana.accountID
        try await ana.engine.setProfile(MessagesProfile(name: "Ana", photoJPEG: nil))
        let chat = try await dm(ana, with: "ben")
        _ = await ana.send("hi", in: chat)
        try await eventually("ben knows the name", seconds: 30) { await name(ben, of: anaID) == "Ana" }
        // As a build before this one left it: a photo on the phone, the name sent, no check run.
        // (The account's profile read waits: the server's copy has no photo in this test.)
        await server.hold("/v1/account/profile", of: "ana")
        let jpeg = Self.photo(red: 0.1, blue: 0.9)
        await ana.engine.storePhoto(jpeg)
        let store = try #require(await ana.engine.store)
        try await store.write { db in try db.setEngineValue("photos.backfilled", nil) }
        // The check a connect runs, called here: under a loaded test host the reconnect's own
        // timing is not what this test is about.
        clock.advance(7 * 3_600)
        await ana.engine.checkProfilePhotos()
        do {
            try await eventually("ben has Ana's photo", seconds: 30) { await photo(ben, of: anaID) == jpeg }
        } catch {
            print("DUMP \(await dump(ana, ben))")
            throw error
        }
        await server.release("/v1/account/profile")
        await stop(ana, ben)
    }

    /// A fetch the network dropped is tried again at a later check, not given up.
    @Test func aDroppedFetchIsTriedAgain() async throws {
        await server.useClock(clock)
        let ana = try await signUp("ana")
        let ben = try await signUp("ben")
        let anaID = await ana.accountID
        let jpeg = Self.photo(red: 0.8, green: 0.8)
        try await ana.engine.setProfile(MessagesProfile(name: "Ana", photoJPEG: jpeg))
        await server.fail("GET /bucket/", times: 1)
        let chat = try await dm(ana, with: "ben")
        _ = await ana.send("hi", in: chat)
        try await eventually("ben knows the name", seconds: 30) { await name(ben, of: anaID) == "Ana" }
        try await eventually("the fetch failed", seconds: 30) { await server.count("GET /bucket/") >= 1 }
        #expect(await ben.probe.photos[anaID] == nil)
        clock.advance(7 * 3_600)
        try await reconnect(ana, ben)
        try await eventually("ben has Ana's photo", seconds: 30) { await photo(ben, of: anaID) == jpeg }
        await stop(ana, ben)
    }

    /// The notification's sender picture: the friend's photo is in the App Group, under the
    /// name the trust snapshot gives it (protocol §14).
    @Test func theSnapshotNamesTheFriendsPhoto() async throws {
        await server.useClock(clock)
        let files = MessagesSharedFiles(container: root.appending(path: "group"))
        let ana = try await signUp("ana")
        let ben = try await signUp("ben", shared: files)
        let anaID = await ana.accountID
        let jpeg = Self.photo(red: 0.2, blue: 0.6)
        try await ana.engine.setProfile(MessagesProfile(name: "Ana", photoJPEG: jpeg))
        let chat = try await dm(ana, with: "ben")
        _ = await ana.send("hi", in: chat)
        try await eventually("ben has Ana's photo", seconds: 30) { await photo(ben, of: anaID) == jpeg }
        let name = TrustSnapshot.avatarFileName(jpeg)
        try await eventually("the snapshot names it", seconds: 30) {
            guard let session = MessagesSessionFile.read(files.session), let snapshot = files.snapshot(secrets: ben.secrets, session: session) else { return false }
            return snapshot.contacts.first { $0.accountID.uuidString == anaID }?.avatar == name
        }
        #expect(files.avatar(named: name) == jpeg)

        // Removed: the copy leaves the App Group with it.
        try await ana.engine.setProfile(MessagesProfile(name: "Ana", photoJPEG: nil))
        try await eventually("the copy is gone", seconds: 30) { files.avatar(named: name) == nil }
        await stop(ana, ben)
    }

    /// Plain Team's notification picture is the app icon the app hands over (owner, 2026-12-16),
    /// never the photo its account sent, and it follows a change of icon; a friend keeps theirs.
    @Test func plainTeamsSnapshotPictureIsTheAppIcon() async throws {
        await server.useClock(clock)
        let files = MessagesSharedFiles(container: root.appending(path: "group"))
        let team = try await signUp("team")
        let ana = try await signUp("ana")
        let teamID = await team.accountID
        let anaID = await ana.accountID
        let clock = clock
        let ben = await TestDevice.make(
            transport: server, baseURL: Self.base, secret: "x", directory: root.appending(path: UUID().uuidString),
            sleep: { _ in try? await Task.sleep(for: .milliseconds(5)) }, now: { clock.now }, shared: files,
            configure: { $0.plainTeam = ID16(uuidString: teamID) }
        )
        try await ben.signUp(name: "ben", handle: "ben")
        try await online(ben)
        let teamPhoto = Self.photo(red: 0.9, green: 0.1)
        let anaPhoto = Self.photo(red: 0.2, blue: 0.6)
        try await team.engine.setProfile(MessagesProfile(name: "Plain Team", photoJPEG: teamPhoto))
        try await ana.engine.setProfile(MessagesProfile(name: "Ana", photoJPEG: anaPhoto))
        _ = await team.send("hi", in: try await dm(team, with: "ben"))
        _ = await ana.send("hi", in: try await dm(ana, with: "ben"))
        try await eventually("ben has both photos", seconds: 30) {
            let teams = await photo(ben, of: teamID)
            let anas = await photo(ben, of: anaID)
            return teams == teamPhoto && anas == anaPhoto
        }
        @Sendable func avatar(_ account: String) -> String? {
            guard let session = MessagesSessionFile.read(files.session), let snapshot = files.snapshot(secrets: ben.secrets, session: session) else { return nil }
            return snapshot.contacts.first { $0.accountID.uuidString == account }?.avatar
        }

        // Before the app hands the icon over, Plain Team has no picture: never its account's photo.
        try await eventually("the snapshot names Ana's photo", seconds: 30) { avatar(anaID) == TrustSnapshot.avatarFileName(anaPhoto) }
        #expect(avatar(teamID) == nil)
        #expect(files.avatar(named: TrustSnapshot.avatarFileName(teamPhoto)) == nil)

        // Stand-ins for two icons' previews: any bytes the snapshot takes.
        let dawn = Self.photo(red: 0.3, green: 0.7, blue: 0.9)
        let night = Self.photo(red: 0.1, green: 0.1, blue: 0.4)
        await ben.engine.setPlainTeamPicture(dawn)
        let dawnName = TrustSnapshot.avatarFileName(dawn)
        try await eventually("the snapshot names the icon", seconds: 30) { avatar(teamID) == dawnName }
        #expect(files.avatar(named: dawnName) == dawn)
        #expect(files.avatar(named: TrustSnapshot.avatarFileName(teamPhoto)) == nil)
        #expect(avatar(anaID) == TrustSnapshot.avatarFileName(anaPhoto))
        #expect(files.avatar(named: TrustSnapshot.avatarFileName(anaPhoto)) == anaPhoto)

        // A new icon: the new picture, and the old one's copy leaves.
        await ben.engine.setPlainTeamPicture(night)
        let nightName = TrustSnapshot.avatarFileName(night)
        try await eventually("the snapshot follows the icon", seconds: 30) { avatar(teamID) == nightName }
        #expect(files.avatar(named: nightName) == night)
        #expect(files.avatar(named: dawnName) == nil)
        #expect(avatar(anaID) == TrustSnapshot.avatarFileName(anaPhoto))
        await stop(team, ana, ben)
    }

    private func dump(_ devices: TestDevice...) async -> String {
        var out = "attachments=\(await server.attachments.count) requests=\(await server.requests.filter { $0.contains("attach") || $0.contains("bucket") || $0.contains("STREAM") })"
        for d in devices {
            let store = await d.engine.store
            let rows: [String] = (try? await store?.read { db -> [String] in
                var lines: [String] = []
                for sql in [
                    "SELECT server_id, state, profile_sent, profile_photo_hash IS NOT NULL AS h, profile_photo_expires FROM conversation",
                    "SELECT account_id, photo_at, avatar_attachment_id, photo_pending_id FROM contact",
                    "SELECT id, kind, state, server_id FROM attachment", "SELECT key FROM engine_value", "SELECT kind, state, last_error FROM outbox",
                ] {
                    for r in try Row.fetchAll(db, sql: sql) { lines.append("\(r)") }
                }
                return lines
            }) ?? []
            out += " | conn=\(await d.probe.connection) \(rows)"
        }
        return out
    }

    private func name(_ d: TestDevice, of account: String) async -> String? {
        let store = await d.engine.store
        return (try? await store?.read { db in
            try String.fetchOne(db, sql: "SELECT display_name FROM contact WHERE account_id = ?", arguments: [account])
        }) ?? nil
    }
}
