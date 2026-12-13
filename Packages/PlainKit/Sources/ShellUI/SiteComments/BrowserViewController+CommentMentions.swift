#if canImport(UIKit)
import BrowserCore
import FeatureUI
import Messages
import MessagesCore
import UIKit
import WebEngine

// Comment mentions in the window (docs/research/comment-mentions-design.md §3): a mention row's
// tap, and a mention card's tap in the chat.

extension BrowserViewController: CommentMentionWindow {
    public var isReadyForCommentMention: Bool {
        Self.isReadyForCommentMention(canOpenMessages: canOpenMessages, restoreDone: session.tabs.isRestoreDone)
    }

    /// Ready once Messages can open and the saved tabs' restore has ended, with them or without
    /// (a failed read): a route never waits on a restore that will not come (independent round
    /// 36, item 1). A window whose restore failed shows its fallback tab, which arriving content
    /// takes; tabs read in late join the window's (`EngineTabs.sessionLoadedLate`).
    nonisolated static func isReadyForCommentMention(canOpenMessages: Bool, restoreDone: Bool) -> Bool {
        canOpenMessages && restoreDone
    }

    public func whenReadyForCommentMention(_ body: @escaping @MainActor () -> Void) {
        if isReadyForCommentMention { return body() }
        siteCommentsUI.mentionReadyWaiters.append(body)
    }

    /// One of `isReadyForCommentMention`'s parts changed (launch done, on screen, a Messages zoom
    /// ended, the saved tabs in late): in the turn the window is ready, before any touch or key
    /// it handles next, the routes waiting for it take their mark.
    func noteCommentMentionReadiness() {
        guard !siteCommentsUI.mentionReadyWaiters.isEmpty, isReadyForCommentMention else { return }
        let waiters = siteCommentsUI.mentionReadyWaiters
        siteCommentsUI.mentionReadyWaiters = []
        for body in waiters { body() }
    }

    /// The tab on screen, the switcher and the address field: what a person starting something
    /// else changes. Sheets are left out: the window's own (an update intro) may come meanwhile,
    /// and every sheet gives way to the route anyway.
    public var commentMentionMark: AnyHashable {
        AnyHashable([currentTab?.id.uuidString ?? "", isShowingGallery ? "gallery" : "", isEditingAddress ? "editing" : ""])
    }

    /// What the person started in this window (design §3, "the person starts something else
    /// first"): a tap, a key or an edit in any field anywhere in the window
    /// (`PersonActivityWatcher`), a shortcut, Back or Forward, the address field or the switcher
    /// opened, and a link or form followed, or Back or Forward in a page (the pool's counts). Each only grows, so the sum changes with any of them.
    public var commentMentionActions: Int {
        siteCommentsUI.personActions &+ session.pool.tappedNavigations &+ session.pool.historyNavigations
    }

    /// The person started something in the window.
    func notePersonAction() {
        siteCommentsUI.personActions &+= 1
    }

    /// Watches the window for the person's taps, keys and typing, once it has one.
    func watchPersonActivity() {
        guard siteCommentsUI.activityWatcher == nil, let window = view.window else { return }
        let watcher = PersonActivityWatcher()
        watcher.onAction = { [weak self] in self?.notePersonAction() }
        watcher.watch(window)
        siteCommentsUI.activityWatcher = watcher
    }

    /// A mention row's tap, checked: whatever covers the window gives way (a sheet, the switcher,
    /// Messages on a phone, the address field), then the page loads as content arriving from
    /// outside Plain in a regular tab with no opener (the window's fallback on screen, else a new
    /// tab; from the private side the window changes mode first), then the thread opens over it
    /// at the comment. Beside the page (the side pane) Messages stays, stepping out of Full Width
    /// when `cause` is still current.
    public func openCommentMention(
        _ target: CommentMentionTarget, check: @escaping @MainActor () -> Bool, otherwise: @escaping @MainActor () -> Void,
        signpost: CommentMentionSignpost, cause: PaneCause
    ) {
        guard let url = target.page ?? URL(string: "https://\(target.host)/") else { return otherwise() }
        let root = navigationController ?? self
        let hasSheet = root.presentedViewController != nil
        let effectiveCause: PaneCause = switch cause {
        case .user where hasSheet: .late(sidePaneUI.ticket(), door: "commentMention")
        case .user, .late: cause
        }
        let open = { [weak self] in
            guard let self else { return }
            // The check again, in the turn that opens the tab.
            guard check() else { return otherwise() }
            let openContent = {
                if self.isShowingGallery { self.dismissGalleryFading() }
                self.endAddressEditing()
                let tab = self.tabForArrivingContent(private: false)
                tab.load(url)
                tab.markArrivedFromOutside()
                self.siteCommentsUI.mentionOpen = signpost
                self.showSiteComments(host: target.host, openAt: target.comment)
            }
            switch effectiveCause {
            case .user:
                self.givePageItsRoom(for: .outside, animated: false, cause: effectiveCause)
                openContent()
            case .late(let ticket, let door):
                self.sidePaneUI.finish(LateWork(ticket: ticket), door: door, content: openContent, pane: {
                    self.givePageItsRoom(for: .outside, animated: false, cause: .late(ticket, door: door))
                })
            }
        }
        if let sheet = root.presentedViewController, !sheet.isBeingDismissed {
            root.dismiss(animated: true, completion: open)
        } else if let sheet = root.presentedViewController, let transition = sheet.transitionCoordinator {
            // Already going (a swipe down): once it has gone.
            transition.animate(alongsideTransition: nil) { _ in open() }
        } else {
            open()
        }
    }

    /// A mention row's chat path: as a notification's tap (`openMessagesFromNotification`), with
    /// the route's check again in the turn that opens the chat, once a sheet has given way.
    public func openCommentMentionChat(conversationID: String?, check: @escaping @MainActor () -> Bool, cause: PaneCause) {
        let deferredCause: PaneCause = switch cause {
        case .user: .late(sidePaneUI.ticket(), door: "commentMention.chat")
        case .late: cause
        }
        afterSheetsClose { [weak self] in
            guard let self, check() else { return }
            if let conversationID {
                _ = self.openMessages(conversationID: conversationID, cause: deferredCause)
            } else {
                _ = self.showMessages(cause: deferredCause)
            }
        }
    }

    /// The card in the chat (design §3, "The card in the chat"): a mention card opens its kept
    /// page only while its chat is, right now, an accepted DM whose peer is not blocked (Codex
    /// round 46, item 2); otherwise it still opens the comment at the site's root (`page: nil`).
    /// Nil for any other card.
    static func mentionCardTarget(
        _ card: MessageCard, in conversationID: String, service: MessagesService
    ) -> (host: String, comment: UUID, page: URL?)? {
        guard let mention = card.commentMention, let named = SiteCommentLink.target(of: card.url) else { return nil }
        let allowed = CommentMentionRoute.Environment.unblockedAcceptedDM(conversationID: conversationID, in: service) != nil
        let page = allowed ? mention.page.flatMap { CommentMentionRules.page($0.absoluteString, host: named.host) } : nil
        return (named.host, named.comment, page)
    }

    func messagesMentionCard(_ post: MessagesPost) -> (host: String, comment: UUID, page: URL?)? {
        guard let model = messagesModel as? MessagesServiceModel,
              let item = model.engineMessage(post.message, in: post.conversation),
              case .card(let card, _) = item.content else { return nil }
        return Self.mentionCardTarget(card, in: item.conversationID, service: model.service)
    }
}
#endif
