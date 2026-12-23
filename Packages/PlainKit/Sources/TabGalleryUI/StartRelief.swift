#if canImport(UIKit)
import DesignSystem
import QuartzCore
import UIKit

/// The start screen's parts going into the paper and coming out of it (`StartReliefMotion`), played
/// by Core Animation: prepared pictures of the light (`StartReliefArt`) over the live views, and
/// nothing but opacities moving. Every value on the layers is the motion's end, so a motion that is
/// taken off, or never played, leaves the screen as it should be. At rest its layers are clear.
@MainActor
final class StartRelief {
    typealias Part = StartReliefMotion.Part

    /// One opacity (or shadow opacity) that follows a part's share.
    struct Track {
        let layer: CALayer
        var path = "opacity"
        /// The value of the live view at rest.
        var full: Double = 1
        /// The value as a share of `full`.
        let value: @Sendable (StartReliefMotion.Pose) -> Double

        /// Color that comes in at `rank` (1 first).
        static func color(_ layer: CALayer, rank: Double, full: Double = 1) -> Track {
            Track(layer: layer, full: full) { StartReliefMotion.through($0.cover, rank: rank) }
        }
    }

    /// One shape as the start screen shows it now, in the host's points.
    struct Shape {
        var art: StartReliefArt.Part
        var tracks: [Track]
        /// Drawn under the live views: Search's color, filling from its middle.
        var fill: (path: CGPath, color: CGColor)?
    }

    /// The start screen as it is now: what the pictures show, and the layers that move.
    struct Scene {
        var shapes: [Part: Shape]
        /// The words that fade by themselves.
        var words: [Part: [CALayer]]
        var look: StartReliefArt.Look
        var scale: CGFloat
        /// Everything the pictures show, in words.
        var key: String
    }

    private struct Lit {
        let shade = CALayer(), sheen = CALayer(), fill = CALayer()
    }

    private weak var host: UIView?
    /// The light over the live views, the fill under them.
    private let over = CALayer(), under = CALayer()
    private var lit: [Part: Lit] = [:]
    private var tracks: [Part: [Track]] = [:]
    private var legs: [Part: StartReliefMotion.Leg] = [:]

    private(set) var key: String?
    private(set) var bytes = 0
    private var making: Task<Void, Never>?
    private var makingKey: String?

    private static let animationKey = "plain.relief"

    /// - Parameter content: the host's subview with the live parts; the light goes over it.
    init(host: UIView, content: UIView) {
        self.host = host
        for layer in [over, under] { layer.actions = Self.still }
        host.layer.insertSublayer(under, below: content.layer)
        host.layer.insertSublayer(over, above: content.layer)
    }

    // MARK: Pictures

    /// Whether the pictures show exactly `key`.
    func isReady(for key: String) -> Bool { self.key == key }

    /// Makes the pictures `scene` needs, off the main thread, unless they are here or on their way.
    /// Never while a motion plays: the caller asks at idle.
    func prepare(_ scene: Scene, completion: (() -> Void)? = nil) {
        guard scene.key != key, scene.key != makingKey else { return }
        making?.cancel()
        makingKey = scene.key
        let art = scene.shapes.mapValues(\.art), look = scene.look, scale = scene.scale
        making = Task { [weak self] in
            let made = await Self.make(art, look: look, scale: scale)
            guard !Task.isCancelled, let self, self.makingKey == scene.key else { return }
            self.makingKey = nil
            self.making = nil
            guard let made else { return }
            self.install(made, scene)
            completion?()
        }
    }

    @concurrent
    private static func make(
        _ parts: [Part: StartReliefArt.Part], look: StartReliefArt.Look, scale: CGFloat
    ) async -> [Part: StartReliefArt.Pictures]? {
        var made: [Part: StartReliefArt.Pictures] = [:]
        for (part, art) in parts {
            guard !Task.isCancelled, let pictures = StartReliefArt.pictures(art, look: look, scale: scale) else { return nil }
            made[part] = pictures
        }
        return made
    }

    /// Lets the pictures go: a memory warning, the background, a look that is gone. The live views
    /// stand at rest.
    func drop() {
        making?.cancel()
        making = nil
        makingKey = nil
        guard key != nil else { return }
        settle(up: true)
        for own in lit.values { for layer in [own.shade, own.sheen, own.fill] { layer.removeFromSuperlayer() } }
        lit = [:]
        tracks = [:]
        key = nil
        bytes = 0
    }

