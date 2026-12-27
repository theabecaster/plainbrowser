import Foundation
import QuartzCore
#if canImport(UIKit)
import UIKit
#endif

/// Two or three taps tied to a signature motion's own moments (docs/ui-reference.md, "Haptics",
/// rule 1): private's ink, the notification that sticks. They answer a person's touch, so they are
/// UI haptics like the eight kinds: the system's generators play them and iOS's System Haptics
/// switch rules them. `HapticCue` (Soundtrack, Core Haptics) is the splash's and the intro's only.
public struct HapticFigure: Sendable, Equatable {
    public enum Style: Sendable { case soft, light, medium, rigid }

    public struct Tap: Sendable, Equatable {
        /// Seconds from the motion's first frame.
        public var time: TimeInterval
        public var style: Style
        public var intensity: Double

        public init(time: TimeInterval, style: Style, intensity: Double) {
            self.time = time
            self.style = style
            self.intensity = intensity
        }
    }

    /// A figure is never a buzz.
    public static let mostTaps = 3

    /// For the tests and the log.
    public var name: String
    public var taps: [Tap]

    public init(_ name: String, taps: [Tap]) {
        self.name = name
        self.taps = taps
    }

    /// At most `mostTaps`, in order, each `gap` or more after the one before (two that close are one
    /// event), within a generator's range.
    public func keepsLimits(gap: TimeInterval = Haptic.Timing().minimumGap) -> Bool {
        taps.count <= Self.mostTaps
            && taps.allSatisfy { $0.time >= 0 && (0...1).contains($0.intensity) }
            && zip(taps, taps.dropFirst()).allSatisfy { $1.time - $0.time >= gap }
    }
}

#if canImport(UIKit)
/// Plays one figure at a time, each tap at its own moment on the media clock and through the gates of
/// every haptic (`Haptic.figure`). A tap the main thread is too late for is dropped, never felt late.
/// Keep one per place that plays figures.
@available(iOSApplicationExtension, unavailable)
@MainActor
public final class HapticFigurePlayer {
    /// Two frames at 60 Hz: later than this a tap no longer belongs to what is seen.
    static let latest: TimeInterval = 2.0 / 60

    private var playing: Task<Void, Never>?

    #if DEBUG
    /// Tests: each figure as it starts; nil when one is cancelled with taps still ahead.
    public var recorder: ((HapticFigure?) -> Void)?
    #endif

    public init() {}

    /// Readies the generators for `styles`, as the press that may start the motion begins. Cheap to
    /// repeat (`PrepareFlag`).
    public func prepare(_ styles: [HapticFigure.Style], in view: UIView?) {
        for style in styles { Haptic.prepareFigure(style, in: view) }
    }

    /// Plays `figure` with its time 0 at `begin` (`CACurrentMediaTime()`'s clock). What was still
    /// playing is cancelled. A caller that waits for its motion's first frame asks
    /// `Haptic.isSuppressed` before the wait.
    public func play(_ figure: HapticFigure, in view: UIView?, from begin: CFTimeInterval) {
        cancel()
        guard !Haptic.isSuppressed, !figure.taps.isEmpty else { return }
        #if DEBUG
        recorder?(figure)
        #endif
        prepare(figure.taps.map(\.style), in: view)
        // One that is due is felt now: the rest of the caller's turn may be long.
        let ahead = figure.taps.drop { tap in
            guard tap.time <= 0, abs(CACurrentMediaTime() - begin) <= Self.latest else { return false }
            Haptic.playFigure(tap, in: view)
            return true
        }
        guard !ahead.isEmpty else { return }
        playing = Task { [weak self, weak view] in
            for tap in ahead {
                let due = begin + tap.time
                try? await Task.sleep(for: .seconds(max(0, due - CACurrentMediaTime())), tolerance: .zero)
                guard !Task.isCancelled, self != nil else { return }
                if CACurrentMediaTime() - due <= Self.latest { Haptic.playFigure(tap, in: view) }
            }
            self?.playing = nil
        }
    }

    /// The motion was turned back or dropped: what has not been felt is not.
    public func cancel() {
        guard let playing else { return }
        playing.cancel()
        self.playing = nil
        #if DEBUG
        recorder?(nil)
        #endif
    }
}
#endif
