import BrowserCore
import Foundation
import os
import PerfSignposts
import Storage
import WebKit

/// Ad, tracker and cookie-banner blocking. Always on; the page menu turns it off per site.
///
/// Three kinds of list (`RuleListManifest.Kind`): the blocking lists follow Content Blocking's
/// per-site switch; the cookie lists follow Cookie Banner Blocking's, which the caller passes to
/// `apply`; the pages list (`$document` rules) follows Content Blocking too, but stays off on a
/// site where the user chose Open Anyway. Private tabs layer their own choices over the regular
/// ones, in memory, for the private session only.
///
/// Create one at launch (`init` does no work), call `prepare()` after the first frame, and `apply`
/// before a web view's first real navigation and for each main-frame navigation.
/// - **No gap on update:** while new lists compile, the previous lists of the same format stay
///   attached as stand-ins. They go in one step when the compiles end, because an update can move
///   rules between lists. A list that failed to compile stays off until the next launch.
/// - **Format change:** a list of an older format never stands in: it could block what a fix
///   opened, and its kind is unknown.
///
/// Per-site off works by detaching, not by an allow-list rule list: WebKit applies
/// `ignore-previous-rules` only to rules in the same compiled list. So each web view needs its own
/// `WKUserContentController`; on a shared one it would turn blocking off for every tab.
@MainActor
public final class ContentBlocker {
    /// What `prepare()` did, for logs and tests.
    public struct PrepareReport: Sendable {
        public struct ListResult: Sendable {
            public let identifier: String
            public let ruleCount: Int
            /// True when the list was compiled, false when it was found in the store.
            public let compiled: Bool
            public let duration: Duration
        }

        public internal(set) var lists: [ListResult] = []
        /// One line per list that could not be loaded or compiled. Blocking runs without it.
        public internal(set) var failures: [String] = []
        /// Old list versions removed from the store.
        public internal(set) var removedStale: [String] = []
        /// Previously compiled lists kept attached while the new ones compiled.
        public internal(set) var standIns: [String] = []
        /// From the start of `prepare()` until every list was available.
        public internal(set) var duration: Duration = .zero
    }

    /// Awaited right before each compile once a restored page may load, so the main-thread part
    /// (WebKit parses the JSON there) runs when the app is quiet (`MainThreadQuiet`). Compiles a
    /// waiting page needs go at once. Nil compiles them back to back (tests).
    public var compileGate: (@MainActor () async -> Void)?

    /// In manifest order. Empty until `prepare()` has found or compiled them.
    public private(set) var ruleLists: [WKContentRuleList] = []
    /// True once `prepare()` has finished.
    public private(set) var isReady = false
    /// For the Privacy Report. It loads its index the first time a page reports, never at launch.
    public let trackerJudge: (any TrackerJudging)? = TrackerJudge()

    private let store: WKContentRuleListStore
    private let allowListStore: any SiteAllowListStore
    private let resourceDirectory: URL?
    private let logger = Logger(subsystem: Signposts.subsystem, category: "contentBlocking")

    private var allowedSites: Set<String> = []
    /// Private tabs' own choices over `allowedSites`, kept applied. Memory only.
    private var privateAllowed = SiteOverlay()
    /// Each list's kind, by identifier: the manifest's, or a stand-in's from its name.
    private var listKinds: [String: RuleListManifest.Kind] = [:]
    private var allowListLoaded = false
    /// Where the user chose Open Anyway, as `SiteKey` entries; saved.
    private var openedSites: Set<String> = []
    /// Private tabs' choices over `openedSites`. Memory only, gone with the private session.
    private var privateOpened = SiteOverlay()
    private var openedSaveTask: Task<Void, Never>?
    /// Allow-list edits made before the stored list finished loading, replayed on top of it.
    private var editsBeforeLoad: [(inout Set<String>) -> Void] = []
    /// Edits made before the stored set loaded, replayed on top of it.
    private var openedEditsBeforeLoad: [(inout Set<String>) -> Void] = []
    /// One read per set, so one failure never holds the other back. A failed read leaves its set
    /// unread (blocking stays on) and goes again until it works (`LaunchRead`).
    private let allowListRead: LaunchRead
    private let openedRead: LaunchRead
    /// The stored Open Anyway set is in (`openedEditsBeforeLoad` replayed on it).
    private var openedLoaded = false
    private var prepareTask: Task<PrepareReport, Never>?
    private var allowListTask: Task<Void, Never>?
    private var saveTask: Task<Void, Never>?

