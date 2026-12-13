#if canImport(UIKit) && DEBUG
import BrowserCore
import DesignSystem
import PerfSignposts
import TabGalleryUI
import UIKit
import WebEngine

/// The Messages phase 0 proofs' state on one browser (docs/research/messages-proofs.md). Debug
/// builds only, and only with `-PlainProofs` in an isolated run (`-PlainTestStore` on the Duo):
/// without the argument nothing of it exists.
final class ProofsController {
    static let argument = "-PlainProofs"

    /// Asked for at launch, in an isolated run (the proofs open tabs; never in the owner's store).
    static var isRequested: Bool {
        ProcessInfo.processInfo.arguments.contains(argument) && TestIsolation.isActive
    }

    /// The proof to open at launch: `hub` (default), `embeds`, `cards`, `zoom`, `memory` or
    /// `ownpages`.
    static var requestedProof: String {
        let arguments = ProcessInfo.processInfo.arguments
        guard let index = arguments.firstIndex(of: argument), index + 1 < arguments.count,
              !arguments[index + 1].hasPrefix("-") else { return "hub" }
        return arguments[index + 1]
    }

    let log = ProofLog()
    let network = ProofNetwork()
    /// The lead's note for this run's results (where, which network), typed in the hub or given
    /// at launch (`-PlainProofsNote <text>`, the unattended run).
    var note = ProofsController.value(after: "-PlainProofsNote") ?? ""
    /// The unattended driver's case (`-PlainProofCase <name>`), written with each zoom event.
    let caseName = ProofsController.value(after: "-PlainProofCase") ?? "manual"
    /// The zoom events of this launch, written to `zoom-<case>-<stamp>.json`.
    var zoomEvents: [ProofZoomEvent] = []
    var zoomState = ProofZoomState()
    var conversation: ProofConversationViewController?
    /// The card-to-tab zoom running now.
    var zoom: TabGalleryTransition?
    /// Bumped when a zoom is replaced, so a late end is ignored.
    var zoomGeneration = 0
    /// The embed proof's place in the corpus and its results so far. `-PlainProofEmbedStart <n>`
    /// starts a walk at link n (a part of the corpus, for a second look at some links).
    var embedIndex = max(0, Int(ProofsController.value(after: "-PlainProofEmbedStart") ?? "") ?? 0)
    var embedResults: [Int: EmbedProofResult] = [:]
    /// This launch's stamp, in every result file's name.
    let runStamp = ProofLog.stamp()
    weak var hub: UINavigationController?
    /// The own-page proof's panel, while it is over the browser.
    weak var ownPages: OwnPageProofViewController?

    static func value(after argument: String) -> String? {
        let arguments = ProcessInfo.processInfo.arguments
        guard let index = arguments.firstIndex(of: argument), index + 1 < arguments.count,
              !arguments[index + 1].hasPrefix("-") else { return nil }
        return arguments[index + 1]
    }

    /// Records how a zoom ended, for the unattended verdict on the zoom cases.
    func recordZoom(_ event: ProofZoomEvent) {
        zoomEvents.append(event)
        let events = zoomEvents
        let name = "zoom-\(caseName)-\(runStamp)"
        Task { [log] in await log.write(events, as: name) }
    }

    func context() -> ProofContext {
        ProofContext(
            network: network.name, region: Locale.current.region?.identifier ?? "unknown", note: note,
            system: "iOS \(ProcessInfo.processInfo.operatingSystemVersionString)", date: Date()
        )
    }

    func saveZoomState() {
        let state = zoomState
        Task { [log] in await log.write(state, as: "zoom-state", in: .state) }
    }
}

