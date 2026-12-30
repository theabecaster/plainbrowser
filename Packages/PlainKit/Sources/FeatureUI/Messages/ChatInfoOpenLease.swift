#if os(iOS)
import UIKit

/// What is open over Info for the gallery's items (the viewer, Quick Look, Share): the one owner of
/// an open's life, so nothing open, or opening, outlives the item it shows. It opens only when
/// nothing else is open or opening, knows what it holds and from which tab, and is revoked the
/// moment that no longer shows.
@MainActor
final class ChatInfoOpenLease {
    /// What an open holds: one item (Quick Look, Share), or the viewer, which pages through many and
    /// is asked for the messages it holds.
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
    /// Bumped on every `open`, so a stale presentation completion never clears a newer open.
    private var openToken = 0

    /// Told when the lease ends (the viewer's pictures stop).
    var onRevoke: (() -> Void)?
    /// Told when a presentation or a close completes (tests wait for it).
    var onChange: (() -> Void)?

    init(host: UIViewController) {
        self.host = host
    }

    /// Nothing is open or opening over Info: a second open (two held taps let go apart) is dropped, as
    /// UIKit would refuse it silently.
    var canOpen: Bool { host?.presentedViewController == nil && !presenting }

    /// The lease's open, while it is on screen or coming.
    var isOpen: Bool { presented != nil && host?.presentedViewController === presented }

    /// Presents `controller` holding `holds`, from `tab`. False when something is already open or
    /// opening, or UIKit refuses (Info off screen or leaving): nothing is held then.
    @discardableResult
    func open(_ controller: UIViewController, holding holds: Holds, from tab: ChatGalleryTab, animated: Bool) -> Bool {
        guard let host, canOpen else { return false }
        openToken += 1
        let token = openToken
        self.holds = holds
        self.tab = tab
        presented = controller
        presenting = true
        revokedWhilePresenting = false
        host.present(controller, animated: animated) { [weak self] in
            guard let self, self.openToken == token, self.presented != nil else { return }
            self.presenting = false
            if self.revokedWhilePresenting {
                self.revokedWhilePresenting = false
                // Next turn, after UIKit finishes tearing down the presentation transition.
                DispatchQueue.main.async { [weak self] in self?.dismissWhenStill() }
            }
            self.onChange?()
        }
        guard host.presentedViewController === controller else {
            end()
            return false
        }
        onChange?()
        return true
    }

    /// Whether what the lease holds still shows in `shownTab`, given what shows there now (`ids`) and
    /// what just left it (`left`). For the viewer only what left is looked at, never its whole list.
    func stillHeld(in shownTab: ChatGalleryTab, ids: Set<String>, left: [ChatGalleryItem]) -> Bool {
        guard isOpen, let holds, shownTab == tab else { return true }
        switch holds {
        case .item(let id):
            return ids.contains(id)
        case .viewer:
            // The viewer holds every photo it can page to: any of them covered or gone ends it.
            guard let viewer = presented as? MediaViewerController else { return true }
            return !left.contains { $0.media.map { viewer.mediaIDs.contains($0.id) } ?? false }
        }
    }

    /// Revokes the lease if what it holds no longer shows in `shownTab`.
    func check(_ shownTab: ChatGalleryTab, ids: Set<String>, left: [ChatGalleryItem]) {
        guard isOpen else {
            if holds != nil || tab != nil || presented != nil || presenting || revokedWhilePresenting { end() }
            return
        }
        if !stillHeld(in: shownTab, ids: ids, left: left) { revoke() }
    }

    /// Ends what is open at once: hidden in this turn, with anything it opened itself (the viewer's own
    /// Share); dismissed when no transition is under way, as UIKit drops a dismissal asked for during
    /// one (a presentation, or a swipe-down that may be cancelled).
    func revoke() {
        onRevoke?()
        guard let presented, host?.presentedViewController === presented else {
            end()
            return
        }
        holds = nil
        tab = nil
        for controller in chain(from: presented) { controller.view.alpha = 0 }
        // The viewer stops decoding and playing now, not at its close.
        (presented as? MediaViewerController)?.silenceNow()
        dismissWhenStill()
    }

    /// `controller` and everything presented over it.
    private func chain(from controller: UIViewController) -> [UIViewController] {
        var chain = [UIViewController]()
        var next: UIViewController? = controller
        while let current = next {
            chain.append(current)
            next = current.presentedViewController
        }
        return chain
    }

    private func dismissWhenStill() {
        guard let presented, host?.presentedViewController === presented else {
            end()
            return
        }
        if presenting {
            // Our presentation's end asks again on the next turn (`open`).
            revokedWhilePresenting = true
            return
        }
        let moving = chain(from: presented)
        if let coordinator = moving.lazy.compactMap(\.transitionCoordinator).first {
            // Asked again on the turn after the transition ends (finished or cancelled), once UIKit has
            // cleared the coordinator.
            let scheduled = coordinator.animate(alongsideTransition: nil) { [weak self] _ in
                DispatchQueue.main.async { self?.dismissWhenStill() }
            }
            if !scheduled { DispatchQueue.main.async { [weak self] in self?.dismissWhenStill() } }
            return
        }
        if moving.contains(where: { $0.isBeingPresented || $0.isBeingDismissed }) {
            // A transition with no coordinator to wait on (not animated): the next turn.
            DispatchQueue.main.async { [weak self] in self?.dismissWhenStill() }
            return
        }
        let done: () -> Void = { [weak self] in self?.onChange?() }
        if let viewer = presented as? MediaViewerController {
            viewer.closeNow(then: done)
        } else {
            host?.dismiss(animated: false, completion: done)
        }
        end()
    }

    private func end() {
        holds = nil
        tab = nil
        presented = nil
        presenting = false
        revokedWhilePresenting = false
        onChange?()
    }
}
#endif
