import BrowserCore
import Foundation
import os
import PerfSignposts
import Storage
import WebKit

/// Ad, tracker and cookie-banner blocking. Always on; the page menu turns it off per site.
///
/// Three kinds of list (`RuleListManifest.Kind`): the blocking lists follow Content Blocking's
/// per-site switch, the cookie lists (the EasyList Cookie List) follow Cookie Banner Blocking's,
/// which the caller passes to `apply` for each navigation, and the pages list (block rules for
/// pages only, `$document`) follows Content Blocking too, but stays off on a site where the user
/// chose Open Anyway on a page it blocked (`openPageAnyway`), while the others stay on there. Private tabs have their own choices,
/// kept in memory for the private session only and layered over the regular ones (as cookie
/// banners' are): a site a private tab has not decided follows the regular choice.
///
/// Lifecycle:
/// 1. Create one `ContentBlocker` at launch. `init` does no work.
/// 2. After the first frame, call `prepare()`. It looks each bundled list up in the
///    `WKContentRuleListStore` by `<name>-f<format>-<hash>` and compiles only the ones that are
///    missing (first launch, or after an app update that changed a list), then removes old
///    versions. Each list found is attached as soon as its lookup returns. Disk reads and hashing
///    run off the main thread; WebKit compiles on its own queue, after parsing the JSON on the
///    main thread (see `compile`).
///    - **No gap on update:** while new lists compile, the previously compiled `blocklist-*`
///      lists of the same format (`RuleListManifest.formatVersion`) stay attached as stand-ins,
///      each as the kind its name says (`RuleListManifest.Kind(inferredFrom:)`), so an old pages
///      list leaves an Open Anyway site too. A list of an older format never stands in (it could
///      block what a fix opened, and its kind is unknown); after a format change the first
///      launch blocks nothing but the lists the change left alone
///      (`RuleListManifest.keptIdentifiers`) until the priority list compiles. When the compiles
///      end, the stand-ins are detached in one step. Swapping all at once, not list by list,
///      matters because an update can move rules between lists. After every compile succeeded,
///      every old list is deleted from the store; if one failed, that list stays off until the
///      next launch tries again (the old lists wait in the store for it), rather than an old copy
///      staying on.
///    - **Most valuable first:** `FixedChoices.priorityBlocklist` compiles first, then
///      `FixedChoices.cosmeticBlocklist`, then the rest in manifest order. Each list is attached
///      as soon as it is ready.
/// 3. Call `apply(to:forMainFrameURL:isPrivate:cookieBannersOff:)` for a web view's
///    `WKUserContentController` before its first real navigation and again in `decidePolicyFor
///    navigationAction` for each main-frame navigation. It attaches the lists, or detaches them
///    on a site where they are off.
///    Lists that finish compiling later are attached to every controller already registered.
///
/// Per-site off works by detaching, not by an allow-list rule list: WebKit applies
/// `ignore-previous-rules` only to rules in the same compiled list, so a separate list cannot
/// unblock the bundled ones (measured; see docs/decisions.md). Detaching needs each web view to
/// have its own `WKUserContentController`; on a shared controller it would turn blocking off for
/// every tab.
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

    /// Awaited right before each compile once a restored page may load (`prepare()`), so the
    /// main-thread part of a compile (WebKit parses the JSON there, 6 to 40 ms a list on the
    /// simulator) runs when the app is quiet: the shell waits for no launch animation and no
    /// recent touch (`MainThreadQuiet`). Compiles a waiting page needs go at once. Nil compiles
    /// them back to back (tests).
    public var compileGate: (@MainActor () async -> Void)?

    /// The compiled lists, in manifest order. Empty until `prepare()` has found or compiled them.
    public private(set) var ruleLists: [WKContentRuleList] = []
    /// True once `prepare()` has finished.
    public private(set) var isReady = false
    /// The Privacy Report's judge of pages' failed loads, over the index built from these lists.
    /// It loads the index the first time a page reports, never at launch.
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
    /// Sites where the user chose Open Anyway (`openPageAnyway`), as `SiteKey` entries; saved.
    private var openedSites: Set<String> = []
    /// Private tabs' Open Anyway choices over `openedSites`, kept applied. Memory only, gone with
    /// the private session.
    private var privateOpened = SiteOverlay()
    private var openedSaveTask: Task<Void, Never>?
    /// Allow-list edits made before the stored list finished loading, replayed on top of it.
    private var editsBeforeLoad: [(inout Set<String>) -> Void] = []
    /// Open Anyway edits made before the stored set loaded, replayed on top of it the same way.
    private var openedEditsBeforeLoad: [(inout Set<String>) -> Void] = []
    /// The stored choices' reads at launch, one per set, so one set's failure never holds the
    /// other back: a failed read leaves its set unread (blocking stays on where a stored choice
    /// would turn it off) and goes again until it works (`LaunchRead`).
    private let allowListRead: LaunchRead
    private let openedRead: LaunchRead
    /// The stored Open Anyway set is in (`openedEditsBeforeLoad` replayed on it).
    private var openedLoaded = false
    private var prepareTask: Task<PrepareReport, Never>?
    private var allowListTask: Task<Void, Never>?
    private var saveTask: Task<Void, Never>?

    /// The controllers this blocker manages and what it attached to each. Weak keys: a controller
    /// that goes away drops out on its own.
    private let controllers = NSMapTable<WKUserContentController, ControllerState>.weakToStrongObjects()

    private final class ControllerState {
        var mainFrameURL: URL?
        var isPrivate = false
        var cookieBannersOff = false
        var attached: [WKContentRuleList] = []
        /// Bumped whenever `attached` changes (`countingToken(for:)`).
        var generation = 0
    }

    /// The identifiers of every list the manifest names, once it is read.
    private var manifestIdentifiers: Set<String> = []
    /// The identifiers of the bundled blocking lists, once the manifest is read.
    private var blockingIdentifiers: Set<String> = []

    /// - Parameters:
    ///   - allowListStore: persists the sites where blocking is off.
    ///   - store: where compiled lists live. Defaults to `WKContentRuleListStore.default()`.
    ///   - resourceDirectory: the folder with `manifest.json` and the lists. Defaults to the
    ///     lists bundled with this module.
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

    /// Loads the allow-list and every bundled list: a store lookup when the list's identifier is
    /// there, a compile when it is not. Never call it before the first frame. Safe to call more
    /// than once; later calls wait for the first and return its report.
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

        // The stored choices load beside the manifest and the lookups. Nothing is attached before
        // they are in, so a site with blocking off never gets the lists for a moment.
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

        // 1. Every list already compiled is attached as soon as its lookup returns. A restored
        //    page waits for all of them (`firstRulesAttached`): together they take about 1 ms.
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

        // 2. While anything has to compile, the previous versions of the same format stand in, so
        //    pages stay blocked during an ordinary update. After a format change nothing stands in
        //    until the priority list compiles (docs/decisions.md).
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
        // in, or once a network list is attached (the priority list, unless it failed); never with
        // only the cosmetic list (kept across a format change, `RuleListManifest.keptIdentifiers`)
        // or the cookie lists.
        let protects = { (list: RuleListManifest.List) in
            ready[list.identifier] != nil && list.kind != .cookieBanners && list.name != FixedChoices.cosmeticBlocklist
        }
        publish(
            ordered.compactMap { ready[$0.identifier] } + standIns,
            releasingWaiters: missing.isEmpty || !standIns.isEmpty || ordered.contains(where: protects))

        // 3. Compile what is missing, most valuable first, attaching each as it lands. Until a
        //    restored page may load, each compile goes at once; after that, each waits for a quiet
        //    main thread (`compileGate`).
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

        // 4. Swap: the compiles are over, so the stand-ins go, after a failure too (that list is
        //    off until the next launch retries; the stand-ins stay in the store for it).
        publish(ordered.compactMap { ready[$0.identifier] })
        report = finish(report, start: start)
        if !compileFailed {
            report.removedStale = await removeStaleLists(keeping: currentIdentifiers)
        }
        return report
    }

    /// `lists` in compile order: the priority list, the cosmetic list, then the rest in manifest
    /// order (`FixedChoices.priorityBlocklist`, `cosmeticBlocklist`).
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

    /// Makes `lists` the attached set for every managed controller. With `releasingWaiters`, a
    /// load waiting in `firstRulesAttached()` goes on, once any list is attached.
    private func publish(_ lists: [WKContentRuleList], releasingWaiters: Bool = false) {
        ruleLists = lists
        syncAllControllers()
        if releasingWaiters && !lists.isEmpty { resumeWaitersForFirstRules() }
    }

    /// Waiting for `firstRulesAttached()`.
    private var firstRulesWaiters: [CheckedContinuation<Void, Never>] = []
    private var hasPublishedRules = false

    /// Returns once the first lists are attached (on a warm launch, every list, right after the
    /// lookups, about 1 ms; during an update, the previous lists standing in; after a format
    /// change, the priority list once compiled), or once `prepare()` has finished without any. Starts `prepare()` if it has not run. For loads that must not go out
    /// unblocked, such as a tab restored at launch.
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
    // WebKit parses the JSON on the calling (main) thread inside the compile call, then compiles
    // on its own queue (Time Profiler, iOS 27.2 simulator: `parseRuleList` under
    // `-[WKContentRuleListStore compileContentRuleListForIdentifier:...]` on the main thread).
    // Moving the call to another Swift task would not change that; `compileGate` picks when.
    // With `gated`, the gate is awaited after the read, right before that call, so nothing can
    // start between the gate's check and the parse.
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

    /// Removes store entries for bundled lists that the manifest no longer names: old hashes and
    /// lists that are no longer produced. Entries other code added (other prefixes) are left alone.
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

    /// Bundled-list entries in the store that the manifest no longer names, sorted.
    private func staleIdentifiers(keeping current: Set<String>) async -> [String] {
        (await store.availableIdentifiers() ?? []).filter {
            $0.hasPrefix(RuleListManifest.namePrefix) && !current.contains($0)
        }.sorted()
    }

    // MARK: - Attaching

    /// Attaches the lists to `controller`, or detaches them where they are off for the site of
    /// `mainFrameURL`: the blocking lists where Content Blocking is off (the private session's
    /// choice in a private tab), the cookie lists where `cookieBannersOff`. Call it before a web
    /// view's first real navigation and for every main-frame navigation (in `decidePolicyFor
    /// navigationAction`, before allowing it). Cheap and idempotent: it only adds or removes what
    /// changed.
    ///
    /// `controller` must belong to a single web view. See the type's documentation.
    public func apply(
        to controller: WKUserContentController, forMainFrameURL mainFrameURL: URL?, isPrivate: Bool,
        cookieBannersOff: Bool
    ) {
        let state = controllers.object(forKey: controller) ?? {
            let state = ControllerState()
            controllers.setObject(state, forKey: controller)
            return state
        }()
        state.mainFrameURL = mainFrameURL
        state.isPrivate = isPrivate
        state.cookieBannersOff = cookieBannersOff
        sync(controller, state)
    }

    /// A page with Cookie Banner Blocking on (`UserContentRules`); a regular tab's by default.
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
            Self.attaches(
                list.identifier.flatMap({ listKinds[$0] }) ?? .blocking, blocking: blocking, pageOpened: opened,
                cookieBannersOff: state.cookieBannersOff)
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

    /// For the Privacy Report: a token while exactly the bundled blocking lists of this version
    /// are attached to `controller` (all compiled, none off for the page's site, no older version
    /// standing in), nil otherwise. It changes whenever what is attached changes, so a page whose
    /// token at commit still holds when its failed loads arrive was blocked by these lists for
    /// its whole life (`TrackerIndex` describes exactly them).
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

    /// Whether a list of `kind` belongs on a page: blocking on or off for its site, the user chose
    /// Open Anyway there, Cookie Banner Blocking off there.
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

    /// True when the user chose Open Anyway on this URL's site (a subdomain of a chosen site
    /// too; `SiteKey`): the pages list stays off there. In a private tab, the private session's
    /// choices over the regular ones.
    public func isPageOpenedAnyway(_ url: URL?, isPrivate: Bool = false) -> Bool {
        let sites = isPrivate && privateOpened.isActive ? privateOpened.sites : openedSites
        return SiteKey.host(url?.host(), isIn: sites)
    }

    /// Open Anyway on a page the pages list blocked (WebKit error 104): the pages list stays off
    /// on the site of `host` from now on, and every other list stays on, so its ads and trackers
    /// are still blocked. Takes effect at once; load the page again to see it. From a private tab
    /// the choice holds for the private session only, never saved.
    public func openPageAnyway(host: String, isPrivate: Bool = false) {
        setPageOpened(true, host: host, isPrivate: isPrivate)
    }

    /// Forgets Open Anyway for the site of `host` (Site Settings): the pages list blocks there
    /// again. Removes an entry for a parent domain that covered `host` too.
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

    /// False when the user turned blocking off for this URL's site (in a private tab: the
    /// private session's choice, else the regular one).
    public func isBlockingEnabled(for url: URL?, isPrivate: Bool = false) -> Bool {
        let sites = isPrivate && privateAllowed.isActive ? privateAllowed.sites : allowedSites
        return !SiteKey.host(url?.host(), isIn: sites)
    }

    /// Turns blocking on or off for the site of `host` ("Content Blocking" in the page menu).
    /// Takes effect at once for every managed controller; reload the page to see it. Turning it
    /// back on also removes an entry for a parent domain that covered `host`.
    ///
    /// From a private tab (`isPrivate`) the choice holds for the private session only: it is
    /// never saved, and it goes with `endPrivateSession()`.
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

    /// Clear History and Data: every site gets blocking and the cookie lists back, the private
    /// session's too, on the pages already open as well. The
    /// empty list is saved after any save already running, so no earlier save lands over it.
    public func removeAllSiteChoices() {
        allowedSites = []
        privateAllowed.removeAll()
        openedSites = []
        privateOpened.removeAll()
        // The clear is the whole answer: empty sets are saved now, read or not, and a read still
        // to come is not taken over them (each set counts as loaded from here).
        editsBeforeLoad = []
        openedEditsBeforeLoad = []
        allowListLoaded = true
        openedLoaded = true
        persistOpenedSites()
        persistAllowList()
        // Cookie Banner Blocking is back on every site too (its choices went with the clear): the
        // cookie lists return to pages that had them left out, as the blocking lists do.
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

    /// Waits until every allow-list change so far is saved. For tests and app suspension. Loads
    /// the stored allow-list first if `prepare()` has not, so edits made before it are saved too.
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

    /// The stored allow-list, with the edits made meanwhile on top. A failed read throws before
    /// anything is taken, and nothing is saved over the stored list until it is in.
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