extension BrowserViewController {
    /// After launch has settled: makes the proofs and opens the one asked for.
    func startProofsIfRequested() {
        guard ProofsController.isRequested, proofs == nil else { return }
        let proofs = ProofsController()
        self.proofs = proofs
        // An unattended run on the owner's phone must not lock under it: Plain keeps the screen on
        // while the proofs run (Plain's own idle timer, not a device setting).
        UIApplication.shared.isIdleTimerDisabled = true
        Task { [log = proofs.log] in await log.removeOtherRuns() }
        // A three-finger long press brings the hub back from anywhere.
        let press = UILongPressGestureRecognizer(target: self, action: #selector(proofHubPressed(_:)))
        press.numberOfTouchesRequired = 3
        press.minimumPressDuration = 0.6
        press.cancelsTouchesInView = false
        view.addGestureRecognizer(press)
        Task { [weak self, log = proofs.log] in
            let state = await log.read(ProofZoomState.self, from: "zoom-state", in: .state)
            guard let self, let proofs = self.proofs else { return }
            if let state { proofs.zoomState = state }
            // Openers of tabs that are gone (closed while the proof was off) are dropped.
            proofs.zoomState.openers = proofs.zoomState.openers.filter { self.session.tabs.existingTab($0.key) != nil }
            // A restored post tab's Back now goes to its conversation.
            self.updateButtons()
            switch ProofsController.requestedProof {
            case "zoom": showProofConversation()
            case "ownpages": showProofOwnPages()
            default: showProofHub(opening: ProofsController.requestedProof)
            }
        }
    }

    @objc private func proofHubPressed(_ press: UILongPressGestureRecognizer) {
        guard press.state == .began else { return }
        showProofHub(opening: "hub")
    }

    func showProofHub(opening proof: String) {
        guard let proofs, presentedViewController == nil else { return }
        Signposts.signposter.emitEvent(Signposts.proofOpen, "hub")
        let hub = ProofHubViewController(browser: self, proofs: proofs)
        let navigation = UINavigationController(rootViewController: hub)
        navigation.modalPresentationStyle = .fullScreen
        proofs.hub = navigation
        present(navigation, animated: true) {
            hub.open(proof)
        }
    }

    // MARK: Own pages

    /// The own-page proof: its panel over the bottom of the browser, the posts' own pages in a
    /// normal tab above it.
    func showProofOwnPages() {
        guard let proofs, proofs.ownPages == nil else { return }
        Signposts.signposter.emitEvent(Signposts.proofOpen, "ownpages")
        if isEditingAddress { endAddressEditing() }
        let panel = OwnPageProofViewController(browser: self, proofs: proofs)
        proofs.ownPages = panel
        addChild(panel)
        panel.view.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(panel.view)
        NSLayoutConstraint.activate([
            panel.view.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            panel.view.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            panel.view.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            panel.view.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -OwnPageProofViewController.panelHeight),
        ])
        panel.didMove(toParent: self)
        view.layoutIfNeeded()
        panel.start()
    }

    // MARK: The conversation

    /// The conversation, made once (or again after a relaunch), with its deleted messages gone.
    func proofConversation() -> ProofConversationViewController {
        guard let proofs else { preconditionFailure("proofs not started") }
        if let conversation = proofs.conversation { return conversation }
        let conversation = ProofConversationViewController(deleted: proofs.zoomState.deleted)
        conversation.onOpen = { [weak self] message in self?.proofOpenPost(message) }
        conversation.onClose = { [weak self] in self?.hideProofConversation() }
        conversation.onDelete = { [weak self] id in
            self?.proofs?.zoomState.deleted.insert(id)
            self?.proofs?.saveZoomState()
        }
        addChild(conversation)
        conversation.view.frame = view.bounds
        conversation.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        conversation.view.isHidden = true
        view.addSubview(conversation.view)
        conversation.didMove(toParent: self)
        proofs.conversation = conversation
        return conversation
    }

    /// Shows the conversation over the browser, at its newest message.
    func showProofConversation() {
        guard proofs != nil else { return }
        Signposts.signposter.emitEvent(Signposts.proofOpen, "zoom")
        // The field and its keyboard close: the conversation is the screen.
        if isEditingAddress { endAddressEditing() }
        let conversation = proofConversation()
        let fresh = conversation.view.isHidden
        view.bringSubviewToFront(conversation.view)
        conversation.view.isHidden = false
        if fresh { conversation.scrollToEnd() }
        conversation.view.alpha = 0
        Motion.animate(Motion.quick) { conversation.view.alpha = 1 }
    }

