#if canImport(UIKit)
import BrowserCore
import PerfSignposts
import Storage
import UIKit

// MARK: - Tabs on your other devices (iCloud sync)

extension BrowserViewController {
    /// "On Other Devices": the open tabs each of the user's other devices sent through iCloud,
    /// one submenu per device, in the menus that already list this window's other tabs (the tabs
    /// menu, the switcher's More), as Other Windows is (docs/decisions.md, "iCloud sync"). Only
    /// the window's profile's tabs, never in private mode, and nothing at all while no device has
    /// any: the section earns its place (docs/state-rules.md). Read off the main thread as the
    /// menu opens.
    func otherDevicesMenuElement(profile: ProfileID? = nil) -> UIMenuElement {
        UIDeferredMenuElement.uncached { [weak self] completion in
            // The tabs menu follows the window's mode; the switcher passes the list it shows.
            guard let self, profile != nil || !showsPrivateMode else { return completion([]) }
            let profile = profile ?? session.tabs.activeProfile
            let profileData = session.profileData
            Task { [weak self] in
                let devices = await (try? profileData.database(for: Profile.defaultID)?.otherDevices(profile: profile)) ?? []
                completion(self?.otherDevicesMenu(devices) ?? [])
            }
        }
    }

    /// The switcher's More menu: the section for the list it shows (`GalleryTabs` offers it only
    /// for the window's regular list).
    func galleryOtherDevicesMenu(profile: ProfileID) -> UIMenuElement {
        otherDevicesMenuElement(profile: profile)
    }

    func galleryHasOtherDevices(profile: ProfileID) -> Bool {
        tabsUI.otherDevicesProfiles.contains(profile)
    }

    /// Reads which profiles another device sent open tabs of, off the main thread, so the
    /// switcher's More knows before it opens that On Other Devices has something (a menu button
    /// with an item always shows; docs/state-rules.md). On the switcher's open and when sync
    /// says the devices changed.
    public func refreshOtherDevices() {
        tabsUI.otherDevicesRead += 1
        let request = tabsUI.otherDevicesRead
        let profileData = session.profileData
        Task { [weak self] in
            let profiles = await Self.otherDeviceProfiles(in: profileData.database(for: Profile.defaultID))
            guard let self, tabsUI.otherDevicesRead == request else { return }
            guard profiles != tabsUI.otherDevicesProfiles else { return }
            tabsUI.otherDevicesProfiles = profiles
            tabsUI.gallery?.reloadTabs(animated: false)
        }
    }

    /// The profiles whose tabs another device sent, read, decoded and filtered off the main thread.
    @concurrent
    private nonisolated static func otherDeviceProfiles(in database: AppDatabase?) async -> Set<ProfileID> {
        let devices = (try? await database?.otherDevices()) ?? []
        return Set(openable(devices).flatMap { $0.tabs.map(\.profileID) })
    }

    /// Only pages Plain can open; a device with none is not listed.
    private nonisolated static func openable(_ devices: [OtherDevice]) -> [OtherDevice] {
        devices.compactMap { device -> OtherDevice? in
            var device = device
            device.tabs = device.tabs.filter { ["http", "https"].contains($0.url.scheme?.lowercased()) }
            return device.tabs.isEmpty ? nil : device
        }
    }

    private func otherDevicesMenu(_ devices: [OtherDevice]) -> [UIMenuElement] {
        let menus = Self.openable(devices).enumerated().map { index, device -> UIMenuElement in
            let tabs = device.tabs
            let actions = tabs.map { tab -> UIMenuElement in
                let host = tab.url.host(percentEncoded: false).map { $0.hasPrefix("www.") ? String($0.dropFirst(4)) : $0 }
                let title = tab.title.flatMap { $0.isEmpty ? nil : $0 } ?? host ?? tab.url.absoluteString
                let action = UIAction(title: title, subtitle: host) { [weak self] _ in
                    self?.openTabFromOtherDevice(tab.url, cause: .user)
                }
                action.accessibilityIdentifier = "otherDeviceTab"
                return action
            }
            let menu = UIMenu(
                title: device.name, subtitle: String(localized: "\(tabs.count) tabs"),
                image: UIImage(systemName: Self.symbol(for: device.kind)), children: actions)
            menu.accessibilityIdentifier = "otherDevice.\(index)"
            return menu
        }
        guard !menus.isEmpty else { return [] }
        let section = UIMenu(title: String(localized: "On Other Devices"), options: .displayInline, children: menus)
        section.accessibilityIdentifier = "menu.otherDevices"
        return [section]
    }

    private static func symbol(for kind: OtherDevice.Kind) -> String {
        switch kind {
        case .phone: "iphone"
        case .pad: "ipad"
        case .mac: "laptopcomputer"
        }
    }

    /// A page from another device opens here in a new tab of the window's profile, as a link
    /// from another app does (the new tab's own motion; no haptic of Plain's: the menu's own).
    func openTabFromOtherDevice(_ url: URL, cause: PaneCause) {
        Signposts.signposter.emitEvent(Signposts.syncOpenRemoteTab)
        openInThisWindow(url, isPrivate: false, cause: cause)
    }

    /// iCloud is full, so Plain can't sync: said once per launch, the one sync state that needs
    /// the user (docs/state-rules.md, "iCloud sync").
    public func showICloudFull() {
        showToastWhenFree(isFailure: true) { [weak self] in
            self?.tabsUI.toast.show(
                String(localized: "iCloud is full, so Plain can't sync. Free up space in Settings."), haptic: .failed,
                duration: FixedChoices.toastInstructionDuration
            )
        }
    }

    /// A profile deleted on another device goes here too, with its tabs and data, as Delete
    /// Profile does (without its haptic: the user did nothing here).
    public func deleteProfileFromOtherDevice(_ id: ProfileID) {
        guard session.tabs.store.profiles.contains(where: { $0.id == id }) else { return }
        deleteProfile(id, silently: true)
    }

    /// Whether this window's page is a tab of `profile`.
    public func shows(profile: ProfileID) -> Bool {
        currentTab.map { !$0.isPrivate && $0.profileID == profile } ?? false
    }
}
#endif
