#if canImport(UIKit)
import BrowserCore
import Storage
import UIKit
import WebKit

/// The website data store every regular tab shares: the default one, or in an isolated test run
/// (`TestIsolation`) a separate store, so tests never touch the user's cookies, logins or site
/// storage. Clearing browsing data clears this store, never `.default()` directly.
///
/// The test store is persistent, not `.nonPersistent()`: WebKit keeps no session state for an
/// ephemeral store, so tabs would restore differently from the real app. It lasts across relaunches
/// until `-PlainResetStore`; an in-memory run gets a new store each launch.
public enum AppWebsiteData {
    public static let store: WKWebsiteDataStore = {
        guard let id = isolatedBase else { return .default() }
        let store = WKWebsiteDataStore(forIdentifier: id)
        DemoProxy.apply(to: store)
        return store
    }()

    /// Nil when not isolated. Reading it also starts removing older runs' stores.
    private static let isolatedBase: UUID? = {
        guard TestIsolation.isActive else { return nil }
        let ledger = IsolatedStores()
        let id = ledger.storeForThisLaunch()
        Task(priority: .background) { await ledger.prune(keeping: id) }
        return id
    }()

    /// Each profile has one store object per launch.
    @MainActor private static var profileStores: [ProfileID: WKWebsiteDataStore] = [:]

    /// Made the first time a pool uses the store, which starts the keeper's launch check.
    @MainActor private static var keepers: [ObjectIdentifier: SessionCookieKeeper] = [:]

    /// For Personal's and each profile's store only: never a private or hidden page's, and none
    /// outside the app (package tests make their own).
    @MainActor
    public static func sessionCookies(for store: WKWebsiteDataStore) -> SessionCookieKeeper? {
        guard BackgroundWork.isInApp, store.isPersistent else { return nil }
        if let keeper = keepers[ObjectIdentifier(store)] { return keeper }
        let name: String
        if store === Self.store {
            name = "default"
        } else if let id = profileStores.first(where: { $0.value === store })?.key {
            name = identifier(forProfile: id).uuidString
        } else {
            return nil
        }
        let keeper = SessionCookieKeeper(store: store, vault: SessionCookieVault(fileURL: sessionCookiesFile(name)))
        keepers[ObjectIdentifier(store)] = keeper
        return keeper
    }

    /// Application Support/Plain/SessionCookies, beside the database, or the isolated run's own
    /// folder.
    private static func sessionCookiesFile(_ name: String) -> URL {
        let folder = TestIsolation.folder(EngineChoices.sessionCookiesFolderName)
            ?? URL.applicationSupportDirectory.appending(path: "Plain/" + EngineChoices.sessionCookiesFolderName, directoryHint: .isDirectory)
        return folder.appending(path: name + ".cookies", directoryHint: .notDirectory)
    }

    /// The saved cookies of `profile`'s store go while `clear` removes the store's own data:
    /// nothing is saved or put back in between (`SessionCookieKeeper.forget`).
    @MainActor
    private static func forgetSessionCookies(
        ofProfile profile: ProfileID, permanently: Bool = false, while clear: () async -> Void = {}
    ) async {
        let store = profile == Profile.defaultID ? Self.store : profileStores[profile]
        if let store, let keeper = keepers[ObjectIdentifier(store)] {
            await keeper.forget(permanently: permanently, while: clear)
        } else {
            let name = profile == Profile.defaultID ? "default" : identifier(forProfile: profile).uuidString
            let vault = SessionCookieVault(fileURL: sessionCookiesFile(name))
            await vault.remove()
            await clear()
        }
    }

    /// Personal's is `store`; every other profile has a store of its own, normally named by the
    /// profile's id, so its cookies, logins, caches and site storage never meet another profile's.
    /// An isolated run maps each profile to a fresh identifier, so a test's profiles never reach a
    /// real profile's store.
    @MainActor
    public static func store(forProfile id: ProfileID) -> WKWebsiteDataStore {
        if id == Profile.defaultID { return store }
        if let made = profileStores[id] { return made }
        let made = WKWebsiteDataStore(forIdentifier: identifier(forProfile: id))
        profileStores[id] = made
        return made
    }

    private static func identifier(forProfile id: ProfileID) -> UUID {
        guard let base = isolatedBase else { return id }
        return IsolatedStores().profileStore(for: id, base: base)
    }

    /// Call it once no web view uses the store. WebKit refuses while a web view is still letting go
    /// of it, so it is tried again a moment later, and a store it still can't remove waits for the
    /// next launch (`removeLeftoverProfileData(keeping:)`).
    @MainActor
    public static func removeProfileData(_ id: ProfileID) async {
        guard id != Profile.defaultID else { return }
        await forgetSessionCookies(ofProfile: id, permanently: true)
        if let store = profileStores[id] { keepers[ObjectIdentifier(store)] = nil }
        profileStores[id] = nil
        let store = identifier(forProfile: id)
        PendingRemovals.add(store)
        for attempt in 0 ..< 3 {
            if attempt > 0 { try? await Task.sleep(for: .seconds(2)) }
            if await remove(store) { return }
        }
    }

    /// Finishes the store removals an earlier launch could not, never for a profile in `profiles`:
    /// a deletion that never reached the disk left its profile in place, and its store with it. Run
    /// after launch settles.
    @MainActor
    public static func removeLeftoverProfileData(keeping profiles: [ProfileID]) async {
        let live = Set(profiles.filter { $0 != Profile.defaultID }.map(identifier(forProfile:)))
        for store in PendingRemovals.all {
            if live.contains(store) {
                PendingRemovals.remove(store)
            } else {
                _ = await remove(store)
            }
        }
    }

