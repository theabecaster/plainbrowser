#if canImport(UIKit)
import BrowserCore
import ContentBlocking
import Foundation
import Reader
import Storage
import Synchronization
import WebEngine
import WebKit

// Adapters between the engine-layer seams (WebEngine, ContentBlocking, Reader) and Storage. They
// live in the shell because it is the one layer that sees both sides: Storage never imports the
// engine, and engine targets never import each other.

/// Permission answers (camera, microphone, location, motion) remembered per site in Storage.
nonisolated final class StorageSitePermissionStore: SitePermissionStore {
    private let provider: DatabaseProvider
    /// The database once a read or write reached it, so `clearMark` answers at once. A site asks
    /// only after its answers were read, so by any prompt it is here.
    private let opened = Mutex<AppDatabase?>(nil)

    init(database: @escaping DatabaseProvider) {
        provider = database
    }

    private func database() async -> AppDatabase? {
        if let database = opened.withLock({ $0 }) { return database }
        let database = await provider()
        opened.withLock { $0 = database }
        return database
    }

    func isAllowed(_ permission: SitePermission, forSite site: String) async -> Bool? {
        guard let database = await database() else { return nil }
        return try? await database.sitePermission(permission.rawValue, forSite: site)
    }

    func setAllowed(_ allowed: Bool, _ permission: SitePermission, forSite site: String) async {
        await setAllowed(allowed, [permission], forSite: site, ifNotClearedSince: nil)
    }

    func clearMark() -> Int? {
        opened.withLock { $0 }?.sitePermissionClears
    }

    func setAllowed(_ allowed: Bool, _ permissions: [SitePermission], forSite site: String, ifNotClearedSince mark: Int?) async {
        guard let database = await database() else { return }
        try? await database.setSitePermissions(
            allowed, permissions.map(\.rawValue), forSite: site, ifNotClearedSince: mark
        )
    }

    func answers(forSite site: String) async -> [SitePermission: Bool] {
        guard let database = await database(), let stored = try? await database.sitePermissions(forSite: site) else {
            return [:]
        }
        var answers: [SitePermission: Bool] = [:]
        for (name, allowed) in stored {
            if let permission = SitePermission(rawValue: name) { answers[permission] = allowed }
        }
        return answers
    }
}

/// The engine's seams over the stores in SiteChoiceStores.swift.
extension StorageSiteContentModeStore: SiteContentModeStore {}
extension StorageSitePageZoomStore: SitePageZoomStore {}
extension StoragePageAppearanceStore: PageAppearanceStore {}
extension StorageHiddenItemsStore: HiddenItemsStore {}
extension StorageSitePopupStore: SitePopupStore {}

/// `CookieBanners` already has `PageScripts`' one method.
extension CookieBanners: PageScripts {}

/// The shell's page scripts, in order: Reader's check, then cookie banners.
final class ShellPageScripts: PageScripts {
    let parts: [any PageScripts]

    init(_ parts: [any PageScripts]) {
        self.parts = parts
    }

    func install(in controller: WKUserContentController) {
        for part in parts { part.install(in: controller) }
    }
}

/// The sites where blocking is off, in Storage.
nonisolated struct StorageSiteAllowListStore: SiteAllowListStore {
    let database: DatabaseProvider

    func loadAllowedSites() async throws -> Set<String> {
        guard let database = await database() else { return [] }
        return try await database.blockingAllowList()
    }

    func saveAllowedSites(_ sites: Set<String>) async throws {
        guard let database = await database() else { return }
        try await database.saveBlockingAllowList(sites)
    }

    func loadOpenedPages() async throws -> Set<String> {
        guard let database = await database() else { return [] }
        return try await database.openedBlockedPages()
    }

    func saveOpenedPages(_ sites: Set<String>) async throws {
        guard let database = await database() else { return }
        try await database.saveOpenedBlockedPages(sites)
    }
}

/// `ContentBlocker` already has `UserContentRules`' two methods.
extension ContentBlocker: UserContentRules {}

/// Content blocking for one window's pool. The pool's seam (`UserContentRules`) carries a
/// controller, a page and whether the web view is private (its blocking choice is then the
/// private session's); this adds whether Cookie Banner Blocking is off for the page (the cookie
/// lists stay out). The session sets that question once its cookie banners exist.
final class SessionContentRules: UserContentRules {
    let blocker: ContentBlocker
    /// Whether Cookie Banner Blocking is off for the page (private: the private session's choice).
    var cookieBannersOff: (URL?, _ isPrivate: Bool) -> Bool = { _, _ in false }

    init(blocker: ContentBlocker) {
        self.blocker = blocker
    }

    func apply(to controller: WKUserContentController, forMainFrameURL mainFrameURL: URL?, isPrivate: Bool) {
        // No page yet (a new web view): every list applies.
        blocker.apply(
            to: controller, forMainFrameURL: mainFrameURL, isPrivate: isPrivate,
            cookieBannersOff: mainFrameURL != nil && cookieBannersOff(mainFrameURL, isPrivate)
        )
    }

    func release(_ controller: WKUserContentController) {
        blocker.release(controller)
    }

    // The Privacy Report: forwarded, or the protocol's defaults would turn it off.
    func countingToken(for controller: WKUserContentController) -> Int? {
        blocker.countingToken(for: controller)
    }

    var trackerJudge: (any TrackerJudging)? { blocker.trackerJudge }
}

/// Adds Reader's readerable check to every tab's controller. The check's source is read off the
/// main thread after launch; controllers made before that (the warm web view) get it when it is
/// ready, from their next page on; the session asks the pages that already loaded.
final class ReaderPageScripts: PageScripts {
    let extractor: ReaderExtractor
    private let waiting = NSHashTable<WKUserContentController>.weakObjects()

    init(extractor: ReaderExtractor) {
        self.extractor = extractor
    }

    func install(in controller: WKUserContentController) {
        if !extractor.installPrepared(in: controller) { waiting.add(controller) }
    }

    #if DEBUG
    /// Holds the check back until it returns: a page that loads before the check is ready.
    static var debugHold: (@MainActor () async -> Void)?
    #endif

    /// Reads the check, then installs it in every controller made while it was being read.
    func prepare() async {
        #if DEBUG
        await Self.debugHold?()
        #endif
        guard (try? await extractor.prepare()) != nil else { return }
        for controller in waiting.allObjects { extractor.installPrepared(in: controller) }
        waiting.removeAllObjects()
    }
}
#endif
