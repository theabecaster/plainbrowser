#if canImport(UIKit)
import DesignSystem
import QuartzCore
import UIKit

/// The start screen's parts going into the paper and coming out of it (`StartReliefMotion`), played
/// by Core Animation: prepared pictures of the light (`StartReliefArt`) over the live views, and
/// nothing but opacities moving. Every value on the layers is the motion's end, so a motion that is
/// taken off, or never played, leaves the screen as it should be. At rest its layers are clear.
@MainActor
final class StartRelief: PaperMover {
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
        /// What it presses into the paper; read only to make its pictures.
        var art: () -> StartReliefArt.Part?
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
        /// Regular paper and private's Pine each keep their pictures: a new tab of the other kind is
        /// made of paper too.
        var isPrivate: Bool
        /// Everything the pictures show, in words.
        var key: String
    }

    private struct Lit {
        let shade = CALayer(), sheen = CALayer(), fill = CALayer()
    }

    private struct Made {
        var key: String
        var pictures: [Part: StartReliefArt.Pictures]
        var bytes: Int { pictures.values.reduce(0) { $0 + $1.bytes } }
    }

    private weak var host: UIView?
    /// The light over the live views, the fill under them.
    private let over = CALayer(), under = CALayer()
    private var lit: [Part: Lit] = [:]
    private var tracks: [Part: [Track]] = [:]
    private var ways: [Part: StartReliefMotion.Way] = [:]

    /// The pictures at hand, by kind of paper.
    private var made: [Bool: Made] = [:]
    private var making: [Bool: (key: String, task: Task<Void, Never>)] = [:]
    /// The pictures whose layers are in place.
    private(set) var key: String?
    var bytes: Int { made.values.reduce(0) { $0 + $1.bytes } }

    private static let animationKey = "plain.relief"

    /// - Parameter content: the host's subview with the live parts; the light goes over it.
    init(host: UIView, content: UIView) {
        self.host = host
        for layer in [over, under] { layer.actions = Self.still }
        host.layer.insertSublayer(under, below: content.layer)
        host.layer.insertSublayer(over, above: content.layer)
    }

    // MARK: Pictures

    /// Whether there are pictures of exactly `scene`.
    func isReady(for scene: Scene) -> Bool { made[scene.isPrivate]?.key == scene.key }

    /// Makes the pictures `scene` needs, off the main thread, unless they are here or on their way.
    /// Never while a motion plays: the caller asks at idle. `placing`: the host shows this scene, so
    /// its layers go in now, clear, and not on the tap.
    func prepare(_ scene: Scene, placing: Bool = true, completion: (() -> Void)? = nil) {
        let kind = scene.isPrivate
        guard scene.key != made[kind]?.key, scene.key != making[kind]?.key else { return }
        making.removeValue(forKey: kind)?.task.cancel()
        var art: [Part: StartReliefArt.Part] = [:]
        for (part, shape) in scene.shapes {
            guard let own = shape.art() else { return }
            art[part] = own
        }
        let look = scene.look, scale = scene.scale, key = scene.key
        // Below the launch's own work and what the person asks for: nothing waits for these pictures.
        let task = Task(priority: .utility) { [weak self, art] in
            let pictures = await Self.make(art, look: look, scale: scale)
            guard !Task.isCancelled, let self, self.making[kind]?.key == key else { return }
            self.making[kind] = nil
            guard let pictures else { return }
            self.made[kind] = Made(key: key, pictures: pictures)
            if placing, !self.isPlaying { self.place(scene) }
            completion?()
        }
        making[kind] = (key, task)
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

    /// Every picture there is, or is to be, lies outside Plain's memory: nothing to gain by letting go.
    var isOnDisk: Bool {
        making.isEmpty && !made.isEmpty && made.values.allSatisfy { $0.pictures.values.allSatisfy(\.areOnDisk) }
            // The layers in place hold pictures too: one of these, or none.
            && (key == nil || made.values.contains { $0.key == key })
    }

    /// Lets the pictures go: a memory warning, the background. The live views stand at rest.
    func drop() {
        for own in making.values { own.task.cancel() }
        making = [:]
        made = [:]
        takeOff()
    }

    private func takeOff() {
        guard key != nil else { return }
        settle(up: true)
        for own in lit.values { for layer in [own.shade, own.sheen, own.fill] { layer.removeFromSuperlayer() } }
        lit = [:]
        tracks = [:]
        ways = [:]
        key = nil
    }

    /// Takes the live views of `scene`, at rest, or on the way a motion already has them. False
    /// without its pictures.
    func take(_ scene: Scene) -> Bool {
        guard isReady(for: scene) else { return false }
        if key == scene.key, isPlaying { return true }
        place(scene)
        return true
    }

    private func place(_ scene: Scene) {
        guard let own = made[scene.isPrivate], own.key == scene.key else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if key != scene.key {
            takeOff()
            placeLight(own.pictures, scale: scene.scale)
            key = scene.key
        }
        tracks = [:]
        for (part, shape) in scene.shapes {
            guard let layers = lit[part] else { continue }
            let leaves = scene.look.sheenLeaves
            var own = shape.tracks
            own.append(Track(layer: layers.shade) { $0.relief })
            own.append(Track(layer: layers.sheen) { $0.relief * (1 - leaves * $0.cover) })
            if let fill = shape.fill {
                // A soft shape: only its shadow is drawn.
                layers.fill.shadowPath = fill.path
                layers.fill.shadowColor = fill.color
                // Gone once the live shape is flat: nothing stays under it.
                own.append(Track(layer: layers.fill) { StartReliefMotion.through($0.cover, rank: 1) * (1 - $0.settled) })
            }
            tracks[part] = own
        }
        for (part, layers) in scene.words {
            tracks[part] = layers.map { Track(layer: $0) { $0.words } }
        }
        ways = [:]
        CATransaction.commit()
    }

    private func placeLight(_ pictures: [Part: StartReliefArt.Pictures], scale: CGFloat) {
        for (part, pictures) in pictures {
            let own = Lit()
            for (layer, picture) in [(own.shade, pictures.shade), (own.sheen, pictures.sheen)] {
                layer.actions = Self.still
                layer.contents = picture
                layer.contentsScale = scale
                layer.frame = pictures.frame
                layer.opacity = 0
                over.addSublayer(layer)
            }
            own.fill.actions = Self.still
            own.fill.shadowOffset = .zero
            own.fill.shadowRadius = Self.fillSoftness
            own.fill.shadowOpacity = 1
            own.fill.opacity = 0
            under.addSublayer(own.fill)
            lit[part] = own
        }
    }

    private static let fillSoftness: CGFloat = 2.5

    // MARK: Playing

    /// Where `part` is, on the media clock.
    func share(of part: Part, at time: TimeInterval = CACurrentMediaTime()) -> Double {
        ways[part]?.share(at: time) ?? 1
    }

    /// Whether a motion is still on its way, or bound to start.
    var isPlaying: Bool {
        let now = CACurrentMediaTime()
        return ways.values.contains { $0.leg.ends > now }
    }

    var isPaperMoving: Bool { isPlaying }

    /// Every part is under the paper and none is on its way.
    var isUnder: Bool { !ways.isEmpty && !isPlaying && ways.values.allSatisfy { $0.leg.to == 0 } }

    /// Sends every part up or under at `start` (media time; the sheet's own start), from where it is
    /// then. A motion under way plays on until that moment. One transaction, no layout, nothing drawn.
    func play(up: Bool, from start: TimeInterval, pace: Double = 1) {
        guard key != nil else { return }
        PaperStage.take(self)
        let now = CACurrentMediaTime()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for (part, own) in tracks {
            var way = ways[part] ?? .init(resting: 1)
            way.turn(part, up: up, at: max(start, now), now: now, pace: pace)
            ways[part] = way
            let points = way.points(step: 1 / Self.samples)
            for track in own { play(track, part, along: points, to: way.leg.to) }
        }
        CATransaction.commit()
        #if DEBUG
        if let log = StartReliefLog.shared, let host, let search = tracks[.button]?.first?.layer {
            log.watch(search, up: up, in: host) { [weak self] in self?.isPlaying != true }
        }
        #endif
    }

    /// When the hand may feel `part` on the last way it was sent; nil where it does not pass there.
    func felt(_ part: Part) -> TimeInterval? { ways[part].flatMap { StartReliefMotion.felt(on: $0.leg) } }

    /// Ends what plays where it was going.
    func finish() {
        guard isPlaying, let up = ways.values.first.map({ $0.leg.to == 1 }) else { return }
        settle(up: up)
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
    /// Tests: the pictures of that kind of paper are here.
    func isMade(private isPrivate: Bool) -> Bool { made[isPrivate] != nil }
    /// Tests and stills: every part at one share.
    func debugPlace(_ share: Double) { place { _ in share } }
    #endif

    private func place(_ share: (Part) -> Double) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for (part, own) in tracks {
            let s = share(part)
            ways[part] = .init(resting: s)
            for track in own {
                track.layer.removeAnimation(forKey: Self.key(track))
                track.layer.setValue(Self.value(track, part, s), forKeyPath: track.path)
            }
        }
        CATransaction.commit()
    }

    private func play(_ track: Track, _ part: Part, along points: [(time: TimeInterval, share: Double)], to end: Double) {
        track.layer.setValue(Self.value(track, part, end), forKeyPath: track.path)
        track.layer.removeAnimation(forKey: Self.key(track))
        guard let first = points.first, let last = points.last, last.time > first.time else { return }
        let values = points.map { Self.value(track, part, $0.share) }
        guard values.contains(where: { $0 != values[0] }) else { return }
        let length = last.time - first.time
        let animation = CAKeyframeAnimation(keyPath: track.path)
        animation.values = values
        animation.keyTimes = points.map { NSNumber(value: ($0.time - first.time) / length) }
        animation.calculationMode = .linear
        animation.duration = length
        animation.beginTime = track.layer.convertTime(first.time, from: nil)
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
