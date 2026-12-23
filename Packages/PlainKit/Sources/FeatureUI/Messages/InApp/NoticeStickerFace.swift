#if os(iOS)
import DesignSystem
import QuartzCore
import UIKit
import simd

/// The sticker a notice's card draws itself as: the words drawn once on the main thread, their
/// paper made on another, then every frame on the renderer's own. The card keeps its place, its
/// gestures and its accessibility.
@MainActor
final class NoticeStickerFace {
    private let kit: NoticeStickerKit
    private let seed = NoticeStickerFace.newSeed()
    /// Counts its starts to leave: a newer one, or a finger, ends the one being made ready.
    private var leavings = 0
    /// It is drying, or about to.
    private(set) var isLeaving = false
    /// From its glue failing to its last corner letting go.
    private(set) var holdsFor: TimeInterval = 0
    /// Main thread: it has dried and its glue fails.
    var onDry: (() -> Void)?
    private var renderer: NoticeStickerRenderer?
    private var first: NoticeStickerPicture?
    private var drawn = 0
    /// Main-thread time to draw the words, for the probe.
    private var cost = 0.0
    private var onGone: (() -> Void)?

    init?() {
        guard let kit = NoticeStickerKit.ready else { return nil }
        self.kit = kit
    }

    /// Its window went away without a word: the render thread never outlives the card.
    deinit { renderer?.stop() }

    private static func newSeed() -> UInt64 {
        #if DEBUG
        // The recordings compare one sticker with its drawn film.
        if let i = ProcessInfo.processInfo.arguments.firstIndex(of: "-PlainStickerSeed"), let seed = ProcessInfo.processInfo.arguments.dropFirst(i + 1).first.flatMap(UInt64.init) { return seed }
        #endif
        return UInt64.random(in: 1...(.max))
    }

