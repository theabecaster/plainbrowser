#if DEBUG
import ObjectiveC
import QuartzCore
import UIKit

/// `-PlainIdleProbe` (Debug builds only): finds what keeps the app from going idle.
///
/// XCUITest waits for the app's animations before each action, up to 60 s, then logs "App
/// animations complete notification not received". What it waits on is UIKit's own count:
/// XCTAutomationSupport counts `-[UIViewAnimationState animationDidStart:]` against
/// `animationDidStop:finished:`, and the app is idle only when they match. Plain Core Animation
/// (the caret's blink, the glass's matching animations, a `CABasicAnimation` added by hand) is not
/// in that count; a UIKit animation (`UIView.animate`, a property animator, the system's own) is.
///
/// Once a second the probe writes to `tmp/plain-idle-probe.log` in the app's container:
/// - `openState`: a UIKit animation state started 2 s ago or more that has not stopped (exactly
///   what XCUITest waits on), with each of its animations' key path, layer, view chain and the
///   stack that added it;
/// - `animator`: a `UIViewPropertyAnimator` still active after 2 s, with where it was first
///   started or paused;
/// - `anim`: a layer animation on a layer for 2 s or more, in any window (the keyboard's too);
/// - `link` and `updateLink`: a display link still unpaused, or an update link still enabled
///   (`continuous=` says whether it asks for frames), after 2 s.
/// Each repeats every 10 s while it lasts. Read the file with `xcrun simctl get_app_container
/// <udid> <bundle id> data`. UI test runs pass the argument with
/// `TEST_RUNNER_PLAIN_MATRIX_ARGS=-PlainIdleProbe` (`IsolatedApplication.applyMatrixRow`).
@MainActor
enum IdleProbe {
    static let argument = "-PlainIdleProbe"
    /// A state, animation or link this old is reported: past any transition Plain runs.
    static let reportAge: TimeInterval = 2
    static let repeatEvery: TimeInterval = 10

    private static var seen: [String: (first: TimeInterval, reported: TimeInterval)] = [:]
    private static let writer = DispatchQueue(label: "plain.idle-probe")
    private static let file = FileManager.default.temporaryDirectory.appendingPathComponent("plain-idle-probe.log")
    private static var timer: Timer?

    static func startIfRequested() {
        guard ProcessInfo.processInfo.arguments.contains(argument), timer == nil else { return }
        AnimationAddLedger.install()
        ViewAnimationLedger.install()
        AnimatorLedger.install()
        DisplayLinkLedger.install()
        UpdateLinkLedger.install()
        write("=== launch pid \(ProcessInfo.processInfo.processIdentifier)")
        // A hardware keyboard coming or going: iOS then minimizes or restores the software
        // keyboard, whose minimize can leave UIKit animation states open.
        NotificationCenter.default.addObserver(forName: nil, object: nil, queue: nil) { note in
            let name = note.name.rawValue
            guard name.localizedCaseInsensitiveContains("hardwarekeyboard") else { return }
            let now = CACurrentMediaTime()
            Task { @MainActor in write("t=\(fmt(now)) notification \(name) \(keyboardMinimizing())") }
        }
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { _ in
            MainActor.assumeIsolated { sample() }
        }
    }

    /// Whether the probe is currently running (`-PlainIdleProbe`).
    static var isRunning: Bool { timer != nil }

    /// A line from elsewhere in the app (`TestAnimationIdle`), only while the probe runs.
    static func note(_ line: String) {
        guard isRunning else { return }
        write("t=\(fmt(CACurrentMediaTime())) \(line)")
    }

    /// Since when XCTest's own counter has said an animation is in progress: the very flag its
    /// "Wait for <app> to idle" waits on (`+[XCTAnimationsIdleNotifier isAnimationInProgress]`).
    private static var busySince: TimeInterval?
    private static var busyReported: TimeInterval = 0

    static func xctestBusy() -> Bool? {
        guard let notifier = NSClassFromString("XCTAnimationsIdleNotifier"), let meta = object_getClass(notifier) else { return nil }
        let selector = NSSelectorFromString("isAnimationInProgress")
        guard class_respondsToSelector(meta, selector), let imp = class_getMethodImplementation(meta, selector) else { return nil }
        typealias Ask = @convention(c) (AnyClass, Selector) -> Bool
        return unsafeBitCast(imp, to: Ask.self)(notifier, selector)
    }

