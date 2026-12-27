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
/// appearance needs it, and kept: 256 KB each, in a file for all but the first. Until it is ready,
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

    /// The ground of what is private: textured Coal drawn dark, `Palette.privateBackground`'s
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

    /// Gives `view` the textured Paper background, or private's Coal, and keeps it current.
    public static func apply(to view: UIView, private isPrivate: Bool = false) {
        Surfaces.shared.add(view)
        view.backgroundColor = isPrivate ? privateBackground : background
    }

    /// Paper for these traits: the textured pattern when its tile is ready and texture is wanted,
    /// otherwise the flat color. Starts making the tile when it is missing.
    public static func resolved(for traits: UITraitCollection, private isPrivate: Bool = false) -> UIColor {
        let flat = flat(for: traits, private: isPrivate)
        guard let sheet = sheet(for: traits, private: isPrivate) else { return flat }
        // A trait collection outside a window has no scale yet; every iPhone Plain runs on is 3x.
        let scale = traits.displayScale > 0 ? traits.displayScale : 3
        return Tiles.shared.pattern(sheet, scale: scale) ?? flat
    }

    /// Whether Paper for these traits is flat only until its tile is made, and still so on screen: a
    /// picture drawn now, or taken of the screen, may not be the finished one. Asking starts nothing.
    public static func awaitsTile(for traits: UITraitCollection, private isPrivate: Bool = false) -> Bool {
        sheet(for: traits, private: isPrivate).map { !Tiles.shared.shows($0) } ?? false
    }

    #if DEBUG
    /// As before private's tile was first asked for (tests): it is made again when next drawn, or is
    /// back with the closure returned.
    static func debugForgetCoal() -> () -> Void { Tiles.shared.forget(.coal) }
    #endif

    /// The sheet these traits show; nil where Paper stays flat.
    private static func sheet(for traits: UITraitCollection, private isPrivate: Bool) -> PaperTexture.Sheet? {
        guard traits.accessibilityContrast != .high, !Surfaces.shared.reduceTransparency else { return nil }
        let dark = traits.userInterfaceStyle == .dark
        // Private's light step is a strip behind the status bar: no sheet of its own.
        if isPrivate { return dark ? .coal : nil }
        return dark ? .night : .day
    }

    /// The size of the generated tiles, in bytes; only the first one's are in memory.
    public static var tileBytes: Int { Tiles.shared.bytes }

    private nonisolated static func flat(for traits: UITraitCollection, private isPrivate: Bool) -> UIColor {
        let dark = traits.userInterfaceStyle == .dark
        return isPrivate ? (dark ? Flat.coal : Flat.coalDay) : (dark ? Flat.night : Flat.day)
    }

    /// `Palette.background`'s and `Palette.privateBackground`'s colors, readable from any thread.
    private nonisolated enum Flat {
        static let day = UIColor(red: 1, green: 246 / 255, blue: 230 / 255, alpha: 1)
        static let night = UIColor(red: 10 / 255, green: 33 / 255, blue: 51 / 255, alpha: 1)
        static let coalDay = UIColor(red: 232 / 255, green: 232 / 255, blue: 232 / 255, alpha: 1)
        static let coal = UIColor(red: 18 / 255, green: 18 / 255, blue: 18 / 255, alpha: 1)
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
    private var shown: Set<PaperTexture.Sheet> = []

    var bytes: Int { images.values.reduce(0) { $0 + $1.bytesPerRow * $1.height } }

    /// The tile is made, and what stands on it has been sent to the screen so.
    func shows(_ sheet: PaperTexture.Sheet) -> Bool { shown.contains(sheet) }

    #if DEBUG
    func forget(_ sheet: PaperTexture.Sheet) -> () -> Void {
        let image = images.removeValue(forKey: sheet)
        shown.remove(sheet)
        patterns = patterns.filter { $0.key.sheet != sheet }
        pending.remove(sheet)
        return {
            self.images[sheet] = image
            self.shown.insert(sheet)
        }
    }
    #endif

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
        // The launch's own sheet writes nothing. The others, private's Coal among them, are made ahead for
        // screens most launches never show: they wait in a file, outside Plain's memory.
        let isFirst = pending.isEmpty
        guard pending.insert(sheet).inserted else { return }
        Task.detached(priority: .userInitiated) {
            let state = Signposts.signposter.beginInterval(Signposts.paperTile)
            let image = PaperTexture.makeImage(sheet, inFile: !isFirst)
            Signposts.signposter.endInterval(Signposts.paperTile, state)
            await MainActor.run {
                guard let image else { return }
                Tiles.shared.images[sheet] = image
                Surfaces.shared.refresh()
                // Until Core Animation's commit (its observer's order is 2,000,000) the screen still
                // shows them flat. Once per tile.
                let committed = CFRunLoopObserverCreateWithHandler(nil, CFRunLoopActivity.beforeWaiting.rawValue, false, 2_000_001) { _, _ in
                    MainActor.assumeIsolated { _ = Tiles.shared.shown.insert(sheet) }
                }
                CFRunLoopAddObserver(CFRunLoopGetMain(), committed, .commonModes)
            }
        }
    }
}
#endif
