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
/// How: every state that starts gets a small `Ledger` tied to it, recording `open` starts (started
/// once XCTest's start wrapper is in the chain) separately from `uncounted` starts (started before
/// it). XCTest wraps the two callbacks with its own functions (`class_replaceMethod`), so each
/// wrapper is an implementation living in XCTAutomationSupport: the one ours replaced (XCTest
/// first), the one IdleProbe's replaces (XCTest between the two), or the outermost one when a
/// callback fires (XCTest last, as in practice: its session starts after launch). Once seen, it
/// stays: XCTest never unwraps.
///
/// A stop on a state first consumes its `open` count. If none are open and it instead consumes an
/// `uncounted` start (or arrives with no open start at all) while XCTest's stop wrapper is in the
/// chain, XCTest received a stop whose start it never counted, so global `xctestDeficit` grows by
/// 1. When a state is freed with `open` starts left, `reportStops(_:)` first pays down
/// `xctestDeficit` (skipping that many synthetic stops), and only reports the remainder to
/// `+[XCTAnimationsIdleNotifier animationDidStop]` under `isAnimationInProgress`.
///
/// Why the deficit matters: `isAnimationInProgress` only proves some animation is open, not that
/// XCTest still holds the freed state's count. If A starts before XCTest wraps (`A.uncounted = 1`),
/// B starts after (`B.open = 1`, XCTest = 1), A stops while B is open (XCTest = 0, `deficit = 1`),
/// C starts (`C.open = 1`, XCTest = 1), and B is freed while C still moves, B's freed start pays
/// the deficit (`deficit = 0`) and reports 0 stops, leaving XCTest at 1 until C stops. Over-
/// reporting hides live motion and is never acceptable; under-reporting can only cost a 60 s wait.
@MainActor
enum TestAnimationIdle {
    private static let notifierName = "XCTAnimationsIdleNotifier"
    private static let startSelector = NSSelectorFromString("animationDidStart:")
    private static let stopSelector = NSSelectorFromString("animationDidStop:finished:")
    nonisolated(unsafe) private static var ledgerKey: UInt8 = 0
    /// XCTest's wrapper of `animationDidStart:` is in the chain, around ours or inside it.
    private static var xctestCounts = false
    /// XCTest's wrapper of `animationDidStop:finished:` is in the chain, around ours or inside it.
    private static var xctestStops = false
    /// Unmatched stops XCTest already received without a counted start; paid by freed `open`
    /// starts before any synthetic `animationDidStop` is emitted.
    private static var xctestDeficit = 0
    private static var installed = false

    /// The open starts of one animation state; freed with it.
    private final class Ledger {
        /// Starts counted by XCTest (started once `xctestCounts` became true).
        var open = 0
        /// Starts observed before `xctestCounts` became true (not counted by XCTest).
        var uncounted = 0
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
        if isXCTest(method_getImplementation(stop)) { xctestStops = true }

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

    /// IdleProbe is about to wrap `animationDidStart:` around `replaced` (and
    /// `animationDidStop:finished:` right after). When XCTest's wrapper sits there, it is between
    /// ours and the probe's, where no later callback can see it as outermost.
    static func probeWraps(_ replaced: IMP) {
        guard installed else { return }
        if !xctestCounts, isXCTest(replaced) {
            xctestCounts = true
            IdleProbe.note("ledger: XCTest's wrapper is under the probe's; counting from here")
        }
        if !xctestStops, isXCTestOutermost(stopSelector) {
            xctestStops = true
            IdleProbe.note("ledger: XCTest's stop wrapper is under the probe's")
        }
    }

    /// `imp` is XCTest's own function, in XCTAutomationSupport.
    private static func isXCTest(_ imp: IMP) -> Bool {
        var info = Dl_info()
        guard dladdr(UnsafeRawPointer(imp), &info) != 0, let path = info.dli_fname else { return false }
        return String(cString: path).hasSuffix("/XCTAutomationSupport")
    }

    /// Whether XCTest's own function is the current outermost implementation of `selector`.
    private static func isXCTestOutermost(_ selector: Selector) -> Bool {
        guard let type = NSClassFromString("UIViewAnimationState"),
              let method = class_getInstanceMethod(type, selector) else { return false }
        return isXCTest(method_getImplementation(method))
    }

    private static func didStart(_ state: AnyObject) {
        if !xctestCounts, isXCTestOutermost(startSelector) {
            // XCTest's wrapper is the outermost, so it is around this start, and every one after it.
            xctestCounts = true
            IdleProbe.note("ledger: XCTest's wrapper is in the chain; counting from here")
        }
        let ledger = objc_getAssociatedObject(state, &ledgerKey) as? Ledger ?? {
            let made = Ledger()
            objc_setAssociatedObject(state, &ledgerKey, made, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
            return made
        }()
        if xctestCounts {
            ledger.open += 1
        } else {
            ledger.uncounted += 1
        }
    }

    private static func didStop(_ state: AnyObject) {
        if !xctestStops, isXCTestOutermost(stopSelector) {
            // XCTest's stop wrapper is the outermost, so it sees this stop and every one after it.
            xctestStops = true
            IdleProbe.note("ledger: XCTest's stop wrapper is in the chain")
        }
        let ledger = objc_getAssociatedObject(state, &ledgerKey) as? Ledger
        if let ledger {
            if ledger.open > 0 {
                ledger.open -= 1
                return
            }
            if ledger.uncounted > 0 {
                ledger.uncounted -= 1
                if xctestStops {
                    xctestDeficit += 1
                    IdleProbe.note("ledger: unmatched stop for uncounted start; deficit now \(xctestDeficit)")
                }
                return
            }
        }
        // No ledger, or a ledger with neither `open` nor `uncounted` starts left. If XCTest's stop
        // wrapper is not in the chain yet, XCTest did not receive this stop. If it is, XCTest
        // received a stop for which we recorded no start: either UIKit stopped a state without ever
        // starting it, or the start ran before `balanceFreedStatesIfTesting()` installed. When
        // XCTest wrapped after us (the usual case), it never unwraps and cannot have counted that
        // earlier start; even when XCTest had already wrapped before us, we cannot tell a start
        // after XCTest's install from one before it or a stop with no start at all. Because
        // under-reporting can only cost a 60 s wait while over-reporting hides live motion, any
        // such wrapped stop adds to the deficit.
        if xctestStops {
            xctestDeficit += 1
            let reason = ledger == nil ? "no ledger" : "no open start"
            IdleProbe.note("ledger: unmatched stop (\(reason)); deficit now \(xctestDeficit)")
        }
    }

    /// Reports `count` stops to XCTest's counter, first paying any `xctestDeficit` from unmatched
    /// stops XCTest already received, and never past the starts it has open.
    private static func reportStops(_ count: Int) {
        let paid = min(count, xctestDeficit)
        if paid > 0 {
            xctestDeficit -= paid
            let skipped = count == paid ? "; skipped all stops" : ""
            IdleProbe.note("ledger: paid \(paid) of deficit (now \(xctestDeficit)) from freed state with \(count) open\(skipped)")
        }
        let remaining = count - paid
        guard remaining > 0 else { return }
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
        while told < remaining, ask(notifier, inProgress) {
            tell(notifier, stop)
            told += 1
        }
        let detail = paid > 0 ? " (\(remaining) after deficit)" : ""
        IdleProbe.note("ledger: a freed state had \(count) open\(detail); reported \(told) stops, xctest busy \(before) then \(ask(notifier, inProgress))")
    }
}
#endif
