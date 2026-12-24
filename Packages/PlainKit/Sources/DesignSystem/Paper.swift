#if canImport(UIKit)
import PerfSignposts
import SwiftUI
import UIKit

/// The Paper background with its fine paper texture (`PaperTexture`): the one way a Paper
/// surface gets its background. UIKit views call `apply(to:)`; SwiftUI screens put
/// `PaperBackground()` behind their content.
///
/// The texture is an opaque tile baked onto the Paper color, drawn by Core Animation as a pattern
/// in the layer's background color: no extra layer, no blending, no offscreen pass, nothing per
/// frame. Each tile (day, night) is generated once, off the main thread, the first time an
/// appearance needs it (Pine's once private is opened), and kept: 256 KB each. Until it is ready,
/// and whenever Increase Contrast or Reduce Transparency is on, the surface is the flat `Palette.background`, which the texture
/// averages to, so the change can't be seen.
///
/// Never put it on web content and never animate it. Glass stays glass: the texture is for the
/// flat surfaces under the controls.
public enum Paper {
    /// The textured Paper color. A dynamic color: it follows light and dark mode, the display
    /// scale and Increase Contrast. Prefer `apply(to:)`, which also refreshes the view when its
    /// tile is ready or Reduce Transparency changes.
    public static var background: UIColor { Surfaces.shared.current }

    /// The ground of what is private: textured Pine drawn dark, `Palette.privateBackground`'s
    /// light step in a light app. The same rules as `background`.
    public static var privateBackground: UIColor { Surfaces.shared.currentPrivate }

    /// Made outside the main actor: a provider written in main-actor code is the main actor's, and
    /// Swift checks that on entry, before the thread guard below could run (b91's tilt crash shape).
    nonisolated static func makeDynamicColor(private isPrivate: Bool = false) -> UIColor {
        UIColor { @Sendable traits in
            // UIKit resolves views' colors on the main thread; anywhere else, the flat color.
            guard Thread.isMainThread else { return flat(for: traits, private: isPrivate) }
            return MainActor.assumeIsolated { resolved(for: traits, private: isPrivate) }
        }
    }

    /// Gives `view` the textured Paper background, or private's Pine, and keeps it current.
    public static func apply(to view: UIView, private isPrivate: Bool = false) {
        Surfaces.shared.add(view)
        view.backgroundColor = isPrivate ? privateBackground : background
    }

    /// Paper for these traits: the textured pattern when its tile is ready and texture is wanted,
    /// otherwise the flat color. Starts making the tile when it is missing.
    public static func resolved(for traits: UITraitCollection, private isPrivate: Bool = false) -> UIColor {
        let flat = flat(for: traits, private: isPrivate), dark = traits.userInterfaceStyle == .dark
        guard traits.accessibilityContrast != .high, !Surfaces.shared.reduceTransparency else { return flat }
        // Private's light step is a strip behind the status bar: no sheet of its own.
        if isPrivate, !dark { return flat }
        let sheet: PaperTexture.Sheet = isPrivate ? .pine : dark ? .night : .day
        // A trait collection outside a window has no scale yet; every iPhone Plain runs on is 3x.
        let scale = traits.displayScale > 0 ? traits.displayScale : 3
        return Tiles.shared.pattern(sheet, scale: scale) ?? flat
    }

    /// The paper's grain on the underside of a folding sheet: made off the main thread (about
    /// 1.5 ms) as the fold starts, and gone with `view`. Flat until then, and with Increase
    /// Contrast or Reduce Transparency.
    static func applyPineUnderside(to view: UIView, traits: UITraitCollection) {
        guard let pine = Palette.pineUnderside.last else { return }
        view.backgroundColor = pine
        var (r, g, b, a) = (CGFloat(0), CGFloat(0), CGFloat(0), CGFloat(0))
        pine.getRed(&r, green: &g, blue: &b, alpha: &a)
        let base = (r: Double(r) * 255, g: Double(g) * 255, b: Double(b) * 255)
        guard traits.accessibilityContrast != .high, !Surfaces.shared.reduceTransparency else { return }
        let scale = traits.displayScale
        Task { [weak view] in
            let tile = await Task.detached(priority: .userInitiated) { PaperTexture.makeImage(.pine, dyed: base) }.value
            guard let view, let tile else { return }
            view.backgroundColor = UIColor(patternImage: UIImage(cgImage: tile, scale: max(1, scale), orientation: .up))
        }
    }

    /// The memory the generated tiles hold, in bytes.
    public static var tileBytes: Int { Tiles.shared.bytes }

