#if canImport(UIKit)
import BrowserCore
import DesignSystem
import FeatureUI
import Messages
import os
import PerfSignposts
import SwiftUI
import UIKit
import WebEngine

/// What the app gives Site Comments: Messages' service, and the two screens Site Comments opens but does not own. Set once,
/// when Messages is wired to the window.
@MainActor public struct SiteCommentsHooks {
    /// Nil: no Site Comments in this window (the page sheet has no row).
    public var messages: MessagesService?
    /// Shows the Passport screen over the given sheet, and calls back when it has closed, signed in or not.
    public var showPassport: ((_ over: UIViewController, _ closed: @escaping @MainActor () -> Void) -> Void)?
    public var sendInMessages: ((_ card: MessageCard, _ over: UIViewController) -> Void)?
    /// Plain's data folder, where the liked hearts are kept. Nil: in memory only.
    public var dataDirectory: URL?

    public init(
        messages: MessagesService? = nil, dataDirectory: URL? = nil,
        showPassport: ((UIViewController, @escaping @MainActor () -> Void) -> Void)? = nil,
        sendInMessages: ((MessageCard, UIViewController) -> Void)? = nil
    ) {
        self.messages = messages
        self.dataDirectory = dataDirectory
        self.showPassport = showPassport
        self.sendInMessages = sendInMessages
    }
}

/// Site Comments' state in a window, in memory only.
@MainActor final class SiteCommentsUIState {
    var hooks = SiteCommentsHooks()
    /// A draft per host, dropped when another account (or none) takes over (`SiteCommentKeptDrafts`).
    var drafts = SiteCommentKeptDrafts()
    var cameFrom: [String: UUID] = [:]
    /// The last address the pill's glyph asked about and its key: worked out once per address, not on every chrome update.
    var pillKey: (url: URL?, isPrivate: Bool, key: String?)?
    /// Created on the first tap on Site Comments.
    var client: LiveSiteCommentsClient?
    weak var model: SiteCommentsModel?
    var openInterval: OSSignpostIntervalState?
    var likesClient: CommentsClient?
    var likesRefreshing = false
    /// The account the hearts were last fetched for at a sign-in.
    var likesAccount: String?
    var foregroundObserver: (any NSObjectProtocol)?
    /// A mention's tap waiting for its sheet's first answer (`comments.mention.open`).
    var mentionOpen: CommentMentionSignpost?
    /// What the person started in the window that the pool does not count (`commentMentionActions`).
    var personActions = 0
    var activityWatcher: PersonActivityWatcher?
    /// Mention routes waiting for the window's ready turn (`whenReadyForCommentMention`).
    var mentionReadyWaiters: [@MainActor () -> Void] = []
}

extension BrowserViewController {
    public var siteCommentsHooks: SiteCommentsHooks {
        get { siteCommentsUI.hooks }
        set {
            siteCommentsUI.hooks = newValue
            if let directory = newValue.dataDirectory {
                let claims = newValue.messages.map { SiteClaims.shared(for: $0) }
                Task {
                    await CommentLikes.shared.use(directory: directory)
                    await claims?.use(directory: directory)
                }
            }
            eraseSiteCommentLikesOnSignOut()
            // The hearts follow the account: fetched after launch, at each sign-in and, at most hourly, when Plain comes to
            // the front. Never when a sheet opens, so the fetch says nothing about which site is read.
            refreshSiteCommentLikes(after: FixedChoices.commentsLikesLaunchDelay)
            if siteCommentsUI.foregroundObserver == nil {
                siteCommentsUI.foregroundObserver = NotificationCenter.default.addObserver(
                    forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main
                ) { [weak self] _ in
                    MainActor.assumeIsolated { self?.refreshSiteCommentLikes() }
                }
            }
        }
    }