    /// Weak keys: a controller that goes away drops out on its own.
    private let controllers = NSMapTable<WKUserContentController, ControllerState>.weakToStrongObjects()

    private final class ControllerState {
        var mainFrameURL: URL?
        var isPrivate = false
        var cookieBannersOff = false
        var loadsOnly = false
        var attached: [WKContentRuleList] = []
        /// Bumped whenever `attached` changes (`countingToken(for:)`).
        var generation = 0
    }

    /// The identifiers of every list the manifest names, once it is read.
    private var manifestIdentifiers: Set<String> = []
    /// The identifiers of the bundled blocking lists, once the manifest is read.
    private var blockingIdentifiers: Set<String> = []

    /// `store` and `resourceDirectory` default to WebKit's own store and the lists bundled with
    /// this module.
    public init(
        allowListStore: any SiteAllowListStore,
        store: WKContentRuleListStore? = nil,
        resourceDirectory: URL? = nil,
        readRetryDelay: Duration = FixedChoices.storeReadRetryDelay
    ) {
        self.allowListRead = LaunchRead("contentBlocking.allowList", retryDelay: readRetryDelay)
        self.openedRead = LaunchRead("contentBlocking.openedPages", retryDelay: readRetryDelay)
        self.allowListStore = allowListStore
        self.store = store ?? .default()
        self.resourceDirectory = resourceDirectory
    }

    // MARK: - Preparing

    /// Never call it before the first frame. Safe to call more than once; later calls wait for the
    /// first and return its report.
    @discardableResult
    public func prepare() async -> PrepareReport {
        if let prepareTask { return await prepareTask.value }
        let task = Task { await load() }
        prepareTask = task
        return await task.value
    }

