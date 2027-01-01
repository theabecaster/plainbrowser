#if canImport(UIKit)
import BrowserCore
import DesignSystem
import FeatureUI
import PerfSignposts
import TabGalleryUI
import UIKit
import WebEngine

// MARK: - An empty tab's card: its mode's resting start screen

/// Every empty tab of a mode (and profile) shows the same card: the start screen at rest
/// (docs/decisions.md, "Empty-tab cards are drawn at rest"). The live start screen draws it when it
/// shows at rest; otherwise a resting copy, never in the window, draws it off screen. Pictures are
/// keyed by everything they show, so a change of look is a new key.
extension BrowserViewController {
    /// Draws the live start screen as a page's thumbnail is, and files it as its mode's card picture,
    /// so the zoom lands on exactly what moved. Nil when the start screen is not on screen at rest.
    @discardableResult
    func startScreenPicture() -> UIImage? {
        let start = tabsUI.start
        let size = start.bounds.size
        guard !start.isHidden, start.window != nil, size.width > 0, size.height > 0,
              !isEditingAddress, !start.isReceded, !start.isSearchFieldActive, !start.isPaperMoving else { return nil }
        // Leaving for another profile's tab, the window's profile has already changed while this
        // screen still shows the old one.
        let profile = session.tabs.activeProfile
        guard start.message == startScreenMessage(private: start.isPrivate, profile: profile),
              (start.offer != nil) == startShowsOffer(private: start.isPrivate, profile: profile),
              tabsUI.startShortcuts == startShortcuts(private: start.isPrivate, profile: profile),
              tabsUI.startMessagesBadge == MessagesUnreadWatch.unread else { return nil }
        let top = startPictureTop
        let picture = startPictureRenderer(size: size, top: top).image { _ in
            start.drawHierarchy(in: CGRect(x: 0, y: -top, width: size.width, height: size.height), afterScreenUpdates: false)
        }
        let key = startPictureKey(private: start.isPrivate, profile: profile)
        tabsUI.startPictures[key] = picture
        tabsUI.startPictureGenerations[key, default: 0] += 1
        return picture
    }

    /// Its mode's resting start screen, drawn now if this look has none yet. Nil only before the start
    /// screen was ever laid out.
    func startPicture(for id: TabID) -> UIImage? {
        guard let look = startLook(of: id) else { return nil }
        return restingStartPicture(private: look.isPrivate, profile: look.profile)
    }

    /// The same for a card, which can wait for one being drawn off the main thread. Nil when the look
    /// changed in the wait: the change asks again.
    func startPictureOnceDrawn(for id: TabID) async -> UIImage? {
        guard let look = startLook(of: id) else { return nil }
        let key = startLookKey(private: look.isPrivate, profile: look.profile)
        while let work = tabsUI.startPictureWork[key] {
            await work.value
            guard let now = startLook(of: id), startLookKey(private: now.isPrivate, profile: now.profile) == key else { return nil }
        }
        return startPicture(for: id)
    }

    /// Moves with the look and with a fresh live picture of it, so the card reloads only then.
    func startPictureRevision(for id: TabID) -> Int {
        guard let look = startLook(of: id) else { return 0 }
        let key = startPictureKey(private: look.isPrivate, profile: look.profile)
        var hasher = Hasher()
        hasher.combine(key)
        hasher.combine(tabsUI.startPictureGenerations[key, default: 0])
        return hasher.finalize()
    }

    /// A private tab belongs to no profile: its screen follows the window's, as the live one does.
    private func startLook(of id: TabID) -> (isPrivate: Bool, profile: ProfileID)? {
        guard let entry = session.tabs.entry(id) else { return nil }
        return (entry.isPrivate, entry.isPrivate ? session.tabs.activeProfile : entry.profileID)
    }

    func restingStartPicture(private isPrivate: Bool, profile: ProfileID) -> UIImage? {
        let key = startPictureKey(private: isPrivate, profile: profile)
        if let picture = tabsUI.startPictures[key] { return picture }
        let signposter = Signposts.signposter
        let interval = signposter.beginInterval(Signposts.startPictureDraw, id: signposter.makeSignpostID(), "\(isPrivate ? "private" : "regular", privacy: .public)")
        defer { signposter.endInterval(Signposts.startPictureDraw, interval) }
        guard let picture = drawRestingStartScreen(private: isPrivate, profile: profile) else { return nil }
        tabsUI.startPictures[key] = picture
        return picture
    }

