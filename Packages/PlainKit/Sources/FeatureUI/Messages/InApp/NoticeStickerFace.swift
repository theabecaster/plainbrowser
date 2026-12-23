#if os(iOS)
import DesignSystem
import QuartzCore
import Soundtrack
import UIKit
import simd

/// The sticker a notice's card draws itself as: the words drawn once on the main thread, their
/// paper made on another, then every frame on the renderer's own. The card keeps its place, its
/// gestures and its accessibility.
@MainActor
final class NoticeStickerFace {
    private let kit: NoticeStickerKit
    private let seed = UInt64.random(in: 1...(.max))
    private var renderer: NoticeStickerRenderer?
    private var first: NoticeStickerPicture?
    private var drawn = 0
    /// Main-thread time to draw the words, for the probe.
    private var cost = 0.0
    /// It touched the page.
    var onContact: (() -> Void)?
    private var onGone: (() -> Void)?

    init?() {
        guard let kit = NoticeStickerKit.ready else { return nil }
        self.kit = kit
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
        let paper = SIMD3(Float(r), Float(g), Float(b))
        Task { [weak self] in
            let picture = await Task.detached(priority: .userInitiated) {
                NoticeStickerPicture(ink: ink, width: width, height: height, bytesPerRow: width * 4, scale: scale,
                                     radius: InAppNoticeCard.radius, paper: paper, kit: kit)
            }.value
            // Only the newest words show.
            guard let self, let picture, number == self.drawn else { return }
            if self.renderer == nil { self.first = picture } else { self.change(to: picture, in: card, scale: scale) }
            done()
        }
    }

    var isReady: Bool { first != nil }

    /// The drawn area in the card: from the window's top edge to well under the card, side to side,
    /// so nothing it does is cut.
    private func area(of card: UIView) -> CGRect {
        guard let window = card.window else { return card.bounds }
        let frame = card.frame
        let whole = CGRect(x: 0, y: 0, width: window.bounds.width, height: min(frame.maxY + 190, window.bounds.height))
        let wide = whole.intersection(frame.insetBy(dx: -90, dy: -400))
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

    /// Pressed on. `stays`: how long it will be there, which its age is spread over.
    /// `haptics`: the figure's player, when this arrival is felt; `otherwise` if it cannot play.
    func press(on card: UIView, scale: CGFloat, stays: TimeInterval, haptics: HapticCuePlayer?, otherwise: @escaping @MainActor @Sendable () -> Void) {
        guard renderer == nil, let first else { return }
        let area = area(of: card), motion = motion(in: card, area: area), cue = NoticeStickerHaptics.press(motion)
        let renderer = NoticeStickerRenderer(
            kit: kit, motion: motion, picture: first, stays: stays,
            onPress: { haptics?.play(cue, atHost: $0, otherwise: otherwise) },
            onContact: { [weak self] in self?.onContact?(); self?.onContact = nil },
            onGone: { [weak self] in self?.gone() }
        )
        self.renderer = renderer
        place(renderer.layer, area, scale: scale)
        card.layer.addSublayer(renderer.layer)
        renderer.press()
    }

    /// Newer words, or another size: the same sticker, never a new one.
    private func change(to picture: NoticeStickerPicture, in card: UIView, scale: CGFloat) {
        guard let renderer else { return }
        let area = area(of: card)
        place(renderer.layer, area, scale: scale)
        renderer.show(picture, motion: motion(in: card, area: area))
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

    func fall(done: @escaping () -> Void) {
        onGone = done
        renderer?.fall()
    }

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
        self.renderer = nil
    }
}
#endif
