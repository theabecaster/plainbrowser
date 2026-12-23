#if os(iOS)
import BrowserCore
import UIKit
import WebKit

/// The one door every change to the bars' items goes through (b86 and b88 full sets, iPhone Duo:
/// a long press on Tabs began 0.13 s after a page showed; its menu's lift started and dissolved).
/// A bar item set again while a finger (or a pointer's click) is on a bar, or while one of its
/// menus shows, can take the press or the menu away: the system's bar rebuilds the item's view.
/// So while a press is on a bar or a menu shows, changes are held, the last one of each kind kept,
/// and applied once it ends (lifted finger, cancelled touch, closed menu, the app leaving the
/// front), on the next turn of the main queue, after the pressed control has had its touch-up.
/// Never lost, applied once, against the state at that moment (a change and its undo while held
/// leave nothing to do). Off the hold a change runs at once: one Bool read (`isHeld`) decides.
@MainActor
final class BarItemGate {
    /// What changes. The latest change of a key wins.
    enum Key: Hashable {
        case hidden(PageButton), enabled(PageButton), menu(PageButton), value(PageButton)
        case selected(PageButton), badge(PageButton), priority(PageButton)
        case buttonVisibility(PageButton), buttonValue(PageButton), buttonMenu(PageButton)
        case toolbarItems, sidebarMenu, sidebarToggle
    }

    private(set) var isHeld = false
    private var pending: [Key: () -> Void] = [:]
    private var order: [Key] = []
    private var touches = 0
    /// Bumped by every touch: a release scheduled before a newer touch does nothing.
    private var generation = 0
    /// Bumped when a hold begins: its limit counts from then (`holdLimit(for:)`).
    private var hold = 0
    private var menuCheck: Timer?
    /// Whether one of the bars' menus shows now (`UIContextMenuInteraction.updateVisibleMenu`);
    /// asked only while held.
    var menuIsVisible: () -> Bool = { false } { didSet { menuIsVisibleUnset = false } }
    private(set) var menuIsVisibleUnset = true
    /// Runs after held changes were applied: layout that depends on them is worked out again.
    var onRelease: () -> Void = {}
    /// The watchers forget their touches (the app left the front: every touch is over).
    var resetWatchers: () -> Void = {}
    /// The longest a hold lasts (`FixedChoices.barChangeHoldLimit`) and how often an open menu is
    /// looked at; tests shorten them to wait for the event, not the clock.
    var holdLimitSeconds: TimeInterval = FixedChoices.barChangeHoldLimit
    var menuCheckInterval: TimeInterval = 0.3
    /// How long a cancelled press keeps the hold before the first look for a menu
    /// (`FixedChoices.barMenuLiftGrace`).
    var menuLiftGraceSeconds: TimeInterval = FixedChoices.barMenuLiftGrace
    /// Unit tests only: takes the grace's end instead of the clock, for the test to run it.
    var liftGraceForTests: ((@escaping @Sendable () -> Void) -> Void)?

    /// Runs `change` now, or keeps it (the last of its key) until the hold ends.
    func apply(_ key: Key, _ change: @escaping () -> Void) {
        guard isHeld else { change(); return }
        if pending.updateValue(change, forKey: key) == nil { order.append(key) }
    }

    /// Sets a value only when it differs from `current`, read when the change is applied (a held
    /// change and its undo leave nothing to set; never a stale value over a newer one).
    func update<V: Equatable>(_ key: Key, current: @escaping () -> V, to desired: V, _ write: @escaping (V) -> Void) {
        if isHeld {
            apply(key) { if current() != desired { write(desired) } }
        } else if current() != desired {
            write(desired)
        }
    }

    /// The changes waiting now (tests).
    var pendingCount: Int { pending.count }

    /// Whether `view` is a page's (in a web view): a touch there never holds the bars' changes.
    /// One walk up its ancestors (a public type check each), once per touch's start.
    nonisolated static func isOnPage(_ view: UIView) -> Bool {
        var current: UIView? = view
        while let v = current {
            if v is WKWebView { return true }
            current = v.superview
        }
        return false
    }

    // MARK: The hold

    func touchBegan() {
        touches += 1
        generation &+= 1
        let first = !isHeld
        isHeld = true
        menuCheck?.invalidate(); menuCheck = nil
        // Never held for good: a press or a menu whose end the gate misses lets go
        // `FixedChoices.barChangeHoldLimit` after the hold began, however many touches came
        // since, and the bar is as it would have been anyway.
        if first {
            hold &+= 1
            holdLimit(for: hold)
        }
    }

    private func holdLimit(for scheduled: Int) {
        DispatchQueue.main.asyncAfter(deadline: .now() + holdLimitSeconds) { [weak self] in
            MainActor.assumeIsolated {
                // A hold that ended already, or a later one with its own limit: nothing to do.
                guard let self, self.isHeld, self.hold == scheduled else { return }
                self.touches = 0
                self.generation &+= 1
                self.resetWatchers()
                self.release()
            }
        }
    }