    /// Draws every card picture the open tabs need, and drops the ones no tab needs. At idle, so the
    /// switcher's open and a card's tap never draw.
    func prewarmStartPictures() {
        let looks = neededStartLooks()
        let keys = Set(looks.map { startPictureKey(private: $0.isPrivate, profile: $0.profile) })
        tabsUI.startPictures = tabsUI.startPictures.filter { keys.contains($0.key) }
        tabsUI.startPictureGenerations = tabsUI.startPictureGenerations.filter { keys.contains($0.key) }
        for look in looks { drawStartPictureAside(private: look.isPrivate, profile: look.profile) }
    }

    private func neededStartLooks() -> [(isPrivate: Bool, profile: ProfileID)] {
        let tabs = session.tabs
        var looks: [(isPrivate: Bool, profile: ProfileID)] = []
        func add(_ id: TabID) {
            guard let look = startLook(of: id), !looks.contains(where: { $0 == look }) else { return }
            looks.append(look)
        }
        // Every profile's list: the switcher shows another profile's cards too.
        let regular = tabs.profiles.flatMap { tabs.entries(private: false, profile: $0.id) }
        for entry in regular + tabs.entries(private: true) where tabs.isEmpty(entry.id) { add(entry.id) }
        return looks
    }

    /// Draws a look's card picture with only its layout on the main thread (about 10 ms): UIKit's
    /// renderer notes down what is drawn and works out the pixels (70 ms) on its own thread.
    private func drawStartPictureAside(private isPrivate: Bool, profile: ProfileID) {
        let look = startLookKey(private: isPrivate, profile: profile)
        let key = startPictureKey(private: isPrivate, profile: profile)
        let size = tabsUI.start.bounds.size, top = startPictureTop
        guard tabsUI.startPictures[key] == nil, tabsUI.startPictureWork[look] == nil, size.width > 0, size.height > top else { return }
        let renderer = startPictureRenderer(size: size, top: top)
        tabsUI.startPictureWork[look] = Task { [weak self] in
            let picture = await StartPictureDrawing.image(renderer) { context in
                // Changed since it was asked for: the change asks for its own.
                guard let self, key == self.startPictureKey(private: isPrivate, profile: profile) else { return false }
                let signposter = Signposts.signposter
                let interval = signposter.beginInterval(Signposts.startPictureDraw, id: signposter.makeSignpostID(), "aside")
                defer { signposter.endInterval(Signposts.startPictureDraw, interval) }
                return self.drawRestingStartScreen(private: isPrivate, profile: profile, top: top, in: context)
            }
            guard let self else { return }
            self.tabsUI.startPictureWork[look] = nil
            // Only the paper's tile came meanwhile: nothing else asks for the finished picture.
            if key != self.startPictureKey(private: isPrivate, profile: profile),
               look == self.startLookKey(private: isPrivate, profile: profile),
               self.neededStartLooks().contains(where: { $0 == (isPrivate, profile) }) {
                return self.drawStartPictureAside(private: isPrivate, profile: profile)
            }
            // One drawn meanwhile (the live start screen's, or one that could not wait) stays.
            guard let picture, self.tabsUI.startPictures[key] == nil,
                  self.neededStartLooks().contains(where: { self.startPictureKey(private: $0.isPrivate, profile: $0.profile) == key })
            else { return }
            self.tabsUI.startPictures[key] = picture
            if let spare = self.tabsUI.spareGallery { spare.reloadTabs(animated: false) }
            self.tabsUI.gallery?.reloadTabs(animated: false)
        }
    }

