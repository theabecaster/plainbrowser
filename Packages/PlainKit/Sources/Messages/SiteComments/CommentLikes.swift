import Foundation

/// The comments this phone liked, to draw the filled heart (docs/research/site-comments.md,
/// section 5). The heart is this phone's memory, not the server's: a tap answers with the
/// server's truth. Kept for one account; Sign Out, another account and Clear History and Data
/// erase it.
///
/// One small file in Application Support, read on the first use and written off the main thread.
public actor CommentLikes {
    private struct Stored: Codable {
        var account: String
        var ids: [UUID]
    }

    /// The newest this many are kept: far more than anyone sees again.
    static let limit = 5_000

    private let file: URL
    private var stored: Stored?
    private var didLoad = false

    /// The app's one store, so Clear History and Data erases what the open sheet reads.
    public static let shared = CommentLikes(directory: defaultDirectory())

    public init(directory: URL) {
        file = directory.appendingPathComponent("site-comment-likes.json")
    }

    /// Plain's own folder for it.
    public static func defaultDirectory() -> URL {
        let base = (try? FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true))
            ?? FileManager.default.temporaryDirectory
        return base.appendingPathComponent("SiteComments", isDirectory: true)
    }

    /// The liked ids of `account`; another account's (or none, signed out) are erased first.
    public func liked(for account: String?) -> Set<UUID> {
        load()
        guard let account else {
            if stored != nil { erase() }
            return []
        }
        if let stored, stored.account != account { erase() }
        return Set(stored?.ids ?? [])
    }

    public func set(_ liked: Bool, comment: UUID, account: String) {
        load()
        if stored?.account != account { stored = Stored(account: account, ids: []) }
        stored?.ids.removeAll { $0 == comment }
        if liked { stored?.ids.append(comment) }
        if let count = stored?.ids.count, count > Self.limit { stored?.ids.removeFirst(count - Self.limit) }
        save()
    }

    /// Sign Out, Clear History and Data.
    public func erase() {
        stored = nil
        didLoad = true
        try? FileManager.default.removeItem(at: file)
    }

    private func load() {
        guard !didLoad else { return }
        didLoad = true
        stored = (try? Data(contentsOf: file)).flatMap { try? JSONDecoder().decode(Stored.self, from: $0) }
    }

    private func save() {
        guard let stored, let data = try? JSONEncoder().encode(stored) else { return }
        try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }
}