    private func load() async -> PrepareReport {
        let signpost = Signposts.signposter.beginInterval(Signposts.contentBlockingPrepare)
        defer { Signposts.signposter.endInterval(Signposts.contentBlockingPrepare, signpost) }
        let clock = ContinuousClock()
        let start = clock.now
        var report = PrepareReport()

        // Nothing is attached before the stored choices are in, so a site with blocking off never
        // gets the lists for a moment.
        startAllowListLoad()

        guard let directory = resourceDirectory ?? RuleListManifest.bundledDirectory else {
            report.failures.append("resources: \(ContentBlockerError.missingResources)")
            await ensureAllowListLoaded()
            return finish(report, start: start)
        }
        let manifest: RuleListManifest
        do {
            manifest = try await RuleListManifest.load(from: directory)
        } catch {
            report.failures.append("manifest: \(error)")
            await ensureAllowListLoaded()
            return finish(report, start: start)
        }

        let ordered = Self.compileOrder(manifest.lists)
        for list in manifest.lists { listKinds[list.identifier] = list.kind }
        manifestIdentifiers = Set(manifest.lists.map(\.identifier))
        blockingIdentifiers = Set(manifest.lists.filter { $0.kind == .blocking }.map(\.identifier))
        let currentIdentifiers = Set(manifest.lists.map(\.identifier))

        // 1. Every list already compiled is attached as soon as its lookup returns.
        var ready: [String: WKContentRuleList] = [:]
        var missing: [RuleListManifest.List] = []
        for list in ordered {
            let lookupStart = clock.now
            if let found = try? await store.contentRuleList(forIdentifier: list.identifier) {
                ready[list.identifier] = found
                report.lists.append(.init(
                    identifier: list.identifier, ruleCount: list.ruleCount, compiled: false,
                    duration: clock.now - lookupStart))
                if !allowListLoaded { await ensureAllowListLoaded() }
                publish(ordered.compactMap { ready[$0.identifier] })
            } else {
                missing.append(list)
            }
        }
        await ensureAllowListLoaded()

        // 2. While anything has to compile, the previous versions of the same format stand in.
        var standIns: [WKContentRuleList] = []
        if !missing.isEmpty {
            // Only lists of the current format: an older one could block what a fix opened.
            for identifier in await staleIdentifiers(keeping: currentIdentifiers)
            where RuleListManifest.isCurrentFormat(identifier) {
                if let old = try? await store.contentRuleList(forIdentifier: identifier) {
                    standIns.append(old)
                    listKinds[identifier] = RuleListManifest.Kind(inferredFrom: identifier)
                }
            }
            report.standIns = standIns.compactMap(\.identifier)
        }
        // A restored page may load now when nothing has to compile, when the previous lists stand
        // in, or once a network list is attached; never with only the cosmetic list or the cookie
        // lists.
        let protects = { (list: RuleListManifest.List) in
            ready[list.identifier] != nil && list.kind != .cookieBanners && list.name != FixedChoices.cosmeticBlocklist
        }
        publish(
            ordered.compactMap { ready[$0.identifier] } + standIns,
            releasingWaiters: missing.isEmpty || !standIns.isEmpty || ordered.contains(where: protects))

        // 3. Compile what is missing, most valuable first: at once until a restored page may load,
        //    then each when the main thread is quiet (`compileGate`).
        var compileFailed = false
        for list in missing {
            let listStart = clock.now
            do {
                ready[list.identifier] = try await compile(list, in: directory, gated: hasPublishedRules)
                report.lists.append(.init(
                    identifier: list.identifier, ruleCount: list.ruleCount, compiled: true,
                    duration: clock.now - listStart))
            } catch {
                compileFailed = true
                report.failures.append("\(list.name): \(error)")
                logger.error("Content rule list \(list.identifier, privacy: .public) failed: \(error)")
            }
            publish(
                ordered.compactMap { ready[$0.identifier] } + standIns,
                releasingWaiters: ordered.contains(where: protects))
        }

        // 4. The stand-ins go, after a failed compile too (they stay in the store for the next
        //    launch's retry).
        publish(ordered.compactMap { ready[$0.identifier] })
        report = finish(report, start: start)
        if !compileFailed {
            report.removedStale = await removeStaleLists(keeping: currentIdentifiers)
        }
        return report
    }

    /// The priority list, the cosmetic list, then the rest in manifest order.
    nonisolated static func compileOrder(_ lists: [RuleListManifest.List]) -> [RuleListManifest.List] {
        func rank(_ list: RuleListManifest.List) -> Int {
            switch list.name {
            case FixedChoices.priorityBlocklist: 0
            case FixedChoices.cosmeticBlocklist: 1
            default: 2
            }
        }
        return lists.enumerated().sorted { (rank($0.element), $0.offset) < (rank($1.element), $1.offset) }.map(\.element)
    }

    /// With `releasingWaiters`, a load waiting in `firstRulesAttached()` goes on, once any list is
    /// attached.
    private func publish(_ lists: [WKContentRuleList], releasingWaiters: Bool = false) {
        ruleLists = lists
        syncAllControllers()
        if releasingWaiters && !lists.isEmpty { resumeWaitersForFirstRules() }
    }

    /// Waiting for `firstRulesAttached()`.
    private var firstRulesWaiters: [CheckedContinuation<Void, Never>] = []
    private var hasPublishedRules = false

