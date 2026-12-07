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
            // The app's footprint once the music has played a while, and once it is gone.
            guard audibility == .playing || audibility == .off else { return }
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(audibility == .playing ? 3 : 1.5))
                record("\(audibility == .playing ? "memPlaying" : "memOff"):\(footprintMB)")
            }
        }
        // `-PlainIntroHaptics fake`: what the haptic companion handed to its recorder.
        // `live-log` (the device proofs): what the real engine was asked and what it answered.
        switch HapticCompanion.launchMode(arguments: ProcessInfo.processInfo.arguments) {
        case .fake: HapticCompanion.shared.onLog = { record($0) }
        case .liveLog: HapticCompanion.shared.onLog = { record("haptics:" + $0.replacingOccurrences(of: " ", with: "_")) }
        case .off, .live: break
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
                case let .muted(_, muted): record(muted ? "music:muted" : "music:unmuted")
                case let .firstBuffer(_, ms): record("firstBuffer:\(ms)ms")
                case let .held(_, held, _): record(held ? "music:held" : "music:rejoined")
                case .cancelled, .ducked, .latency, .reanchored: break
                }
            }
        }
    }

    private static func record(_ entry: String) {
        entries.append(entry)
        if entries.count > 120 { entries.removeFirst(entries.count - 120) }
        for view in views.allObjects { view.accessibilityValue = value }
    }

    private static var value: String { entries.joined(separator: " ") }

    /// The process's physical footprint in MB (what Xcode's memory gauge shows), one decimal.
    private static var footprintMB: String {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
        }
        guard result == KERN_SUCCESS else { return "?" }
        return String(format: "%.1f", Double(info.phys_footprint) / 1_048_576)
    }
}
#endif
