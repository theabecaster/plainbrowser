#if os(iOS)
import BrowserCore
import Soundtrack
import UIKit

/// With `-PlainSoundtrack silent` in an isolated run: what the soundtrack did (its audibility,
/// each scene and one-shot, each stop), on a tiny accessibility element in every window, for the
/// UI tests. Nothing otherwise, so the perf gate and the owner's app never make it.
public enum SoundtrackLog {
    public static let identifier = "soundtrackLog"
    private static let views = NSHashTable<UIView>.weakObjects()
    private static var entries: [String] = []
    private static var listening = false

    public static func install(in window: UIWindow) {
        // Read from the arguments alone: no soundtrack object is made unless the run asked for one.
        guard TestIsolation.isActive, Soundtrack.launchMode(arguments: ProcessInfo.processInfo.arguments) == .silent else { return }
        let view = UIView(frame: CGRect(x: 0, y: 0, width: 1, height: 1))
        view.isUserInteractionEnabled = false
        view.isAccessibilityElement = true
        view.accessibilityIdentifier = identifier
        view.accessibilityLabel = "Soundtrack log"
        view.accessibilityValue = value
        window.addSubview(view)
        views.add(view)
        guard !listening else { return }
        listening = true
        Soundtrack.shared.onAudibilityChange = { audibility in
            switch audibility {
            case .off: record("off")
            case .playing: record("playing")
            case let .silent(reason): record("silent:\(reason.rawValue)")
            }
        }
        let events = Soundtrack.shared.events()
        Task { @MainActor in
            for await event in events {
                switch event {
                case let .started(timeline): record(timeline.hasAudio ? "started:audio" : "started:clock")
                case let .scene(_, scene, _): record("scene:\(scene)")
                case let .oneShot(_, _, clip, _, _): record("clip:\(clip)")
                case let .ending(_, ending): record("ending:\(ending)")
                case let .stopped(_, reason): record("stopped:\(reason.rawValue)")
                case .cancelled, .ducked, .latency: break
                }
            }
        }
    }

    private static func record(_ entry: String) {
        entries.append(entry)
        if entries.count > 60 { entries.removeFirst(entries.count - 60) }
        for view in views.allObjects { view.accessibilityValue = value }
    }

    private static var value: String { entries.joined(separator: " ") }
}
#endif
