#if canImport(UIKit)
import BrowserCore
import DesignSystem
import FeatureUI
import Messages
import os
import PerfSignposts
import TabGalleryUI
import UIKit
import WebEngine

/// Plain Team's places in this window (docs/research/team-friend-design.md §6.2, §6.3): what a
/// card shows, and its Open. One stored property on `BrowserViewController`.
@MainActor
final class HelpPlacesUIState {
    /// The open `team.place.open` interval: a card's tap to its mark on screen.
    var interval: OSSignpostIntervalState?
    /// Bumped by every Open: a step of an earlier one that arrives late does nothing.
    var generation = 0
    /// The page sheet's mark, sent once the sheet has settled (`pageSheetDidSettle`).
    var onPageSheetSettled: (() -> Void)?
    /// The SwiftUI screen's mark of the Open in progress (Settings, the Passport): cancelled when
    /// the Open ends any other way, so it never scrolls or pulses later.
    var placeMark: PlaceMarkRequest?
    /// The Passport's waiter for this Open (`PassportHost.whenShown`): cancelled when it ends.
    var passportWaiter: Int?

    /// The window went with an Open still in progress: its interval ends ("closed"), its mark and
    /// waiter with it, so nothing plays later and no interval is left open.
    isolated deinit {
        if let interval { Signposts.signposter.endInterval(Signposts.teamPlaceOpen, interval, "closed") }
        placeMark?.cancel()
        if let passportWaiter { PassportHost.shared.cancelWaiter(passportWaiter) }
    }
    /// The Settings sheet this Open presented: its mark plays only while it is the screen on top.
    weak var settingsSheet: UIViewController?
}

/// How an Open ended, the interval's end message.
private enum PlaceOutcome: String {
    case marked, shown, missing, unavailable, replaced
}

extension BrowserViewController: HelpPlaceOpening {
    // MARK: What the card shows

    public func helpPlaceContext() -> HelpPlaceContext {
        let rules = currentRules()
        var context = HelpPlaceContext(
            signedIn: isSignedInToMessages,
            downloadsListed: !downloadsMenuItems().isEmpty,
            appIconChangeable: AppIcons.isSupported,
            tabLayoutApplies: duo.layout?.tabLayoutAvailable ?? false,
            switcherOpens: galleryListToOpen() != nil
        )
        guard rules.shareAndCopy, let tab = currentTab, let url = pageAddress else { return context }
        context.pageOpen = true
        context.regularPage = siteSettingsMenu(for: tab, url: url, rules: rules) != nil
        context.pageSheetItems = pageSheetPlaces(for: tab, rules: rules)
        return context
    }

    public func helpPlaceValue(_ place: HelpPlace) -> String? {
        switch place {
        case .settingsSearchEngine: return data.searchEngine.name
        case .settingsArchiveTabs: return data.archiveAfter?.title
        case .settingsTabLayout: return duo.layout?.tabLayoutAvailable == true ? data.tabLayout?.title : nil
        case .settingsAppearance: return data.appearance?.title
        case .settingsPageAppearance: return data.pageAppearance.map { ($0 ?? .off).settingsTitle }
        case .settingsAppIcon: return AppIcons.isSupported ? AppIcons.current.title : nil
        case .settingsAutofill: return sheets.autoFillModel?.summary
        case .pageZoom:
            guard let tab = currentTab, pageAddress != nil else { return nil }
            return "\(tab.zoomPercent)%"
        case .pageDesktopSite:
            guard let tab = currentTab, pageAddress != nil else { return nil }
            return tab.contentMode == .desktop ? onWord : offWord
        case .pageContentBlocking:
            guard let tab = currentTab, let url = pageAddress else { return nil }
            return session.isBlockingEnabled(for: url, isPrivate: tab.isPrivate) ? onWord : offWord
        case .pageCookieBanners:
            switch currentRules().cookieBanners {
            case .hidden: return nil
            case .turnOn: return offWord
            default: return onWord
            }
        case .pageAppearance:
            guard let tab = currentTab, pageAddress != nil, let site = tab.siteKey else { return nil }
            return AddressPill.title(tab.pageAppearanceChoices.appearance(for: site))
        default: return nil
        }
    }

    private var onWord: String { String(localized: "On") }
    private var offWord: String { String(localized: "Off") }

    /// Signed in to Messages with a username (the made-up data of Debug runs counts).
    private var isSignedInToMessages: Bool {
        #if DEBUG
        if MessagesEntry.designScenario != nil { return PassportHost.shared.isInstalled }
        #endif
        return MessagesEntry.service?.account.account?.handle != nil
    }

    /// The page sheet's items that show now (docs/state-rules.md §4), as places.
    private func pageSheetPlaces(for tab: Tab, rules: ControlRules) -> Set<HelpPlace> {
        var places: Set<HelpPlace> = [.pageShare]
        if rules.findOnPage { places.insert(.pageFind) }
        if !readerMenuItems(rules.reader).isEmpty { places.insert(.pageReader) }
        if !summarizeMenuItems(rules).isEmpty { places.insert(.pageSummarize) }
        if !translateMenuItems(for: tab, item: rules.translate).isEmpty { places.insert(.pageTranslate) }
        if rules.favorite { places.insert(.pageFavorite) }
        if rules.readLater { places.insert(.pageReadLater) }
        if sendInPlainMenuItem(rules) != nil { places.insert(.pageSend) }
        if siteCommentsMenuItem(for: tab, rules: rules) != nil { places.insert(.pageComments) }
        if listenSheetRow(for: tab, rules: rules) != nil { places.insert(.pageListen) }
        return places
    }

    // MARK: Open

