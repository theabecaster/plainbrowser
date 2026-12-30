import Foundation

/// The comments this account likes, to draw the filled heart: a cache of the server's list (`GET
/// /v1/comments/liked`). A tap's answer updates it at once, and a refresh never drops a tap
/// answered while it ran. Kept for one account; Sign Out, another account and Clear History and
/// Data erase it.
///
/// One small file in Plain's data folder, written off the main thread. In memory only until the app
/// has named the folder (`use`).
public actor CommentLikes {
    private struct Stored: Codable {
        var account: String
        var ids: [UUID]
    }

    static let limit = 5_000

    private var file: URL?
    private var stored: Stored?
    private var didLoad = false
    /// Raised by every tap's answer; a refresh keeps the answers newer than its start.
    private var generation = 0
    private var answered: [UUID: (liked: Bool, generation: Int)] = [:]
    /// Sign-outs and clears: a refresh that began before one keeps nothing.
    private var erasures = 0
    private var refreshedAt: Date?

    /// The app's one store, so Clear History and Data erases what the open sheet reads.
    public static let shared = CommentLikes(directory: nil)

    public init(directory: URL?) {
        file = directory.map(Self.file)
    }

    public func use(directory: URL) {
        let file = Self.file(in: directory)
        guard file != self.file else { return }
        self.file = file
        if stored == nil { didLoad = false } else { save() }
    }

    private static func file(in directory: URL) -> URL {
        directory.appendingPathComponent("SiteComments", isDirectory: true).appendingPathComponent("likes.json")
    }

    /// Another account's likes are erased first.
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
        generation += 1
        answered[comment] = (liked, generation)
        save()
    }

    public func isStale(for account: String, interval: TimeInterval, now: Date = Date()) -> Bool {
        load()
        guard stored?.account == account, let refreshedAt else { return true }
        return now.timeIntervalSince(refreshedAt) >= interval
    }

    /// Replaces the hearts of `account` with the server's list, up to `limit`. A tap answered while
    /// the pages came is kept as answered. A failure changes nothing. Nothing is kept when another
    /// account signed in meanwhile.
    @discardableResult
    public func refresh(
        account: String, fetch: @Sendable (_ cursor: String?) async throws -> (ids: [UUID], next: String?)
    ) async -> Bool {
        let start = generation, erased = erasures
        var ids: [UUID] = []
        var cursor: String?
        repeat {
            guard let page = try? await fetch(cursor) else { return false }
            ids += page.ids
            cursor = page.next
        } while cursor != nil && ids.count < Self.limit
        load()
        if let stored, stored.account != account { return false }
        if erasures != erased { return false }
        var seen = Set<UUID>()
        var list = Array(ids.filter { seen.insert($0).inserted }.prefix(Self.limit).reversed())
        for (comment, answer) in answered where answer.generation > start {
            list.removeAll { $0 == comment }
            if answer.liked { list.append(comment) }
        }
        answered = answered.filter { $0.value.generation > start }
        stored = Stored(account: account, ids: list)
        refreshedAt = Date()
        save()
        return true
    }

    public func erase() {
        stored = nil
        answered = [:]
        refreshedAt = nil
        erasures += 1
        didLoad = true
        if let file { try? FileManager.default.removeItem(at: file) }
    }

    private func load() {
        guard !didLoad else { return }
        didLoad = true
        stored = file.flatMap { try? Data(contentsOf: $0) }.flatMap { try? JSONDecoder().decode(Stored.self, from: $0) }
    }

    private func save() {
        guard let file, let stored, let data = try? JSONEncoder().encode(stored) else { return }
        try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }
}
