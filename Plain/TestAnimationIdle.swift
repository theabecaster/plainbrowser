#if DEBUG
import BrowserCore
import ObjectiveC
import UIKit

/// Isolated UI test runs in Debug builds: a UIKit animation state that UIKit frees before it
/// reports its stop still reports it to XCUITest. Release builds have none of this.
///
/// Why: XCUITest counts `-[UIViewAnimationState animationDidStart:]` against
/// `animationDidStop:finished:` and acts only when the two match. UIKit sometimes cuts a state's
/// animations off and frees the state without calling its stop. Seen on the iPad: the keyboard's
/// 0.38 s move (its shortcuts bar and glass) when XCUITest's `typeText` detaches its hardware
/// keyboard inside it. Nothing is left moving, but the count never matches again, so every later
/// step waits 60 s for "App animations complete" (docs/decisions.md, "UI test idle stalls").
///
/// How: installed in `Plain/main.swift` before `UIApplicationMain` so every UIKit animation start
/// the app makes is observed from the first callback (an idempotent fallback in `AppDelegate`
/// installs before `IdleProbe` if the early lookup ever misses, and suppresses synthetic stops for
/// the whole run so an unseen start can never cause over-reporting). Every state that starts gets a
/// small `Ledger` tied to it that counts its open starts.
///
/// One rule, needing no knowledge of how or when XCTest counts:
/// - Global `liveOpen` counts starts observed whose state has neither stopped them nor been freed.
/// - A start increments its state's `open` count and `liveOpen`.
/// - A stop decrements its state's `open` count and `liveOpen` (only if that state has open
///   starts).
/// - A freed state with open starts subtracts them from `liveOpen` and adds them to `phantom`
///   (starts XCTest may still be waiting for that can never stop), always on a later main-queue
///   turn.
/// - Synthetic stops are reported only when `liveOpen == 0` and `phantom > 0`: then nothing real
///   is animating as far as UIKit's animation states go, so any count XCTest still holds is
///   phantom. When `liveOpen` drops to 0 (on a stop or a free) with `phantom > 0`, a flush is
///   scheduled on a later main-queue turn. On that turn, while `liveOpen == 0` and
///   `+[XCTAnimationsIdleNotifier isAnimationInProgress]` is true, call
///   `+[XCTAnimationsIdleNotifier animationDidStop]` at most `phantom` times, re-checking
///   `liveOpen == 0` before each call; then set `phantom = 0` (once XCTest is idle, any remaining
///   phantom no longer matters; if a start arrived synchronously mid-flush, the unspent phantom
///   stops stay until `liveOpen` returns to 0).
/// - When a start arrives, nothing is cancelled or reset: any scheduled flush re-checks
///   `liveOpen == 0`.
/// Over-reporting (XCTest acting while a UIKit animation state is still open) is never acceptable;
/// under-reporting can only cost a 60 s wait.
///
/// Walk-throughs:
/// (a) A freed state while another animation runs:
///     A and B both start (`A.open = 1`, `B.open = 1`, `liveOpen = 2`). A frees without stopping:
///     on a later main-queue turn `didFree(open: 1)` subtracts 1 from `liveOpen` (`2 -> 1`) and
///     adds 1 to `phantom` (`0 -> 1`). Because `liveOpen == 1`, no flush runs and no synthetic
///     stop is reported while B animates. When B stops (`B.open = 0`, `liveOpen = 0`), a flush is
///     scheduled; on that later turn `liveOpen == 0` and `phantom == 1`, so `flush()` calls
///     `animationDidStop` while `isAnimationInProgress` is true and sets `phantom = 0`.
/// (b) Pre-wrapper starts whose stops arrive later:
///     A starts before XCTest wraps `UIViewAnimationState` (`A.open = 1`, `liveOpen = 1`, XCTest =
///     0). XCTest wraps; B starts (`B.open = 1`, `liveOpen = 2`, XCTest = 1) and frees without
///     stopping (`liveOpen = 1`, `phantom = 1`). Because A is still live (`liveOpen == 1`), no
///     synthetic stop is reported meanwhile. When A's stop arrives later (`A.open = 0`,
///     `liveOpen = 0`), XCTest's own stop wrapper drops XCTest `1 -> 0` (idle); on the next turn
///     `flush()` sees `isAnimationInProgress == false`, reports 0 stops, and sets `phantom = 0`.
///     (Had A stopped earlier while B still ran, XCTest dropped `1 -> 0` then and B's later free
///     with `liveOpen == 0` also sees `isAnimationInProgress == false` and reports 0 stops; had a
///     third animation C also been running, `liveOpen > 0` blocks any report until C stops.)
/// (c) A freed state with nothing else running:
///     A starts (`A.open = 1`, `liveOpen = 1`, XCTest = 1) and frees without stopping. On a later
///     main-queue turn `didFree(open: 1)` drops `liveOpen` `1 -> 0`, sets `phantom = 1`, and
///     schedules `flush()`. On that later turn `liveOpen == 0`, `phantom == 1`, and
///     `isAnimationInProgress` is true: `flush()` calls `animationDidStop` once (XCTest `1 -> 0`,
///     now idle), stops because `isAnimationInProgress` is false (and the budget of 1 is spent),
///     and sets `phantom = 0`.
@MainActor
enum TestAnimationIdle {
    private static let notifierName = "XCTAnimationsIdleNotifier"
    private static let startSelector = NSSelectorFromString("animationDidStart:")
    private static let stopSelector = NSSelectorFromString("animationDidStop:finished:")
    nonisolated(unsafe) private static var ledgerKey: UInt8 = 0
    /// Starts observed across all `UIViewAnimationState` instances that have neither stopped nor
    /// finished freeing. Synthetic stops are never reported while this is above zero.
    private static var liveOpen = 0
    /// Open starts from freed states that XCTest may still be waiting for and that can never stop.
    private static var phantom = 0
    private static var flushScheduled = false
    private static var installed = false
    /// Whether the hooks installed in `Plain/main.swift` before `UIApplicationMain`. Only then has
    /// the ledger observed every UIKit animation start in the process; a late fallback install
    /// suppresses synthetic stops for the whole run so an unseen start cannot cause over-reporting.
    private static var installedBeforeLaunch = false
    private static var loggedNotifier = false

