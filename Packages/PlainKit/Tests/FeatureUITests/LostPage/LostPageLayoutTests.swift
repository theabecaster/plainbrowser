import CoreGraphics
@testable import FeatureUI
import Testing

/// The lost page's world on every screen Plain runs on: as high for the plane, and never over the sentence.
@Suite struct LostPageLayoutTests {
    /// The sentence with Reload and Play Instead, where the error page puts them.
    private func words(in size: CGSize, top: CGFloat, bottom: CGFloat, width: CGFloat = 240, height: CGFloat = 132) -> CGRect {
        CGRect(x: (size.width - width) / 2, y: (top + size.height - bottom) / 2 - 48 - height / 2, width: width, height: height)
    }

    private func layout(_ width: CGFloat, _ height: CGFloat, top: CGFloat, bottom: CGFloat) -> LostPageLayout? {
        let size = CGSize(width: width, height: height)
        return LostPageLayout(size: size, words: words(in: size, top: top, bottom: bottom), top: top, bottom: bottom)
    }

    @Test(arguments: [
        (402.0, 874.0, 62.0, 84.0), (440, 956, 62, 84), (375, 667, 20, 70), (466, 640, 40, 84),
        (950, 668, 118, 20), (744, 1133, 110, 20), (1376, 1032, 110, 20),
    ]) func oneWorldHeightEverywhere(width: CGFloat, height: CGFloat, top: CGFloat, bottom: CGFloat) throws {
        let place = try #require(layout(width, height, top: top, bottom: bottom))
        #expect(abs(place.height - LostPageFlight.Rule.fullHeight) < 25, "a kick is the same share of what is seen")
        #expect(LostPageLayout.units.contains(place.unit))
        #expect(place.ground < height - bottom)
        #expect(place.point(0, 0).y == place.ground)
        #expect(abs(place.point(0, place.height).y - place.ceiling) < 0.001)
    }

    @Test func aPhoneOnItsSideHasTheWholePage() throws {
        let place = try #require(layout(874, 402, top: 0, bottom: 80))
        #expect(place.height >= LostPageFlight.Rule.leastHeight - 0.001)
    }

