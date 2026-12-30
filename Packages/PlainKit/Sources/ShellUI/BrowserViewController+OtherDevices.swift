#if canImport(UIKit)
import BrowserCore
import PerfSignposts
import Storage
import UIKit

// MARK: - Tabs on your other devices (iCloud sync)

extension BrowserViewController {
    /// The open tabs each of the user's other devices sent through iCloud (docs/decisions.md, "iCloud sync"). Only
    /// the window's profile's tabs, never in private mode. Read off the main thread as the menu opens.
    func otherDevicesMenuElement(profile: ProfileID? = nil) -> UIMenuElement {
        UIDeferredMenuElement.uncached { [weak self] completion in
            guard let self, profile != nil || !showsPrivateMode else { return completion([]) }
            let profile = profile ?? session.tabs.activeProfile
            let profileData = session.profileData
            Task { [weak self] in
                let devices = await (try? profileData.database(for: Profile.defaultID)?.otherDevices(profile: profile)) ?? []
                completion(self?.otherDevicesMenu(devices) ?? [])
            }
        }
    }

    func galleryOtherDevicesMenu(profile: ProfileID) -> UIMenuElement {
        otherDevicesMenuElement(profile: profile)
    }

    func galleryHasOtherDevices(profile: ProfileID) -> Bool {
        tabsUI.otherDevicesProfiles.contains(profile)
    }

    /// So the switcher's More knows before it opens that On Other Devices has something: a menu button with an item
    /// always shows.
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

    func openTabFromOtherDevice(_ url: URL, cause: PaneCause) {
        Signposts.signposter.emitEvent(Signposts.syncOpenRemoteTab)
        openInThisWindow(url, isPrivate: false, cause: cause)
    }

    /// Said once per launch: the one sync state that needs the user.
    public func showICloudFull() {
        showToastWhenFree(isFailure: true) { [weak self] in
            self?.tabsUI.toast.show(
                String(localized: "iCloud is full, so Plain can't sync. Free up space in Settings."), haptic: .failed,
                duration: FixedChoices.toastInstructionDuration
            )
        }
    }

    /// Its tabs and data go too. No haptic: the user did nothing here.
    public func deleteProfileFromOtherDevice(_ id: ProfileID) {
        guard session.tabs.store.profiles.contains(where: { $0.id == id }) else { return }
        deleteProfile(id, silently: true)
    }

    public func shows(profile: ProfileID) -> Bool {
        currentTab.map { !$0.isPrivate && $0.profileID == profile } ?? false
    }
}
#endif