    private nonisolated static func flat(for traits: UITraitCollection, private isPrivate: Bool) -> UIColor {
        let dark = traits.userInterfaceStyle == .dark
        return isPrivate ? (dark ? Flat.pine : Flat.pineDay) : (dark ? Flat.night : Flat.day)
    }

    /// `Palette.background`'s and `Palette.privateBackground`'s colors, readable from any thread.
    private nonisolated enum Flat {
        static let day = UIColor(red: 1, green: 246 / 255, blue: 230 / 255, alpha: 1)
        static let night = UIColor(red: 10 / 255, green: 33 / 255, blue: 51 / 255, alpha: 1)
        static let pineDay = UIColor(red: 228 / 255, green: 234 / 255, blue: 229 / 255, alpha: 1)
        static let pine = UIColor(red: 23 / 255, green: 54 / 255, blue: 46 / 255, alpha: 1)
    }
}

/// Paper behind a SwiftUI screen: `.background(PaperBackground())`. A plain UIKit view with
/// `Paper.apply`, so SwiftUI draws the same tile the same way.
public struct PaperBackground: UIViewRepresentable {
    private let isPrivate: Bool

    public init(private isPrivate: Bool = false) { self.isPrivate = isPrivate }

    public func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.isUserInteractionEnabled = false
        Paper.apply(to: view, private: isPrivate)
        return view
    }

    public func updateUIView(_ view: UIView, context: Context) {}
}

/// The views showing Paper, so they pick up a tile that just finished and follow Reduce
/// Transparency, which is a setting, not a trait.
@MainActor
final class Surfaces {
    static let shared = Surfaces()

    private let views = NSHashTable<UIView>.weakObjects()
    /// The dynamic color the views were given. A refresh swaps in a new one, so UIKit resolves it
    /// again, and only on views that still show the old one (not one since set to clear).
    private(set) var current = Paper.makeDynamicColor()
    private(set) var currentPrivate = Paper.makeDynamicColor(private: true)
    private(set) var reduceTransparency = UIAccessibility.isReduceTransparencyEnabled

    private init() {
        NotificationCenter.default.addObserver(
            forName: UIAccessibility.reduceTransparencyStatusDidChangeNotification, object: nil, queue: .main
        ) { _ in
            MainActor.assumeIsolated {
                Surfaces.shared.reduceTransparency = UIAccessibility.isReduceTransparencyEnabled
                Surfaces.shared.refresh()
            }
        }
    }

    func add(_ view: UIView) {
        views.add(view)
    }

    func refresh() {
        let old = current, oldPrivate = currentPrivate
        current = Paper.makeDynamicColor()
        currentPrivate = Paper.makeDynamicColor(private: true)
        for view in views.allObjects {
            if view.backgroundColor === old {
                view.backgroundColor = current
            } else if view.backgroundColor === oldPrivate {
                view.backgroundColor = currentPrivate
            }
        }
    }
}

/// The generated tiles and their pattern colors.
@MainActor
private final class Tiles {
    static let shared = Tiles()

    private var images: [PaperTexture.Sheet: CGImage] = [:]
    private struct Key: Hashable { var sheet: PaperTexture.Sheet; var scale: CGFloat }
    private var patterns: [Key: UIColor] = [:]
    private var pending: Set<PaperTexture.Sheet> = []

    var bytes: Int { images.values.reduce(0) { $0 + $1.bytesPerRow * $1.height } }

    /// The pattern color for `sheet` at `scale`, or nil while its tile is being made.
    func pattern(_ sheet: PaperTexture.Sheet, scale: CGFloat) -> UIColor? {
        let key = Key(sheet: sheet, scale: scale)
        if let pattern = patterns[key] { return pattern }
        guard let image = images[sheet] else {
            make(sheet)
            return nil
        }
        let state = Signposts.signposter.beginInterval(Signposts.paperPattern)
        let pattern = UIColor(patternImage: UIImage(cgImage: image, scale: scale, orientation: .up))
        Signposts.signposter.endInterval(Signposts.paperPattern, state)
        patterns[key] = pattern
        return pattern
    }

    /// Generates the tile on a background thread, then refreshes the surfaces.
    private func make(_ sheet: PaperTexture.Sheet) {
        guard pending.insert(sheet).inserted else { return }
        Task.detached(priority: .userInitiated) {
            let state = Signposts.signposter.beginInterval(Signposts.paperTile)
            let image = PaperTexture.makeImage(sheet)
            Signposts.signposter.endInterval(Signposts.paperTile, state)
            await MainActor.run {
                guard let image else { return }
                Tiles.shared.images[sheet] = image
                Surfaces.shared.refresh()
            }
        }
    }
}
#endif
