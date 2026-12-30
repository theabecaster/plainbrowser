#if canImport(UIKit)
import BrowserCore
import DesignSystem
import PerfSignposts
import TabGalleryUI
import UIKit
import WebEngine

// MARK: - Profiles (docs/decisions.md, "Profiles, no tab groups")
//
// The window's profile is the profile of the tab on screen; the switcher may list another profile's tabs, and
// opening one of them moves the window to it.

extension BrowserViewController {
    func wireProfiles() {
        session.tabs.onProfileChange = { [weak self] profile in self?.profileDidChange(profile) }
        sheets.attachProfiles(session.profileData) { [weak session] in session?.tabs.profiles.map(\.id) ?? [] }
        wirePackages()
    }

    /// History, favorites, typed-input learning and the archive follow. The history database opens off the main thread
    /// the first time.
    private func profileDidChange(_ profile: ProfileID) {
        data.profile = profile
        // The field never shows another profile's pages, not even for a moment.
        focusUI.content = .empty
        focusUI.contentLoaded = false
        sheet.setFavorites([])
        refreshFocusRowsIfShown()
        sheets.useProfile(profile, database: nil)
        updateStartScreenMessage()
        Task { [weak self, session] in
            let database = await session.profileData.database(for: profile)
            guard let self, session.tabs.activeProfile == profile else { return }
            sheets.useProfile(profile, database: database)
            if let database { onProfileDatabaseChange?(database) }
            updateButtons()
            refreshFocusContent()
        }
    }

    /// So a new search never starts in the wrong profile unnoticed.
    func updateStartScreenMessage() {
        let message = startScreenMessage
        if tabsUI.start.message != message { tabsUI.start.message = message }
        updateStartOffer(animated: false)
    }

    /// Nil with Personal alone, and in a private tab, which keeps nothing in any profile.
    var shownProfileName: String? {
        let tabs = session.tabs
        guard tabs.profiles.count > 1, currentTab?.isPrivate != true else { return nil }
        return tabs.store.profile(tabs.activeProfile)?.name
    }

    var startScreenMessage: String {
        startScreenMessage(private: currentTab?.isPrivate == true, profile: session.tabs.activeProfile)
    }

    func startScreenMessage(private isPrivate: Bool, profile: ProfileID) -> String {
        if isPrivate { return String(localized: "Plain keeps no history of private tabs.") }
        let tabs = session.tabs
        guard tabs.profiles.count > 1, let name = tabs.store.profile(profile)?.name else {
            return EmptyTabView.defaultMessage
        }
        return String(localized: "Start with a search or an address in \(name).")
    }

    // MARK: The switcher's menu

    /// Rename and Delete act on the shown profile (never Delete for Personal).
    func galleryProfileMenu() -> [UIMenuElement] {
        guard let galleryTabs = tabsUI.galleryTabs else { return [] }
        let tabs = session.tabs
        let shown = galleryTabs.shownProfile
        let switches = tabs.profiles.map { profile in
            let action = UIAction(title: profile.name, state: profile.id == shown ? .on : .off) { [weak self] _ in
                self?.showProfile(profile.id)
            }
            action.accessibilityIdentifier = "profile.\(profile.name)"
            return action
        }
        var elements: [UIMenuElement] = [UIMenu(options: .displayInline, children: switches)]
        if tabs.store.canAddProfile {
            let add = UIAction(title: String(localized: "New Profile…"), image: UIImage(systemName: "plus")) { [weak self] _ in
                self?.galleryNewProfile()
            }
            add.accessibilityIdentifier = "profile.new"
            elements.append(UIMenu(options: .displayInline, children: [add]))
        }
        guard let profile = tabs.store.profile(shown) else { return elements }
        let rename = UIAction(title: String(localized: "Rename Profile…"), image: UIImage(systemName: "pencil")) { [weak self] _ in
            self?.renameProfile(profile)
        }
        rename.accessibilityIdentifier = "profile.rename"
        elements.append(UIMenu(options: .displayInline, children: [rename]))
        if !profile.isDefault {
            let delete = UIAction(
                title: String(localized: "Delete Profile…"), image: UIImage(systemName: "trash"), attributes: .destructive
            ) { [weak self] _ in
                self?.confirmDeleteProfile(profile)
            }
            delete.accessibilityIdentifier = "profile.delete"
            elements.append(UIMenu(options: .displayInline, children: [delete]))
        }
        return elements
    }

    /// The window keeps its profile until a tab is opened.
    func showProfile(_ profile: ProfileID, tick: Bool = true) {
        guard let galleryTabs = tabsUI.galleryTabs, galleryTabs.shownProfile != profile || galleryTabs.isShowingPrivateTabs
        else { return }
        Signposts.signposter.emitEvent(Signposts.profileShow)
        let order = session.tabs.profiles.map(\.id)
        var step: ProfileStep?
        if !galleryTabs.isShowingPrivateTabs, let from = order.firstIndex(of: galleryTabs.shownProfile),
           let to = order.firstIndex(of: profile) {
            step = ProfileStep(from: galleryTabs.shownProfile, to: profile, isForward: to > from)
        }
        galleryTabs.setShowingProfile(profile)
        if step != nil { dropModeCrossfades() }
        tabsUI.gallery?.showList(tick: tick, turning: step)
    }