    private func install(_ made: [Part: StartReliefArt.Pictures], _ scene: Scene) {
        drop()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for (part, shape) in scene.shapes {
            guard let pictures = made[part] else { continue }
            let own = Lit()
            for (layer, picture) in [(own.shade, pictures.shade), (own.sheen, pictures.sheen)] {
                layer.actions = Self.still
                layer.contents = picture
                layer.contentsScale = scene.scale
                layer.frame = pictures.frame
                layer.opacity = 0
                over.addSublayer(layer)
            }
            let leaves = scene.look.sheenLeaves
            var own_ = shape.tracks
            own_.append(Track(layer: own.shade) { $0.relief })
            own_.append(Track(layer: own.sheen) { $0.relief * (1 - leaves * $0.cover) })
            if let fill = shape.fill {
                // A soft shape: only its shadow is drawn.
                own.fill.actions = Self.still
                own.fill.shadowPath = fill.path
                own.fill.shadowColor = fill.color
                own.fill.shadowOffset = .zero
                own.fill.shadowRadius = Self.fillSoftness
                own.fill.shadowOpacity = 1
                own.fill.opacity = 0
                under.addSublayer(own.fill)
                // Gone once the live shape is flat: nothing stays under it.
                own_.append(Track(layer: own.fill) { StartReliefMotion.through($0.cover, rank: 1) * (1 - $0.settled) })
            }
            lit[part] = own
            tracks[part] = own_
            bytes += pictures.bytes
        }
        for (part, layers) in scene.words {
            tracks[part] = layers.map { Track(layer: $0) { $0.words } }
        }
        CATransaction.commit()
        key = scene.key
    }

    private static let fillSoftness: CGFloat = 2.5

    // MARK: Playing

    /// Where `part` is now, on the media clock.
    func share(of part: Part, at time: TimeInterval = CACurrentMediaTime()) -> Double {
        legs[part]?.share(at: time) ?? 1
    }

    /// Whether a motion is still on its way.
    var isPlaying: Bool {
        let now = CACurrentMediaTime()
        return legs.values.contains { $0.ends > now }
    }

    /// Sends every part up or under from where it stands, from `start` (media time; the sheet's own
    /// start). One transaction, no layout, nothing drawn.
    func play(up: Bool, from start: TimeInterval, pace: Double = 1) {
        guard key != nil else { return }
        let now = CACurrentMediaTime()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for (part, own) in tracks {
            let leg = StartReliefMotion.Leg(part, up: up, from: share(of: part, at: now), start: max(start, now), pace: pace)
            legs[part] = leg
            for track in own { play(track, part, along: leg) }
        }
        CATransaction.commit()
    }

    /// The parts under a finger that has pulled the sheet `uncovered` of its way down.
    func hold(uncovered: Double) {
        place { StartReliefMotion.held($0, uncovered: uncovered) }
    }

    /// Ends any motion at once with the parts at rest (`up`) or under the paper.
    func settle(up: Bool) {
        place { _ in up ? 1 : 0 }
    }

    #if DEBUG
    /// Tests and stills: every part at one share.
    func debugPlace(_ share: Double) { place { _ in share } }
    #endif

    private func place(_ share: (Part) -> Double) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for (part, own) in tracks {
            let s = share(part)
            legs[part] = .resting(s)
            for track in own {
                track.layer.removeAnimation(forKey: Self.key(track))
                track.layer.setValue(Self.value(track, part, s), forKeyPath: track.path)
            }
        }
        CATransaction.commit()
    }

    private func play(_ track: Track, _ part: Part, along leg: StartReliefMotion.Leg) {
        track.layer.setValue(Self.value(track, part, leg.to), forKeyPath: track.path)
        track.layer.removeAnimation(forKey: Self.key(track))
        guard leg.length > 0 else { return }
        let steps = max(2, Int((leg.length * Self.samples).rounded(.up)))
        let values = (0 ... steps).map { Self.value(track, part, leg.from + (leg.to - leg.from) * Double($0) / Double(steps)) }
        guard values.contains(where: { $0 != values[0] }) || values[0] != Self.value(track, part, leg.to) else { return }
        let animation = CAKeyframeAnimation(keyPath: track.path)
        animation.values = values
        animation.calculationMode = .linear
        animation.duration = leg.length
        animation.beginTime = track.layer.convertTime(leg.begins, from: nil)
        // Holds where the part stands until its turn comes.
        animation.fillMode = .backwards
        animation.preferredFrameRateRange = SpringDriver.frameRateRange
        track.layer.add(animation, forKey: Self.key(track))
    }

    private static let samples: Double = 60

    private static func value(_ track: Track, _ part: Part, _ share: Double) -> Double {
        // Words follow their own clock: their share is their fade.
        let pose = part.isShape ? StartReliefMotion.pose(share)
            : StartReliefMotion.Pose(relief: 0, cover: 1, settled: 1, words: StartReliefMotion.fade(share))
        return track.full * track.value(pose)
    }

    private static func key(_ track: Track) -> String { "\(animationKey).\(track.path)" }

    private static let still: [String: any CAAction] = [
        "opacity": NSNull(), "contents": NSNull(), "position": NSNull(), "bounds": NSNull(), "sublayers": NSNull(), "hidden": NSNull(),
    ]
}
#endif
