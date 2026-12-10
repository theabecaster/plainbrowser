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
/// How: each state counts its open starts in a small object tied to it. When the state is freed
/// with starts still open, that object reports one stop per open start to XCTest's own counter,
/// `+[XCTAnimationsIdleNotifier animationDidStop]`. A start counts only once XCTest has wrapped
/// the callbacks (it does when its session starts, after launch), so both count the same starts;
/// and it never reports more stops than XCTest has open (`isAnimationInProgress`).
@MainActor
enum TestAnimationIdle {
    private static let notifierName = "XCTAnimationsIdleNotifier"
    private static let startSelector = NSSelectorFromString("animationDidStart:")
    private static let stopSelector = NSSelectorFromString("animationDidStop:finished:")
    nonisolated(unsafe) private static var ledgerKey: UInt8 = 0
    /// Our wrapper of `animationDidStart:`: when the method's implementation is no longer it,
    /// XCTest has wrapped it.
    nonisolated(unsafe) private static var ownStart: IMP?

    /// The open starts of one animation state; freed with it.
    private final class Ledger {
        var open = 0
        deinit {
            let open = open
            guard open > 0 else { return }
            if Thread.isMainThread {
                MainActor.assumeIsolated { TestAnimationIdle.reportStops(open) }
            } else {
                DispatchQueue.main.async { TestAnimationIdle.reportStops(open) }
            }
        }
    }

    /// Call after `IdleProbe.startIfRequested()`: its wrapper then sits inside this one, so a
    /// replaced implementation can only be XCTest's.
    static func balanceFreedStatesIfTesting() {
        guard TestIsolation.isActive, ownStart == nil,
              let state = NSClassFromString("UIViewAnimationState"),
              let start = class_getInstanceMethod(state, startSelector),
              let stop = class_getInstanceMethod(state, stopSelector) else { return }

        typealias Start = @convention(c) (AnyObject, Selector, CAAnimation?) -> Void
        let originalStart = unsafeBitCast(method_getImplementation(start), to: Start.self)
        let startBlock: @convention(block) (AnyObject, CAAnimation?) -> Void = { object, animation in
            // UIKit calls both on the main thread.
            nonisolated(unsafe) let stateObject = object
            MainActor.assumeIsolated { didStart(stateObject) }
            originalStart(object, startSelector, animation)
        }
        let startIMP = imp_implementationWithBlock(startBlock)
        ownStart = startIMP
        method_setImplementation(start, startIMP)

        typealias Stop = @convention(c) (AnyObject, Selector, CAAnimation?, Bool) -> Void
        let originalStop = unsafeBitCast(method_getImplementation(stop), to: Stop.self)
        let stopBlock: @convention(block) (AnyObject, CAAnimation?, Bool) -> Void = { object, animation, finished in
            nonisolated(unsafe) let stateObject = object
            MainActor.assumeIsolated { didStop(stateObject) }
            originalStop(object, stopSelector, animation, finished)
        }
        method_setImplementation(stop, imp_implementationWithBlock(stopBlock))
    }

    /// XCTest counts starts: its wrapper is around ours and its counter is loaded.
    private static var xctestCounts: Bool {
        guard let state = NSClassFromString("UIViewAnimationState"),
              let start = class_getInstanceMethod(state, startSelector) else { return false }
        return method_getImplementation(start) != ownStart && NSClassFromString(notifierName) != nil
    }

    private static func didStart(_ state: AnyObject) {
        guard xctestCounts else { return }
        let ledger = objc_getAssociatedObject(state, &ledgerKey) as? Ledger ?? {
            let made = Ledger()
            objc_setAssociatedObject(state, &ledgerKey, made, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
            return made
        }()
        ledger.open += 1
    }

    private static func didStop(_ state: AnyObject) {
        guard let ledger = objc_getAssociatedObject(state, &ledgerKey) as? Ledger, ledger.open > 0 else { return }
        ledger.open -= 1
    }

    /// Reports `count` stops to XCTest's counter, never past the starts it has open.
    private static func reportStops(_ count: Int) {
        guard let notifier = NSClassFromString(notifierName), let meta = object_getClass(notifier) else { return }
        let inProgress = NSSelectorFromString("isAnimationInProgress")
        let stop = NSSelectorFromString("animationDidStop")
        guard let askIMP = class_getMethodImplementation(meta, inProgress),
              let stopIMP = class_getMethodImplementation(meta, stop),
              class_respondsToSelector(meta, inProgress), class_respondsToSelector(meta, stop) else { return }
        typealias Ask = @convention(c) (AnyClass, Selector) -> Bool
        typealias Tell = @convention(c) (AnyClass, Selector) -> Void
        let ask = unsafeBitCast(askIMP, to: Ask.self)
        let tell = unsafeBitCast(stopIMP, to: Tell.self)
        for _ in 0..<count where ask(notifier, inProgress) {
            tell(notifier, stop)
        }
    }
}
#endif