    private static func xctestLine(now: TimeInterval) -> [String] {
        guard xctestBusy() == true else {
            if let since = busySince, now - since >= reportAge { busySince = nil; return ["xctest idle again after \(fmt(now - since))"] }
            busySince = nil
            return []
        }
        let since = busySince ?? now
        busySince = since
        guard isDue(first: since, reported: busyReported, now: now) else { return [] }
        busyReported = now
        return ["xctest busy age=\(fmt(now - since))"]
    }

    private static func sample() {
        let now = CACurrentMediaTime()
        var lines = xctestLine(now: now)
        lines += ViewAnimationLedger.report(now: now)
        lines += AnimatorLedger.report(now: now)
        lines += layerAnimations(now: now)
        lines += DisplayLinkLedger.report(now: now)
        lines += UpdateLinkLedger.report(now: now)
        if !lines.isEmpty { write("t=\(fmt(now)) " + lines.joined(separator: "\n  ")) }
    }

    /// What the keyboard makes of a hardware keyboard: the text input preference
    /// (`TIPreferencesController.automaticMinimizationEnabled`) and UIKit's answer
    /// (`+[UIKeyboard shouldMinimizeForHardwareKeyboard]`). Private API, Debug probe only.
    private static func keyboardMinimizing() -> String {
        var parts: [String] = []
        if let type = NSClassFromString("TIPreferencesController") as? NSObject.Type,
           type.responds(to: NSSelectorFromString("sharedPreferencesController")),
           let shared = type.perform(NSSelectorFromString("sharedPreferencesController"))?.takeUnretainedValue() as? NSObject,
           shared.responds(to: NSSelectorFromString("automaticMinimizationEnabled")) {
            parts.append("preference=\(shared.value(forKey: "automaticMinimizationEnabled") ?? "-")")
        }
        if let keyboard = NSClassFromString("UIKeyboard") as? NSObject.Type,
           keyboard.responds(to: NSSelectorFromString("shouldMinimizeForHardwareKeyboard")) {
            parts.append("shouldMinimize=\((keyboard as AnyObject).value(forKey: "shouldMinimizeForHardwareKeyboard") ?? "-")")
        }
        return parts.joined(separator: " ")
    }

    /// Whether a line first seen at `first` and last reported at `reported` is due now.
    static func isDue(first: TimeInterval, reported: TimeInterval, now: TimeInterval) -> Bool {
        now - first >= reportAge && now - reported >= repeatEvery
    }

    static func fmt(_ value: Double) -> String { String(format: "%.2f", value) }

    /// Return addresses (cheap to take) named by their symbols, only when a line is written.
    static func symbols(_ addresses: [NSNumber]) -> String {
        addresses.map { number -> String in
            var info = Dl_info()
            guard let pointer = UnsafeRawPointer(bitPattern: number.uintValue), dladdr(pointer, &info) != 0,
                  let name = info.dli_sname else { return String(format: "0x%lx", number.uintValue) }
            return String(cString: name)
        }.joined(separator: " | ")
    }

    // MARK: Layer animations in every window

    private static func layerAnimations(now: TimeInterval) -> [String] {
        var present = Set<String>()
        var lines: [String] = []
        for window in allWindows() {
            walk(window.layer) { layer, key, animation in
                let id = "\(ObjectIdentifier(layer).hashValue)|\(key)|\(ObjectIdentifier(animation).hashValue)"
                present.insert(id)
                var entry = seen[id] ?? (first: now, reported: 0)
                if isDue(first: entry.first, reported: entry.reported, now: now) {
                    entry.reported = now
                    lines.append("anim age=\(fmt(now - entry.first)) key=\(key) \(describe(animation)) on \(describe(layer, in: window))")
                }
                seen[id] = entry
            }
        }
        seen = seen.filter { present.contains($0.key) }
        return lines
    }

    /// Every window in every scene, the keyboard's and the text effects windows included.
    private static func allWindows() -> [UIWindow] {
        var windows = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.flatMap(\.windows)
        let selector = NSSelectorFromString("allWindowsIncludingInternalWindows:onlyVisibleWindows:")
        typealias AllWindows = @convention(c) (AnyClass, Selector, Bool, Bool) -> NSArray
        if let method = class_getClassMethod(UIWindow.self, selector) {
            let all = unsafeBitCast(method_getImplementation(method), to: AllWindows.self)(UIWindow.self, selector, true, false)
            for case let window as UIWindow in all where !windows.contains(window) { windows.append(window) }
        }
        return windows
    }