    /// For loads that must not go out unblocked, such as a tab restored at launch. Returns once the
    /// first lists are attached, or once `prepare()` has finished without any. Starts `prepare()`
    /// if it has not run.
    public func firstRulesAttached() async {
        if hasPublishedRules || isReady { return }
        if prepareTask == nil { Task { await prepare() } }
        await withCheckedContinuation { firstRulesWaiters.append($0) }
    }

    private func resumeWaitersForFirstRules() {
        hasPublishedRules = true
        let waiters = firstRulesWaiters
        firstRulesWaiters = []
        waiters.forEach { $0.resume() }
    }

    private func finish(_ report: PrepareReport, start: ContinuousClock.Instant) -> PrepareReport {
        var report = report
        report.duration = ContinuousClock.now - start
        isReady = true
        resumeWaitersForFirstRules()
        let compiled = report.lists.filter(\.compiled).count
        logger.info(
            "Content blocking ready: \(report.lists.count) lists (\(compiled) compiled) in \(report.duration)")
        return report
    }

    // A lookup miss throws (WKError.contentRuleListStoreLookUpFailed), as does a list compiled by
    // an older WebKit (contentRuleListStoreVersionMismatch). Both mean: compile it.
    //
    // WebKit parses the JSON on the main thread inside the compile call, whatever Swift task calls
    // it; `compileGate` picks when. The gate is awaited after the read, right before that call, so
    // nothing can start between the gate's check and the parse.
    private func compile(_ list: RuleListManifest.List, in directory: URL, gated: Bool) async throws -> WKContentRuleList {
        let json = try await RuleListManifest.readJSON(of: list, in: directory)
        if gated, let compileGate { await compileGate() }
        let signpost = Signposts.signposter.beginInterval(Signposts.contentBlockingCompile)
        defer { Signposts.signposter.endInterval(Signposts.contentBlockingCompile, signpost) }
        guard
            let compiled = try await store.compileContentRuleList(
                forIdentifier: list.identifier, encodedContentRuleList: json.value as String)
        else {
            throw ContentBlockerError.missingResources
        }
        return compiled
    }

    /// Old hashes and lists that are no longer produced. Entries other code added (other prefixes)
    /// are left alone.
    private func removeStaleLists(keeping current: Set<String>) async -> [String] {
        let stale = await staleIdentifiers(keeping: current)
        var removed: [String] = []
        for identifier in stale {
            do {
                try await store.removeContentRuleList(forIdentifier: identifier)
                removed.append(identifier)
            } catch {
                logger.error("Removing stale list \(identifier, privacy: .public) failed: \(error)")
            }
        }
        return removed
    }

    private func staleIdentifiers(keeping current: Set<String>) async -> [String] {
        (await store.availableIdentifiers() ?? []).filter {
            $0.hasPrefix(RuleListManifest.namePrefix) && !current.contains($0)
        }.sorted()
    }

    // MARK: - Attaching

    /// Attaches the lists, or detaches them where they are off for the site of `mainFrameURL`. Call
    /// it before a web view's first real navigation and in `decidePolicyFor navigationAction` for
    /// every main-frame navigation. Cheap and idempotent.
    ///
    /// `controller` must belong to a single web view (see the type's documentation).
    public func apply(
        to controller: WKUserContentController, forMainFrameURL mainFrameURL: URL?, isPrivate: Bool,
        cookieBannersOff: Bool
    ) {
        apply(to: controller, forMainFrameURL: mainFrameURL, isPrivate: isPrivate, cookieBannersOff: cookieBannersOff, loadsOnly: false)
    }

    /// For a page Plain makes of an article at `mainFrameURL`: the lists that stop the page's loads,
    /// without the ones that hide elements (they would take text away) or refuse whole pages.
    public func applyLoadRules(to controller: WKUserContentController, forMainFrameURL mainFrameURL: URL?, isPrivate: Bool) {
        apply(to: controller, forMainFrameURL: mainFrameURL, isPrivate: isPrivate, cookieBannersOff: true, loadsOnly: true)
    }