    func hideProofConversation() {
        guard let conversation = proofs?.conversation, proofs?.zoom == nil else { return }
        Motion.animate(Motion.quick, changes: { conversation.view.alpha = 0 }) {
            conversation.view.isHidden = true
            conversation.view.alpha = 1
        }
    }

    // MARK: Card to tab

    /// A card was tapped: its post opens in a new tab that grows out of the card (the switcher's
    /// card-to-tab zoom). The page's bar comes in over the end of the zoom, as from the switcher.
    func proofOpenPost(_ message: ProofMessage) {
        guard let proofs, let conversation = proofs.conversation, let card = message.card, proofs.zoom == nil,
              !isShowingGallery, presentedViewController == nil else { return }
        let interval = Signposts.signposter.beginInterval(Signposts.messagesOpenPost)
        let firstFrame = Signposts.signposter.beginInterval(Signposts.messagesOpenPostFirstFrame)
        if isEditingAddress { endAddressEditing() }
        // A tab with its address from the start: an empty one would open the search field.
        let tab = session.tabs.newTab(url: card.url)
        // Loading before it shows: a tab that only carries its address stays blank.
        tab.load(card.url)
        show(tab)
        proofs.zoomState.openers[tab.id] = ProofOpener(conversationID: ProofConversationViewController.conversationID, messageID: message.id)
        proofs.saveZoomState()
        // After `show`: the web view is attached and carries the page's insets.
        let top = session.pool.obscuredTop(for: tab)
        let snapshot = proofPostPicture(conversation.image(for: message.id), size: webContainer.bounds.size, top: top)
        // The bar starts gone (the conversation covered it) and arrives as the page lands.
        setChromeGalleryProgress(1)
        proofs.zoomGeneration += 1
        let generation = proofs.zoomGeneration
        let started = ContinuousClock.now
        let transition = TabGalleryTransition(
            itemID: message.id, source: conversation, container: view, snapshot: snapshot,
            pageFrame: pageClip.convert(pageClip.bounds, to: view), contentTop: top, from: .gallery, fades: false,
            signposts: (Signposts.messagesOpenPost, Signposts.messagesOpenPostFirstFrame),
            interval: interval, firstFrameInterval: firstFrame
        ) { [weak self, weak tab] end in
            self?.proofOpenEnded(at: end, tab: tab, image: conversation.image(for: message.id), generation: generation)
            self?.recordProofZoom("open", end: end, messageID: message.id, fades: false, known: true, since: started, generation: generation)
        }
        transition.onReverse = { [weak self] end, staggered in
            self?.setChromeHiddenForGallery(end == .gallery, animated: true, staggered: staggered)
        }
        view.bringSubviewToFront(chromeGlass)
        proofs.zoom = transition
        transition.run()
        setChromeHiddenForGallery(false, animated: true)
    }

    private func proofOpenEnded(at end: TabGalleryTransition.End, tab: Tab?, image: UIImage?, generation: Int) {
        guard let proofs, generation == proofs.zoomGeneration, let conversation = proofs.conversation else { return }
        proofs.zoom = nil
        switch end {
        case .page:
            conversation.view.isHidden = true
            // The card's picture stays over the page until it has painted, then fades.
            if let tab, tab === currentTab {
                holdPostPicture(proofPostPicture(image, size: webContainer.bounds.size, top: session.pool.obscuredTop(for: tab)), over: tab)
            }
        case .gallery:
            // Turned back to the card mid-way (a tap on the moving page): the tab goes.
            if isShowingGallery {
                conversation.view.isHidden = true
            } else {
                view.bringSubviewToFront(conversation.view)
            }
            setChromeHiddenForGallery(false, animated: false)
            if let tab {
                proofs.zoomState.openers[tab.id] = nil
                proofs.saveZoomState()
                if session.tabs.existingTab(tab.id) != nil { closeTab(tab, offer: .undoOnly) }
            }
        }
    }