    /// Fetches the account's liked comments into the hearts' cache. `force`: a sign-in, whatever the last fetch's age.
    func refreshSiteCommentLikes(force: Bool = false, after delay: Duration? = nil) {
        guard let messages = siteCommentsUI.hooks.messages, !siteCommentsUI.likesRefreshing,
              messages.account.isReady, let account = messages.account.account?.id else { return }
        let client = siteCommentsUI.likesClient ?? CommentsClient(session: messages)
        siteCommentsUI.likesClient = client
        siteCommentsUI.likesRefreshing = true
        Task { [weak self] in
            if let delay { try? await Task.sleep(for: delay) }
            let likes = CommentLikes.shared
            let stale = await likes.isStale(for: account, interval: FixedChoices.commentsLikesRefresh)
            if force || stale {
                await likes.refresh(account: account) { cursor in try await client.liked(cursor: cursor) }
            }
            self?.siteCommentsUI.likesRefreshing = false
            // Once per phone: a thread then knows its owner with no request that would name the site read.
            await SiteClaims.shared(for: messages).fetchIfUnknown()
        }
    }

    /// Sign Out erases the hearts this phone filled, whether or not Site Comments is open; a sign-in fetches the account's.
    private func eraseSiteCommentLikesOnSignOut() {
        guard let messages = siteCommentsUI.hooks.messages else { return }
        withObservationTracking {
            _ = messages.account
        } onChange: { [weak self, weak messages] in
            Task { @MainActor in
                guard let self, let messages, self.siteCommentsUI.hooks.messages === messages else { return }
                if messages.account == .signedOut {
                    await CommentLikes.shared.erase()
                    await SiteClaims.shared(for: messages).erase()
                }
                // A sign-in (this account newly ready), not every change while signed in.
                let ready = messages.account.isReady ? messages.account.account?.id : nil
                if ready != self.siteCommentsUI.likesAccount {
                    self.siteCommentsUI.likesAccount = ready
                    if ready != nil { self.refreshSiteCommentLikes(force: true) }
                }
                self.eraseSiteCommentLikesOnSignOut()
            }
        }
    }

    // MARK: The page sheet's row

    /// The thread the tab's page belongs to: its committed address's host key (with Reader open, the article's), nil in a
    /// private tab. Worked out when the page sheet opens: nothing about Site Comments runs on navigation.
    func siteCommentsHost(for tab: WebEngine.Tab) -> String? {
        #if DEBUG
        if SiteCommentsFixtures.requested != nil, !tab.isPrivate, tab.url != nil { return Self.fixtureHost }
        #endif
        return CommentHost.key(for: tab.url, isPrivate: tab.isPrivate)
    }

    /// The pill's glyph shows. A string check once per address; nothing is made or sent before the tap.
    func hasCommentThread(_ tab: WebEngine.Tab) -> Bool {
        if let last = siteCommentsUI.pillKey, last.url == tab.url, last.isPrivate == tab.isPrivate { return last.key != nil }
        let key = siteCommentsHost(for: tab)
        siteCommentsUI.pillKey = (tab.url, tab.isPrivate, key)
        return key != nil
    }

    func hasCommentThread(placeholder url: URL) -> Bool {
        #if DEBUG
        if SiteCommentsFixtures.requested != nil { return true }
        #endif
        return CommentHost.key(for: url) != nil
    }

    /// The pill's glyph: opens the thread of the page on screen. Messages is made first if the tap came in the moment before it
    /// was.
    func siteCommentsPillTapped() {
        guard presentedViewController == nil, let tab = currentTab, let host = siteCommentsHost(for: tab) else { return }
        if siteCommentsUI.hooks.messages == nil { MessagesEntry.makeService?() }
        var isWired = siteCommentsUI.hooks.messages != nil
        #if DEBUG
        isWired = isWired || SiteCommentsFixtures.requested != nil
        #endif
        guard isWired else { return }
        showSiteComments(host: host)
    }

    /// The page sheet's chip ("Comments", after Send). `ControlRules.siteComments` decides.
    func siteCommentsMenuItem(for tab: WebEngine.Tab, rules: ControlRules) -> UIAction? {
        var isWired = siteCommentsUI.hooks.messages != nil
        #if DEBUG
        isWired = isWired || SiteCommentsFixtures.requested != nil
        #endif
        guard isWired, let host = siteCommentsHost(for: tab), rules.siteComments(hostKey: host) else { return nil }
        let action = UIAction(title: String(localized: "Site Comments"), image: UIImage(systemName: "text.bubble")) { [weak self] _ in
            self?.showSiteComments(host: host)
        }
        action.accessibilityIdentifier = "menu.siteComments"
        return action
    }