    private static func walk(_ layer: CALayer, _ visit: (CALayer, String, CAAnimation) -> Void) {
        for key in layer.animationKeys() ?? [] {
            if let animation = layer.animation(forKey: key) { visit(layer, key, animation) }
        }
        if let mask = layer.mask { walk(mask, visit) }
        for sublayer in layer.sublayers ?? [] { walk(sublayer, visit) }
    }

    private static func describe(_ animation: CAAnimation) -> String {
        var parts = ["\(type(of: animation))"]
        if let property = animation as? CAPropertyAnimation { parts.append("path=\(property.keyPath ?? "-")") }
        parts.append("dur=\(fmt(animation.duration)) rep=\(animation.repeatCount) speed=\(animation.speed)")
        if let delegate = animation.delegate { parts.append("delegate=\(type(of: delegate))") }
        return parts.joined(separator: " ")
    }

    private static func describe(_ layer: CALayer, in window: UIWindow) -> String {
        var chain: [String] = []
        var current: CALayer? = layer
        while let item = current, chain.count < 8 {
            if let view = item.delegate as? UIView {
                chain.append("\(type(of: view))\(view.accessibilityIdentifier.map { "#\($0)" } ?? "")")
            } else {
                chain.append("\(type(of: item))")
            }
            current = item.superlayer
        }
        return "\(chain.joined(separator: " < ")) frame=\(layer.frame) window=\(type(of: window))"
    }

    /// The log stops growing at this size: a stall that lasts hours repeats its lines every 10 s.
    private static let largestLog: UInt64 = 32 << 20

    private static func write(_ line: String) {
        let data = Data((line + "\n").utf8)
        let file = file
        let largest = largestLog
        writer.async {
            if let handle = try? FileHandle(forWritingTo: file) {
                if handle.seekToEndOfFile() < largest { handle.write(data) }
                try? handle.close()
            } else {
                try? data.write(to: file)
            }
        }
    }
}

// MARK: - UIKit animation states (what XCUITest counts)

/// Each `UIViewAnimationState` from its first `animationDidStart:` until its starts and stops
/// match, with a short history of both. UIKit starts and stops a block that changed nothing with
/// a nil animation, and XCUITest counts those too, so they count here.
@MainActor
enum ViewAnimationLedger {
    private final class Open {
        /// Weak: a state freed with its count still open is reported once, then dropped.
        weak var state: AnyObject?
        let first = CACurrentMediaTime()
        var reported: TimeInterval = 0
        var count = 0
        var history: [String] = []
        let startedFrom: [NSNumber]
        init(state: AnyObject, startedFrom: [NSNumber]) {
            self.state = state
            self.startedFrom = startedFrom
        }
    }

    /// Held by identifier; the state itself stays alive while UIKit holds it.
    private static var open: [ObjectIdentifier: Open] = [:]
    private static var unmatchedStops = 0
    private static let historyLimit = 12

    /// Wraps both callbacks with blocks (the class is private, so no Swift method can be swapped
    /// in). XCTest wraps them again when its session starts; both wrappers call through.
    nonisolated static func install() {
        guard let state = NSClassFromString("UIViewAnimationState") else { return }
        let startSelector = NSSelectorFromString("animationDidStart:")
        let stopSelector = NSSelectorFromString("animationDidStop:finished:")
        if let method = class_getInstanceMethod(state, startSelector) {
            typealias Start = @convention(c) (AnyObject, Selector, CAAnimation?) -> Void
            nonisolated(unsafe) let replaced = method_getImplementation(method)
            // Called on the main thread at launch (`IdleProbe.startIfRequested`).
            MainActor.assumeIsolated { TestAnimationIdle.probeWraps(replaced) }
            let original = unsafeBitCast(replaced, to: Start.self)
            let block: @convention(block) (AnyObject, CAAnimation?) -> Void = { object, animation in
                // Main thread: UIKit delivers these there.
                nonisolated(unsafe) let stateObject = object, started = animation
                let stack = Array(Thread.callStackReturnAddresses.dropFirst(1).prefix(64))
                MainActor.assumeIsolated { didStart(stateObject, started, stack: stack) }
                original(object, startSelector, animation)
            }
            method_setImplementation(method, imp_implementationWithBlock(block))
        }
        if let method = class_getInstanceMethod(state, stopSelector) {
            typealias Stop = @convention(c) (AnyObject, Selector, CAAnimation?, Bool) -> Void
            let original = unsafeBitCast(method_getImplementation(method), to: Stop.self)
            let block: @convention(block) (AnyObject, CAAnimation?, Bool) -> Void = { object, animation, finished in
                nonisolated(unsafe) let stateObject = object, stopped = animation
                MainActor.assumeIsolated { didStop(stateObject, stopped) }
                original(object, stopSelector, animation, finished)
            }
            method_setImplementation(method, imp_implementationWithBlock(block))
        }
    }