    /// A finger left the bar (lifted or cancelled). The release waits for the next turn of the
    /// main queue, so the pressed control gets its touch-up (and a menu its start) first; it lasts
    /// while a menu shows, looked at every 0.3 s, and only then. A press the system `cancelled`
    /// may be a menu starting to lift, which the menu check cannot see yet: the first look waits
    /// `menuLiftGraceSeconds`.
    func touchEnded(cancelled: Bool = false) {
        touches = max(0, touches - 1)
        guard touches == 0 else { return }
        let scheduled = generation
        let release: @Sendable () -> Void = { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.touches == 0, self.generation == scheduled else { return }
                self.releaseWhenNoMenu()
            }
        }
        if cancelled, let liftGraceForTests {
            liftGraceForTests(release)
        } else if cancelled {
            DispatchQueue.main.asyncAfter(deadline: .now() + menuLiftGraceSeconds, execute: release)
        } else {
            DispatchQueue.main.async(execute: release)
        }
    }

    /// The app leaves the front: every touch and menu is over.
    func appLeftFront() {
        touches = 0
        generation &+= 1
        resetWatchers()
        if isHeld { release() }
    }

    private func releaseWhenNoMenu() {
        menuCheck?.invalidate(); menuCheck = nil
        // Nothing held: no menu to look for (the window walk costs only when a change waits).
        guard !order.isEmpty, menuIsVisible() else { return release() }
        let scheduled = generation
        menuCheck = Timer.scheduledTimer(withTimeInterval: menuCheckInterval, repeats: true) { [weak self] timer in
            // An orphaned timer (the gate is gone) stops itself.
            guard let self else { return timer.invalidate() }
            MainActor.assumeIsolated { self.checkMenu(scheduled) }
        }
    }

    private func checkMenu(_ scheduled: Int) {
        guard touches == 0, generation == scheduled else {
            menuCheck?.invalidate(); menuCheck = nil
            return
        }
        guard !menuIsVisible() else { return }
        release()
    }

    /// Applies the held changes one key at a time, still held: a change that brings newer ones
    /// (an update a write sets off) queues them behind, never under an older one.
    private func release() {
        menuCheck?.invalidate(); menuCheck = nil
        guard isHeld else { return }
        let held = !order.isEmpty
        while !order.isEmpty {
            let key = order.removeFirst()
            pending.removeValue(forKey: key)?()
        }
        isHeld = false
        if held { onRelease() }
    }
}

/// Watches touches on a bar without taking part: it never recognizes, never cancels or delays a
/// touch, and lets every other gesture run with it. Fingers and a pointer's clicks alike.
final class BarTouchWatcher: UIGestureRecognizer, UIGestureRecognizerDelegate, TouchWatching {
    private let began: () -> Void
    /// The touches ended: `true` when the system cancelled them (a menu's lift starts so).
    private let ended: (Bool) -> Void
    /// Whether a touch landed on a bar (the window's other touches are not the bars').
    private let onBar: (UITouch) -> Bool
    private var down: Set<ObjectIdentifier> = []
    /// Every touch it was given, on a bar or not: it fails once the last one is over.
    private(set) var received: Set<UITouch> = []

    init(onBar: @escaping (UITouch) -> Bool, began: @escaping () -> Void, ended: @escaping (Bool) -> Void) {
        self.onBar = onBar
        self.began = began
        self.ended = ended
        super.init(target: nil, action: nil)
        cancelsTouchesInView = false
        delaysTouchesBegan = false
        delaysTouchesEnded = false
        allowedTouchTypes = [UITouch.TouchType.direct, .indirect, .indirectPointer, .pencil].map { NSNumber(value: $0.rawValue) }
        delegate = self
    }

    /// The app left the front: no touch is down any more.
    func forget() { down = [] }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        received.formUnion(touches)
        let mine = touches.filter(onBar)
        guard !mine.isEmpty else { return }
        let first = down.isEmpty
        down.formUnion(mine.map(ObjectIdentifier.init))
        if first { began() }
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) { lift(touches, cancelled: false) }
    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) { lift(touches, cancelled: true) }

    private func lift(_ touches: Set<UITouch>, cancelled: Bool) {
        // By phase too: a touch whose end was never delivered here is over all the same.
        received = received.filter { !touches.contains($0) && $0.phase != .ended && $0.phase != .cancelled }
        // Nothing to recognize: back to possible for the next touch.
        defer { if received.isEmpty { state = .failed } }
        guard !down.isEmpty else { return }
        down.subtract(touches.map(ObjectIdentifier.init))
        guard down.isEmpty else { return }
        ended(cancelled)
    }

    /// Touches still down at a reset were taken away without an end: as a cancel.
    override func reset() {
        super.reset()
        received = []
        if !down.isEmpty { down = []; ended(true) }
    }

    override func canPrevent(_ preventedGestureRecognizer: UIGestureRecognizer) -> Bool { false }
    override func canBePrevented(by preventingGestureRecognizer: UIGestureRecognizer) -> Bool { false }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool { true }
    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldBeRequiredToFailBy other: UIGestureRecognizer) -> Bool { false }
    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldRequireFailureOf other: UIGestureRecognizer) -> Bool { false }
}
#endif
