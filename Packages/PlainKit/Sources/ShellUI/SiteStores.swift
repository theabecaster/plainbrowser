#if canImport(UIKit)
import BrowserCore
import ContentBlocking
import Foundation
import Reader
import Storage
import Synchronization
import WebEngine
import WebKit

// Adapters between the engine-layer seams and Storage, here because the shell is the one layer that sees both sides.

/// Camera, microphone, location and motion answers.
nonisolated final class StorageSitePermissionStore: SitePermissionStore {
    private let provider: DatabaseProvider
    /// Set once a read or write reached the database, so `clearMark` answers at once. A site asks only after its answers were read.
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

extension StorageSiteContentModeStore: SiteContentModeStore {}
extension StorageSitePageZoomStore: SitePageZoomStore {}
extension StoragePageAppearanceStore: PageAppearanceStore {}
extension StorageHiddenItemsStore: HiddenItemsStore {}
extension StorageSitePopupStore: SitePopupStore {}

extension CookieBanners: PageScripts {}

final class ShellPageScripts: PageScripts {
    let parts: [any PageScripts]

    init(_ parts: [any PageScripts]) {
        self.parts = parts
    }

    func install(in controller: WKUserContentController) {
        for part in parts { part.install(in: controller) }
    }
}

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

extension ContentBlocker: UserContentRules {}

/// Content blocking for one window's pool. The session sets `cookieBannersOff` once its cookie banners exist.
final class SessionContentRules: UserContentRules {
    let blocker: ContentBlocker
    var cookieBannersOff: (URL?, _ isPrivate: Bool) -> Bool = { _, _ in false }

    init(blocker: ContentBlocker) {
        self.blocker = blocker
    }

    func apply(to controller: WKUserContentController, forMainFrameURL mainFrameURL: URL?, isPrivate: Bool) {
        // A new web view: every list applies.
        blocker.apply(
            to: controller, forMainFrameURL: mainFrameURL, isPrivate: isPrivate,
            cookieBannersOff: mainFrameURL != nil && cookieBannersOff(mainFrameURL, isPrivate)
        )
    }

    func applyLoadRules(to controller: WKUserContentController, forMainFrameURL mainFrameURL: URL?, isPrivate: Bool) {
        blocker.applyLoadRules(to: controller, forMainFrameURL: mainFrameURL, isPrivate: isPrivate)
    }

    func release(_ controller: WKUserContentController) {
        blocker.release(controller)
    }

    // Forwarded: the protocol's defaults would turn the Privacy Report off.
    func countingToken(for controller: WKUserContentController) -> Int? {
        blocker.countingToken(for: controller)
    }

    var trackerJudge: (any TrackerJudging)? { blocker.trackerJudge }
}

/// Adds Reader's readerable check to every tab's controller. Its source is read off the main thread after launch; controllers made before that
/// get it from their next page on, and the session asks the pages that already loaded.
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
    /// For a page that loads before the check is ready.
    static var debugHold: (@MainActor () async -> Void)?
    #endif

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