    private static func name(_ animation: CAAnimation?) -> String {
        guard let animation else { return "nil" }
        let path = (animation as? CAPropertyAnimation)?.keyPath ?? "\(type(of: animation))"
        return "\(path) dur=\(IdleProbe.fmt(animation.duration)) speed=\(animation.speed)"
    }

    private static func didStart(_ state: AnyObject, _ animation: CAAnimation?, stack: [NSNumber]) {
        let id = ObjectIdentifier(state)
        let entry = open[id].flatMap { $0.state === state ? $0 : nil } ?? Open(state: state, startedFrom: stack)
        entry.count += 1
        if entry.history.count < historyLimit {
            let added = animation.map { AnimationAddLedger.addition(of: $0) } ?? ""
            entry.history.append("start \(name(animation)) \(added)")
        }
        open[id] = entry
    }

    private static func didStop(_ state: AnyObject, _ animation: CAAnimation?) {
        let id = ObjectIdentifier(state)
        guard let entry = open[id] else {
            unmatchedStops += 1
            return
        }
        if entry.history.count < historyLimit { entry.history.append("stop \(name(animation))") }
        entry.count -= 1
        if entry.count <= 0 { open[id] = nil }
    }

    static func report(now: TimeInterval) -> [String] {
        var lines: [String] = []
        for (id, entry) in open where entry.state == nil {
            open[id] = nil
            lines.append("openState freed with \(entry.count) open, age=\(IdleProbe.fmt(now - entry.first))"
                + "\n    history: \(entry.history.joined(separator: "\n      "))"
                + "\n    first start from: \(IdleProbe.symbols(entry.startedFrom))")
        }
        for entry in open.values where IdleProbe.isDue(first: entry.first, reported: entry.reported, now: now) {
            entry.reported = now
            lines.append("openState age=\(IdleProbe.fmt(now - entry.first)) open=\(entry.count) of \(open.count) states, "
                + "unmatched stops \(unmatchedStops)\n    history: \(entry.history.joined(separator: "\n      "))"
                + "\n    first start from: \(IdleProbe.symbols(entry.startedFrom))")
        }
        return lines
    }
}

/// Where each layer animation was added (`-[CALayer addAnimation:forKey:]`), keyed by the layer's
/// own copy, the object its delegate's callbacks name. Held weakly: entries go with their
/// animations.
enum AnimationAddLedger {
    nonisolated private final class Addition {
        weak var animation: CAAnimation?
        let describe: String
        let addresses: [NSNumber]
        init(animation: CAAnimation, describe: String, addresses: [NSNumber]) {
            self.animation = animation
            self.describe = describe
            self.addresses = addresses
        }
    }

    /// Main thread only (`record` skips other threads).
    nonisolated(unsafe) private static var additions: [Addition] = []