    /// After a change the cards show, the start pictures are drawn again at idle, and the page on
    /// screen takes a fresh thumbnail.
    func observeStartLook() {
        let traits: [UITrait] = [
            UITraitUserInterfaceStyle.self, UITraitPreferredContentSizeCategory.self,
            UITraitAccessibilityContrast.self, UITraitLegibilityWeight.self,
        ]
        registerForTraitChanges(traits) { (controller: BrowserViewController, _) in
            controller.scheduleStartLookRefresh(page: true)
        }
        // Reduce Transparency flattens the paper: a setting, not a trait.
        NotificationCenter.default.addObserver(
            forName: UIAccessibility.reduceTransparencyStatusDidChangeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.scheduleStartLookRefresh() }
        }
        observeImprints()
    }

    /// Something a start picture shows may have changed: drawn again at idle when its look did.
    /// `page`: the page on screen's thumbnail too.
    func scheduleStartLookRefresh(page: Bool = false) {
        tabsUI.refreshesPageThumbnail = tabsUI.refreshesPageThumbnail || page
        guard tabsUI.isLaunchDone, !tabsUI.isStartPrewarmScheduled else { return }
        tabsUI.isStartPrewarmScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + FixedChoices.startPictureIdleDelay) { [weak self] in
            RunLoop.main.perform(inModes: [.default]) { [weak self] in
                MainActor.assumeIsolated { self?.refreshStartLook() }
            }
        }
    }

    /// Called on every layout pass: one comparison.
    func startGeometryMayHaveChanged() {
        let start = tabsUI.start
        let geometry = [start.bounds.width, start.bounds.height, start.safeAreaInsets.top, start.safeAreaInsets.left,
                        start.safeAreaInsets.bottom, start.safeAreaInsets.right,
                        start.chromeInsets.top, start.chromeInsets.bottom]
        guard geometry != tabsUI.startGeometry else { return }
        tabsUI.startGeometry = geometry
        scheduleStartLookRefresh()
    }

    func refreshStartLook() {
        tabsUI.isStartPrewarmScheduled = false
        // The launch's keyboard first (`letImprintsIn`).
        guard !launchUI.imprintsWait else { return launchUI.imprintsAsked = true }
        if tabsUI.galleryTransition != nil || tabsUI.swipe.isActive {
            scheduleStartLookRefresh()
            return
        }
        prewarmStartPictures()
        prepareImprints()
        InkFillView.warm()
        if tabsUI.refreshesPageThumbnail {
            tabsUI.refreshesPageThumbnail = false
            if !isShowingGallery, let tab = currentTab, !session.tabs.isEmpty(tab.id) { session.pool.captureThumbnail(of: tab) }
        }
    }

    // MARK: Drawing

    /// The look, and whether the paper's tile was still being made (`Paper.awaitsTile`): a picture drawn
    /// flat until then is not the finished one, so the next use after the tile draws anew.
    func startPictureKey(private isPrivate: Bool, profile: ProfileID) -> String {
        let look = startLookKey(private: isPrivate, profile: profile)
        let traits = isPrivate ? view.traitCollection.modifyingTraits { $0.userInterfaceStyle = .dark } : view.traitCollection
        return "\(look)|\(Paper.awaitsTile(for: traits, private: isPrivate))"
    }

    /// Everything a start screen shows at rest.
    func startLookKey(private isPrivate: Bool, profile: ProfileID) -> String {
        let start = tabsUI.start
        let traits = view.traitCollection
        let size = start.bounds.size, insets = start.safeAreaInsets, chrome = start.chromeInsets
        let style = isPrivate ? "night" : "\(traits.userInterfaceStyle.rawValue)"
        var shortcuts = startShortcuts(private: isPrivate, profile: profile).map { "\($0)" }.joined(separator: ",")
        if let badge = MessagesUnreadWatch.unread.badge, offersMessages { shortcuts += " \(badge)" }
        return [
            style, traits.preferredContentSizeCategory.rawValue, "\(traits.accessibilityContrast.rawValue)",
            "\(traits.legibilityWeight.rawValue)", "\(traits.displayScale)", "\(UIAccessibility.isReduceTransparencyEnabled)",
            "\(Int(size.width))x\(Int(size.height))",
            "\(Int(insets.top)) \(Int(insets.left)) \(Int(insets.bottom)) \(Int(insets.right)) \(Int(startPictureTop))",
            "\(Int(chrome.top)) \(Int(chrome.bottom))",
            startScreenMessage(private: isPrivate, profile: profile),
            startShowsOffer(private: isPrivate, profile: profile) ? "offer" : "", shortcuts,
        ].joined(separator: "|")
    }

    private func startShortcuts(private isPrivate: Bool, profile: ProfileID) -> [StartShortcut] {
        let tabs = session.tabs
        var state = ChromeState()
        state.hasTab = true
        state.isPrivate = isPrivate
        state.hasClosed = tabs.store.lastClosedBatch(in: profile) != nil
        state.hasArchived = tabs.hasArchivedTabs(in: profile)
        state.offersImport = profile == tabs.activeProfile && offersImport
        state.offersMessages = offersMessages
        return ControlRules(state).startShortcuts
    }

    private var startPictureTop: CGFloat {
        let height = tabsUI.start.bounds.height
        return min(max(0, currentTab.map { session.pool.obscuredTop(for: $0) } ?? 0), height / 2)
    }

    private func startPictureRenderer(size: CGSize, top: CGFloat) -> UIGraphicsImageRenderer {
        let format = UIGraphicsImageRendererFormat.preferred()
        format.opaque = true
        format.scale = min(format.scale, CGFloat(FixedChoices.thumbnailWidth) * EngineChoices.thumbnailPixelsPerPoint / size.width)
        return UIGraphicsImageRenderer(size: CGSize(width: size.width, height: size.height - top), format: format)
    }

    /// Drawn with Core Animation's own renderer: no window, no screen update to wait for.
    private func drawRestingStartScreen(private isPrivate: Bool, profile: ProfileID) -> UIImage? {
        let size = tabsUI.start.bounds.size, top = startPictureTop
        guard size.width > 0, size.height > 0 else { return nil }
        var isDrawn = false
        let picture = startPictureRenderer(size: size, top: top).image { context in
            isDrawn = drawRestingStartScreen(private: isPrivate, profile: profile, top: top, in: context.cgContext)
        }
        return isDrawn ? picture : nil
    }

    private func drawRestingStartScreen(private isPrivate: Bool, profile: ProfileID, top: CGFloat, in context: CGContext) -> Bool {
        guard let copy = restingStartCopy(private: isPrivate, profile: profile) else { return false }
        context.translateBy(x: 0, y: -top)
        copy.layer.render(in: context)
        return true
    }

    func restingStartCopy(private isPrivate: Bool, profile: ProfileID) -> EmptyTabView? {
        let live = tabsUI.start
        let size = live.bounds.size
        guard live.superview != nil, size.width > 0, size.height > 0 else { return nil }
        let message = startScreenMessage(private: isPrivate, profile: profile)
        let shortcuts = startShortcuts(private: isPrivate, profile: profile).map(startShortcutItem)
        let offer = startShowsOffer(private: isPrivate, profile: profile) ? startOffer() : nil
        return Self.restingStartCopy(private: isPrivate, traits: view.traitCollection, size: size) { copy in
            copy.restingInsets = live.safeAreaInsets
            copy.chromeInsets = live.chromeInsets
            copy.bottomReserve = live.bottomReserve
            copy.buttonTitle = live.buttonTitle
            copy.message = message
            copy.setShortcuts(shortcuts)
            copy.setOffer(offer, animated: false)
        }
    }

    /// A fresh copy per draw, its `traits` applied before it resolves a color (a view outside the
    /// window gets none): a reused copy keeps an old appearance.
    static func restingStartCopy(
        private isPrivate: Bool, traits: UITraitCollection, size: CGSize, configure: (EmptyTabView) -> Void
    ) -> EmptyTabView {
        let host = UIView(frame: CGRect(origin: .zero, size: size))
        host.traitOverrides.userInterfaceStyle = isPrivate ? .dark : traits.userInterfaceStyle
        host.traitOverrides.preferredContentSizeCategory = traits.preferredContentSizeCategory
        host.traitOverrides.accessibilityContrast = traits.accessibilityContrast
        host.traitOverrides.legibilityWeight = traits.legibilityWeight
        host.traitOverrides.displayScale = traits.displayScale > 0 ? traits.displayScale : 3
        host.traitOverrides.layoutDirection = traits.layoutDirection
        let copy = EmptyTabView(resting: true)
        copy.frame = host.bounds
        host.addSubview(copy)
        copy.setPrivate(isPrivate)
        configure(copy)
        host.updateTraitsIfNeeded()
        copy.updateTraitsIfNeeded()
        copy.setNeedsLayout()
        copy.layoutIfNeeded()
        return copy
    }
}

/// A picture whose views are laid out and noted down on the main thread, and whose pixels are worked
/// out off it.
@MainActor enum StartPictureDrawing {
    private nonisolated struct Handed<Value>: @unchecked Sendable { let value: Value }

    /// `draw` runs on the main thread, in one turn; false means there is nothing to show (nil).
    static func image(_ renderer: UIGraphicsImageRenderer, _ draw: @escaping @MainActor (CGContext) -> Bool) async -> UIImage? {
        let renderer = Handed(value: renderer), draw = Handed(value: draw)
        return await withCheckedContinuation { continuation in
            // A thread of the queue's, never one of Swift's own few: it waits for the main thread.
            DispatchQueue.global(qos: .userInitiated).async {
                var isDrawn = false
                let picture = renderer.value.image { context in
                    let context = Handed(value: context.cgContext)
                    isDrawn = DispatchQueue.main.sync { MainActor.assumeIsolated { draw.value(context.value) } }
                }
                continuation.resume(returning: isDrawn ? picture : nil)
            }
        }
    }
}
#endif