    /// The open starts of one animation state; freed with it.
    private final class Ledger {
        var open = 0
        deinit {
            let open = open
            guard open > 0 else { return }
            // Always on a later turn of the main queue, never inside this free: a state released
            // inside a wrapped `animationDidStart:` would otherwise run before XCTest's wrapper,
            // which counts after it calls through, has counted the start.
            DispatchQueue.main.async { TestAnimationIdle.didFree(open: open) }
        }
    }

    static func balanceFreedStatesIfTesting(beforeLaunch: Bool = false) {
        guard TestIsolation.isActive, !installed,
              let state = NSClassFromString("UIViewAnimationState"),
              let start = class_getInstanceMethod(state, startSelector),
              let stop = class_getInstanceMethod(state, stopSelector) else { return }

        installed = true
        installedBeforeLaunch = beforeLaunch

        typealias Start = @convention(c) (AnyObject, Selector, CAAnimation?) -> Void
        let originalStart = unsafeBitCast(method_getImplementation(start), to: Start.self)
        let startBlock: @convention(block) (AnyObject, CAAnimation?) -> Void = { object, animation in
            // UIKit calls both on the main thread.
            nonisolated(unsafe) let stateObject = object
            MainActor.assumeIsolated { didStart(stateObject) }
            originalStart(object, startSelector, animation)
        }
        method_setImplementation(start, imp_implementationWithBlock(startBlock))

        typealias Stop = @convention(c) (AnyObject, Selector, CAAnimation?, Bool) -> Void
        let originalStop = unsafeBitCast(method_getImplementation(stop), to: Stop.self)
        let stopBlock: @convention(block) (AnyObject, CAAnimation?, Bool) -> Void = { object, animation, finished in
            nonisolated(unsafe) let stateObject = object
            MainActor.assumeIsolated { didStop(stateObject) }
            originalStop(object, stopSelector, animation, finished)
        }
        method_setImplementation(stop, imp_implementationWithBlock(stopBlock))
    }