    /// True when the store is gone (or never existed); it then leaves the list.
    @MainActor
    private static func remove(_ store: UUID) async -> Bool {
        do {
            try await WKWebsiteDataStore.remove(forIdentifier: store)
        } catch {
            guard !(await WKWebsiteDataStore.allDataStoreIdentifiers).contains(store) else { return false }
        }
        PendingRemovals.remove(store)
        IsolatedStores.forgetProfileStore(store)
        return true
    }

    /// Clear History and Data: Personal and each of `profiles`. An isolated run clears its own
    /// stores only.
    @MainActor
    public static func removeAllData(profiles: [ProfileID]) async {
        let types = WKWebsiteDataStore.allWebsiteDataTypes()
        for profile in Set(profiles + [Profile.defaultID]) {
            let store = store(forProfile: profile)
            await forgetSessionCookies(ofProfile: profile) {
                await store.removeData(ofTypes: types, modifiedSince: .distantPast)
            }
        }
    }
}

/// Stores of deleted profiles that WebKit has not removed yet, in the app's defaults.
private enum PendingRemovals {
    private static let key = "plain.profileStoresToRemove"

    static var all: [UUID] {
        (TestIsolation.defaults.stringArray(forKey: key) ?? []).compactMap(UUID.init(uuidString:))
    }

    static func add(_ id: UUID) {
        let ids = all.map(\.uuidString)
        guard !ids.contains(id.uuidString) else { return }
        TestIsolation.defaults.set(ids + [id.uuidString], forKey: key)
    }

    static func remove(_ id: UUID) {
        TestIsolation.defaults.set(all.filter { $0 != id }.map(\.uuidString), forKey: key)
    }
}

/// The record of the stores isolated runs made, in a defaults suite of its own that no isolated run
/// empties.
private struct IsolatedStores {
    private static let suiteName = "plain.isolated-tests.website-data"
    private static let madeKey = "made"
    private static let testStoreKey = "testStore"
    /// "<run's store>|<profile>" to the store's identifier: kept while that run's store is kept,
    /// removed with it.
    private static let profileStoresKey = "profileStores"

    private var defaults: UserDefaults {
        guard let suite = UserDefaults(suiteName: Self.suiteName) else {
            fatalError("isolated test run without its defaults suite \(Self.suiteName)")
        }
        return suite
    }

    private var made: [String] { defaults.stringArray(forKey: Self.madeKey) ?? [] }

    private var profileStores: [String: String] {
        defaults.dictionary(forKey: Self.profileStoresKey) as? [String: String] ?? [:]
    }

    /// Made and recorded on first use. `base`: the run's own store.
    func profileStore(for profile: UUID, base: UUID) -> UUID {
        let key = "\(base.uuidString)|\(profile.uuidString)"
        var stores = profileStores
        if let saved = stores[key].flatMap(UUID.init(uuidString:)) { return saved }
        let id = UUID()
        stores[key] = id.uuidString
        defaults.set(stores, forKey: Self.profileStoresKey)
        return id
    }

    static func forgetProfileStore(_ store: UUID) {
        guard TestIsolation.isActive else { return }
        let ledger = IsolatedStores()
        let stores = ledger.profileStores.filter { $0.value != store.uuidString }
        ledger.defaults.set(stores, forKey: profileStoresKey)
    }

    /// The test store's own until a reset; a new one for an in-memory run or after a reset.
    func storeForThisLaunch() -> UUID {
        if TestIsolation.mode == .testStore, !TestIsolation.resetRequested,
           let saved = defaults.string(forKey: Self.testStoreKey).flatMap(UUID.init(uuidString:)) {
            return saved
        }
        let id = UUID()
        defaults.set(made + [id.uuidString], forKey: Self.madeKey)
        if TestIsolation.mode == .testStore { defaults.set(id.uuidString, forKey: Self.testStoreKey) }
        return id
    }

    /// All but this launch's and the test store's. Only stores this ledger recorded, so nothing
    /// else in the app is ever removed.
    @MainActor
    func prune(keeping current: UUID) async {
        let keep = Set([current.uuidString, defaults.string(forKey: Self.testStoreKey)].compactMap { $0 })
        for value in made where !keep.contains(value) {
            guard let id = UUID(uuidString: value) else { continue }
            do {
                try await WKWebsiteDataStore.remove(forIdentifier: id)
            } catch {
                // Not on disk (never written) or still busy: drop it only when it is gone.
                let existing = await WKWebsiteDataStore.allDataStoreIdentifiers
                if existing.contains(id) { continue }
            }
            defaults.set(made.filter { $0 != value }, forKey: Self.madeKey)
        }
        // Profile stores of runs whose own store is gone go with it.
        for (key, value) in profileStores {
            guard let base = key.split(separator: "|").first, !keep.contains(String(base)),
                  let id = UUID(uuidString: value) else { continue }
            do {
                try await WKWebsiteDataStore.remove(forIdentifier: id)
            } catch {
                if await WKWebsiteDataStore.allDataStoreIdentifiers.contains(id) { continue }
            }
            var stores = profileStores
            stores[key] = nil
            defaults.set(stores, forKey: Self.profileStoresKey)
        }
    }
}

extension UIPasteboard {
    /// The general pasteboard, or in an isolated test run a private one, so tests never replace the
    /// user's clipboard.
    public static var plain: UIPasteboard {
        guard TestIsolation.isActive else { return .general }
        return UIPasteboard(name: UIPasteboard.Name(TestIsolation.pasteboardName), create: true) ?? .withUniqueName()
    }
}
#endif