    // MARK: The sheet

    /// A comment card in Messages was tapped: a tab after the one on screen loads the site, and the thread opens over it at that
    /// comment.
    ///
    /// A mention card passes `mention`: its tab loads the kept `page` instead of the site's root, and from the private side the
    /// window changes to the regular side first (Site Comments has no private thread).
    public func openSiteComments(host: String, comment: UUID?, mention: (page: URL?, signpost: CommentMentionSignpost)? = nil) {
        guard CommentHost.isKey(host), siteCommentsUI.hooks.messages != nil,
              let url = mention?.page ?? URL(string: "https://\(host)/") else {
            mention?.signpost.end("cancelled")
            return
        }
        let open = { [weak self] in
            guard let self else { return }
            if self.isShowingGallery { self.dismissGalleryFading() }
            self.endAddressEditing()
            let previous = self.currentTab
            // A tab with no address of its own, asked to load the page before it shows. One made with the address only
            // restores it: on the warm web view, whose empty page counts as an address, it stays blank.
            let tab: WebEngine.Tab
            if mention != nil, previous?.isPrivate == true {
                tab = self.session.tabs.newTab()
            } else {
                tab = previous.map { self.session.tabs.newTab(opener: $0) } ?? self.session.tabs.newTab()
            }
            tab.load(url)
            self.show(tab)
            self.siteCommentsUI.mentionOpen = mention?.signpost
            self.showSiteComments(host: host, openAt: comment)
        }
        if presentedViewController != nil { closeSheet(then: open) } else { open() }
    }

