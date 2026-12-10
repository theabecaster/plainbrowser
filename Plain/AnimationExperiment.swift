#if DEBUG
import ObjectiveC
import SwiftUI
import UIKit

/// `-PlainAnimationExperiment` (Debug builds only): which UIKit animations report their stop.
///
/// XCUITest waits before every action until UIKit's animation states have reported as many stops
/// (`-[UIViewAnimationState animationDidStop:finished:]`) as starts; one that never stops makes
/// every later action wait 60 s (docs/decisions.md, "UI test idle stalls"). This runs one small
/// animation per case on a view in the key window, 6 s after launch, and writes per case how many
/// states started and stopped and whether the completion ran, to `tmp/plain-animation-experiment.log`
/// in the app's container (and the console).
@MainActor
enum AnimationExperiment {
    static let argument = "-PlainAnimationExperiment"
    nonisolated(unsafe) private static var starts = 0
    nonisolated(unsafe) private static var stops = 0
    private static let file = FileManager.default.temporaryDirectory.appendingPathComponent("plain-animation-experiment.log")

    /// `swiftUI` is `Motion.reflow` (`.snappy(duration: 0.3)`, what `Motion.animate` runs); the
    /// other three are the other ways Plain animates a view.
    enum Kind: String { case swiftUI, swiftUISpring, duration, springDuration }

    static func startIfRequested() {
        guard ProcessInfo.processInfo.arguments.contains(argument) else { return }
        countStates()
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(6))
            await runAll()
        }
    }

    private static func runAll() async {
        log("=== experiment pid \(ProcessInfo.processInfo.processIdentifier)")
        for kind in [Kind.swiftUI, .swiftUISpring, .duration, .springDuration] {
            await run("\(kind.rawValue) visible", kind: kind)
            await run("\(kind.rawValue) not in a window", kind: kind, inWindow: false)
            await run("\(kind.rawValue) under a hidden view", kind: kind, setUp: { container, _ in container.isHidden = true })
            await run("\(kind.rawValue) under a clear view", kind: kind, setUp: { container, _ in container.alpha = 0 })
            await run("\(kind.rawValue) hidden mid-flight", kind: kind, mid: { container, _ in container.isHidden = true })
            await run("\(kind.rawValue) removed mid-flight", kind: kind, mid: { container, _ in container.removeFromSuperview() })
            await run("\(kind.rawValue) hidden mid-flight, then shown", kind: kind,
                      mid: { container, _ in container.isHidden = true }, later: { container, _ in container.isHidden = false })
            await run("\(kind.rawValue) hidden mid-flight, then set without animation", kind: kind,
                      mid: { container, _ in container.isHidden = true },
                      later: { _, view in UIView.performWithoutAnimation { view.alpha = 0; view.transform = .identity } })
            await run("\(kind.rawValue) hidden mid-flight, then layer animations removed", kind: kind,
                      mid: { container, _ in container.isHidden = true }, later: { _, view in view.layer.removeAllAnimations() })
        }
        log("=== done")
    }

    private static func run(
        _ name: String, kind: Kind, inWindow: Bool = true,
        setUp: (UIView, UIView) -> Void = { _, _ in },
        mid: ((UIView, UIView) -> Void)? = nil, later: ((UIView, UIView) -> Void)? = nil
    ) async {
        guard let window = keyWindow() else { return log("\(name): no key window") }
        let startsBefore = starts, stopsBefore = stops
        let container = UIView(frame: CGRect(x: 40, y: 200, width: 120, height: 120))
        let view = UIView(frame: container.bounds)
        view.backgroundColor = .systemRed
        container.addSubview(view)
        if inWindow { window.addSubview(container) }
        setUp(container, view)
        let completed = Flag()
        let changes = {
            view.alpha = 0.2
            view.transform = CGAffineTransform(translationX: 0, y: -12).scaledBy(x: 0.94, y: 0.94)
        }
        switch kind {
        case .swiftUI: UIView.animate(.snappy(duration: 0.3), changes: changes) { completed.value = true }
        case .swiftUISpring: UIView.animate(.spring(duration: 0.35, bounce: 0), changes: changes) { completed.value = true }
        case .duration: UIView.animate(withDuration: 0.3, animations: changes) { _ in completed.value = true }
        case .springDuration: UIView.animate(springDuration: 0.3, bounce: 0, animations: changes) { _ in completed.value = true }
        }
        if let mid {
            try? await Task.sleep(for: .milliseconds(60))
            mid(container, view)
        }
        if let later {
            try? await Task.sleep(for: .seconds(1))
            later(container, view)
        }
        try? await Task.sleep(for: .seconds(2))
        let open = (starts - startsBefore) - (stops - stopsBefore)
        log("\(name): starts=\(starts - startsBefore) stops=\(stops - stopsBefore) completion=\(completed.value) \(open > 0 ? "OPEN" : "ok")")
        container.removeFromSuperview()
        try? await Task.sleep(for: .milliseconds(500))
        let openAfter = (starts - startsBefore) - (stops - stopsBefore)
        if openAfter != open { log("  after its container left the window: stops=\(stops - stopsBefore) completion=\(completed.value)") }
    }

    private final class Flag { var value = false }

    private static func keyWindow() -> UIWindow? {
        UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.flatMap(\.windows).first(where: \.isKeyWindow)
    }

    private static func log(_ line: String) {
        print("animation-experiment: \(line)")
        let data = Data((line + "\n").utf8)
        if let handle = try? FileHandle(forWritingTo: file) {
            handle.seekToEndOfFile()
            handle.write(data)
            try? handle.close()
        } else {
            try? data.write(to: file)
        }
    }

    /// Counts every UIKit animation state's start and stop, as XCTest's own counter does.
    private static func countStates() {
        guard let state = NSClassFromString("UIViewAnimationState") else { return }
        let startSelector = NSSelectorFromString("animationDidStart:")
        let stopSelector = NSSelectorFromString("animationDidStop:finished:")
        if let method = class_getInstanceMethod(state, startSelector) {
            typealias Start = @convention(c) (AnyObject, Selector, CAAnimation?) -> Void
            let original = unsafeBitCast(method_getImplementation(method), to: Start.self)
            let block: @convention(block) (AnyObject, CAAnimation?) -> Void = { object, animation in
                starts += 1
                original(object, startSelector, animation)
            }
            method_setImplementation(method, imp_implementationWithBlock(block))
        }
        if let method = class_getInstanceMethod(state, stopSelector) {
            typealias Stop = @convention(c) (AnyObject, Selector, CAAnimation?, Bool) -> Void
            let original = unsafeBitCast(method_getImplementation(method), to: Stop.self)
            let block: @convention(block) (AnyObject, CAAnimation?, Bool) -> Void = { object, animation, finished in
                stops += 1
                original(object, stopSelector, animation, finished)
            }
            method_setImplementation(method, imp_implementationWithBlock(block))
        }
    }
}
#endif