    /// Keeps the card's picture over the new post tab until its page has loaded (it started
    /// loading and stopped), as the launch picture does, so the zoom never lands on a blank page:
    /// a new tab reads as not loading for a moment before its first navigation starts, and a post
    /// page often takes longer than the switcher's short hold. At most
    /// `FixedChoices.launchPictureMaxHold`, so a slow network never leaves a frozen picture.
    private func holdPostPicture(_ cover: UIView, over tab: Tab) {
        cover.frame = webContainer.bounds
        webContainer.addSubview(cover)
        let deadline = ContinuousClock.now + FixedChoices.launchPictureMaxHold
        Task { [weak self, weak tab, weak cover] in
            var sawLoading = false
            while ContinuousClock.now < deadline {
                try? await Task.sleep(for: .milliseconds(50))
                guard let self, let tab, self.currentTab === tab, cover?.superview != nil else { break }
                if tab.isLoading {
                    sawLoading = true
                    continue
                }
                if tab.loadError != nil { break }
                if sawLoading, tab.tier == .live {
                    // Loaded: one more beat for WebKit to put the first frame on screen.
                    try? await Task.sleep(for: .milliseconds(100))
                    break
                }
            }
            guard let cover else { return }
            Motion.animate(Motion.quick, changes: { cover.alpha = 0 }) { cover.removeFromSuperview() }
        }
    }

    /// The post as its card shows it, sized like the page: the card's picture pinned under the
    /// strip a floating bar covers, on paper. The moving page's stand-in until the page paints.
    func proofPostPicture(_ image: UIImage?, size: CGSize, top: CGFloat) -> UIView {
        let picture = UIView(frame: CGRect(origin: .zero, size: size))
        picture.backgroundColor = Palette.surface
        picture.clipsToBounds = true
        if let image, image.size.width > 0 {
            let imageView = UIImageView(image: image)
            imageView.contentMode = .scaleAspectFill
            imageView.frame = CGRect(x: 0, y: top, width: size.width, height: size.width * image.size.height / image.size.width)
            picture.addSubview(imageView)
        }
        return picture
    }

    /// Writes how a zoom ended (after its end handler ran, so a newer zoom's generation wins).
    private func recordProofZoom(_ kind: String, end: TabGalleryTransition.End, messageID: UUID, fades: Bool, known: Bool,
                                 since started: ContinuousClock.Instant, generation: Int, target: CGRect? = nil) {
        guard let proofs, generation == proofs.zoomGeneration else { return }
        let duration = ContinuousClock.now - started
        let ms = Double(duration.components.seconds) * 1000 + Double(duration.components.attoseconds) / 1e15
        let onScreen = proofs.conversation.map { !$0.view.isHidden && $0.thumbnailFrame(for: messageID, in: view) != nil } ?? false
        // Where the card is now against where the page was sent.
        var shift: Double?
        if let target, let now = proofs.conversation?.thumbnailFrame(for: messageID, in: view) {
            shift = Double(max(abs(now.minX - target.minX), abs(now.minY - target.minY), abs(now.maxX - target.maxX), abs(now.maxY - target.maxY)))
        }
        proofs.recordZoom(ProofZoomEvent(
            kind: kind, end: end == .page ? "page" : "card", fades: fades, cardKnown: known, cardOnScreen: onScreen,
            cardShift: shift, ms: ms, caseName: proofs.caseName, date: Date()
        ))
    }

    // MARK: Tab back to card

    /// A post tab on its first page goes back to its conversation (its typed opener).
    func proofReturnsToConversation(_ tab: Tab) -> Bool {
        proofs?.zoomState.openers[tab.id] != nil
    }

    /// Back on a post tab's first page: the page zooms back into its card, or fades when the card
    /// is gone (deleted, or the conversation with it).
    func proofBackToConversation(_ tab: Tab) {
        // Busy (a zoom runs, the switcher or a sheet is up, another tab is on screen): nothing.
        guard let proofs, proofs.zoom == nil, !isShowingGallery, presentedViewController == nil, tab === currentTab else { return }
        guard let transition = proofBeginBack(tab) else {
            // The page could not be pictured: Back still goes, without the zoom.
            proofs.zoomState.openers[tab.id] = nil
            proofs.saveZoomState()
            closeTab(tab, offer: .undoOnly)
            return
        }
        transition.run()
        setChromeHiddenForGallery(true, animated: true)
    }

