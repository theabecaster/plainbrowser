#if os(iOS)
import BrowserCore
import UIKit
import WebKit

/// The one door every change to the bars' items goes through. A bar item set again while a press is on a bar, or while one of its menus shows,
/// can take the press or the menu away: the system's bar rebuilds the item's view. So changes are held meanwhile, the last of each kind, and
/// applied on the main queue's next turn after it ends, once the pressed control has had its touch-up. Off the hold a change runs at once.
@MainActor
final class BarItemGate {
    /// The latest change of a key wins.
    enum Key: Hashable {
        case enabled(PageButton), menu(PageButton), value(PageButton), priority(PageButton)
        case buttonVisibility(PageButton), buttonValue(PageButton), buttonMenu(PageButton)
        case toolbarItems, sidebarMenu, sidebarToggle
    }

    private(set) var isHeld = false
    private var pending: [Key: () -> Void] = [:]
    private var order: [Key] = []
    private var touches = 0
    /// A release scheduled before a newer touch does nothing.
    private var generation = 0
    /// Bumped when a hold begins.
    private var hold = 0
    private var menuCheck: Timer?
    /// `UIContextMenuInteraction.updateVisibleMenu`; asked only while held.
    var menuIsVisible: () -> Bool = { false } { didSet { menuIsVisibleUnset = false } }
    private(set) var menuIsVisibleUnset = true
    /// For layout that depends on the held changes.
    var onRelease: () -> Void = {}
    /// The app left the front.
    var resetWatchers: () -> Void = {}
    /// Tests shorten these.
    var holdLimitSeconds: TimeInterval = FixedChoices.barChangeHoldLimit
    var menuCheckInterval: TimeInterval = 0.3
    /// After a cancelled press, before the first look for a menu.
    var menuLiftGraceSeconds: TimeInterval = FixedChoices.barMenuLiftGrace
    /// Takes the grace's end instead of the clock.
    var liftGraceForTests: ((@escaping @Sendable () -> Void) -> Void)?

    func apply(_ key: Key, _ change: @escaping () -> Void) {
        guard isHeld else { change(); return }
        if pending.updateValue(change, forKey: key) == nil { order.append(key) }
    }

    /// `current` is read when the change is applied, so a held change and its undo leave nothing to set.
    func update<V: Equatable>(_ key: Key, current: @escaping () -> V, to desired: V, _ write: @escaping (V) -> Void) {
        if isHeld {
            apply(key) { if current() != desired { write(desired) } }
        } else if current() != desired {
            write(desired)
        }
    }

    var pendingCount: Int { pending.count }

    /// A touch in a web view never holds the bars' changes.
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
        // A press or a menu whose end the gate misses lets go after `FixedChoices.barChangeHoldLimit`, however many touches came since.
        if first {
            hold &+= 1
            holdLimit(for: hold)
        }
    }

    private func holdLimit(for scheduled: Int) {
        DispatchQueue.main.asyncAfter(deadline: .now() + holdLimitSeconds) { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.isHeld, self.hold == scheduled else { return }
                self.touches = 0
                self.generation &+= 1
                self.resetWatchers()
                self.release()
            }
        }
    }

    /// The release waits for the main queue's next turn, so the pressed control gets its touch-up (and a menu its start) first, and lasts while a
    /// menu shows. A press the system `cancelled` may be a menu starting to lift, which the menu check cannot see yet.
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

    /// Every touch and menu is over.
    func appLeftFront() {
        touches = 0
        generation &+= 1
        resetWatchers()
        if isHeld { release() }
    }

    private func releaseWhenNoMenu() {
        menuCheck?.invalidate(); menuCheck = nil
        // The look for a menu walks the window.
        guard !order.isEmpty, menuIsVisible() else { return release() }
        let scheduled = generation
        menuCheck = Timer.scheduledTimer(withTimeInterval: menuCheckInterval, repeats: true) { [weak self] timer in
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

    /// Still held while they apply: a change that brings newer ones queues them behind.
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

/// Never recognizes, cancels or delays a touch.
final class BarTouchWatcher: UIGestureRecognizer, UIGestureRecognizerDelegate, TouchWatching {
    private let began: () -> Void
    /// `true` when the system cancelled the touches (a menu's lift starts so).
    private let ended: (Bool) -> Void
    private let onBar: (UITouch) -> Bool
    private var down: Set<ObjectIdentifier> = []
    /// On a bar or not: it fails once the last one is over.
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
        // By phase too: a touch's end may never be delivered here.
        received = received.filter { !touches.contains($0) && $0.phase != .ended && $0.phase != .cancelled }
        defer { if received.isEmpty { state = .failed } }
        guard !down.isEmpty else { return }
        down.subtract(touches.map(ObjectIdentifier.init))
        guard down.isEmpty else { return }
        ended(cancelled)
    }

    /// Touches still down were taken away without an end: as a cancel.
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