    private func apply(
        to controller: WKUserContentController, forMainFrameURL mainFrameURL: URL?, isPrivate: Bool,
        cookieBannersOff: Bool, loadsOnly: Bool
    ) {
        let state = controllers.object(forKey: controller) ?? {
            let state = ControllerState()
            controllers.setObject(state, forKey: controller)
            return state
        }()
        state.mainFrameURL = mainFrameURL
        state.isPrivate = isPrivate
        state.cookieBannersOff = cookieBannersOff
        state.loadsOnly = loadsOnly
        sync(controller, state)
    }

    /// For a page with Cookie Banner Blocking on.
    public func apply(to controller: WKUserContentController, forMainFrameURL mainFrameURL: URL?, isPrivate: Bool = false) {
        apply(to: controller, forMainFrameURL: mainFrameURL, isPrivate: isPrivate, cookieBannersOff: false)
    }

    /// What is attached to `controller` now, by identifier. For tests.
    func attachedIdentifiers(for controller: WKUserContentController) -> [String] {
        controllers.object(forKey: controller)?.attached.compactMap(\.identifier) ?? []
    }

    /// Detaches the lists from `controller` and stops managing it.
    public func release(_ controller: WKUserContentController) {
        guard let state = controllers.object(forKey: controller) else { return }
        for list in state.attached { controller.remove(list) }
        controllers.removeObject(forKey: controller)
    }

    private func sync(_ controller: WKUserContentController, _ state: ControllerState) {
        let blocking = isBlockingEnabled(for: state.mainFrameURL, isPrivate: state.isPrivate)
        let opened = isPageOpenedAnyway(state.mainFrameURL, isPrivate: state.isPrivate)
        let wanted = ruleLists.filter { list in
            let kind = list.identifier.flatMap({ listKinds[$0] }) ?? .blocking
            if state.loadsOnly, kind != .blocking || list.identifier?.hasPrefix(FixedChoices.cosmeticBlocklist + "-") == true { return false }
            return Self.attaches(kind, blocking: blocking, pageOpened: opened, cookieBannersOff: state.cookieBannersOff)
        }
        for list in state.attached where !wanted.contains(where: { $0 === list }) {
            controller.remove(list)
        }
        for list in wanted where !state.attached.contains(where: { $0 === list }) {
            controller.add(list)
        }
        if wanted.count != state.attached.count || zip(wanted, state.attached).contains(where: { $0 !== $1 }) {
            state.generation += 1
        }
        state.attached = wanted
    }

    /// A token while exactly this version's blocking lists are attached (all compiled, none off for
    /// the page's site, no stand-in), else nil. It changes whenever what is attached changes, so a
    /// page whose token at commit still holds when its failed loads arrive was blocked by these
    /// lists for its whole life.
    public func countingToken(for controller: WKUserContentController) -> Int? {
        guard !blockingIdentifiers.isEmpty, let state = controllers.object(forKey: controller) else { return nil }
        let attachedBlocking = Set(state.attached.compactMap(\.identifier).filter {
            (listKinds[$0] ?? .blocking) == .blocking
        })
        guard attachedBlocking == blockingIdentifiers else { return nil }
        // A stand-in from an older version has an identifier the manifest doesn't name.
        guard state.attached.allSatisfy({ $0.identifier.map(manifestIdentifiers.contains) ?? false }) else { return nil }
        return state.generation
    }

    private func syncAllControllers() {
        for case let controller as WKUserContentController in controllers.keyEnumerator().allObjects {
            if let state = controllers.object(forKey: controller) { sync(controller, state) }
        }
    }

    nonisolated static func attaches(
        _ kind: RuleListManifest.Kind, blocking: Bool, pageOpened: Bool, cookieBannersOff: Bool
    ) -> Bool {
        switch kind {
        case .blocking: blocking
        case .pages: blocking && !pageOpened
        case .cookieBanners: !cookieBannersOff
        }
    }

