#if canImport(UIKit)
import BrowserCore
import UIKit
import WebEngine

/// The tabs' post frames, kept across a relaunch (docs/research/messages.md §4: "restoring the
/// tab after a relaunch restores the frame from the stored card and URL"): by tab, the post and
/// whether the frame or the full site was the tab's page. One store for every window. Private
/// tabs keep nothing.
@MainActor
enum PostFrames {
    /// Every frame, in order. Read element by element (`LossyList`), so a frame of a platform a
    /// later build adds never costs the others.
    private static let key = "messages.postFrames.2"
    /// The frames builds before 2026-12-08 can decode (`SavedPostFrame.firstPlatforms`): they
    /// read the whole list or nothing. Read here too: it holds what an earlier build changed
    /// since this one last ran (a TestFlight build installed over this one, then this again).
    private static let firstKey = "messages.postFrames"
    /// The most frames kept: past it the oldest noted go first. Closed tabs' entries are never
    /// removed one by one (the store spans every window), so recency bounds the store, and a
    /// frame noted recently is never lost to old ones.
    private static let limit = 200
    /// The post viewer's pages (`EngineTabs.makeDetachedTab`): tabs in no list, so nothing of
    /// theirs is kept for a relaunch until "Open as Tab" makes one a tab.
    static var detached: Set<UUID> = []
    private static var saved: [UUID: SavedPostFrame] = [:]
    /// The tabs in `saved`, oldest noted first.
    private static var order: [UUID] = []
    private static var isLoaded = false
    private static var load: Task<Void, Never>?
    private static var needsSave = false
    /// The last write: each write waits for the one before, so an older snapshot never lands
    /// after a newer one.
    private static var writing: Task<Void, Never>?

    /// One stored frame, in the order kept.
    nonisolated private struct Entry: Codable, Sendable {
        var id: UUID
        var frame: SavedPostFrame
    }

    /// Gives `pool` the last launch's frames, read once, off the main thread. Asked for as the
    /// window is made, so the frames are there before the saved tabs get their web views; a tab
    /// that got one first is handled by the pool (`restorePostFrames`).
    static func restore(into pool: WebViewPool) {
        if isLoaded { return pool.restorePostFrames(saved) }
        let reading = load ?? Task {
            let key = key, firstKey = firstKey, limit = limit
            let stored = await Task.detached(priority: .userInitiated) { () -> [Entry] in
                func read(_ name: String) -> [Entry]? {
                    TestIsolation.defaults.data(forKey: name).flatMap { try? JSONDecoder().decode(LossyList<Entry>.self, from: $0).elements }
                }
                return Array(PostFrames.merge(full: read(key), first: read(firstKey)).suffix(limit))
            }.value
            // What this launch already recorded wins, and stays the most recent.
            var merged = stored.filter { saved[$0.id] == nil }
            merged.append(contentsOf: order.compactMap { id in saved[id].map { Entry(id: id, frame: $0) } })
            order = merged.map(\.id)
            saved = Dictionary(merged.map { ($0.id, $0.frame) }, uniquingKeysWith: { _, last in last })
            isLoaded = true
            if needsSave { save() }
        }
        load = reading
        Task { [weak pool] in
            await reading.value
            pool?.restorePostFrames(saved)
        }
    }

    /// The full list, with the first builds' frames as `first` has them: an earlier build run
    /// since wrote only that key, so its changes to those frames win, and the frames it added
    /// come last (the most recent). Without the full list, `first` is all there is.
    nonisolated private static func merge(full: [Entry]?, first: [Entry]?) -> [Entry] {
        guard let full else { return first ?? [] }
        guard let first else { return full }
        let earlier = Dictionary(first.map { ($0.id, $0.frame) }, uniquingKeysWith: { _, last in last })
        var merged: [Entry] = full.compactMap { entry in
            guard entry.frame.isReadableByFirstBuilds else { return entry }
            return earlier[entry.id].map { Entry(id: entry.id, frame: $0) }
        }
        let kept = Set(merged.map(\.id))
        merged.append(contentsOf: first.filter { !kept.contains($0.id) })
        return merged
    }