    public func openHelpPlace(_ place: HelpPlace) {
        let state = helpPlacesUI
        if let open = state.interval { Signposts.signposter.endInterval(Signposts.teamPlaceOpen, open, "replaced") }
        state.generation += 1
        state.onPageSheetSettled = nil
        state.placeMark?.cancel()
        state.placeMark = nil
        if let waiter = state.passportWaiter {
            state.passportWaiter = nil
            PassportHost.shared.cancelWaiter(waiter)
        }
        state.interval = Signposts.signposter.beginInterval(Signposts.teamPlaceOpen, "\(place.id, privacy: .public)")
        // Checked again at the tap: the tab may have closed since the card was drawn.
        let availability = place.availability(in: helpPlaceContext())
        guard availability == .available else {
            Haptic.nothingThere.play(in: view)
            return finishPlace(.unavailable, generation: state.generation, detail: "at the tap: \(availability)")
        }
        let generation = state.generation
        switch place.area {
        case .settings: openSettingsPlace(place, generation: generation)
        case .messages: openMessagesPlace(place, generation: generation)
        case .pageSheet, .siteSettings, .pageAppearance, .tabs, .places:
            // A page's place opens on the page: on a phone Messages goes first, with the motion
            // of its own button; beside the page (the side pane) it stays, narrowed if it had the
            // whole width and the place is on the page or its bars (a list's sheet rises over
            // both and leaves the pane as it was). The narrowing plays out before the place
            // opens, so a popover, a menu or an on-screen check reads the page where it settles.
            clearSheetsForPlace(generation) { [weak self] in
                guard let self, self.helpPlacesUI.generation == generation else { return }
                let narrows = self.isMessagesInPane && self.sidePaneUI.takesOver && Self.isOnThePage(place)
                if narrows { self.givePageItsRoom(for: .place, cause: .user) }
                self.hideMessagesSurface(animated: true, cause: .user) { [weak self] in
                    guard let self, self.helpPlacesUI.generation == generation else { return }
                    // Messages could not leave (a post's zoom holds it): nothing opens behind it.
                    guard !self.isMessagesSurfaceOpen else {
                        Haptic.nothingThere.play(in: self.view)
                        return self.finishPlace(.missing, generation: generation, detail: "openHelpPlace #1")
                    }
                    if narrows {
                        self.afterPlaceSettles(generation) { [weak self] in self?.openPagePlace(place, generation: generation) }
                    } else {
                        self.openPagePlace(place, generation: generation)
                    }
                }
            }
        }
    }

    /// A place on the page or its bars (the page sheet, Site Settings, the pill, the tabs button,
    /// the switcher), where the pane makes way; not a sheet that rises over everything.
    private static func isOnThePage(_ place: HelpPlace) -> Bool {
        switch place.area {
        case .pageSheet, .siteSettings, .pageAppearance: true
        case .tabs: place != .tabsArchived
        case .places, .settings, .messages: false
        }
    }

    /// - Parameter detail: why, for UI tests only (Debug builds add it to the outcome probe).
    private func finishPlace(_ outcome: PlaceOutcome, generation: Int, detail: String? = nil) {
        let state = helpPlacesUI
        guard state.generation == generation, let interval = state.interval else { return }
        state.interval = nil
        state.placeMark?.cancel()
        state.placeMark = nil
        if let waiter = state.passportWaiter {
            state.passportWaiter = nil
            PassportHost.shared.cancelWaiter(waiter)
        }
        Signposts.signposter.endInterval(Signposts.teamPlaceOpen, interval, "\(outcome.rawValue, privacy: .public)")
        #if DEBUG
        noteOutcomeForTests(outcome.rawValue, detail: detail)
        #endif
    }

    #if DEBUG
    /// UI tests read how the last Open ended (`helpPlace.outcome`), on the window itself so no
    /// sheet or surface hides it from them; its label says where Messages is (`messages` in the
    /// side pane, `messages-full` taking the whole width, `none`).
    /// `detail` (why it ended so) goes on a second probe, `helpPlace.outcomeDetail`, so a failing
    /// test can say it.
    private func noteOutcomeForTests(_ outcome: String, detail: String? = nil) {
        guard PlaceMark.leavesProbe, let window = view.window else { return }
        func probe(_ id: String) -> UIView {
            window.subviews.first { $0.accessibilityIdentifier == id } ?? {
                let made = UIView(frame: CGRect(x: 0, y: 0, width: 1, height: 1))
                made.isUserInteractionEnabled = false
                made.isAccessibilityElement = true
                made.accessibilityIdentifier = id
                made.alpha = 0.02
                window.addSubview(made)
                return made
            }()
        }
        let ended = probe("helpPlace.outcome")
        ended.accessibilityValue = outcome
        ended.accessibilityLabel = isMessagesInPane ? (sidePaneUI.takesOver ? "messages-full" : "messages") : "none"
        // The hook's steps and when each ended (`waitForTests`), after the reason; then whether
        // the search is still up as the Open ends.
        let steps = Self.helpPlaceTrace.isEmpty ? "" : " | " + Self.helpPlaceTrace.joined(separator: ", ")
        let trace = steps + (isEditingAddress ? " | search up" : "")
        probe("helpPlace.outcomeDetail").accessibilityValue = (detail ?? "-") + trace
    }

    /// The hook's steps for a failing test's message: each wait, met or given up, in seconds
    /// since the hook started.
    static var helpPlaceTrace: [String] = []
    static var helpPlaceTraceStart = ContinuousClock.now
    static func traceHelpPlace(_ step: String) {
        let elapsed = ContinuousClock.now - helpPlaceTraceStart
        helpPlaceTrace.append("\(step) \(String(format: "%.1f", elapsed / .seconds(1)))s")
    }
    #endif