    // MARK: - Open Anyway

    /// On this URL's site or a parent of it. In a private tab, the private session's choices come
    /// first.
    public func isPageOpenedAnyway(_ url: URL?, isPrivate: Bool = false) -> Bool {
        let sites = isPrivate && privateOpened.isActive ? privateOpened.sites : openedSites
        return SiteKey.host(url?.host(), isIn: sites)
    }

    /// For a page the pages list blocked (WebKit error 104): that list stays off on the site of
    /// `host`, and every other list stays on. Load the page again to see it. From a private tab the
    /// choice holds for the private session only.
    public func openPageAnyway(host: String, isPrivate: Bool = false) {
        setPageOpened(true, host: host, isPrivate: isPrivate)
    }

    /// Removes an entry for a parent domain that covered `host` too.
    public func forgetOpenedPage(host: String, isPrivate: Bool = false) {
        setPageOpened(false, host: host, isPrivate: isPrivate)
    }

    private func setPageOpened(_ opened: Bool, host: String, isPrivate: Bool) {
        guard let site = SiteKey.site(forHost: host) else { return }
        let signpost = Signposts.signposter.beginInterval(Signposts.openPageAnyway)
        defer { Signposts.signposter.endInterval(Signposts.openPageAnyway, signpost) }
        if isPrivate {
            if opened {
                privateOpened.insert(site, over: openedSites)
            } else {
                privateOpened.removeEntries(covering: site, over: openedSites)
            }
        } else {
            let edit: (inout Set<String>) -> Void = { Self.applyChoice(!opened, site: site, to: &$0) }
            edit(&openedSites)
            privateOpened.rebase(openedSites)
            if openedLoaded {
                persistOpenedSites()
            } else {
                openedEditsBeforeLoad.append(edit)
            }
        }
        syncAllControllers()
    }

    /// Saves the current set after any save already running, so saves land in order.
    private func persistOpenedSites() {
        let snapshot = openedSites
        let previous = openedSaveTask
        let store = allowListStore
        let logger = logger
        openedSaveTask = Task {
            await previous?.value
            do {
                try await store.saveOpenedPages(snapshot)
            } catch {
                logger.error("Saving the pages opened anyway failed: \(error)")
            }
        }
    }

    // MARK: - Per-site off

    /// In a private tab: the private session's choice, else the regular one.
    public func isBlockingEnabled(for url: URL?, isPrivate: Bool = false) -> Bool {
        let sites = isPrivate && privateAllowed.isActive ? privateAllowed.sites : allowedSites
        return !SiteKey.host(url?.host(), isIn: sites)
    }

    /// Takes effect at once for every managed controller; reload the page to see it. Turning it
    /// back on also removes an entry for a parent domain that covered `host`.
    ///
    /// From a private tab the choice is never saved and goes with `endPrivateSession()`.
    public func setBlockingEnabled(_ enabled: Bool, forHost host: String, isPrivate: Bool = false) {
        guard let site = SiteKey.site(forHost: host) else { return }
        let signpost = Signposts.signposter.beginInterval(Signposts.contentBlockingSiteToggle)
        defer { Signposts.signposter.endInterval(Signposts.contentBlockingSiteToggle, signpost) }
        if isPrivate {
            if enabled {
                privateAllowed.removeEntries(covering: site, over: allowedSites)
            } else {
                privateAllowed.insert(site, over: allowedSites)
            }
            syncAllControllers()
            return
        }
        let edit: (inout Set<String>) -> Void = { Self.applyChoice(enabled, site: site, to: &$0) }
        edit(&allowedSites)
        if allowListLoaded {
            persistAllowList()
        } else {
            editsBeforeLoad.append(edit)
        }
        privateAllowed.rebase(allowedSites)
        syncAllControllers()
    }

