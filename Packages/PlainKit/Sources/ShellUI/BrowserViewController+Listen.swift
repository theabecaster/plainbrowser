#if canImport(UIKit)
import BrowserCore
import DesignSystem
import Listen
import Observation
import PerfSignposts
import Reader
import UIKit
import WebEngine

/// Listen to Page in this window (docs/decisions.md, "Listen to Page"): the tab it reads when
/// this window started it, watched so the voice stops when the tab closes or leaves the page, and
/// the pill's menu, made once and filled each time it opens.
final class ListenUIState {
    var observer: (any NSObjectProtocol)?
    /// The tab this window started reading; nil when nothing is read or another window reads.
    weak var tab: WebEngine.Tab?
    var tabID: TabID?
    /// The page's address when Listen started (a new one, the fragment aside, stops it).
    var url: URL?
    /// Bumped by every Listen, so an older page's watch goes quiet.
    var watch = 0
    /// What the pill's glyph showed last, for its signpost.
    var shownFace = ListenFace.off
    /// The pill's menu: one deferred element, filled when it opens.
    var pillMenu: UIMenu?
    /// What the open menus last showed (the page, the face and the speed): a sentence that
    /// changes none leaves them alone, so a submenu the person opened (Speed) is not redrawn
    /// under them.
    var menuState: String?

    isolated deinit {
        // The window went: what it was reading goes with it.
        if let observer { NotificationCenter.default.removeObserver(observer) }
        if let tabID { ListenPlayer.ifMade?.stop(tab: tabID, "closed") }
    }
}