    /// `tab`'s frame became its page, or stopped being it.
    static func note(_ tab: Tab) {
        guard !tab.isPrivate, !detached.contains(tab.id) else { return }
        let entry = tab.postFrame.map { SavedPostFrame(post: $0.post, isShown: tab.showsPostFrame) }
        guard saved[tab.id] != entry else { return }
        saved[tab.id] = entry
        order.removeAll { $0 == tab.id }
        if entry != nil { order.append(tab.id) }
        while order.count > limit { saved[order.removeFirst()] = nil }
        save()
    }

    /// Written off the main thread, in order: the encoding is not the main thread's work.
    private static func save() {
        // Not before the last launch's frames are in: they would be written over.
        guard isLoaded else { return needsSave = true }
        needsSave = false
        let entries = order.compactMap { id in saved[id].map { Entry(id: id, frame: $0) } }
        let key = key, firstKey = firstKey
        let previous = writing
        writing = Task.detached(priority: .utility) {
            await previous?.value
            guard let data = try? JSONEncoder().encode(entries),
                  let first = try? JSONEncoder().encode(entries.filter(\.frame.isReadableByFirstBuilds))
            else { return }
            TestIsolation.defaults.set(data, forKey: key)
            TestIsolation.defaults.set(first, forKey: firstKey)
        }
    }
}

extension BrowserViewController {
    /// The post frame's place in this window: the pool gets the view a frame shows and the last
    /// launch's frames, and tells when a tab's frame changes.
    func startPostFrames() {
        #if DEBUG
        // UI tests: a local stand-in for the platforms (`PostViewTestSite`).
        let arguments = ProcessInfo.processInfo.arguments
        if TestIsolation.isActive, let index = arguments.firstIndex(of: "-PlainPostViewTestSite"), index + 1 < arguments.count {
            PostViewTestSite.origin = arguments[index + 1]
        }
        #endif
        let pool = session.pool
        if pool.makePostFrameSurface == nil {
            pool.makePostFrameSurface = { PostFrameView($0) }
            pool.postFrameDidChange = { PostFrames.note($0) }
        }
        PostFrames.restore(into: pool)
    }

    /// A card's post opens in `tab`, just made for it: in the post frame for the platforms
    /// whose own pages wall (`FixedChoices.postFramePlatforms`), else as the page at its address.
    func openPost(_ card: PostCard, in tab: Tab) {
        guard !tab.isPrivate, let post = FramedPost(card) else { return }
        session.pool.framePost(post, in: tab)
    }

    #if DEBUG
    /// `-PlainPostFrame <address>` (Debug builds, isolated runs: captures and UI tests): once
    /// launch has settled, a shared post opens as a card's tap opens it, without a conversation.
    /// `-PlainPostFrameAuthor <name>` is the card's author; `-PlainPostFrameKill` ends the
    /// embed's process once the post shows, for a look at "Tap to reload".
    func startPostFrameIfRequested() {
        let arguments = ProcessInfo.processInfo.arguments
        func value(after name: String) -> String? {
            guard let index = arguments.firstIndex(of: name), index + 1 < arguments.count else { return nil }
            return arguments[index + 1]
        }
        guard TestIsolation.isActive, let address = value(after: "-PlainPostFrame"), let url = URL(string: address) else { return }
        let card = PostCard(url: url, platform: SocialLink(url)?.platform, authorName: value(after: "-PlainPostFrameAuthor"))
        // The launch's search field and its keyboard close: the post is the screen.
        if isEditingAddress { endAddressEditing() }
        let tab = session.tabs.newTab(url: Self.postAddress(for: card))
        openPost(card, in: tab)
        // Loading before it shows, unless the frame is its page: one that only carries its
        // address stays blank.
        if !tab.showsPostFrame { tab.load(card.url) }
        show(tab)
        guard arguments.contains("-PlainPostFrameKill") else { return }
        Task { [weak tab] in
            for _ in 0..<300 {
                try? await Task.sleep(for: .milliseconds(100))
                guard let frame = tab?.postFrame else { return }
                if frame.phase == .shown {
                    try? await Task.sleep(for: .seconds(2))
                    await frame.killEmbedProcess()
                    return
                }
            }
        }
    }
    #endif
}
#endif