    /// The Site Comments sheet for `host`: a page sheet in a compact window (large at once where the window is short), a
    /// centered form sheet in a regular one. The first read starts here, never before.
    func showSiteComments(host: String, openAt: UUID? = nil) {
        // A mention's tap: ended with what the sheet found.
        let mentionOpen = siteCommentsUI.mentionOpen
        siteCommentsUI.mentionOpen = nil
        guard presentedViewController == nil else {
            mentionOpen?.end("cancelled")
            return
        }
        let signposter = Signposts.signposter
        siteCommentsUI.openInterval = signposter.beginInterval(Signposts.commentsOpen, id: signposter.makeSignpostID())
        let sheetInterval = signposter.beginInterval(Signposts.commentsSheet, id: signposter.makeSignpostID())
        if isEditingAddress { endAddressEditing() }
        view.window?.endEditing(true)

        let model = makeSiteCommentsModel(host: host, openAt: openAt)
        siteCommentsUI.model = model
        let wiring = wireCommentMentions(model)
        weak var sheet: UISheetPresentationController?
        let hosting = UIHostingController(rootView: SiteCommentsView(model: model) {
            // Writing wants the room.
            sheet?.animateChanges { sheet?.selectedDetentIdentifier = .large }
        })
        hosting.modalPresentationStyle = .formSheet
        hosting.view.accessibilityIdentifier = "siteCommentsSheet"
        var registration: (any UITraitChangeRegistration)?
        if let presentation = hosting.sheetPresentationController {
            sheet = presentation
            let height = view.window?.bounds.height ?? view.bounds.height
            Self.shape(presentation, compact: traitCollection.horizontalSizeClass == .compact)
            presentation.selectedDetentIdentifier = height < CGFloat(FixedChoices.commentsShortWindow) ? .large : .medium
            registration = registerForTraitChanges([UITraitHorizontalSizeClass.self]) { (browser: BrowserViewController, _) in
                guard let sheet else { return }
                sheet.animateChanges { Self.shape(sheet, compact: browser.traitCollection.horizontalSizeClass == .compact) }
            }
        }
        model.onClosed = { [weak self, weak model] in
            guard let self else { return }
            if let registration { self.unregisterForTraitChanges(registration) }
            // Kept while the app runs; never on disk.
            if let model { self.siteCommentsUI.drafts.keep(model.draft, for: host, owner: model.draftOwner) }
            wiring?.stop()
            self.endSiteCommentsOpen("closed")
            mentionOpen?.end("cancelled")
        }
        let scripted = model.onFirstShown
        model.onFirstShown = { [weak self, weak model] in
            self?.endSiteCommentsOpen("shown")
            scripted?()
            if let mentionOpen, let model { mentionOpen.end(Self.mentionOutcome(model)) }
        }
        model.onDone = { [weak self] in self?.closeSheet() }
        model.onOpenLink = { [weak self] url, comment in
            guard let self else { return }
            self.siteCommentsUI.cameFrom[host] = comment
            let ticket = self.sidePaneUI.ticket()
            // The app first where one claims the link, else a new tab after the page.
            self.closeSheet { [weak self] in
                Task { await self?.openLink(url, from: .comments, cause: .late(ticket, door: "siteComments.link")) }
            }
        }
        model.onNeedsPassport = { [weak self, weak hosting, weak model] intent in
            guard let self, let hosting, let showPassport = self.siteCommentsUI.hooks.showPassport else { return }
            showPassport(hosting) { [weak self, weak model] in
                guard let self, let model else { return }
                // Signed in: the action that asked happens once. Cancelled: nothing happens.
                let account = self.siteCommentsAccount()
                if case .signedIn = account { model.signedIn(as: account, resuming: intent) } else { model.accountChanged(account) }
            }
        }
        model.onSendInMessages = { [weak self, weak hosting] comment in
            guard let self, var over: UIViewController = hosting, let send = self.siteCommentsUI.hooks.sendInMessages,
                  let url = SiteCommentLink.url(host: host, comment: comment.id) else { return }
            while let next = over.presentedViewController, !next.isBeingDismissed { over = next }
            // A copy: deleting the comment later does not change it.
            send(MessageCard(url: url, title: host, caption: comment.body, handle: comment.handle), over)
        }
        // A tap on a commenter (docs/decisions.md, "Site Comments: a tap on a person"): their person card over the sheet,
        // one's own Passport, or the sign-in first. A friend's Message goes straight to the conversation.
        var hasPassport = siteCommentsUI.hooks.messages != nil && PassportHost.shared.isInstalled
        #if DEBUG
        // `-PlainTestComments` with `-PlainPassport comments`: the card on the scripted Passport.
        hasPassport = hasPassport || (SiteCommentsFixtures.requested != nil && PassportHost.shared.isInstalled)
        #endif
        if hasPassport {
            model.onAddFriend = { handle in _ = PassportHost.shared.present(route: .find(handle)) }
            model.friendConversation = { [weak self] account in
                self?.siteCommentsUI.hooks.messages?.friends.first { $0.id.lowercased() == account.lowercased() }?.conversationID
            }
            model.prepareMessageFriend = { [weak self] in
                let ticket = self?.sidePaneUI.ticket()
                return { [weak self] conversation in
                    guard let self, let ticket else { return }
                    self.closeSheet { [weak self] in
                        _ = self?.openMessages(conversationID: conversation, cause: .late(ticket, door: "siteComments.messageFriend"))
                    }
                }
            }
            model.onMessageFriend = { [weak self] conversation in
                guard let self else { return }
                let ticket = self.sidePaneUI.ticket()
                self.closeSheet { [weak self] in
                    _ = self?.openMessages(conversationID: conversation, cause: .late(ticket, door: "siteComments.messageFriend"))
                }
            }
            model.makePerson = { comment in
                guard let account = comment.authorID, let handle = comment.handle else { return nil }
                return PassportHost.shared.commenterCard(accountID: account, handle: handle)
            }
            model.onOpenPassport = { [weak self, weak model] in
                PassportHost.shared.present { [weak self, weak model] in
                    #if DEBUG
                    if SiteCommentsFixtures.requested != nil { return }
                    #endif
                    // Setting up may have finished, or the account changed, while it was up.
                    guard let self, let model, self.siteCommentsUI.hooks.messages != nil else { return }
                    model.accountChanged(self.siteCommentsAccount())
                }
            }
        }
        #if DEBUG
        if SiteCommentsFixtures.requested != nil, model.onAddFriend == nil { model.onAddFriend = { _ in } }
        #endif
        model.onBlock = { [weak self, weak model] comment in
            guard let messages = self?.siteCommentsUI.hooks.messages, let account = comment.authorID else { return false }
            do {
                try await messages.block(accountID: account)
                return true
            } catch {
                model?.show(toast: String(localized: "Couldn't block @\(comment.handle ?? "")."))
                return false
            }
        }
        followSiteCommentsAccount(for: model)
        hosting.presentationController?.delegate = self
        present(hosting, animated: true)
        // The sheet's first frame is committed with this turn of the run loop.
        DispatchQueue.main.async { signposter.endInterval(Signposts.commentsSheet, sheetInterval) }
    }