    /// The private session ended: its choices go with it.
    public func endPrivateSession() {
        guard privateAllowed.isActive || privateOpened.isActive else { return }
        privateAllowed.removeAll()
        privateOpened.removeAll()
        syncAllControllers()
    }

    /// Clear History and Data: the private session's choices go too, on open pages as well. The
    /// empty list is saved after any save already running, so no earlier save lands over it.
    public func removeAllSiteChoices() {
        allowedSites = []
        privateAllowed.removeAll()
        openedSites = []
        privateOpened.removeAll()
        // Each set counts as loaded from here, so a read still to come is not taken over them.
        editsBeforeLoad = []
        openedEditsBeforeLoad = []
        allowListLoaded = true
        openedLoaded = true
        persistOpenedSites()
        persistAllowList()
        // The clear took Cookie Banner Blocking's choices too, so the cookie lists return as well.
        for case let controller as WKUserContentController in controllers.keyEnumerator().allObjects {
            controllers.object(forKey: controller)?.cookieBannersOff = false
        }
        syncAllControllers()
    }

    /// One choice applied to a set of allow-list entries: one lookup per label of `site`.
    private nonisolated static func applyChoice(_ enabled: Bool, site: String, to sites: inout Set<String>) {
        if enabled {
            SiteKey.removeEntries(covering: site, from: &sites)
        } else {
            sites.insert(site)
        }
    }

    /// For tests and app suspension. Loads the stored allow-list first if `prepare()` has not, so
    /// edits made before it are saved too.
    public func waitForPendingSaves() async {
        await ensureAllowListLoaded()
        await saveTask?.value
        await openedSaveTask?.value
    }

    private func ensureAllowListLoaded() async {
        startAllowListLoad()
        await allowListTask?.value
    }

    private func startAllowListLoad() {
        if allowListTask == nil {
            allowListTask = Task { await loadAllowList() }
        }
    }

    private func loadAllowList() async {
        async let allowed: Void = allowListRead.run { [weak self] in try await self?.readAllowedSites() }
        async let opened: Void = openedRead.run { [weak self] in try await self?.readOpenedSites() }
        _ = await (allowed, opened)
    }

    /// Tests: stored-choices reads that failed have gone again.
    public func allowListReadFinished() async {
        await allowListRead.finished()
        await openedRead.finished()
    }

    /// A failed read throws before anything is taken, and nothing is saved over the stored list
    /// until it is in.
    private func readAllowedSites() async throws {
        // A clear came first: nothing left to read (and no retry after a failure).
        guard !allowListLoaded else { return }
        let allowed = try await allowListStore.loadAllowedSites()
        guard !allowListLoaded else { return }
        allowedSites = allowed
        for edit in editsBeforeLoad { edit(&allowedSites) }
        let hadEdits = !editsBeforeLoad.isEmpty
        editsBeforeLoad = []
        allowListLoaded = true
        if hadEdits { persistAllowList() }
        privateAllowed.rebase(allowedSites)
        syncAllControllers()
    }

    /// The stored Open Anyway set, the same way (`readAllowedSites`).
    private func readOpenedSites() async throws {
        guard !openedLoaded else { return }
        let opened = try await allowListStore.loadOpenedPages()
        guard !openedLoaded else { return }
        openedSites = opened
        for edit in openedEditsBeforeLoad { edit(&openedSites) }
        let hadEdits = !openedEditsBeforeLoad.isEmpty
        openedEditsBeforeLoad = []
        openedLoaded = true
        if hadEdits { persistOpenedSites() }
        privateOpened.rebase(openedSites)
        syncAllControllers()
    }

    /// Saves the current set after any save already running, so saves land in order.
    private func persistAllowList() {
        let snapshot = allowedSites
        let previous = saveTask
        let store = allowListStore
        let logger = logger
        saveTask = Task {
            await previous?.value
            do {
                try await store.saveAllowedSites(snapshot)
            } catch {
                logger.error("Saving the allow-list failed: \(error)")
            }
        }
    }
}
