import CoreGraphics

/// Where the lost page's world lies on an error page. The world is the whole page: the ground is just
/// above the bottom bars, the ceiling just under the clock or the top bar. Between them the world is
/// as many units high on every screen, so a kick is the same share of what is seen; a wider page
/// shows more of what comes. Only a very low page (a phone on its side) has fewer, for a plane that
/// can still be seen.
///
/// With no room for the plane beside the sentence and its buttons (the largest text) there is no
/// world at all, and they have the page to themselves.
public nonisolated struct LostPageLayout: Equatable, Sendable {
    public var size: CGSize
    /// The ground's edge, and what the plane can't fly above (y runs down).
    public var ground: CGFloat
    public var ceiling: CGFloat
    /// Points for one unit of the flight.
    public var unit: CGFloat
    /// Where the plane flies and rests, from the leading edge.
    public var planeX: CGFloat

    /// Smaller than the first the plane is a speck; the last is a large iPad's.
    static let units: ClosedRange<CGFloat> = 0.8 ... 2.1
    private static let wide: CGFloat = 700
    /// Half the plane's drawn length, in units: its outline for a touch is smaller (`LostPageFlight.outline`).
    static let planeHalf: CGFloat = 34.5

    /// - Parameters:
    ///   - words: the sentence with its buttons.
    ///   - top, bottom: what the clock and the bars cover.
    public init?(size: CGSize, words: CGRect, top: CGFloat, bottom: CGFloat) {
        guard size.width >= 300 else { return nil }
        self.size = size
        ceiling = top
        ground = size.height - bottom - (size.height < 500 ? 22 : 40)
        let field = ground - ceiling
        unit = min(Self.units.upperBound, max(Self.units.lowerBound, field / LostPageFlight.Rule.fullHeight))
        guard field / unit >= LostPageFlight.Rule.leastHeight else { return nil }
        planeX = size.width >= Self.wide ? 210 : 126
        guard words.minY >= top, !words.insetBy(dx: -12, dy: -8).intersects(restingFrame) else { return nil }
    }

    /// The plane on the ground.
    public var restingFrame: CGRect {
        let half = Self.planeHalf * unit
        return CGRect(x: planeX - half, y: ground - half, width: 2 * half, height: half + 4)
    }

    /// Several strips are in view at once.
    var isWide: Bool { size.width >= Self.wide }

    /// How far ahead of the plane a run's first strip stands, in units: near, but never under the
    /// words, which end at `wordsEnd` and are still being read. At the latest it comes in at the edge.
    func firstStrip(wordsEnd: CGFloat) -> Double {
        let clear = min(size.width, wordsEnd + 40) + LostPageFlight.Rule.stripWidth * unit / 2
        return max(LostPageFlight.Rule.firstStrip, Double((clear - planeX) / unit))
    }

    var width: Double { Double(size.width / unit) }
    var height: Double { Double((ground - ceiling) / unit) }

    /// A place in the flight's world, on the page.
    func point(_ x: Double, _ y: Double) -> CGPoint { CGPoint(x: CGFloat(x) * unit, y: ground - CGFloat(y) * unit) }
}
