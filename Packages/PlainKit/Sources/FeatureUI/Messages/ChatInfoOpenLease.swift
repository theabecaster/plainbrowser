#if os(iOS)
import UIKit

/// What is open over Info for the gallery's items (the viewer, Quick Look, Share): the one owner
/// of an open's life (lead, 2026-12-11). Ten review rounds found the same class of fault: something
/// open, or opening, outliving the item it showed. The lease opens only when nothing else is open
/// or opening, knows what it holds and from which tab, and is revoked the moment that no longer
/// shows: hidden in that turn, dismissed as soon as UIKit lets it be (a dismissal asked for during
/// a presentation is dropped by UIKit, so it waits for the presentation's end).
@MainActor
final class ChatInfoOpenLease {
    /// What an open holds: one item (Quick Look, Share), or the viewer, which pages through many
    /// photos and is asked for the messages it holds.
    enum Holds: Equatable {
        case item(String)
        case viewer
    }

    private weak var host: UIViewController?
    /// The controller this lease presented; nothing else over Info is ever closed by it.
    private weak var presented: UIViewController?
    private(set) var holds: Holds?
    private(set) var tab: ChatGalleryTab?
    private(set) var presenting = false
    private var revokedWhilePresenting = false

    /// Told when the lease ends (the viewer's pictures stop).
    var onRevoke: (() -> Void)?
    /// Told when a presentation or a close completes (tests wait for it).
    var onChange: (() -> Void)?

    init(host: UIViewController) {
        self.host = host
    }

    /// Nothing is open or opening over Info: a second open (two held taps let go apart) is
    /// dropped, as UIKit would refuse it without a word (review code-14).
    var canOpen: Bool { host?.presentedViewController == nil && !presenting }

    /// The lease's open, while it is on screen or coming.
    var isOpen: Bool { presented != nil && host?.presentedViewController === presented }

    /// Presents `controller` holding `holds`, from `tab`. False when something is already open or
    /// opening, or UIKit refuses (Info off screen or leaving): nothing is held then.
    @discardableResult
    func open(_ controller: UIViewController, holding holds: Holds, from tab: ChatGalleryTab, animated: Bool) -> Bool {
        guard let host, canOpen else { return false }
        self.holds = holds
        self.tab = tab
        presented = controller
        presenting = true
        host.present(controller, animated: animated) { [weak self] in
            guard let self else { return }
            self.presenting = false
            if self.revokedWhilePresenting {
                self.revokedWhilePresenting = false
                self.dismiss()
            }
            self.onChange?()
        }
        guard host.presentedViewController === controller else {
            end()
            return false
        }
        return true
    }

    /// Whether what the lease holds still shows in `shownTab` (`ids` and `messages` are what shows
    /// there now). A lease from another tab is checked when that tab's list changes.
    func stillHeld(in shownTab: ChatGalleryTab, ids: Set<String>, messages: Set<UUID>) -> Bool {
        guard isOpen, let holds, shownTab == tab else { return true }
        switch holds {
        case .item(let id):
            return ids.contains(id)
        case .viewer:
            // The viewer holds every photo it can page to: any of them covered or gone ends it.
            guard let viewer = presented as? MediaViewerController else { return true }
            return viewer.messages.isSubset(of: messages)
        }
    }

    /// Revokes the lease if what it holds no longer shows in `shownTab`.
    func check(_ shownTab: ChatGalleryTab, ids: Set<String>, messages: Set<UUID>) {
        if !stillHeld(in: shownTab, ids: ids, messages: messages) { revoke() }
    }

    /// Ends what is open at once: hidden in this turn, dismissed now or as its presentation ends.
    func revoke() {
        onRevoke?()
        guard isOpen, let presented, !presented.isBeingDismissed else {
            end()
            return
        }
        holds = nil
        tab = nil
        if presenting {
            presented.view.alpha = 0
            revokedWhilePresenting = true
            return
        }
        dismiss()
    }

    private func end() {
        holds = nil
        tab = nil
        presented = nil
        presenting = false
        revokedWhilePresenting = false
    }

    private func dismiss() {
        guard let presented, host?.presentedViewController === presented, !presented.isBeingDismissed else {
            end()
            return
        }
        let done: () -> Void = { [weak self] in self?.onChange?() }
        if let viewer = presented as? MediaViewerController {
            viewer.closeNow(then: done)
        } else {
            presented.dismiss(animated: false, completion: done)
        }
        end()
    }
}
#endif
