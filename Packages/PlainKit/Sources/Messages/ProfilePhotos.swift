import Foundation
import Observation

/// A profile photo as this device holds it: a JPEG file, and an id that changes when the photo does
/// (the SHA-256 of its bytes, hex).
public struct ProfilePhotoFile: Hashable, Sendable {
    public let url: URL
    public let id: String

    public init(url: URL, id: String) {
        self.url = url
        self.id = id
    }
}

/// The photos of the people Messages knows, the user's own included, by account id (lowercase
/// UUID), and of groups, by `groupKey`: the one place every avatar looks (docs/decisions.md,
/// "Messages: profile photos"). A person with no photo is not in it.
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

    /// The key a group's photo is kept under. Not the conversation id alone: whoever creates a
    /// group chooses its id, so one made with a friend's account id would put its photo in that
    /// friend's place.
    public nonisolated static func groupKey(_ conversation: String) -> String { "group:" + conversation.lowercased() }

    public func file(forGroup conversation: String?) -> ProfilePhotoFile? {
        guard let conversation, !conversation.isEmpty else { return nil }
        return files[Self.groupKey(conversation)]
    }

    public func put(_ file: ProfilePhotoFile?, forGroup conversation: String) {
        var next = files
        next[Self.groupKey(conversation)] = file
        set(next)
    }

    public func put(_ file: ProfilePhotoFile?, for id: String) {
        var next = files
        next[id.lowercased()] = file
        set(next)
    }

    public func set(_ files: [String: ProfilePhotoFile]) {
        if self.files != files { self.files = files }
    }
}