    static func mentionOutcome(_ model: SiteCommentsModel) -> String {
        switch model.phase {
        case .off: "off"
        case .failed: "failed"
        case .loading, .thread: model.showsGoneNotice ? "gone" : "found"
        }
    }

    private func endSiteCommentsOpen(_ message: String) {
        guard let interval = siteCommentsUI.openInterval else { return }
        siteCommentsUI.openInterval = nil
        Signposts.signposter.endInterval(Signposts.commentsOpen, interval, "\(message, privacy: .public)")
    }

    private func makeSiteCommentsModel(host: String, openAt: UUID?) -> SiteCommentsModel {
        let startAt = openAt == nil ? siteCommentsUI.cameFrom.removeValue(forKey: host) : nil
        #if DEBUG
        if let fixture = SiteCommentsFixtures.requested {
            let hold = Self.fixtureValue(after: "-PlainTestCommentsTintHold").flatMap(Double.init).map { Duration.seconds($0) }
            let target = Self.fixtureValue(after: "-PlainTestCommentsTarget").flatMap(UUID.init(uuidString:))
            let model = SiteCommentsFixtures.model(
                for: fixture, host: host, tintHold: hold ?? FixedChoices.commentSharedTintHold, openAt: openAt, fixedTarget: target
            )
            let kept = siteCommentsUI.drafts.draft(for: host, as: model.account).text
            if !kept.isEmpty { model.draft = kept }
            return model
        }
        #endif
        let account = siteCommentsAccount()
        let kept = siteCommentsUI.drafts.draft(for: host, as: account)
        let model = SiteCommentsModel(
            host: host, account: account, client: siteCommentsClient(), openAt: openAt, startAt: startAt,
            draft: kept.text, draftOwner: kept.owner
        )
        if let messages = siteCommentsUI.hooks.messages {
            let claims = SiteClaims.shared(for: messages)
            model.claims = claims
            Task { await claims.refresh(ifClaims: host) }
        }
        return model
    }

    /// The client, made on the first tap: its read session, the liked hearts and the feed.
    private func siteCommentsClient() -> LiveSiteCommentsClient {
        if let client = siteCommentsUI.client { return client }
        guard let messages = siteCommentsUI.hooks.messages else { preconditionFailure("Site Comments opened without Messages") }
        let feed = SiteCommentsFeed(client: CommentsClient(session: messages), likes: .shared) { [weak messages] in
            await MainActor.run {
                guard let messages else { return SiteCommentsViewer() }
                // Friends: the people this account talks to, minus the blocked. Used on the
                // phone only; never sent.
                return SiteCommentsViewer(
                    accountID: messages.account.isReady ? messages.account.account?.id : nil,
                    friends: Set(messages.friends.filter { !$0.isBlocked }.map(\.id)), blocked: messages.blockedAccountIDs
                )
            }
        }
        let client = LiveSiteCommentsClient(feed: feed, mentions: messages)
        siteCommentsUI.client = client
        return client
    }