    /// Puts the conversation under the page, at the message, and makes the zoom back (not yet
    /// running: the button runs it, the edge swipe drives it). Nil when it cannot run now.
    func proofBeginBack(_ tab: Tab) -> TabGalleryTransition? {
        guard let proofs, let opener = proofs.zoomState.openers[tab.id], proofs.zoom == nil, !isShowingGallery,
              presentedViewController == nil, tab === currentTab, view.window != nil,
              let snapshot = webContainer.snapshotView(afterScreenUpdates: false) else { return nil }
        let interval = Signposts.signposter.beginInterval(Signposts.messagesBackToConversation)
        let firstFrame = Signposts.signposter.beginInterval(Signposts.messagesBackFirstFrame)
        let conversation = proofConversation()
        conversation.view.isHidden = false
        conversation.view.alpha = 1
        view.insertSubview(conversation.view, belowSubview: chromeGlass)
        conversation.view.frame = view.bounds
        let known = opener.conversationID == ProofConversationViewController.conversationID
            && conversation.message(opener.messageID) != nil
        // The card on screen (the conversation reopens at it): zoom; gone: the page fades.
        conversation.prepareForTransition(to: opener.messageID, revealFully: true)
        let target = conversation.thumbnailFrame(for: opener.messageID, in: view)
        let fades = !known || target == nil
        proofs.zoomGeneration += 1
        let generation = proofs.zoomGeneration
        let started = ContinuousClock.now
        let transition = TabGalleryTransition(
            itemID: opener.messageID, source: conversation, container: view, snapshot: snapshot,
            pageFrame: pageClip.convert(pageClip.bounds, to: view), contentTop: session.pool.obscuredTop(for: tab),
            from: .page, fades: fades, signposts: (Signposts.messagesBackToConversation, Signposts.messagesBackFirstFrame),
            fadesIntoCard: true, interval: interval, firstFrameInterval: firstFrame
        ) { [weak self, weak tab] end in
            self?.proofBackEnded(at: end, tab: tab, generation: generation)
            self?.recordProofZoom(
                "back", end: end, messageID: opener.messageID, fades: fades, known: known, since: started, generation: generation,
                target: target
            )
        }
        transition.onReverse = { [weak self] end, staggered in
            self?.setChromeHiddenForGallery(end == .gallery, animated: true, staggered: staggered)
        }
        view.bringSubviewToFront(chromeGlass)
        proofs.zoom = transition
        return transition
    }

    /// Whether a back that landed may close `tab` (the edge swipe's checks): still on screen,
    /// with no page of its own to go back to, not in Reader.
    func proofMayCloseForBack(_ tab: Tab) -> Bool {
        tab === currentTab && !tab.canGoBack && !isShowingReader
    }

    private func proofBackEnded(at end: TabGalleryTransition.End, tab: Tab?, generation: Int) {
        guard let proofs, generation == proofs.zoomGeneration, let conversation = proofs.conversation else { return }
        proofs.zoom = nil
        switch end {
        case .gallery:
            // The switcher came up meanwhile: it is the screen; the conversation steps aside.
            guard !isShowingGallery else {
                conversation.view.isHidden = true
                setChromeHiddenForGallery(false, animated: false)
                return
            }
            // In the card: the conversation is the screen now, the tab goes, unless it changed
            // meanwhile (navigated, Reader, another tab on screen): then it stays, under it.
            view.bringSubviewToFront(conversation.view)
            setChromeHiddenForGallery(false, animated: false)
            if let tab, session.tabs.existingTab(tab.id) != nil, proofMayCloseForBack(tab) {
                proofs.zoomState.openers[tab.id] = nil
                proofs.saveZoomState()
                dropLaunchCover(animated: false)
                closeTab(tab, offer: .undoOnly)
            }
        case .page:
            // Back on the page (the swipe let go short, or a tap turned it): the conversation
            // leaves and the bar returns.
            conversation.view.isHidden = true
            setChromeHiddenForGallery(false, animated: true)
        }
    }
}
#endif