    /// At take-off no strip stands under the words, wherever they end, and there is time to find the
    /// tap before the first gap. The phone's own start stays as it was.
    @Test(arguments: [320.0, 375, 402, 440, 466, 744, 820, 874, 951, 1032, 1210, 1376], [114.0, 240, 330, 600])
    func theFirstStripIsClearOfTheWords(width: Double, words: Double) throws {
        guard words < width else { return }
        let size = CGSize(width: width, height: 900), end = CGFloat(width + words) / 2
        let place = try #require(LostPageLayout(size: size, words: CGRect(x: 0, y: 300, width: 1, height: 1), top: 60, bottom: 80))
        let half = LostPageFlight.Rule.stripWidth / 2, planeX = Double(place.planeX / place.unit)
        for seed in 1 ... 20 as ClosedRange<UInt64> {
            var flight = LostPageFlight(
                width: place.width, height: place.height, planeX: planeX, firstStrip: place.firstStrip(wordsEnd: end), seed: seed
            )
            let first = CGFloat(try #require(flight.strips.first).x - half) * place.unit
            #expect(first >= min(size.width, end + 40) - 0.001)
            if width < 700, words == 114 { #expect(place.firstStrip(wordsEnd: end) == LostPageFlight.Rule.firstStrip) }
            // Level with the first gap all the way: when does its edge reach the nose?
            var time = 0.0
            while flight.phase == .flying, let strip = flight.strips.first, strip.x - half > planeX + 28, time < 20 {
                if flight.wantsKick { flight.puff() }
                _ = flight.advance(by: 1 / 120)
                time += 1 / 120
            }
            #expect(time >= 1.5)
        }
    }

    /// The largest text: the sentence and its buttons win.
    @Test func noRoomNoWorld() {
        let size = CGSize(width: 402, height: 874)
        let large = CGRect(x: 20, y: 80, width: 362, height: 660)
        #expect(LostPageLayout(size: size, words: large, top: 62, bottom: 84) == nil)
        #expect(layout(280, 600, top: 62, bottom: 84) == nil, "a narrow split")
        #expect(layout(874, 300, top: 60, bottom: 84) == nil, "too low to fly in")
    }

    /// The hills cover the page wherever they have drifted, and only just go on from one frame to
    /// the next: no seam, no jump.
    @Test(arguments: [402.0, 951, 1366]) func hillsNeverEnd(width: Double) {
        let hills = LostPageArt.Hills(size: CGSize(width: width, height: 874), floor: 750)
        var last = hills.first(moved: 0)
        #expect(abs((last + hills.length / 2 - width * 0.6).remainder(dividingBy: hills.length)) < 0.001, "a crest at rest where the picture has it")
        for step in 1 ... 4000 {
            let first = hills.first(moved: CGFloat(step) * 0.7)
            #expect(first <= 0 && first + CGFloat(hills.count) * hills.length >= width)
            #expect(abs((first - last + 0.7).remainder(dividingBy: hills.length)) < 0.001)
            last = first
        }
    }

    /// A turn or a fold at any moment of a run: the plane is at the new page's own place, touches
    /// nothing, and the tap that goes on is never the one that loses.
    @Test func aTurnKeepsTheRound() {
        let fields = [(350.0, 598.0, 110.0), (1090, 375, 262), (582, 595, 158), (1160, 598, 256)]
        var turns = 0, inGaps = 0
        for seed in 1 ... 12 as ClosedRange<UInt64> {
            for (from, to) in [(0, 1), (1, 0), (2, 3), (3, 2)] {
                let (one, other) = (fields[from], fields[to])
                var flight = LostPageFlight(width: one.0, height: one.1, planeX: one.2, seed: seed)
                for frame in 1 ... 900 {
                    if flight.wantsKick { flight.puff() }
                    _ = flight.advance(by: 1 / 120)
                    guard flight.phase == .flying else { break }
                    guard frame.isMultiple(of: 9) else { continue }
                    var turned = flight
                    turned.setField(width: other.0, height: other.1, planeX: other.2)
                    #expect(turned.planeX == other.2)
                    if turned.strips.contains(where: { abs($0.x - turned.planeX) < 20 }) { inGaps += 1 }
                    turned.puff()
                    // To the top of the kick.
                    for _ in 0 ..< 34 { #expect(!turned.advance(by: 1 / 120).ended, "seed \(seed) frame \(frame) \(from) to \(to)") }
                    turns += 1
                }
            }
        }
        #expect(turns > 1000 && inGaps > 100)
    }

    /// The plane is touched where its paper is, at every tilt (picture and outline turn together): a
    /// little inside it, in the player's favour, and never far from its nose.
    @Test(arguments: [LostPageArt.Pose.climb, .level, .glide]) func theTouchIsThePaper(pose: LostPageArt.Pose) {
        let half = Double(LostPageLayout.planeHalf)
        let plane = LostPageArt.PlanePainter(pose: pose, tones: .of(.day), half: half, scale: 1, grain: 1, tiles: .init())
        let paper = plane.path(plane.wing(far: false)).union(plane.path(plane.wing(far: true))).union(plane.path(plane.body))
        for corner in LostPageFlight.outline {
            #expect(paper.contains(CGPoint(x: corner.x / half, y: corner.y / half)), "\(corner)")
        }
        let drawn = paper.boundingBox, xs = LostPageFlight.outline.map(\.x)
        #expect(Double(drawn.maxX) * half - (xs.max() ?? 0) < 8)
        #expect((xs.min() ?? 0) - Double(drawn.minX) * half < 13)
    }

    /// The pictures come out for every paper, and stay within their memory.
    @Test(arguments: LostPageArt.Look.allCases) func picturesOfAPhone(look: LostPageArt.Look) throws {
        let place = try #require(layout(402, 874, top: 62, bottom: 84))
        let key = LostPagePictures.Key(layout: place, look: look, scale: 3)
        let still = try #require(LostPagePictures.Still(key)), run = try #require(LostPagePictures.Run(key))
        let images = [still.dawn, still.hill, still.ground, still.plane] + run.planes + run.hanging + run.standing
        let bytes = images.reduce(0) { $0 + $1.bytesPerRow * $1.height }
        print("lost page pictures: \(bytes / 1024) KB")
        #expect(bytes < 12_000_000)
    }
}
