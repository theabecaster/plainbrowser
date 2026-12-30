import BrowserCore
import CloudSync
import FeatureUI
import Foundation
import ShellUI
import Storage

/// What iCloud sync asks of the app (`SyncHost`), done on the main actor where the owners live:
/// `TabStore` has the profile list, the browser deletes a profile, `AppStores` has the databases.
final class AppSyncHost: SyncHost, @unchecked Sendable {
    // Only touched on the main actor (every method hops there first).
    private weak var services: AppServices?
    /// "iCloud is full" is said once per launch.
    private var toldFull = false

    @MainActor init(services: AppServices) {
        self.services = services
    }

    func applyRemoteProfiles(_ profiles: [RemoteProfile]) async -> Bool {
        let expected = await MainActor.run { () -> [ProfileID: String] in
            let ordered = profiles.sorted { $0.position < $1.position }
            services?.stores.tabs.applyRemoteProfiles(ordered.map { Profile(id: $0.id, name: $0.name) })
            return Dictionary(services?.stores.tabs.store.profiles.map { ($0.id, $0.name) } ?? [], uniquingKeysWith: { a, _ in a })
        }
        // Names too: an unwritten rename fails the check.
        return await saved { $0 == expected }
    }

    /// Whether the tab list on disk names the profiles `check` expects: the engine's state, saved after
    /// this, must never be ahead of the disk.
    private func saved(_ check: ([ProfileID: String]) -> Bool) async -> Bool {
        guard let main = await database(for: Profile.defaultID) else { return false }
        await main.tabSession.flush()
        guard let profiles = try? await main.savedProfiles() else { return false }
        return check(profiles)
    }

    @discardableResult
    func deleteRemoteProfile(_ id: ProfileID) async -> Bool {
        await MainActor.run {
            guard let browsers = services?.browsers.allObjects else { return }
            // The window that shows the profile deletes it, so its page gives way first.
            let browser = browsers.first { $0.shows(profile: id) } ?? browsers.first
            browser?.deleteProfileFromOtherDevice(id)
        }
        return await saved { $0[id] == nil }
    }

    func profileIDs() async -> [ProfileID] {
        await MainActor.run { services?.stores.tabs.store.profiles.map(\.id) ?? [] }
    }

    func database(for id: ProfileID) async -> AppDatabase? {
        guard let profileData = await MainActor.run(body: { services?.stores.profileData }) else { return nil }
        return await profileData.database(for: id)
    }

    /// The switcher's More shows for On Other Devices alone, so each window reads them again.
    func otherDevicesChanged() async {
        await MainActor.run {
            for browser in services?.browsers.allObjects ?? [] { browser.refreshOtherDevices() }
        }
    }

    func iCloudFull() async {
        await MainActor.run {
            guard !toldFull else { return }
            toldFull = true
            services?.browsers.allObjects.first?.showICloudFull()
        }
    }

    /// Sync started or stopped: Clear History's wording follows it, and the other devices' tabs, held
    /// back until the account was known, are read again.
    func syncRunning(_ running: Bool) async {
        await MainActor.run {
            CloudSyncStatus.isOn = running
            for browser in services?.browsers.allObjects ?? [] { browser.refreshOtherDevices() }
        }
    }
}