    private static func didStart(_ state: AnyObject) {
        logNotifierOnce()
        let ledger = objc_getAssociatedObject(state, &ledgerKey) as? Ledger ?? {
            let made = Ledger()
            objc_setAssociatedObject(state, &ledgerKey, made, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
            return made
        }()
        ledger.open += 1
        liveOpen += 1
    }

    private static func didStop(_ state: AnyObject) {
        logNotifierOnce()
        guard let ledger = objc_getAssociatedObject(state, &ledgerKey) as? Ledger,
              ledger.open > 0 else { return }
        ledger.open -= 1
        liveOpen -= 1
        if liveOpen == 0, phantom > 0 {
            scheduleFlush()
        }
    }

    /// Runs on a later main-queue turn when a state's `Ledger` is freed with open starts: moves
    /// them from `liveOpen` to `phantom` and schedules a flush if nothing else is live.
    private static func didFree(open: Int) {
        liveOpen -= open
        guard installedBeforeLaunch else {
            IdleProbe.note("ledger: suppressed \(open) phantom stop(s) (installed after launch)")
            return
        }
        phantom += open
        IdleProbe.note("ledger: freed state added \(open) phantom (phantom \(phantom), liveOpen \(liveOpen))")
        if liveOpen == 0 {
            scheduleFlush()
        }
    }

    /// Schedules `flush()` on a later turn of the main queue, never inside a stop callback (whose
    /// XCTest wrapper may not have decremented its counter yet).
    private static func scheduleFlush() {
        guard !flushScheduled, liveOpen == 0, phantom > 0 else { return }
        flushScheduled = true
        DispatchQueue.main.async { TestAnimationIdle.flush() }
    }

    /// Reports synthetic stops only when `liveOpen == 0` and `phantom > 0`, bounded by `phantom`
    /// and `isAnimationInProgress`, re-checking `liveOpen == 0` before each call. Suppressed for
    /// the whole run if the hooks did not install before `UIApplicationMain`.
    private static func flush() {
        flushScheduled = false
        guard installedBeforeLaunch else {
            phantom = 0
            return
        }
        guard liveOpen == 0, phantom > 0 else { return }
        logNotifierOnce()

        guard let notifier = NSClassFromString(notifierName), let meta = object_getClass(notifier) else {
            let dropped = phantom
            phantom = 0
            IdleProbe.note("ledger: flush dropped \(dropped) phantom (notifier \(notifierName) not found)")
            return
        }
        let inProgress = NSSelectorFromString("isAnimationInProgress")
        let stop = NSSelectorFromString("animationDidStop")
        guard let askIMP = class_getMethodImplementation(meta, inProgress),
              let stopIMP = class_getMethodImplementation(meta, stop),
              class_respondsToSelector(meta, inProgress), class_respondsToSelector(meta, stop) else {
            let dropped = phantom
            phantom = 0
            IdleProbe.note("ledger: flush dropped \(dropped) phantom (notifier missing selectors)")
            return
        }

        typealias Ask = @convention(c) (AnyClass, Selector) -> Bool
        typealias Tell = @convention(c) (AnyClass, Selector) -> Void
        let ask = unsafeBitCast(askIMP, to: Ask.self)
        let tell = unsafeBitCast(stopIMP, to: Tell.self)
        let budget = phantom
        phantom = 0
        let before = ask(notifier, inProgress)
        var told = 0
        while told < budget, liveOpen == 0, ask(notifier, inProgress) {
            tell(notifier, stop)
            told += 1
        }
        if liveOpen != 0 {
            // A start arrived synchronously during a stop callback: keep the unspent phantom stops
            // so they flush once `liveOpen` returns to 0.
            phantom += budget - told
        }
        if IdleProbe.isRunning {
            let after = ask(notifier, inProgress)
            IdleProbe.note("ledger: flushed \(told) of \(budget) phantom stop(s); xctest busy \(before) -> \(after), liveOpen \(liveOpen), phantom \(phantom)")
        }
        if liveOpen == 0, phantom > 0 {
            scheduleFlush()
        }
    }

    /// Logs `XCTAnimationsIdleNotifier`'s superclass chain, ivars, methods, and properties (on
    /// both the class and its metaclass) once per run while `-PlainIdleProbe` is active.
    private static func logNotifierOnce() {
        guard !loggedNotifier, IdleProbe.isRunning, let cls = NSClassFromString(notifierName) else { return }
        loggedNotifier = true
        var chain: [String] = []
        var current: AnyClass? = cls
        while let type = current {
            chain.append(String(cString: class_getName(type)))
            current = class_getSuperclass(type)
        }
        IdleProbe.note("ledger: notifier superclass chain: \(chain.joined(separator: " -> "))")
        IdleProbe.note("ledger: notifier ivars: \(describeIvars(of: cls))")
        IdleProbe.note("ledger: notifier instance methods: \(describeMethods(of: cls))")
        IdleProbe.note("ledger: notifier instance properties: \(describeProperties(of: cls))")
        if let meta = object_getClass(cls) {
            IdleProbe.note("ledger: notifier metaclass ivars: \(describeIvars(of: meta))")
            IdleProbe.note("ledger: notifier class methods: \(describeMethods(of: meta))")
            IdleProbe.note("ledger: notifier class properties: \(describeProperties(of: meta))")
        }
    }

    private static func describeIvars(of cls: AnyClass) -> String {
        var count: UInt32 = 0
        guard let list = class_copyIvarList(cls, &count) else { return "none" }
        defer { free(list) }
        guard count > 0 else { return "none" }
        return (0..<Int(count)).map { i in
            let ivar = list[i]
            let name = ivar_getName(ivar).map { String(cString: $0) } ?? "?"
            let type = ivar_getTypeEncoding(ivar).map { String(cString: $0) } ?? "?"
            return "\(name)(\(type))"
        }.joined(separator: ", ")
    }

    private static func describeMethods(of cls: AnyClass) -> String {
        var count: UInt32 = 0
        guard let list = class_copyMethodList(cls, &count) else { return "none" }
        defer { free(list) }
        guard count > 0 else { return "none" }
        return (0..<Int(count)).map { i in
            let method = list[i]
            let name = NSStringFromSelector(method_getName(method))
            let type = method_getTypeEncoding(method).map { String(cString: $0) } ?? "?"
            return "\(name)(\(type))"
        }.joined(separator: ", ")
    }

    private static func describeProperties(of cls: AnyClass) -> String {
        var count: UInt32 = 0
        guard let list = class_copyPropertyList(cls, &count) else { return "none" }
        defer { free(list) }
        guard count > 0 else { return "none" }
        return (0..<Int(count)).map { i in
            let prop = list[i]
            let name = String(cString: property_getName(prop))
            let attrs = property_getAttributes(prop).map { String(cString: $0) } ?? "?"
            return "\(name)(\(attrs))"
        }.joined(separator: ", ")
    }
}
#endif