    /// The words made into a picture; `done` once it can show.
    func draw(_ views: [UIView], in card: UIView, scale: CGFloat, done: @escaping () -> Void) {
        let start = CACurrentMediaTime()
        let size = card.bounds.size, width = Int((size.width * scale).rounded()), height = Int((size.height * scale).rounded())
        guard width > 0, height > 0, let context = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4, space: SplashColor.space,
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        ) else { return }
        context.translateBy(x: 0, y: CGFloat(height))
        context.scaleBy(x: scale, y: -scale)
        for view in views where !view.isHidden {
            context.saveGState()
            context.translateBy(x: view.frame.minX, y: view.frame.minY)
            view.layer.render(in: context)
            context.restoreGState()
        }
        guard let data = context.data else { return }
        let ink = Data(bytes: data, count: width * height * 4), kit = self.kit
        cost = max(cost, CACurrentMediaTime() - start)
        drawn += 1
        let number = drawn
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0
        BrandArt.paperField.getRed(&r, green: &g, blue: &b, alpha: nil)
        let paper = SIMD3(Float(r), Float(g), Float(b)), outlined = card.traitCollection.accessibilityContrast == .high
        Task { [weak self] in
            let picture = await Task.detached(priority: .userInitiated) {
                NoticeStickerPicture(ink: ink, width: width, height: height, bytesPerRow: width * 4, scale: scale,
                                     radius: InAppNoticeCard.radius, paper: paper, outlined: outlined, kit: kit)
            }.value
            // Only the newest words show.
            guard let self, let picture, number == self.drawn else { return }
            if self.renderer == nil { self.first = picture } else { self.change(to: picture, in: card, scale: scale) }
            done()
        }
    }

    var isReady: Bool { first != nil }

    /// The drawn area in the card: from the window's top edge to well under the card, or to the
    /// bottom for the fall, and as far aside as it may drift, so nothing it does is cut. Its top
    /// left corner is the same for both.
    private func area(of card: UIView, toTheBottom: Bool = false) -> CGRect {
        guard let window = card.window else { return card.bounds }
        let frame = card.frame
        let whole = CGRect(x: 0, y: 0, width: window.bounds.width, height: toTheBottom ? window.bounds.height : min(frame.maxY + 190, window.bounds.height))
        let wide = whole.intersection(CGRect(x: frame.minX - 400, y: 0, width: frame.width + 800, height: whole.height))
        return wide.offsetBy(dx: -frame.minX, dy: -frame.minY)
    }

    private func motion(in card: UIView, area: CGRect) -> NoticeStickerMotion {
        NoticeStickerMotion(
            area: SIMD2(Float(area.width), Float(area.height)), sheet: SIMD2(Float(card.bounds.width), Float(card.bounds.height)),
            radius: Float(InAppNoticeCard.radius),
            middle: SIMD2(Float(card.bounds.midX - area.midX), Float(card.bounds.midY - area.midY)),
            isDark: card.superview?.traitCollection.userInterfaceStyle == .dark || card.overrideUserInterfaceStyle == .dark,
            mirrored: card.effectiveUserInterfaceLayoutDirection == .rightToLeft, seed: seed
        )
    }

    private func place(_ layer: CAMetalLayer, _ area: CGRect, scale: CGFloat) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.contentsScale = scale
        layer.frame = area
        layer.drawableSize = CGSize(width: (area.width * scale).rounded(), height: (area.height * scale).rounded())
        CATransaction.commit()
    }

    /// Put on. `began`: told with what the hand feels and the moment of the first frame.
    func press(on card: UIView, scale: CGFloat, began: @escaping @MainActor @Sendable (HapticFigure, CFTimeInterval) -> Void) {
        begin(on: card, scale: scale) { time in
            DispatchQueue.main.async { MainActor.assumeIsolated { began(NoticeStickerHaptics.press, time) } }
        }?.press()
    }

    /// There, flat and still: Reduce Motion. The card fades it.
    func lay(on card: UIView, scale: CGFloat) { begin(on: card, scale: scale) { _ in }?.lay() }

    private func begin(on card: UIView, scale: CGFloat, onPress: @escaping @Sendable (Double) -> Void) -> NoticeStickerRenderer? {
        guard renderer == nil, let first else { return nil }
        let area = area(of: card)
        let renderer = NoticeStickerRenderer(
            kit: kit, motion: motion(in: card, area: area), picture: first, onPress: onPress,
            onGone: { [weak self] in self?.gone() }
        )
        self.renderer = renderer
        if let layer = renderer.layer {
            // A taller area for the fall leaves what is drawn where it is until the next frame.
            layer.contentsGravity = Self.fromTheTop
            place(layer, area, scale: scale)
            card.layer.addSublayer(layer)
        }
        renderer.start()
        return renderer
    }

    /// `contentsGravity` of what stays at the top left as its layer grows. UIKit's own answer: Core
    /// Animation counts y upward there, and says bottom.
    private static let fromTheTop: CALayerContentsGravity = {
        let view = UIView()
        view.contentMode = .topLeft
        return view.layer.contentsGravity
    }()

    /// Newer words, or another size: the same sticker, never a new one.
    private func change(to picture: NoticeStickerPicture, in card: UIView, scale: CGFloat) {
        guard let renderer, let layer = renderer.layer else { return }
        let area = area(of: card, toTheBottom: isLeaving)
        place(layer, area, scale: scale)
        renderer.show(picture, motion: motion(in: card, area: area))
    }

    /// Begins the last of its stay: it dries, its glue fails, it falls off the screen
    /// (`NoticeStickerPaper`, solved here off the main thread while it still lies flat).
    /// False: it cannot yet.
    func age(in card: UIView, scale: CGFloat) -> Bool {
        if isLeaving { return true }
        guard renderer != nil, kit.canLeave, let window = card.window else { return false }
        leavings += 1
        isLeaving = true
        let number = leavings, sheet = SIMD2(Float(card.bounds.width), Float(card.bounds.height)), room = Float(window.bounds.height - card.frame.midY)
        let mirrored = card.effectiveUserInterfaceLayoutDirection == .rightToLeft, seed = seed &+ UInt64(number)
        Task { [weak self, weak card] in
            let paper = await Task.detached(priority: .userInitiated) {
                #if DEBUG
                let start = CACurrentMediaTime()
                defer { NoticeStickerProbe.say(String(format: "its leaving solved in %.1f ms", (CACurrentMediaTime() - start) * 1000)) }
                #endif
                return NoticeStickerPaper(sheet: sheet, room: room, mirrored: mirrored, seed: seed)
            }.value
            guard let self, let card, number == self.leavings, let renderer = self.renderer else { return }
            // Its area as it lies has room for this much, with the shadow.
            let hangs = paper.hangs(below: Float(self.area(of: card).maxY - card.bounds.midY) - 90) - NoticeStickerPaper.dries
            let isDry: @Sendable () -> Void = { [weak self, weak card] in
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        // Pressed on again, or drying anew, since that frame.
                        guard let self, number == self.leavings else { return }
                        if let card { self.makeRoom(on: card, scale: scale, in: hangs, number: number) }
                        self.onDry?()
                    }
                }
            }
            // It is still coming or going back down: the next look asks again.
            guard renderer.leave(paper, onDry: isDry) else { return self.isLeaving = false }
            self.holdsFor = paper.free - NoticeStickerPaper.dries
        }
        return true
    }

    /// Room to fall, just before any of it hangs lower than its area so far. A whole screen of three
    /// pixels a point costs 3.6 ms a frame (iPhone 14 Pro), so a moment later it has two: by then
    /// the sheet moves too fast for anyone to read it.
    private func makeRoom(on card: UIView, scale: CGFloat, in wait: Double, number: Int) {
        DispatchQueue.main.asyncAfter(deadline: .now() + max(wait - 0.05, 0)) { [weak self, weak card] in
            guard let self, let card, number == self.leavings, let layer = self.renderer?.layer else { return }
            self.place(layer, self.area(of: card, toTheBottom: true), scale: scale)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
                guard let self, number == self.leavings, let layer = self.renderer?.layer else { return }
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                // The frame on screen fills the same place with its own pixels until the next.
                layer.contentsGravity = .resize
                layer.drawableSize = CGSize(width: (layer.bounds.width * 2).rounded(), height: (layer.bounds.height * 2).rounded())
                CATransaction.commit()
            }
        }
    }

    /// Pressed flat and fresh again.
    func smooth() {
        guard isLeaving else { return }
        isLeaving = false
        leavings += 1
        renderer?.smooth()
    }

    func touch(_ point: CGPoint?, in card: UIView) {
        renderer?.touch(point.map { SIMD2(Float($0.x - card.bounds.midX), Float($0.y - card.bounds.midY)) })
    }

    func peel(_ direction: SIMD2<Float>, by travel: CGFloat) { renderer?.peel(direction, travel: Float(travel)) }
    func layDown() { renderer?.layDown() }

    func throwAway(_ direction: SIMD2<Float>, speed: CGFloat, done: @escaping () -> Void) {
        onGone = done
        renderer?.throwAway(direction, speed: Float(speed))
    }

    /// Its glue has failed: the rest of it is on its way.
    func fall(done: @escaping () -> Void) { onGone = done }

    private func gone() {
        stop()
        onGone?()
        onGone = nil
    }

    func stop() {
        guard let renderer else { return }
        renderer.stop()
        #if DEBUG
        renderer.probe.report(main: cost)
        #endif
        renderer.layer?.removeFromSuperlayer()
        self.renderer = nil
    }
}
#endif