    /// Every sheet over the window closes first, and the place opens once none is left. One
    /// coming up or going away holds `presentedViewController` until its transition ends (a
    /// dismissal asked mid-presentation is dropped by UIKit, a sheet presented mid-dismissal is
    /// refused): the place waits for that end, then looks again. Each close is asked of this
    /// controller, so a sheet and whatever is over it (Share, an alert on the page sheet) go
    /// together. A later Open (`generation` moved on) stops every step here before it dismisses
    /// anything, so a waiter left from an earlier card never closes the newer card's place; one
    /// whose sheets never finished closing (about two seconds of looks) ends `missing` and
    /// presents nothing.
    private func clearSheetsForPlace(_ generation: Int, looks: Int = 0, then open: @escaping () -> Void) {
        guard helpPlacesUI.generation == generation else { return }
        if isEditingAddress { endAddressEditing() }
        guard let sheet = presentedViewController else { return open() }
        guard looks < Self.sheetLooks else { return finishPlace(.missing, generation: generation, detail: "clearSheetsForPlace #1") }
        let again = { [weak self] in self?.clearSheetsForPlace(generation, looks: looks + 1, then: open) }
        if sheet.isBeingDismissed || sheet.isBeingPresented {
            if let transition = sheet.transitionCoordinator {
                transition.animate(alongsideTransition: nil) { _ in again() }
            } else {
                // Between the transition's start and its coordinator: a frame or so later.
                Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(Self.sheetLookMs))
                    again()
                }
            }
            return
        }
        if sheet === pageSheet {
            dismiss(animated: true) { again() }
        } else {
            closeSheet { again() }
        }
    }

    /// How often, and how far apart without a transition to wait on, the sheets are looked at
    /// before an Open gives up: 40 looks of 50 ms, two seconds, longer than any sheet's motion.
    private static let sheetLooks = 40
    private static let sheetLookMs = 50

    // MARK: Settings and the Passport: sheets over the chat

    /// Settings, scrolled to the row, the row pulsing. On a phone it rises over Messages, and
    /// Done comes back to the chat as it was; beside the page it rises over both.
    private func openSettingsPlace(_ place: HelpPlace, generation: Int) {
        let mark = PlaceMarkRequest(target: place.id)
        mark.onMarked = { [weak self] found in self?.finishPlace(found ? .marked : .missing, generation: generation, detail: found ? nil : "the mark found no target") }
        mark.stillWanted = sheetMarkWanted(generation) { [weak self] in self?.helpPlacesUI.settingsSheet }
        helpPlacesUI.placeMark = mark
        helpPlacesUI.settingsSheet = nil
        endPlaceIfNoMark(generation)
        clearSheetsForPlace(generation) { [weak self] in
            guard let self, self.isPlaceOpen(generation) else { return }
            self.showSettings(mark: mark)
            // Bound to the sheet it presented (nothing was up: the sheets were cleared first).
            if self.isPlaceOpen(generation) { self.helpPlacesUI.settingsSheet = self.presentedViewController }
        }
    }

    /// This Open is still the one in progress: same generation, and not ended (by its deadline,
    /// a missing target, a newer Open).
    private func isPlaceOpen(_ generation: Int) -> Bool {
        helpPlacesUI.generation == generation && helpPlacesUI.interval != nil
    }

    /// A SwiftUI sheet's mark may still play: the Open is in progress and its `destination` (the
    /// sheet this Open put up, Settings or the Passport) is the screen on top, with nothing over
    /// it (an alert, another sheet) and nothing in the chain on its way out.
    private func sheetMarkWanted(_ generation: Int, destination: @escaping () -> UIViewController?) -> () -> Bool {
        { [weak self] in
            guard let self, self.isPlaceOpen(generation) else { return false }
            var chain: [PresentedScreen] = []
            var next = self.presentedViewController
            while let screen = next {
                chain.append(PresentedScreen(id: ObjectIdentifier(screen), isLeaving: screen.isBeingDismissed))
                next = screen.presentedViewController
            }
            return Self.isOnTopAndStaying(destination().map(ObjectIdentifier.init), chain: chain)
        }
    }

    /// A presented screen, bottom first, as the mark's check reads it.
    struct PresentedScreen: Equatable {
        var id: ObjectIdentifier
        var isLeaving: Bool
    }

    /// `destination` is the last screen of `chain` and nothing in the chain is leaving.
    static func isOnTopAndStaying(_ destination: ObjectIdentifier?, chain: [PresentedScreen]) -> Bool {
        guard let destination, let top = chain.last, top.id == destination else { return false }
        return !chain.contains(where: \.isLeaving)
    }

    private func openMessagesPlace(_ place: HelpPlace, generation: Int) {
        switch place {
        case .passport, .passportReadReceipts, .passportNotifications, .passportSignOut, .passportDeleteAccount:
            openPassportPlace(place, generation: generation)
        default:
            openMessagesScreenPlace(place, generation: generation)
        }
    }

    /// The Passport over Messages (a sheet over the chat; Done comes back to it), its row pulsing.
    /// Already up on its first screen, it stays and takes the mark; any other sheet (or the
    /// Passport on another of its screens, or with a sheet over it) closes first, so the
    /// Passport never stacks over an unrelated sheet and its mark never goes under one.
    private func openPassportPlace(_ place: HelpPlace, generation: Int) {
        let host = PassportHost.shared
        // Every route has the deadline, started now: a sheet that never comes up, a waiter never
        // called, all end `missing` within it.
        endPlaceIfNoMark(generation)
        let open = { [weak self] in
            guard let self, self.isPlaceOpen(generation) else { return }
            // Over this window, whichever window is in front by now.
            guard let coordinator = host.present(from: self.navigationController ?? self) else {
                return self.finishPlace(.missing, generation: generation, detail: "openPassportPlace #1")
            }
            guard place != .passport else {
                self.helpPlacesUI.passportWaiter = host.whenShown { [weak self] shown in
                    guard let self, self.isPlaceOpen(generation) else { return }
                    // The Passport's own sheet, up in this window and on top.
                    guard shown, let sheet = host.shownSheet, sheet.view.window === self.view.window, self.topPresented === sheet else {
                        return self.finishPlace(.missing, generation: generation, detail: "openPassportPlace #2")
                    }
                    PlaceMark.noteShown(in: sheet.view, place: place.id)
                    UIAccessibility.post(notification: .screenChanged, argument: sheet.view)
                    self.finishPlace(.shown, generation: generation)
                }
                return
            }
            // Delete Account is the footer under Sign Out: the list scrolls to Sign Out's row, top
            // first, and the words under it come into view with it.
            let mark = PlaceMarkRequest(target: place.id, scrollTo: place == .passportDeleteAccount ? HelpPlace.passportSignOut.id : nil)
            mark.onMarked = { [weak self] found in self?.finishPlace(found ? .marked : .missing, generation: generation, detail: found ? nil : "the mark found no target") }
            mark.stillWanted = self.sheetMarkWanted(generation) { host.shownSheet }
            self.helpPlacesUI.placeMark = mark
            coordinator.placeMark = mark
            self.helpPlacesUI.passportWaiter = host.whenShown { [weak self] shown in
                guard let self, self.isPlaceOpen(generation) else { return }
                guard shown else { return self.finishPlace(.missing, generation: generation, detail: "openPassportPlace #3") }
                mark.fire()
            }
        }
        // Up in another window (one Passport for the app): it closes there and opens here, in the
        // window whose card was tapped, so the mark is where the person is.
        if let sheet = host.shownSheet, sheet.view.window !== view.window {
            return host.dismiss { [weak self] in
                guard let self, self.isPlaceOpen(generation) else { return }
                self.clearSheetsForPlace(generation, then: open)
            }
        }
        if host.isShownAtHome { return open() }
        clearSheetsForPlace(generation, then: open)
    }

    /// Messages itself: its list, New Message or Add Friends marked in its header. The chat's own
    /// screen is already up on a phone; beside the page, the pane shows Messages.
    private func openMessagesScreenPlace(_ place: HelpPlace, generation: Int) {
        clearSheetsForPlace(generation) { [weak self] in
            guard let self, self.helpPlacesUI.generation == generation else { return }
            if !self.isMessagesSurfaceOpen, !self.isMessagesInPane { self.showMessages(cause: .user) }
            guard let messages = self.shownMessages else { return self.finishPlace(.missing, generation: generation, detail: "openMessagesScreenPlace #1") }
            messages.showList(animated: true)
            let identifier: String? = switch place {
            case .messagesNew: "messages.new"
            case .messagesAddFriends: "messages.addFriends"
            default: nil
            }
            self.afterPlaceSettles(generation) { [weak self] in
                guard let self else { return }
                // Messages closed meanwhile, or the person went on (a chat, New Message): the Open
                // ends, nothing announced.
                guard self.shownMessages === messages, messages.view.window != nil, messages.isListShownAlone else {
                    return self.finishPlace(.missing, generation: generation, detail: "openMessagesScreenPlace #2")
                }
                guard let identifier else {
                    PlaceMark.noteShown(in: messages.view, place: place.id)
                    UIAccessibility.post(notification: .screenChanged, argument: messages.view)
                    return self.finishPlace(.shown, generation: generation)
                }
                self.mark(identifier, in: messages.view, place: place, generation: generation)
            }
        }
    }

    /// The switcher an Open showed: its gallery and the motion generation that showed it.
    struct GalleryShown {
        weak var gallery: TabGalleryViewController?
        let generation: Int
    }

    /// That switcher is still what shows: the same gallery, no motion since (a tab picked starts
    /// one: the switcher is leaving). `arriving` when its own opening is still playing.
    private func galleryState(_ shown: GalleryShown) -> (stays: Bool, arriving: Bool) {
        guard let gallery = shown.gallery, tabsUI.gallery === gallery, tabsUI.galleryGeneration == shown.generation else {
            return (false, false)
        }
        return (tabsUI.galleryTransition == nil, tabsUI.galleryTransition != nil)
    }

    /// The switcher's places once it has arrived: VoiceOver to it, or its Private side marked
    /// (switched to first). The person left it meanwhile (a tab picked): missing, nothing moves.
    private func arriveInGallery(_ place: HelpPlace, shown: GalleryShown, generation: Int, again: Bool = true) {
        guard isPlaceOpen(generation) else { return }
        let state = galleryState(shown)
        if state.arriving, again {
            return afterPlaceSettles(generation) { [weak self] in
                self?.arriveInGallery(place, shown: shown, generation: generation, again: false)
            }
        }
        guard state.stays, let gallery = shown.gallery else { return finishPlace(.missing, generation: generation, detail: "arriveInGallery #1") }
        if place == .tabsMenu {
            guard let more = Self.findView("galleryMenu", in: gallery.view) as? UIButton, Self.isOnScreen(more) else {
                return finishPlace(.missing, generation: generation, detail: "arriveInGallery #4")
            }
            guard currentRules().menuReopenClosedTab else { return mark(more, place: place, generation: generation) }
            return openMenu(of: more, marking: "gallery.reopenClosedTab", place: place, generation: generation)
        }
        guard place == .tabsPrivate else {
            PlaceMark.noteShown(in: gallery.view, place: place.id)
            UIAccessibility.post(notification: .screenChanged, argument: gallery.view)
            return finishPlace(.shown, generation: generation)
        }
        guard let side = Self.findView("galleryPrivate", in: gallery.view) as? UIControl else {
            return finishPlace(.missing, generation: generation, detail: "arriveInGallery #2")
        }
        // Already on its Private side: the mark at once. Else the switcher's own way there
        // (the segment's slide), then the mark, if the switcher still shows.
        let markSide = { [weak self] in
            guard let self, self.isPlaceOpen(generation) else { return }
            guard self.galleryState(shown).stays, Self.isOnScreen(side) else { return self.finishPlace(.missing, generation: generation, detail: "arriveInGallery #3") }
            self.mark(side, place: place, generation: generation)
        }
        guard tabsUI.galleryTabs?.isShowingPrivateTabs != true else { return markSide() }
        side.sendActions(for: .primaryActionTriggered)
        afterPlaceSettles(generation, markSide)
    }

    /// Messages on screen in this window: the full-screen surface, or the pane's section.
    var shownMessages: MessagesViewController? {
        if isMessagesSurfaceOpen { return messagesUI.surface }
        return isMessagesInPane ? sidePaneUI.controller?.messages : nil
    }

    // MARK: The page's places

    private func openPagePlace(_ place: HelpPlace, generation: Int) {
        guard helpPlacesUI.generation == generation else { return }
        // Checked again once the sheets and Messages have gone: the tab may have closed or left
        // its page meanwhile.
        let availability = place.availability(in: helpPlaceContext())
        guard availability == .available else {
            Haptic.nothingThere.play(in: view)
            // What made it so, for a test that fails here: no page, still loading, or no Share.
            let page = "share \(currentRules().shareAndCopy), tab \(currentTab != nil), address \(pageAddress != nil), loading \(currentTab?.isLoading == true), editing \(isEditingAddress), up \(presentedViewController.map { String(describing: type(of: $0)) } ?? "none")"
            return finishPlace(.unavailable, generation: generation, detail: "at the page: \(availability) (\(page))")
        }
        switch place.area {
        case .pageSheet: openPageSheetPlace(place, generation: generation)
        case .siteSettings: openSiteSettingsPlace(place, generation: generation)
        case .pageAppearance: openPageAppearancePlace(generation: generation)
        case .tabs: openTabsPlace(place, generation: generation)
        case .places: openListPlace(place, generation: generation)
        case .settings, .messages: break
        }
    }

    /// The page sheet with its tile, chip or row pulsing (More itself: the sheet, nothing marked).
    private func openPageSheetPlace(_ place: HelpPlace, generation: Int) {
        let identifiers: [String] = switch place {
        case .pageReader: ["menu.reader"]
        case .pageTranslate: ["menu.translate"]
        case .pageSummarize: ["menu.summarize"]
        case .pageFind: ["menu.find"]
        case .pageShare: ["menu.share"]
        case .pageFavorite: ["menu.favorite"]
        case .pageReadLater: ["menu.readLater"]
        case .pageSend: ["menu.sendInPlain"]
        case .pageComments: ["menu.siteComments"]
        case .pageListen: ["menu.listen", "menu.listenControls"]
        default: []
        }
        withPageSheet(generation) { [weak self] sheet in
            guard let self else { return }
            guard !identifiers.isEmpty else {
                PlaceMark.noteShown(in: sheet.view, place: place.id)
                return self.finishPlace(.shown, generation: generation)
            }
            let found = identifiers.lazy.compactMap { Self.findView($0, in: sheet.view) }.first
            guard let target = found else { return self.finishPlace(.missing, generation: generation, detail: "openPageSheetPlace #1") }
            self.mark(target, place: place, generation: generation)
        }
    }

    /// Site Settings: the page sheet, then its menu open with the item marked. Where the item
    /// isn't in the menu on this page (Pop-ups before a pop-up, a permission never asked), or for
    /// Site Settings itself, the row pulses instead.
    private func openSiteSettingsPlace(_ place: HelpPlace, generation: Int) {
        let item: String? = switch place {
        case .pageContentBlocking: "menu.blocking"
        case .pageCookieBanners: "menu.cookieBanners"
        case .pageZoom: "menu.zoomReset"
        case .pagePopups: "menu.popups"
        case .pageDesktopSite: "menu.desktopSite"
        case .pagePermissions: "menu.permission."
        default: nil
        }
        withPageSheet(generation) { [weak self] sheet in
            guard let self else { return }
            guard let row = Self.findView("menu.siteSettings", in: sheet.view) as? UIButton else {
                return self.finishPlace(.missing, generation: generation, detail: "openSiteSettingsPlace #1")
            }
            guard let item, let identifier = Self.menuItem(item, in: row.menu) else {
                return self.mark(row, place: place, generation: generation)
            }
            self.openMenu(of: row, marking: identifier, place: place, generation: generation)
        }
    }

    /// The page's appearance: the pill's own control and its menu, the current choice marked;
    /// where the pill shows no control (the page as made), Site Settings › Appearance.
    private func openPageAppearancePlace(generation: Int) {
        let place = HelpPlace.pageAppearance
        if let control = Self.findView("pill.pageAppearance", in: pill) as? UIButton, Self.isOnScreen(control),
           let current = Self.menuItem("pageAppearance.", in: control.menu, checked: true) {
            return openMenu(of: control, marking: current, place: place, generation: generation)
        }
        withPageSheet(generation) { [weak self] sheet in
            guard let self else { return }
            guard let row = Self.findView("menu.siteSettings", in: sheet.view) as? UIButton else {
                return self.finishPlace(.missing, generation: generation, detail: "openPageAppearancePlace #1")
            }
            // No Appearance in this page's Site Settings: the row pulses, its menu stays shut.
            guard Self.menuItem("menu.pageAppearance", in: row.menu) != nil else {
                return self.mark(row, place: place, generation: generation)
            }
            self.openMenu(of: row, marking: "menu.pageAppearance", place: place, generation: generation)
        }
    }

    /// The switcher, its Private side (the side pulsing once it shows), Archived Tabs, or the
    /// tabs menu with Reopen Closed Tab marked (the Tabs button's, More's on the phone bar, or the
    /// switcher's More beside the system's vertical bar).
    private func openTabsPlace(_ place: HelpPlace, generation: Int) {
        switch place {
        case .tabsArchived:
            showArchive()
            let destination = presentedViewController
            afterPlaceSettles(generation) { [weak self] in self?.noteShown(place, on: destination, generation: generation) }
        // The closed Duo's bar is the system's, outside Plain's views: its Tabs button can't be opened
        // or marked from here. The switcher's More has Reopen Closed Tab too.
        case .tabsMenu where !usesVerticalBar:
            // The phone bar has no Tabs button: More's hold is the tabs menu there (the grabber
            // stands for Tabs; docs/decisions.md, "The phone bar's grabber").
            let holder: UIButton? = rules.tabsSlotIsGrabber && usesSingleRow
                ? buttonBar.button(.more)
                : Self.findView("tabs", in: view) as? UIButton
            guard let tabs = holder, Self.isOnScreen(tabs) else {
                Haptic.nothingThere.play(in: view)
                return finishPlace(.missing, generation: generation, detail: "openTabsPlace #1")
            }
            // Nothing closed: no Reopen Closed Tab in the menu. The button pulses, the menu stays
            // shut (a menu opened with nothing marked in it would only cover the page).
            guard currentRules().menuReopenClosedTab else { return mark(tabs, place: place, generation: generation) }
            openMenu(of: tabs, marking: "menu.reopenClosedTab", place: place, generation: generation)
        default:
            // `presentGallery` returns its zoom, nil when the switcher fades in (a lone empty
            // tab): whether the switcher shows is what counts.
            if !isShowingGallery { _ = presentGallery(source: "help") }
            guard isShowingGallery else {
                // No tab for the switcher to show: the start screen has Reopen Tab itself.
                if place == .tabsMenu { return mark("start.reopenClosedTab", in: view, place: place, generation: generation) }
                Haptic.nothingThere.play(in: view)
                return finishPlace(.missing, generation: generation, detail: "openTabsPlace #2")
            }
            // The switcher this Open showed, and the motion that showed it.
            let shown = GalleryShown(gallery: tabsUI.gallery, generation: tabsUI.galleryGeneration)
            afterPlaceSettles(generation) { [weak self] in
                self?.arriveInGallery(place, shown: shown, generation: generation)
            }
        }
    }

    /// History, Reading List, Favorites and Downloads, as sheets. History too where it would
    /// open in the side pane: the pane keeps Messages, and the place is where the card said.
    private func openListPlace(_ place: HelpPlace, generation: Int) {
        switch place {
        case .history: showHistory(cause: .user, asSheet: true)
        case .readingList: showReadingList()
        case .favorites: showFavoritesEditor()
        case .downloads: showDownloads()
        default: return
        }
        // The sheet this Open put up (nothing was up: the sheets were cleared first).
        let destination = presentedViewController
        afterPlaceSettles(generation) { [weak self] in self?.noteShown(place, on: destination, generation: generation) }
    }

    // MARK: Pieces

    /// The page sheet, then `body` once it has settled (at once when it is up already).
    private func withPageSheet(_ generation: Int, _ body: @escaping (PageSheetController) -> Void) {
        if let sheet = pageSheet, sheet.view.window != nil, !sheet.isBeingPresented, !sheet.isBeingDismissed { return body(sheet) }
        // From More where it is on screen (the bar's button, the top bar's item), else the pill,
        // as its long press opens it: a popover needs a source in the window.
        let more = Self.findView("more", in: view).flatMap { Self.isOnScreen($0) ? $0 : nil }
        guard let source = more ?? (Self.isOnScreen(pill) ? pill : nil) else { return finishPlace(.missing, generation: generation, detail: "withPageSheet #1") }
        helpPlacesUI.onPageSheetSettled = { [weak self] in
            guard let self, self.helpPlacesUI.generation == generation else { return }
            guard let sheet = self.pageSheet else { return self.finishPlace(.missing, generation: generation, detail: "withPageSheet #2") }
            body(sheet)
        }
        // Still this Open's, Messages not back over the page, and More (or the pill) still there.
        showPageSheet(from: source) { [weak self] in
            guard let self else { return false }
            return self.isPlaceOpen(generation) && !self.isMessagesSurfaceOpen && Self.isOnScreen(source)
        }
        // The sheet reads the page's marks first (off the main thread), so it comes a moment
        // later. One that never came (a sheet still going, the switcher up): the place says so.
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(FixedChoices.helpPlaceSettle * 6 * PlaceMark.debugSlowdown))
            guard let self, self.helpPlacesUI.generation == generation, self.helpPlacesUI.onPageSheetSettled != nil else { return }
            self.helpPlacesUI.onPageSheetSettled = nil
            self.finishPlace(.missing, generation: generation, detail: "withPageSheet #3")
        }
    }

    /// The page sheet is up and at rest (its rise, or the popover's growth): a waiting mark goes.
    func pageSheetDidSettle() {
        let settled = helpPlacesUI.onPageSheetSettled
        helpPlacesUI.onPageSheetSettled = nil
        settled?()
    }

    /// After the screen that opened has come to rest (a sheet's rise, the switcher's zoom, a
    /// navigation's push): `Motion.surfaceArrive`'s length and a frame to spare.
    private func afterPlaceSettles(_ generation: Int, _ body: @escaping () -> Void) {
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(FixedChoices.helpPlaceSettle * PlaceMark.debugSlowdown))
            guard let self, self.helpPlacesUI.generation == generation else { return }
            body()
        }
    }

    private func mark(_ identifier: String, in container: UIView, place: HelpPlace, generation: Int) {
        guard let target = Self.findView(identifier, in: container), Self.isOnScreen(target) else {
            return finishPlace(.missing, generation: generation, detail: "mark #1")
        }
        mark(target, place: place, generation: generation)
    }

    private func mark(_ target: UIView, place: HelpPlace, generation: Int) {
        // A row as wide as its list (its sheet's, its popover's) grows past its card's margins:
        // its tint alone (`PlaceMark.show`).
        let scales = !PlaceMark.isTooWideToGrow(target, fraction: FixedChoices.helpPlaceMarkScalesBelow)
        PlaceMark.show(target, place: place.id, scales: scales, wanted: { [weak self] in
            // Still this Open's, and the target's screen is not on its way out (a sheet whose
            // dismissal has begun keeps its window until the end). Whether it is in view is
            // `PlaceMark.reveal`'s to check, after it scrolls it there.
            (self?.isPlaceOpen(generation) ?? false) && !Self.isLeaving(target)
        }, marked: { [weak self] shown in
            self?.finishPlace(shown ? .marked : .missing, generation: generation)
        })
    }

    /// Brings `control` into view (a row below the page sheet's fold at the large text sizes),
    /// opens its menu, then marks `identifier` in it once the menu is up. A menu that didn't
    /// open, or has no such item, leaves the control itself pulsing.
    private func openMenu(of control: UIControl, marking identifier: String, place: HelpPlace, generation: Int) {
        PlaceMark.reveal(control, wanted: { [weak self] in
            (self?.isPlaceOpen(generation) ?? false) && !Self.isLeaving(control)
        }) { [weak self] shown in
            guard let self, self.helpPlacesUI.generation == generation else { return }
            guard shown, Self.isOnScreen(control) else { return self.finishPlace(.missing, generation: generation, detail: "openMenu #1") }
            let opened = PlaceMark.openMenu(of: control)
            self.afterPlaceSettles(generation) { [weak self] in
                guard let self, self.isPlaceOpen(generation) else { return }
                switch PlaceMark.markMenuItem(identifier, of: control, place: place.id) {
                case .marked:
                    self.finishPlace(.marked, generation: generation)
                case .notShown where opened:
                    // Opened, then closed by the person before it settled: they moved on, and
                    // nothing pulses behind them or takes VoiceOver back.
                    self.finishPlace(.missing, generation: generation, detail: "openMenu #2")
                case .shownWithoutItem, .notShown:
                    // Up without the item to mark, or no menu to open: the control pulses.
                    self.mark(control, place: place, generation: generation)
                }
            }
        }
    }

    /// The sheet this Open put up, with nothing to mark: VoiceOver goes to it, once it is up
    /// (looked at again a moment later while it still arrives), on top and staying. Gone, covered
    /// or leaving: missing.
    private func noteShown(_ place: HelpPlace, on destination: UIViewController?, generation: Int, again: Bool = true) {
        guard isPlaceOpen(generation) else { return }
        guard let destination, destination.presentingViewController != nil, !destination.isBeingDismissed,
              topPresented === destination else { return finishPlace(.missing, generation: generation, detail: "noteShown #1") }
        if destination.isBeingPresented {
            guard again else { return finishPlace(.missing, generation: generation, detail: "noteShown #2") }
            return afterPlaceSettles(generation) { [weak self, weak destination] in
                self?.noteShown(place, on: destination, generation: generation, again: false)
            }
        }
        PlaceMark.noteShown(in: destination.view, place: place.id)
        UIAccessibility.post(notification: .screenChanged, argument: destination.view)
        finishPlace(.shown, generation: generation)
    }

    private var topPresented: UIViewController? {
        guard var top = presentedViewController else { return nil }
        while let next = top.presentedViewController, !next.isBeingDismissed { top = next }
        return top
    }

    /// The first view with `identifier` that can show: a hidden or faded-out branch (a bar
    /// collapsed after a scroll, the bottom bar where the top bar has the buttons) is skipped.
    static func findView(_ identifier: String, in root: UIView) -> UIView? {
        guard !root.isHidden, root.alpha > 0.01 else { return nil }
        if root.accessibilityIdentifier == identifier { return root }
        for subview in root.subviews {
            if let found = findView(identifier, in: subview) { return found }
        }
        return nil
    }

    /// The view's screen is leaving: a controller it sits in is being dismissed or popped.
    private static func isLeaving(_ view: UIView) -> Bool {
        var next: UIResponder? = view
        while let responder = next {
            if let controller = responder as? UIViewController, controller.isBeingDismissed || controller.isMovingFromParent {
                return true
            }
            next = responder.next
        }
        return false
    }

    /// An Open whose SwiftUI screen never took its mark (the sheet refused, never built its
    /// list, went before it settled) ends `missing` after `helpPlaceGivesUpAfter`, its
    /// request cancelled, so no interval stays open and nothing pulses later.
    private func endPlaceIfNoMark(_ generation: Int) {
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(FixedChoices.helpPlaceGivesUpAfter * PlaceMark.debugSlowdown))
            guard let self, self.helpPlacesUI.generation == generation, self.helpPlacesUI.interval != nil else { return }
            self.finishPlace(.missing, generation: generation, detail: "endPlaceIfNoMark #1")
        }
    }

    /// In a window, with a size, shown by itself and by every view it sits in, and inside the
    /// window's bounds.
    static func isOnScreen(_ view: UIView) -> Bool {
        guard let window = view.window, !view.bounds.isEmpty else { return false }
        var next: UIView? = view
        while let shown = next, shown !== window {
            if shown.isHidden || shown.alpha <= 0.01 { return false }
            next = shown.superview
        }
        return window.bounds.intersects(view.convert(view.bounds, to: window))
    }

    /// The first item of `menu` whose identifier is `identifier`, or starts with it when it ends
    /// in a dot (`menu.permission.`); with `checked`, the one that is on.
    private static func menuItem(_ identifier: String, in menu: UIMenu?, checked: Bool = false) -> String? {
        guard let menu else { return nil }
        for element in menu.children {
            if let submenu = element as? UIMenu {
                if let id = submenu.accessibilityIdentifier, matches(id, identifier), !checked { return id }
                if let found = menuItem(identifier, in: submenu, checked: checked) { return found }
            } else if let action = element as? UIAction, let id = action.accessibilityIdentifier, matches(id, identifier),
                      !checked || action.state == .on {
                return id
            }
        }
        return nil
    }

    private static func matches(_ id: String, _ pattern: String) -> Bool {
        pattern.hasSuffix(".") ? id.hasPrefix(pattern) : id == pattern
    }

    // MARK: UI tests

    #if DEBUG
    /// `-PlainHelpPlace <id>` (Debug builds): once launch has settled and the page of `-PlainOpen`
    /// has loaded and been read (a page's places show only after its language and article checks,
    /// which come after the load), Messages opens as a person would read Plain Team there, and,
    /// once it is up and still, the place opens through Messages' own `helpPlaces`, as a card's
    /// Open does. Each mark leaves a probe. Every wait is for a state, never a fixed time; each is
    /// bounded, and a place that never applies (a not-opened test) opens after its bound to end
    /// `unavailable`.
    func startHelpPlaceIfRequested() {
        guard let id = DesignPrototypes.value(after: "-PlainHelpPlace") else { return }
        PlaceMark.leavesProbe = true
        if let speed = Self.debugAnimationSpeed { PlaceMark.debugSlowdown = 1 / Double(speed) }
        if let hold = DesignPrototypes.value(after: "-PlainHelpPlaceHold").flatMap(Double.init) { PlaceMark.debugHold = hold }
        let arguments = ProcessInfo.processInfo.arguments
        Task { [weak self] in
            // From the first step traced (a capture's set-up may come first), so the steps line up.
            if Self.helpPlaceTrace.isEmpty { Self.helpPlaceTraceStart = ContinuousClock.now }
            Self.traceHelpPlace("hook")
            guard let place = HelpPlace(id: id) else { self?.noteOutcomeForTests("unknown id"); return }
            // The page asked for, loaded (at most 30 s: a loaded test Mac's first load can take 20).
            if arguments.contains("-PlainOpen") {
                // Its web view shows it: a tab carries its address from the moment it is asked
                // to load, before its web view starts (the tab then reads as loaded, then as
                // empty, then as loading), so the address alone says nothing.
                await self?.waitForTests(seconds: 30, step: "page") { controller in
                    guard let tab = controller.currentTab, !tab.isLoading, controller.pageAddress != nil,
                          let page = controller.session.pool.webView(for: tab), !page.isLoading else { return false }
                    return page.url?.scheme?.hasPrefix("http") == true
                }
            }
            // `-PlainSeedSitePermissions`: the seeded answers reach the page's site from the
            // database after launch; Site Settings lists the permission only once they have.
            if arguments.contains("-PlainSeedSitePermissions") {
                await self?.waitForTests(seconds: 15) { browser in
                    browser.currentTab.map { !browser.session.pool.rememberedPermissions(for: $0).isEmpty } ?? false
                }
            }
            // `-PlainHelpPlaceRegularFallback`: a private tab open (`-PlainOpenPrivate`), then back
            // on a lone empty regular tab, so the switcher fades in (no card to zoom into).
            if arguments.contains("-PlainHelpPlaceRegularFallback"), let self {
                await self.waitForTests(seconds: 15) { $0.session.tabs.userTabCount(private: true) > 0 && $0.currentTab?.isLoading == false }
                self.show(self.session.tabs.newFallbackTab(isPrivate: false))
                await self.waitForTests(seconds: 5) { $0.currentTab?.isPrivate == false }
            }
            // `-PlainHelpPlaceClosesTab`: a tab closed first, so Reopen Closed Tab is in the tabs menu.
            if arguments.contains("-PlainHelpPlaceClosesTab"), let self, let tab = self.currentTab {
                self.closeTab(tab, offer: .undoOnly)
                await self.waitForTests(seconds: 5) { $0.currentTab !== tab && $0.currentRules().menuReopenClosedTab }
            }
            // `-PlainHelpPlaceWaitsForPopup`: the page's own pop-up held first, so Site Settings has Pop-ups.
            if arguments.contains("-PlainHelpPlaceWaitsForPopup") {
                await self?.waitForTests(seconds: 10) { controller in
                    guard let tab = controller.currentTab else { return false }
                    return controller.session.pool.heldPopups(in: tab) > 0
                }
            }
            // `-PlainHelpPlaceDarkPage`: Dark picked for the page's site (its pill menu's way), so the
            // pill shows its Page Appearance control.
            if arguments.contains("-PlainHelpPlaceDarkPage"), let self, let tab = self.currentTab {
                self.choosePageAppearance(.dark, for: tab, source: "indicator")
                await self.waitForTests(seconds: 10) { controller in
                    guard let control = Self.findView("pill.pageAppearance", in: controller.pill) else { return false }
                    return Self.isOnScreen(control)
                }
            }
            // The bar at rest: the search sheet still, open or closed (a capture's set-up closes
            // the launch's search; with no page asked for it stays open), no sheet on its way,
            // the pill not moving. The sheet's motion is a `SpringDriver`, not a layer
            // animation, so `isStill` alone can't see it: until the close's last frame the pill
            // is still laid out open.
            await self?.waitForTests(seconds: 10, step: "bar") { controller in
                guard let window = controller.view.window else { return false }
                let sheet = controller.sheetUI
                return !sheet.driver.isRunning && sheet.isLaidOutOpen == controller.isEditingAddress
                    && controller.presentedViewController?.isBeingDismissed != true
                    && Self.isStill(controller.pill, in: window)
            }
            // The page read: the place applies (at most 20 s, for a loaded test Mac: the page's
            // appearance and site reads land after the load; one that never applies goes on as it is).
            await self?.waitForTests(seconds: 20, step: "applies") { place.availability(in: $0.helpPlaceContext()) == .available }
            guard let self else { return }
            self.showMessages(cause: .user)
            // Messages up and still: its arrival played out.
            await self.waitForTests(seconds: 10, step: "messages") { controller in
                guard let messages = controller.shownMessages, messages.helpPlaces != nil, let window = messages.view.window else { return false }
                return Self.isStill(messages.view, in: window)
            }
            guard let messages = self.shownMessages else { return self.noteOutcomeForTests("no messages") }
            // `-PlainHelpPlaceFullWidth`: Messages takes the whole width first (its Full Width
            // button's way), so a wide test sees the page places narrow it and the others keep it.
            if arguments.contains("-PlainHelpPlaceFullWidth") {
                // With no page asked for, the launch's search is still open, and the divider
                // never moves while it is (`sidePaneDividerMayAct`): the search closes first, as
                // a person closes it before giving Messages the whole width. The places themselves
                // close it on their own (`clearSheetsForPlace`): the wide tests without this
                // argument open them with it up.
                if self.isEditingAddress { self.endAddressEditing() }
                await self.waitForTests(seconds: 10, step: "divider") { controller in
                    guard controller.sidePaneDividerMayAct, let window = messages.view.window else { return false }
                    return Self.isStill(messages.view, in: window)
                }
                if !self.sidePaneUI.takesOver { _ = self.toggleSidePaneTakeOver(cause: .user) }
                await self.waitForTests(seconds: 10) { controller in
                    guard controller.sidePaneUI.takesOver, let window = messages.view.window else { return false }
                    return Self.isStill(messages.view, in: window)
                }
                guard self.sidePaneUI.takesOver else {
                    let why = "editing \(self.isEditingAddress), divider \(self.duo.layout?.sidePaneDivider != nil), up \(self.presentedViewController != nil), gallery \(self.isShowingGallery)"
                    return self.noteOutcomeForTests("not full width", detail: why)
                }
            }
            guard let opener = messages.helpPlaces else { return self.noteOutcomeForTests("no opener") }
            // Whether the search was up at the Open: the wide tests beside the search read it.
            Self.traceHelpPlace(self.isEditingAddress ? "open over search" : "open")
            opener.openHelpPlace(place)
        }
    }

    /// Polls `ready` every 50 ms until it holds or `seconds` (slowed with the window) pass.
    private func waitForTests(seconds: Double, step: String? = nil, _ ready: (BrowserViewController) -> Bool) async {
        let deadline = ContinuousClock.now + .seconds(seconds * PlaceMark.debugSlowdown)
        while ContinuousClock.now < deadline, !ready(self) {
            try? await Task.sleep(for: .milliseconds(50))
        }
        if let step { Self.traceHelpPlace(ready(self) ? step : step + " gave up") }
    }

    /// No animation running on `view` or any view it sits in, up to the window.
    private static func isStill(_ view: UIView, in window: UIWindow) -> Bool {
        var next: UIView? = view
        while let shown = next {
            if !(shown.layer.animationKeys() ?? []).isEmpty { return false }
            if shown === window { return true }
            next = shown.superview
        }
        return true
    }
    #endif
}
#endif
