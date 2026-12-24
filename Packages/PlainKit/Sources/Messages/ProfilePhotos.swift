import Foundation
import Observation

/// A person's profile photo as this device holds it: a JPEG file, and an id that changes when
/// the photo does (the SHA-256 of its bytes, hex), so a picture decoded once is reused until then.
public struct ProfilePhotoFile: Hashable, Sendable {
    public let url: URL
    public let id: String

    public init(url: URL, id: String) {
        self.url = url
        self.id = id
    }
}

/// The photos of the people Messages knows, the user's own included, by account id (lowercase
/// UUID), and the photos of groups, each under `groupKey` of its conversation id: the one place every avatar looks, so a row that only knows an account (People Nearby,
/// a request, a scanned code) shows the photo as soon as it is here
/// (docs/decisions.md, "Messages: profile photos"). `MessagesService` keeps it; a person with no
/// photo is not in it and shows their initial.
@MainActor
@Observable
public final class ProfilePhotos {
    public static let shared = ProfilePhotos()

    public private(set) var files: [String: ProfilePhotoFile] = [:]

    public init() {}

    public func file(for account: String?) -> ProfilePhotoFile? {
        guard let account, !account.isEmpty else { return nil }
        return files[account.lowercased()]
    }

    /// The key a group's photo is kept under. Not the conversation id alone: a group's id is
    /// chosen by whoever creates it, so a group made with a friend's account id as its own
    /// would have put its photo in that friend's place everywhere (final review 3). People
    /// and groups never share a key.
    public nonisolated static func groupKey(_ conversation: String) -> String { "group:" + conversation.lowercased() }

    /// A group's photo, by conversation id.
    public func file(forGroup conversation: String?) -> ProfilePhotoFile? {
        guard let conversation, !conversation.isEmpty else { return nil }
        return files[Self.groupKey(conversation)]
    }

    /// One group's photo set or (nil) removed: the fixtures' and the preview's.
    public func put(_ file: ProfilePhotoFile?, forGroup conversation: String) {
        var next = files
        next[Self.groupKey(conversation)] = file
        set(next)
    }

    /// One photo set or (nil) removed: the fixtures' group photo.
    public func put(_ file: ProfilePhotoFile?, for id: String) {
        var next = files
        next[id.lowercased()] = file
        set(next)
    }

    /// Replaces every photo at once (an engine publish, or the fixtures).
    public func set(_ files: [String: ProfilePhotoFile]) {
        if self.files != files { self.files = files }
    }
}
