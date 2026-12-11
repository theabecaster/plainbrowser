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
/// `+[XCTAnimationsIdleNotifier animationDidStop]`. A start counts only once XCTest's wrapper is
/// known to be in the chain, so both count the same starts. XCTest wraps the two callbacks with
/// its own functions (`class_replaceMethod`), so its wrapper is the implementation that lives in
/// XCTAutomationSupport: the one ours replaced (XCTest first), the one IdleProbe's replaces
/// (XCTest between the two), or the outermost one at a start (XCTest last, as in practice: its
/// session starts after launch). Once seen, it stays: XCTest never unwraps. And it never
/// reports more stops than XCTest has open (`isAnimationInProgress`).
@MainActor
enum TestAnimationIdle {
    private static let notifierName = "XCTAnimationsIdleNotifier"
    private static let startSelector = NSSelectorFromString("animationDidStart:")
    private static let stopSelector = NSSelectorFromString("animationDidStop:finished:")
    nonisolated(unsafe) private static var ledgerKey: UInt8 = 0
    /// XCTest's wrapper of `animationDidStart:` is in the chain, around ours or inside it.
    private static var xctestCounts = false
    private static var installed = false

    /// The open starts of one animation state; freed with it.
    private final class Ledger {
        var open = 0
        deinit {
            let open = open
            guard open > 0 else { return }
            // Always on a later turn of the main queue, never inside this free: a state released
            // inside a wrapped `animationDidStart:` would otherwise report its stop before
            // XCTest's wrapper, which counts after it calls through, has counted the start.
            DispatchQueue.main.async { TestAnimationIdle.reportStops(open) }
        }
    }

    static func balanceFreedStatesIfTesting() {
        guard TestIsolation.isActive, !installed,
              let state = NSClassFromString("UIViewAnimationState"),
              let start = class_getInstanceMethod(state, startSelector),
              let stop = class_getInstanceMethod(state, stopSelector) else { return }

        installed = true
        // XCTest wrapped the callbacks before launch finished: ours goes around its wrapper.
        if isXCTest(method_getImplementation(start)) { xctestCounts = true }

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

    /// IdleProbe is about to wrap `animationDidStart:` around `replaced`. When that is XCTest's
    /// wrapper, XCTest sits between ours and the probe's, where no later start can see it.
    static func probeWraps(_ replaced: IMP) {
        if installed, !xctestCounts, isXCTest(replaced) {
            xctestCounts = true
            IdleProbe.note("ledger: XCTest's wrapper is under the probe's; counting from here")
        }
    }

    /// `imp` is XCTest's own function, in XCTAutomationSupport.
    private static func isXCTest(_ imp: IMP) -> Bool {
        var info = Dl_info()
        guard dladdr(UnsafeRawPointer(imp), &info) != 0, let path = info.dli_fname else { return false }
        return String(cString: path).hasSuffix("/XCTAutomationSupport")
    }

    private static func didStart(_ state: AnyObject) {
        if !xctestCounts, let type = NSClassFromString("UIViewAnimationState"),
           let start = class_getInstanceMethod(type, startSelector), isXCTest(method_getImplementation(start)) {
            // XCTest's wrapper is the outermost, so it is around this start, and every one after it.
            xctestCounts = true
            IdleProbe.note("ledger: XCTest's wrapper is in the chain; counting from here")
        }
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
        let before = ask(notifier, inProgress)
        var told = 0
        for _ in 0..<count where ask(notifier, inProgress) {
            tell(notifier, stop)
            told += 1
        }
        IdleProbe.note("ledger: a freed state had \(count) open; reported \(told) stops, xctest busy \(before) then \(ask(notifier, inProgress))")
    }
}
#endif
