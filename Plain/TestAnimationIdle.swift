#if DEBUG
import BrowserCore
import ObjectiveC
import UIKit

/// Isolated UI test runs in Debug builds: a UIKit animation state that UIKit frees before it reports
/// its stop still reports it to XCUITest. Release builds have none of this.
///
/// Why: XCUITest counts `-[UIViewAnimationState animationDidStart:]` against
/// `animationDidStop:finished:` and acts only when the two match. UIKit sometimes frees a state
/// without calling its stop, as when XCUITest's `typeText` detaches its hardware keyboard inside the
/// iPad keyboard's move. The count then never matches again, so every later step waits 60 s for "App
/// animations complete" (docs/decisions.md, "UI test idle stalls").
///
/// How: hooks installed before `UIApplicationMain` give every state that starts a small `Ledger` that
/// counts its open starts.
/// - `liveOpen` counts starts whose state has neither stopped them nor been freed.
/// - A freed state with open starts moves them from `liveOpen` to `phantom`: starts XCTest may still
///   wait for that can never stop.
/// - Synthetic stops are reported only when `liveOpen == 0` and `phantom > 0`: nothing real animates,
///   so any count XCTest still holds is phantom. `flush()` calls
///   `+[XCTAnimationsIdleNotifier animationDidStop]` while `isAnimationInProgress` is true, at most
///   `phantom` times, checking `liveOpen == 0` before each call, then clears `phantom` (XCTest is idle,
///   or never counted those starts). A start that arrives mid-flush keeps the unspent ones.
///
/// Over-reporting (XCTest acting while a UIKit animation state is open) is never acceptable;
/// under-reporting only costs a 60 s wait.
@MainActor
enum TestAnimationIdle {
    private static let notifierName = "XCTAnimationsIdleNotifier"
    private static let startSelector = NSSelectorFromString("animationDidStart:")
    private static let stopSelector = NSSelectorFromString("animationDidStop:finished:")
    nonisolated(unsafe) private static var ledgerKey: UInt8 = 0
    /// Starts, across all states, that have neither stopped nor been freed.
    private static var liveOpen = 0
    /// Open starts of freed states: XCTest may still wait for them, and they can never stop.
    private static var phantom = 0
    private static var flushScheduled = false
    private static var installed = false
    /// Whether the hooks went in before `UIApplicationMain`. Only then has the ledger seen every start; a
    /// late install suppresses synthetic stops for the whole run.
    private static var installedBeforeLaunch = false
    private static var loggedNotifier = false

    /// The open starts of one animation state; freed with it.
    private final class Ledger {
        var open = 0
        deinit {
            let open = open
            guard open > 0 else { return }
            // Always on a later turn of the main queue: a state released inside a wrapped
            // `animationDidStart:` would otherwise run before XCTest's wrapper, which counts after it
            // calls through, has counted the start.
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

    /// Moves a freed state's open starts from `liveOpen` to `phantom`, and schedules a flush if nothing
    /// else is live.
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

    /// Schedules `flush()` on a later turn of the main queue, never inside a stop callback: XCTest's
    /// wrapper may not have decremented its counter yet.
    private static func scheduleFlush() {
        guard !flushScheduled, liveOpen == 0, phantom > 0 else { return }
        flushScheduled = true
        DispatchQueue.main.async { TestAnimationIdle.flush() }
    }

    /// Reports the synthetic stops. Suppressed for the whole run if the hooks were late.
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

    /// Logs `XCTAnimationsIdleNotifier`'s shape (superclasses, ivars, methods, properties) once per run
    /// while `-PlainIdleProbe` is active.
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
