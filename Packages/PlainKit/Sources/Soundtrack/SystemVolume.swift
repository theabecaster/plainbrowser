import BrowserCore
import Foundation
import Observation
#if os(iOS)
import AVFAudio
#endif

/// The device's output volume, for the screens with music: at zero the music is not heard, so
/// the haptic music stops and the music glyph shows Off (`FixedChoices.introHapticsSilentVolume`).
/// It follows the volume buttons both ways. Plain never sets the volume: the glyph opens the
/// system's own slider for that.
///
/// The session is read off the main thread; only the level arrives here. Nothing is observed
/// until a screen with music calls `start`.
@MainActor
@Observable
public final class SystemVolume {
    public static let shared = SystemVolume(source: launchSource(arguments: ProcessInfo.processInfo.arguments))

    /// What reports the level: from any thread, once at start and on every change.
    struct Source: Sendable {
        var start: @Sendable (_ report: @escaping @Sendable (Float) -> Void) -> (any Sendable)?
        /// A stand-in: the level is set by `set` (tests, and Debug launches that ask for it).
        var isFake = false
    }

    /// The last level read; nil before the first.
    public private(set) var level: Float?
    /// The device's volume is at zero: nothing Plain plays is heard. False until known (the glyph
    /// never flashes Off at a run's start).
    public var isSilent: Bool { level.map { $0 <= FixedChoices.introHapticsSilentVolume } ?? false }
    /// The volume is known to be above zero. False until known: the haptic music waits for the
    /// first reading (a few milliseconds; its engine takes longer to start).
    public var isAudible: Bool { level.map { $0 > FixedChoices.introHapticsSilentVolume } ?? false }
    /// The level is a stand-in (`-PlainSystemVolume`): the glyph shows its own slider in place of
    /// the system's, which a simulator cannot draw.
    public var isFake: Bool { source.isFake }

    @ObservationIgnored private let source: Source
    @ObservationIgnored private var token: (any Sendable)?
    @ObservationIgnored private var started = false

    init(source: Source) {
        self.source = source
    }

    /// A stand-in at `level`; nil: not read yet (tests).
    convenience init(fake level: Float?) {
        self.init(source: Source(start: { _ in nil }, isFake: true))
        self.level = level
    }

    /// Starts following the volume. Once per launch; the observation is tiny and stays.
    public func start() {
        guard !started else { return }
        started = true
        let source = source
        Task.detached { [weak self] in
            let token = source.start { level in
                Task { @MainActor in self?.level = level }
            }
            await MainActor.run { self?.token = token }
        }
    }

    /// A stand-in's level (tests, the Debug slider). Does nothing to a real device's volume.
    public func set(_ level: Float) {
        guard source.isFake else { return }
        self.level = level
    }

    nonisolated static func launchSource(arguments: [String]) -> Source {
        #if DEBUG
        // UI tests and the matrix: a stand-in level, since the simulator's volume never changes.
        if let index = arguments.firstIndex(of: "-PlainSystemVolume"), index + 1 < arguments.count, let level = Float(arguments[index + 1]) {
            return Source(start: { report in report(level); return nil }, isFake: true)
        }
        #endif
        return live
    }

    /// The session's `outputVolume`, observed with KVO (Apple: key-value observable).
    nonisolated static let live = Source { report in
        #if os(iOS)
        // The change's own value: the session is never read again here, whatever thread KVO
        // calls back on.
        let observation = AVAudioSession.sharedInstance().observe(\.outputVolume, options: [.initial, .new]) { _, change in
            if let level = change.newValue { report(level) }
        }
        return KVOHolder(observation)
        #else
        return nil
        #endif
    }

    /// Keeps the KVO observation alive; it is never touched again.
    private final class KVOHolder: @unchecked Sendable {
        let held: NSObject
        init(_ held: NSObject) { self.held = held }
    }
}
