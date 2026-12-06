import Foundation
@testable import MessagesCore
import Testing

/// Protocol §9A: the account's own profile, sealed under a key only the account key derives.
@Suite struct ProfileSealTests {
    let key = AccountKey()
    let account = ID16.random()

    @Test func roundTripsTheNameAndPhoto() throws {
        let photo = Data((0..<5000).map { UInt8($0 % 251) })
        let profile = ProfileSeal.Profile(name: "Abraham González", photo: photo, updatedAt: 1_796_378_400_000)
        let blob = try ProfileSeal.seal(profile, accountKey: key, account: account)
        #expect(ProfileSeal.open(blob, accountKey: key, account: account) == .profile(profile))
        // Version, key id, nonce, then the sealed plaintext padded to a multiple of 1,024.
        #expect(blob.first == 1)
        #expect(blob.subdata(in: 1..<17) == ProfileSeal.keyID(accountKey: key.publicKey))
        #expect((blob.count - ProfileSeal.minBlobBytes) % 1024 == 0)
        // The name never shows in the clear.
        #expect(blob.range(of: Data("Abraham".utf8)) == nil)
    }

    @Test func theNamesLengthIsHidden() throws {
        let short = try ProfileSeal.seal(.init(name: "Al", photo: nil, updatedAt: 1), accountKey: key, account: account)
        let long = try ProfileSeal.seal(.init(name: String(repeating: "é", count: 64), photo: nil, updatedAt: 1), accountKey: key, account: account)
        #expect(short.count == long.count)
        // Two seals of one profile differ (a fresh nonce each).
        let again = try ProfileSeal.seal(.init(name: "Al", photo: nil, updatedAt: 1), accountKey: key, account: account)
        #expect(again != short)
    }

    @Test func anotherKeyOrAccountCannotOpenIt() throws {
        let blob = try ProfileSeal.seal(.init(name: "Ana", photo: nil, updatedAt: 1), accountKey: key, account: account)
        // A replaced key: told apart from a broken blob, so the device asks instead of logging.
        #expect(ProfileSeal.open(blob, accountKey: AccountKey(), account: account) == .otherKey)
        // The same key under another account id (a server swapping blobs): it does not open.
        #expect(ProfileSeal.open(blob, accountKey: key, account: ID16.random()) == .unreadable)
    }

    @Test func tamperingAndNewerVersions() throws {
        var blob = try ProfileSeal.seal(.init(name: "Ana", photo: nil, updatedAt: 1), accountKey: key, account: account)
        var flipped = blob
        flipped[flipped.count - 20] ^= 1
        #expect(ProfileSeal.open(flipped, accountKey: key, account: account) == .unreadable)
        #expect(ProfileSeal.open(blob.prefix(44), accountKey: key, account: account) == .unreadable)
        #expect(ProfileSeal.open(Data(), accountKey: key, account: account) == .unreadable)
        blob[0] = 2
        #expect(ProfileSeal.open(blob, accountKey: key, account: account) == .newerVersion)
        blob[0] = 0
        #expect(ProfileSeal.open(blob, accountKey: key, account: account) == .unreadable)
    }

    @Test func plaintextRulesAreStrict() {
        let base = ProfileSeal.plaintext(.init(name: "Ana", photo: nil, updatedAt: 7))
        #expect(ProfileSeal.parse(base) == .init(name: "Ana", photo: nil, updatedAt: 7))
        // Non-zero padding, a short pad, another format: refused.
        var dirty = base
        dirty[dirty.count - 1] = 1
        #expect(ProfileSeal.parse(dirty) == nil)
        #expect(ProfileSeal.parse(base.dropLast()) == nil)
        var format = base
        format[0] = 2
        #expect(ProfileSeal.parse(format) == nil)
        // The name is cleaned and cut to 64 scalars when sealed.
        let long = ProfileSeal.plaintext(.init(name: String(repeating: "a", count: 100) + "\u{202E}", photo: nil, updatedAt: 1))
        #expect(ProfileSeal.parse(long)?.name == String(repeating: "a", count: 64))
    }

    @Test func aPhotoTooLargeIsRefused() {
        let photo = Data(count: ProfileSeal.maxBlobBytes)
        #expect(throws: ProfileSeal.SealError.tooLarge) {
            try ProfileSeal.seal(.init(name: "Ana", photo: photo, updatedAt: 1), accountKey: key, account: account)
        }
        // The largest photo the app allows fits.
        #expect((try? ProfileSeal.seal(.init(name: String(repeating: "é", count: 64), photo: Data(count: ProfileSeal.maxPhotoBytes), updatedAt: 1),
                                       accountKey: key, account: account)) != nil)
    }
}