    // MARK: New, rename, delete

    func galleryNewProfile() {
        let tabs = session.tabs
        let suggestion = tabs.profiles.count == 1 ? String(localized: "Work") : nil
        askForProfileName(
            title: String(localized: "New Profile"),
            message: String(localized: "A profile has its own tabs, history, favorites and website logins."),
            action: String(localized: "Create"), placeholder: suggestion ?? String(localized: "Name"),
            isTaken: { tabs.store.isProfileNameTaken($0) }
        ) { [weak self] name in
            guard let self, let id = tabs.addProfile(named: name) else { return }
            Signposts.signposter.emitEvent(Signposts.profileCreate)
            Haptic.success.play()
            showProfile(id, tick: false)
            tabsUI.gallery?.reloadTabs(animated: false)
        }
    }

    private func renameProfile(_ profile: Profile) {
        let tabs = session.tabs
        askForProfileName(
            title: String(localized: "Rename Profile"), message: nil, action: String(localized: "Rename"),
            placeholder: String(localized: "Name"), text: profile.name,
            isTaken: { tabs.store.isProfileNameTaken($0, besides: profile.id) }
        ) { [weak self] name in
            guard tabs.renameProfile(profile.id, to: name) else { return }
            Signposts.signposter.emitEvent(Signposts.profileRename)
            self?.tabsUI.gallery?.reloadTabs(animated: false)
            self?.updateStartScreenMessage()
        }
    }

    private func confirmDeleteProfile(_ profile: Profile) {
        let count = session.tabs.entries(private: false, profile: profile.id).count
        let message = count == 0
            ? String(localized: "Its archived tabs, history, favorites, logins and site data go too. This can't be undone.")
            : String(localized: "Its \(count) open tabs, archived tabs, history, favorites, logins and site data go too. This can't be undone.")
        let alert = UIAlertController(
            title: String(localized: "Delete “\(profile.name)”?"),
            message: message,
            preferredStyle: .alert
        )
        alert.addAction(UIAlertAction(title: String(localized: "Cancel"), style: .cancel))
        alert.addAction(UIAlertAction(title: String(localized: "Delete Profile"), style: .destructive) { [weak self] _ in
            self?.deleteProfile(profile.id)
        })
        alert.view.accessibilityIdentifier = "profile.deleteAlert"
        present(alert, animated: true)
    }

    func deleteProfile(_ id: ProfileID, silently: Bool = false) {
        if !silently { Haptic.close.play() }
        // Its web view is about to be released.
        let wasShown = currentTab.map { !$0.isPrivate && $0.profileID == id } ?? false
        if wasShown { clearPage() }
        session.tabs.deleteProfile(id)
        if wasShown {
            if let next = session.tabs.selected {
                show(next)
            } else {
                showFallbackTab(private: false, profile: session.tabs.activeProfile)
            }
        }
        tabsUI.galleryTabs?.setShowingProfile(session.tabs.activeProfile)
        tabsUI.gallery?.showList(tick: false)
        updateStartScreen()
        updateStartScreenMessage()
        finishProfileDeletion(id)
    }

    /// The tab list without the profile is written first, so a crash never brings the profile back without its data.
    /// The website data store is removed only after its web views are gone.
    func finishProfileDeletion(_ id: ProfileID) {
        Task { [data, session] in
            // Not written (the disk refused, or the saved session is unread): the data stays, and the profile comes
            // back with it at the next launch rather than coming back empty.
            guard await session.tabs.isProfileDeletionSaved(id) else { return }
            await data.forgetProfile(id)
            await session.profileData.remove(id)
            await AppWebsiteData.removeProfileData(id)
        }
    }

    /// Profiles deleted while the saved session was unread, once it is in.
    func finishProfileDeletions() {
        for id in session.tabs.app.takeProfileDeletionsToFinish() { finishProfileDeletion(id) }
    }

    /// The main button stays off while the name is empty or another profile's.
    private func askForProfileName(
        title: String, message: String?, action: String, placeholder: String, text: String? = nil,
        isTaken: @escaping (String) -> Bool, done: @escaping (String) -> Void
    ) {
        let alert = UIAlertController(title: title, message: message, preferredStyle: .alert)
        let confirm = UIAlertAction(title: action, style: .default) { [weak alert] _ in
            guard let name = alert?.textFields?.first?.text else { return }
            done(name)
        }
        alert.addTextField { field in
            field.placeholder = placeholder
            field.text = text
            field.autocapitalizationType = .words
            field.returnKeyType = .done
            field.clearButtonMode = .whileEditing
            field.accessibilityIdentifier = "profile.name"
            let check = { [weak field] in
                let name = field?.text ?? ""
                confirm.isEnabled = Profile.cleanName(name) != nil && !isTaken(name)
            }
            field.addAction(UIAction { _ in check() }, for: .editingChanged)
            check()
        }
        alert.addAction(UIAlertAction(title: String(localized: "Cancel"), style: .cancel))
        alert.addAction(confirm)
        alert.preferredAction = confirm
        present(alert, animated: true)
    }
}
#endif