    /// Ties a live sheet to Messages and to the tab it opened over. The page is the tab's committed address (`savedURL`), the
    /// article's with Reader open; a private tab gives none. Nil for a scripted sheet, which sets its own.
    private func wireCommentMentions(_ model: SiteCommentsModel) -> SiteCommentsMentionWiring? {
        #if DEBUG
        if SiteCommentsFixtures.requested != nil { return nil }
        #endif
        guard let messages = siteCommentsUI.hooks.messages else { return nil }
        let tab = currentTab
        return SiteCommentsMentionWiring(model: model, messages: messages) { [weak self, weak tab] in
            guard let tab else { return (nil, false) }
            let reading = self.flatMap { $0.currentTab === tab && $0.isShowingReader ? $0.engineUI.reader.articleURL : nil }
            return (reading ?? tab.savedURL, tab.isPrivate)
        }
    }

    /// A Passport with a handle writes; a banned account reads; anything else is offered sign-in.
    private func siteCommentsAccount() -> SiteCommentsAccount {
        guard let messages = siteCommentsUI.hooks.messages else { return .signedOut }
        switch messages.account {
        case .ready(let account):
            guard let handle = account.handle else { return .signedOut }
            let canSend = siteCommentsUI.hooks.sendInMessages != nil && !messages.conversations.isEmpty
            return .signedIn(handle: handle, hasConversations: canSend)
        case .banned:
            return .banned(rule: messages.bannedRule)
        case .settingUp(let account) where account.handle != nil:
            return .settingUp
        case .loading, .signedOut, .needsHandle, .settingUp, .signInAgain, .updateRequired:
            return .signedOut
        }
    }

    /// While the sheet is open, the composer's place follows the account. Skipped for scripted fixtures, which own their account.
    private func followSiteCommentsAccount(for model: SiteCommentsModel) {
        #if DEBUG
        if SiteCommentsFixtures.requested != nil { return }
        #endif
        guard let messages = siteCommentsUI.hooks.messages, siteCommentsUI.model === model else { return }
        withObservationTracking {
            _ = messages.account
            _ = messages.bannedRule
            _ = messages.conversations.isEmpty
        } onChange: { [weak self, weak model] in
            Task { @MainActor in
                guard let self, let model, self.siteCommentsUI.model === model else { return }
                model.accountChanged(self.siteCommentsAccount())
                self.followSiteCommentsAccount(for: model)
            }
        }
        if case .banned = messages.account, messages.bannedRule == nil {
            Task { _ = try? await messages.banRule() }
        }
    }

    /// Compact: two heights and the grabber. Regular: one centered card (with a medium detent a form sheet hangs from the bottom
    /// edge).
    private static func shape(_ sheet: UISheetPresentationController, compact: Bool) {
        sheet.detents = compact ? [.medium(), .large()] : [.large()]
        sheet.prefersGrabberVisible = compact
    }

    // MARK: UI tests (`-PlainTestComments <state>`, Debug builds)

    #if DEBUG
    private static func fixtureValue(after argument: String) -> String? {
        let arguments = ProcessInfo.processInfo.arguments
        guard let index = arguments.firstIndex(of: argument), index + 1 < arguments.count,
              !arguments[index + 1].hasPrefix("-") else { return nil }
        return arguments[index + 1]
    }

    /// The host a scripted run names (`-PlainTestCommentsHost`): the tests' own pages have no thread.
    private static var fixtureHost: String { fixtureValue(after: "-PlainTestCommentsHost") ?? SiteCommentsFixtures.host }

    /// `-PlainTestCommentsOpen`: the scripted state opens by itself once a page has loaded, for captures.
    func startSiteCommentsFixtureIfRequested() {
        guard SiteCommentsFixtures.requested != nil, ProcessInfo.processInfo.arguments.contains("-PlainTestCommentsOpen") else { return }
        Task { [weak self] in
            let deadline = ContinuousClock.now + .seconds(60)
            while ContinuousClock.now < deadline {
                guard let self else { return }
                if let tab = self.currentTab, tab.url != nil, !tab.isLoading { break }
                try? await Task.sleep(for: .milliseconds(200))
            }
            try? await Task.sleep(for: .seconds(1))
            self?.showSiteComments(host: Self.fixtureHost)
        }
    }
    #endif
}
#endif