    nonisolated static func install() {
        guard let from = class_getInstanceMethod(CALayer.self, #selector(CALayer.add(_:forKey:))),
              let to = class_getInstanceMethod(CALayer.self, #selector(CALayer.plainProbeAdd(_:forKey:))) else { return }
        method_exchangeImplementations(from, to)
    }

    nonisolated static func record(_ layer: CALayer, key: String?, animation: CAAnimation) {
        guard Thread.isMainThread, let key, let attached = layer.animation(forKey: key) else { return }
        nonisolated(unsafe) let mainLayer = layer
        let chain: [String] = MainActor.assumeIsolated {
            var chain: [String] = []
            var current = mainLayer.delegate as? UIView
            while let item = current, chain.count < 6 {
                chain.append("\(type(of: item))\(item.accessibilityIdentifier.map { "#\($0)" } ?? "")")
                current = item.superview
            }
            return chain
        }
        let describe = "key=\(key) layer=\(type(of: layer)) view=\(chain.joined(separator: " < "))"
        let addresses = Array(Thread.callStackReturnAddresses.dropFirst(2).prefix(60))
        additions.removeAll { $0.animation == nil }
        additions.append(Addition(animation: attached, describe: describe, addresses: addresses))
    }

    /// Where `animation` (a layer's attached copy) was added, if the ledger saw it.
    @MainActor
    static func addition(of animation: CAAnimation) -> String {
        guard let found = additions.last(where: { $0.animation === animation }) else { return "(added unseen)" }
        return "\(found.describe)\n        added from: \(IdleProbe.symbols(found.addresses))"
    }
}

extension CALayer {
    /// Swapped with `addAnimation:forKey:` by `AnimationAddLedger.install()`: calling itself
    /// calls the original.
    @objc nonisolated func plainProbeAdd(_ animation: CAAnimation, forKey key: String?) {
        plainProbeAdd(animation, forKey: key)
        AnimationAddLedger.record(self, key: key, animation: animation)
    }
}

// MARK: - Property animators

/// Every `UIViewPropertyAnimator` from its first start or pause, held weakly: one that stays
/// active (running, or paused like a drag's lift) keeps its UIKit animation state open.
@MainActor
enum AnimatorLedger {
    private final class Record {
        weak var animator: UIViewPropertyAnimator?
        let stack: [NSNumber]
        let first = CACurrentMediaTime()
        var reported: TimeInterval = 0
        init(animator: UIViewPropertyAnimator, stack: [NSNumber]) {
            self.animator = animator
            self.stack = stack
        }
    }

    private static var records: [Record] = []

    /// Swaps `startAnimation` and `pauseAnimation` (an init swap would break ARC's rules for init
    /// methods).
    static func install() {
        let pairs = [
            (#selector(UIViewPropertyAnimator.startAnimation as (UIViewPropertyAnimator) -> () -> Void),
             #selector(UIViewPropertyAnimator.plainProbeStart)),
            (#selector(UIViewPropertyAnimator.pauseAnimation), #selector(UIViewPropertyAnimator.plainProbePause)),
        ]
        for (original, replacement) in pairs {
            guard let from = class_getInstanceMethod(UIViewPropertyAnimator.self, original),
                  let to = class_getInstanceMethod(UIViewPropertyAnimator.self, replacement) else { continue }
            method_exchangeImplementations(from, to)
        }
    }

    static func record(_ animator: UIViewPropertyAnimator) {
        records.removeAll { $0.animator == nil }
        guard !records.contains(where: { $0.animator === animator }) else { return }
        records.append(Record(animator: animator, stack: Array(Thread.callStackReturnAddresses.dropFirst(2).prefix(24))))
    }

    static func report(now: TimeInterval) -> [String] {
        records.removeAll { $0.animator == nil }
        var lines: [String] = []
        for record in records {
            guard let animator = record.animator, animator.state == .active,
                  IdleProbe.isDue(first: record.first, reported: record.reported, now: now) else { continue }
            record.reported = now
            lines.append("animator age=\(IdleProbe.fmt(now - record.first)) running=\(animator.isRunning) "
                + "fraction=\(animator.fractionComplete) from: \(IdleProbe.symbols(record.stack))")
        }
        return lines
    }
}

extension UIViewPropertyAnimator {
    /// Swapped with `startAnimation` and `pauseAnimation` by `AnimatorLedger.install()`.
    @objc func plainProbeStart() {
        AnimatorLedger.record(self)
        plainProbeStart()
    }

    @objc func plainProbePause() {
        AnimatorLedger.record(self)
        plainProbePause()
    }
}

// MARK: - Display links and update links

/// Every display link made through `+[CADisplayLink displayLinkWithTarget:selector:]`, held
/// weakly: a link the run loop let go of (invalidated) drops out.
@MainActor
enum DisplayLinkLedger {
    private final class Record {
        weak var link: CADisplayLink?
        let target: String, selector: String, stack: [NSNumber]
        let first = CACurrentMediaTime()
        var reported: TimeInterval = 0
        init(link: CADisplayLink, target: String, selector: String, stack: [NSNumber]) {
            self.link = link
            self.target = target
            self.selector = selector
            self.stack = stack
        }
    }

    private static var records: [Record] = []

    static func install() {
        let original = NSSelectorFromString("displayLinkWithTarget:selector:")
        let replacement = #selector(CADisplayLink.plainProbeDisplayLink(withTarget:selector:))
        guard let from = class_getClassMethod(CADisplayLink.self, original),
              let to = class_getClassMethod(CADisplayLink.self, replacement) else { return }
        method_exchangeImplementations(from, to)
    }

    nonisolated static func record(_ link: CADisplayLink, target: Any, selector: Selector) {
        let targetName = "\(type(of: target))"
        let selectorName = NSStringFromSelector(selector)
        let stack = Array(Thread.callStackReturnAddresses.dropFirst(2).prefix(8))
        // The link crosses to the main actor only to be held weakly there.
        nonisolated(unsafe) let held = link
        let add: @Sendable () -> Void = {
            MainActor.assumeIsolated {
                records.removeAll { $0.link == nil }
                records.append(Record(link: held, target: targetName, selector: selectorName, stack: stack))
            }
        }
        if Thread.isMainThread { add() } else { DispatchQueue.main.async(execute: add) }
    }

    static func report(now: TimeInterval) -> [String] {
        records.removeAll { $0.link == nil }
        var lines: [String] = []
        for record in records {
            guard let link = record.link, !link.isPaused,
                  IdleProbe.isDue(first: record.first, reported: record.reported, now: now) else { continue }
            record.reported = now
            lines.append("link age=\(IdleProbe.fmt(now - record.first)) target=\(record.target) selector=\(record.selector) "
                + "from: \(IdleProbe.symbols(record.stack))")
        }
        return lines
    }
}

extension CADisplayLink {
    /// Swapped with `displayLinkWithTarget:selector:` by `DisplayLinkLedger.install()`: calling
    /// itself calls the original.
    @objc nonisolated class func plainProbeDisplayLink(withTarget target: Any, selector: Selector) -> CADisplayLink {
        let link = plainProbeDisplayLink(withTarget: target, selector: selector)
        DisplayLinkLedger.record(link, target: target, selector: selector)
        return link
    }
}

/// Every `UIUpdateLink` enabled (`setEnabled:`), held weakly with where it was enabled from: one
/// that stays enabled asks for frames, as a running display link does.
@MainActor
enum UpdateLinkLedger {
    private final class Record {
        weak var link: UIUpdateLink?
        let stack: [NSNumber]
        let first = CACurrentMediaTime()
        var reported: TimeInterval = 0
        init(link: UIUpdateLink, stack: [NSNumber]) {
            self.link = link
            self.stack = stack
        }
    }

    private static var records: [Record] = []

    static func install() {
        guard let from = class_getInstanceMethod(UIUpdateLink.self, NSSelectorFromString("setEnabled:")),
              let to = class_getInstanceMethod(UIUpdateLink.self, #selector(UIUpdateLink.plainProbeSetEnabled(_:))) else { return }
        method_exchangeImplementations(from, to)
    }

    static func enabled(_ link: UIUpdateLink, _ on: Bool) {
        records.removeAll { $0.link == nil || $0.link === link }
        guard on else { return }
        records.append(Record(link: link, stack: Array(Thread.callStackReturnAddresses.dropFirst(2).prefix(10))))
    }

    static func report(now: TimeInterval) -> [String] {
        records.removeAll { $0.link == nil }
        var lines: [String] = []
        for record in records {
            guard let link = record.link, link.isEnabled,
                  IdleProbe.isDue(first: record.first, reported: record.reported, now: now) else { continue }
            record.reported = now
            lines.append("updateLink age=\(IdleProbe.fmt(now - record.first)) continuous=\(link.requiresContinuousUpdates) "
                + "from: \(IdleProbe.symbols(record.stack))")
        }
        return lines
    }
}

extension UIUpdateLink {
    /// Swapped with `setEnabled:` by `UpdateLinkLedger.install()`.
    @objc func plainProbeSetEnabled(_ on: Bool) {
        plainProbeSetEnabled(on)
        UpdateLinkLedger.enabled(self, on)
    }
}
#endif