extension BrowserViewController {
    /// Follows the player (any window's Listen) from launch. Makes no player.
    func wireListen() {
        listenUI.observer = NotificationCenter.default.addObserver(forName: ListenPlayer.didChange, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.listenDidChange() }
        }
    }

    // MARK: The page sheet

    /// The page sheet's row: Listen to Page on a page Reader can read (`ControlRules.listenToPage`),
    /// or, while this page is read, its controls as a menu, subtitled with what the voice is doing.
    func listenSheetRow(for tab: WebEngine.Tab, rules: ControlRules) -> PageSheetModel.Row? {
        if let player = ListenPlayer.ifMade, player.isActive, player.page?.tabID == tab.id {
            let menu = UIMenu(
                title: String(localized: "Listen to Page"),
                subtitle: player.face == .paused ? String(localized: "Paused") : String(localized: "Playing"),
                image: UIImage(glyph: .listen), children: listenMenuElements(source: "sheet")
            )
            menu.accessibilityIdentifier = "menu.listenControls"
            return .menu(menu)
        }
        guard rules.listenToPage else { return nil }
        let action = UIAction(title: String(localized: "Listen to Page"), image: UIImage(glyph: .listen)) { [weak self] _ in
            self?.startListening()
        }
        action.accessibilityIdentifier = "menu.listen"
        return .action(action)
    }

    // MARK: Starting

    /// Reads the page on screen aloud: its article (the reader's, or the page's), in its language.
    /// The pill's glyph shows at once; the text is read and cut off the main thread.
    func startListening() {
        guard let tab = currentTab, let page = session.pool.webView(for: tab), let url = pageAddress else { return }
        // The reader's article when it is open: it may be a saved copy over a page that failed.
        let readerPage = isShowingReader ? engineUI.reader.webView : nil
        // A page Screen Time covers has no text to give.
        guard pageContentIsReadable(tab) else { return Haptic.nothingThere.play() }
        let title = tab.title.isEmpty ? BrowseForMe.siteName(url) : tab.title
        // A translated page reads in the translation's language: its own is recognized from the text.
        let language = tab.translation == .original ? tab.pageLanguage?.maximalIdentifier : nil
        let listened = ListenPlayer.Page(
            tabID: tab.id, url: url, title: title, site: url.host().map(Self.siteName), isPrivate: tab.isPrivate
        )
        ListenPlayer.shared.start(listened, pageLanguage: language) { [weak self, weak page, weak readerPage, weak tab] in
            // Weak: a page closed meanwhile has no text to give.
            guard let page, let tab, self?.pageContentIsReadable(tab) == true else { return nil }
            var text: ReaderText?
            if let readerPage { text = try? await ReaderExtractor.text(in: readerPage, limit: FixedChoices.listenMaxPageText) }
            if text == nil { text = try? await ReaderExtractor.text(in: page, limit: FixedChoices.listenMaxPageText) }
            guard let text else { return nil }
            return ListenPlayer.Text(title: text.title, text: text.text, language: text.lang)
        }
        watchListenedTab(tab, url: url)
    }

    // MARK: The tab it reads

    /// Stops the voice when `tab` leaves the page (a new address, the fragment aside: a link, Back,
    /// a site's own navigation) or closes (`applyListen`).
    private func watchListenedTab(_ tab: WebEngine.Tab, url: URL) {
        listenUI.tab = tab
        listenUI.tabID = tab.id
        listenUI.url = url
        listenUI.watch += 1
        trackListenedAddress(listenUI.watch)
    }

    private func trackListenedAddress(_ watch: Int) {
        guard listenUI.watch == watch, let tab = listenUI.tab else { return }
        // Weak here, not only in the task: the tab keeps this closure until its address changes.
        let address = withObservationTracking { tab.url } onChange: { [weak self] in
            Task { @MainActor in self?.trackListenedAddress(watch) }
        }
        guard !Self.isSamePage(address, listenUI.url) else { return }
        forgetListenedTab()
        ListenPlayer.ifMade?.stop(tab: tab.id, "navigated")
    }

    /// The same document, whatever its fragment: a jump within the article is not leaving it.
    static func isSamePage(_ a: URL?, _ b: URL?) -> Bool {
        guard let a, let b else { return a == b }
        func withoutFragment(_ url: URL) -> String {
            var parts = URLComponents(url: url, resolvingAgainstBaseURL: false)
            parts?.fragment = nil
            return parts?.string ?? url.absoluteString
        }
        return withoutFragment(a) == withoutFragment(b)
    }

    private func forgetListenedTab() {
        listenUI.watch += 1
        listenUI.tab = nil
        listenUI.tabID = nil
        listenUI.url = nil
    }

    // MARK: The pill's glyph

    /// The glyph's face for the state on screen (`ControlRules.pillListen`), and the tab this
    /// window reads checked against the tab list: one that closed or went to the archive stops the
    /// voice. Called with every `updateButtons` and every change of the player.
    func applyListen() {
        let player = ListenPlayer.ifMade
        if let id = listenUI.tabID {
            if player?.isActive != true || player?.page?.tabID != id {
                // It ended, or another window's Listen replaced it.
                forgetListenedTab()
            } else if session.tabs.existingTab(id) == nil {
                forgetListenedTab()
                player?.stop(tab: id, "closed")
            }
        }
        let face = isShowingGallery ? .off : rules.pillListen(player?.face ?? .off)
        if face != .off, listenUI.pillMenu == nil {
            listenUI.pillMenu = UIMenu(children: [UIDeferredMenuElement.uncached { [weak self] completion in
                completion(self?.listenMenuElements(source: "pill") ?? [])
            }])
        }
        if face != listenUI.shownFace {
            if (face == .off) != (listenUI.shownFace == .off) {
                Signposts.signposter.emitEvent(Signposts.listenGlyph, "\(face == .off ? "out" : "in", privacy: .public)")
            } else {
                Signposts.signposter.emitEvent(Signposts.listenGlyph, "\(face == .paused ? "paused" : "playing", privacy: .public)")
            }
            listenUI.shownFace = face
        }
        pill.setListen(face, menu: face == .off ? nil : listenUI.pillMenu)
    }

    private func listenDidChange() {
        applyListen()
        guard let player = ListenPlayer.ifMade, player.isActive else {
            // It ended (Stop, the last paragraph, Next past it): an open menu of its controls
            // closes, and the sheet's row turns back into Listen to Page.
            pill.listenButton?.contextMenuInteraction?.dismissMenu()
            pageSheet?.retireMenu(identified: "menu.listenControls", replacement: "menu.listen")
            listenUI.menuState = nil
            return
        }
        // Every sentence posts a change; the menus show only the page (its title in the pill's),
        // the face and the speed. A new Listen on another page, at the same face and speed, is a
        // change.
        let page = player.page.map { "\($0.tabID) \($0.title)" } ?? ""
        let state = "\(page) \(player.face) \(player.speed)"
        guard state != listenUI.menuState else { return }
        listenUI.menuState = state
        // An open menu shows the new state (Pause became Play) without closing: the pill's, or
        // the page sheet's row's, whose subtitle follows.
        let pillRoot = listenUI.pillMenu
        pill.listenButton?.contextMenuInteraction?.updateVisibleMenu { [weak self] menu in
            guard let self, ListenPlayer.ifMade?.isActive == true else { return menu }
            // Speed open: its own new choices, never the root's in its place.
            guard let pillRoot else { return menu.replacingChildren(listenMenuElements(source: "pill")) }
            return PageSheetController.updated(menu, root: pillRoot, children: listenMenuElements(source: "pill"))
        }
        let subtitle = player.face == .paused ? String(localized: "Paused") : String(localized: "Playing")
        pageSheet?.refreshMenu(identified: "menu.listenControls", subtitle: subtitle, children: listenMenuElements(source: "sheet"))
    }

    // MARK: The controls

    /// The controls, one menu wherever they show: the page's title (in the pill), then Previous
    /// Paragraph, Pause or Play and Next Paragraph in one row, Speed, and Stop Listening. The
    /// row's buttons keep the menu open (a skip is heard, and the next tap is near; Pause turns
    /// into Play in place); Speed and Stop close it.
    static let listenSpeedMenu = UIMenu.Identifier("dev.abrahamgonzalez.plainbrowser.listen.speed")

    func listenMenuElements(source: String) -> [UIMenuElement] {
        guard let player = ListenPlayer.ifMade, player.isActive else { return [] }
        let keep: UIMenuElement.Attributes = .keepsMenuPresented
        let playing = player.face == .playing
        // The track symbols, as the lock screen's next and previous: a paragraph is the unit, not
        // seconds of audio.
        let back = UIAction(
            title: String(localized: "Previous Paragraph"), image: UIImage(systemName: "backward.end.fill"), attributes: keep
        ) { _ in
            player.skipBack(from: source)
        }
        back.accessibilityIdentifier = "listen.back"
        let toggle = UIAction(
            title: playing ? String(localized: "Pause") : String(localized: "Play"),
            image: UIImage(systemName: playing ? "pause.fill" : "play.fill"), attributes: keep
        ) { _ in
            player.toggle(from: source)
        }
        toggle.accessibilityIdentifier = "listen.toggle"
        let forward = UIAction(
            title: String(localized: "Next Paragraph"), image: UIImage(systemName: "forward.end.fill"), attributes: keep
        ) { _ in
            player.skipForward(from: source)
        }
        forward.accessibilityIdentifier = "listen.forward"
        // A private page is "Private Page" here as on the lock screen: the glyph shows in every
        // window, regular ones and a locked private list's too.
        // The page sheet is the page's own: its row already says "Listen to Page" over it.
        let title = source == "pill" ? player.page.map { $0.isPrivate ? FixedChoices.listenPrivateTitle : $0.title } ?? "" : ""
        let controls = UIMenu(title: title, options: [.displayInline, .displayAsPalette], children: [back, toggle, forward])
        let speeds = FixedChoices.listenSpeeds.map { speed in
            let action = UIAction(title: Self.speedLabel(speed), state: speed == player.speed ? .on : .off) { _ in
                player.setSpeed(speed, from: source)
            }
            action.accessibilityIdentifier = "listen.speed.\(speed)"
            return action
        }
        // A fixed identifier: an open Speed is found again when the menu is redrawn in place.
        let speed = UIMenu(
            title: String(localized: "Speed"), subtitle: Self.speedLabel(player.speed),
            image: UIImage(systemName: "gauge.with.needle"), identifier: Self.listenSpeedMenu, children: speeds
        )
        speed.accessibilityIdentifier = "listen.speed"
        let stop = UIAction(title: String(localized: "Stop Listening"), image: UIImage(systemName: "stop.fill")) { _ in
            Signposts.signposter.emitEvent(Signposts.listenControl, "stop \(source, privacy: .public)")
            player.stop()
        }
        stop.accessibilityIdentifier = "listen.stop"
        return [controls, UIMenu(options: .displayInline, children: [speed, stop])]
    }

    #if DEBUG
    /// `-PlainListenAfter <seconds>`: Debug builds only; once a page Listen can read is on screen,
    /// Listen starts on it by the app itself `seconds` later, then stops 6 s after that (the window
    /// slowed if `-PlainAnimationSpeed` asks), so a UI test's screenshots run through the glyph
    /// arriving and leaving (XCUITest waits for the app to settle after its own taps).
    public func debugListen(after delay: Double) {
        Task { [weak self] in
            while self?.currentRules().listenToPage == false {
                try? await Task.sleep(for: .milliseconds(250))
            }
            try? await Task.sleep(for: .seconds(delay))
            if let speed = Self.debugAnimationSpeed { self?.view.window?.layer.speed = speed }
            self?.startListening()
            try? await Task.sleep(for: .seconds(6))
            ListenPlayer.ifMade?.stop()
        }
    }
    #endif

    /// "1.25×": the multiple, as Podcasts writes it.
    static func speedLabel(_ speed: Double) -> String {
        speed.formatted(.number.precision(.fractionLength(0...2))) + "×"
    }
}
#endif
