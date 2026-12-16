#if os(iOS)
import UIKit

/// The one door every change to the bar's items goes through (b86 and b88 full sets, iPhone Duo:
/// a long press on Tabs began 0.13 s after a page showed; its menu's lift started and dissolved).
/// A bar item set again while a finger is on the bar, or while one of its menus lifts or shows,
/// can take the press or the menu away: the system's bar rebuilds the item's view. So while a
/// press is on a bar or a menu shows, changes are held, the last one of each kind kept, and
/// applied when it ends (lifted finger, cancelled touch, closed menu, the app leaving the
/// front). Never lost, applied once, in arrival order of their first hold. Off the hold, a change
/// runs at once: one Bool read on the hot path (scroll, load).
@MainActor
final class BarItemGate {
    /// What changes: an item's property, the toolbar's items. The latest change of a key wins.
    enum Key: Hashable {
        case hidden(PageButton), enabled(PageButton), menu(PageButton), value(PageButton)
        case buttonVisibility(PageButton), buttonValue(PageButton), buttonMenu(PageButton)
        case toolbarItems, sidebarMenu
    }

    private(set) var isHeld = false
    private var pending: [Key: () -> Void] = [:]
    private var order: [Key] = []
    private var touches = 0
    private var menuCheck: Timer?
    /// Whether one of the bars' menus shows now (`UIContextMenuInteraction.updateVisibleMenu`).
    var menuIsVisible: () -> Bool = { false } { didSet { menuIsVisibleUnset = false } }
    private(set) var menuIsVisibleUnset = true

    /// Runs `change` now, or keeps it (the last of its key) until the hold ends.
    func apply(_ key: Key, _ change: @escaping () -> Void) {
        guard isHeld else { change(); return }
        if pending.updateValue(change, forKey: key) == nil { order.append(key) }
    }

    /// The changes waiting now (tests).
    var pendingCount: Int { pending.count }

    // MARK: The hold

    func touchBegan() {
        touches += 1
        isHeld = true
        menuCheck?.invalidate(); menuCheck = nil
    }

    /// A finger left the bar (lifted or cancelled). The hold lasts while a menu shows: then the
    /// gate looks again every 0.3 s, and only then (never on the hot path).
    func touchEnded() {
        touches = max(0, touches - 1)
        guard touches == 0 else { return }
        releaseWhenNoMenu()
    }

    /// The app leaves the front: every touch and menu is over.
    func appLeftFront() {
        touches = 0
        release()
    }

    private func releaseWhenNoMenu() {
        menuCheck?.invalidate(); menuCheck = nil
        guard menuIsVisible() else { return release() }
        menuCheck = Timer.scheduledTimer(withTimeInterval: 0.3, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.touches == 0, !self.menuIsVisible() else { return }
                self.release()
            }
        }
    }

    private func release() {
        menuCheck?.invalidate(); menuCheck = nil
        isHeld = false
        let changes = order.compactMap { pending[$0] }
        pending = [:]; order = []
        for change in changes { change() }
    }
}

/// Watches touches on a bar without taking part: it never recognizes, never cancels or delays a
/// touch, and lets every other gesture run with it.
final class BarTouchWatcher: UIGestureRecognizer, UIGestureRecognizerDelegate {
    private let began: () -> Void
    private let ended: () -> Void
    private var down = 0

    init(began: @escaping () -> Void, ended: @escaping () -> Void) {
        self.began = began
        self.ended = ended
        super.init(target: nil, action: nil)
        cancelsTouchesInView = false
        delaysTouchesBegan = false
        delaysTouchesEnded = false
        delegate = self
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        if down == 0 { began() }
        down += touches.count
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) { lift(touches.count) }
    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) { lift(touches.count) }

    private func lift(_ count: Int) {
        down = max(0, down - count)
        guard down == 0 else { return }
        ended()
        state = .failed
    }

    override func reset() {
        super.reset()
        if down > 0 { down = 0; ended() }
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool { true }
    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldBeRequiredToFailBy other: UIGestureRecognizer) -> Bool { false }
    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldRequireFailureOf other: UIGestureRecognizer) -> Bool { false }
}
#endif
