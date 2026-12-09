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
/// UUID), and the photos of groups, by conversation id: the one place every avatar looks, so a row that only knows an account (People Nearby,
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
