@testable import FeatureUI
import Testing
import simd

/// How the sticker leaves by itself: it dries, its glue fails, it falls (`NoticeStickerPaper`).
@Suite struct NoticeStickerPaperTests {
    private static let phone = SIMD2<Float>(386, 65)
    private func paper(_ seed: UInt64, _ sheet: SIMD2<Float> = phone, mirrored: Bool = false) -> NoticeStickerPaper {
        NoticeStickerPaper(sheet: sheet, room: 775, mirrored: mirrored, seed: seed)
    }

    @Test func aSeedIsOneLeavingAndNoTwoTheSame() {
        let one = paper(1)
        #expect(one.points == paper(1).points)
        #expect(one.points != paper(2).points)
    }

    /// While it dries its rim lifts and the words, inside it, lie flat.
    @Test(arguments: 1...12 as ClosedRange<UInt64>) func theWordsLieFlatWhileItDries(seed: UInt64) {
        let paper = paper(seed), flat = paper.flat
        #expect(paper.points(at: 0.05).allSatisfy { $0.z < 3 })
        let dry = paper.points(at: NoticeStickerPaper.dries)
        #expect(dry.contains { $0.z > 3 })
        let inside = flat.indices.filter { abs(flat[$0].x) < 120 && abs(flat[$0].y) < 12 }
        #expect(!inside.isEmpty && inside.allSatisfy { dry[$0].z < 2 && simd_distance(dry[$0], flat[$0]) < 2 })
    }

    /// The glue goes faster and faster to the last corner, that one holds alone for a moment, and
    /// the fall takes no longer than a sheet of paper that size may.
    @Test(arguments: 1...20 as ClosedRange<UInt64>) func thePeelRunsAwayAndTheLastCornerHolds(seed: UInt64) throws {
        let paper = paper(seed), last = try #require(paper.glue.firstIndex { $0 <= 1 }), fails = Int(NoticeStickerPaper.dries * 120)
        func lost(_ from: Int, _ to: Int) -> Int { paper.glue[max(from, fails)] - paper.glue[to] }
        let steps = [lost(last - 24, last - 16), lost(last - 16, last - 8), lost(last - 8, last)]
        #expect(steps[0] < steps[1] && steps[1] < steps[2], "\(steps)")
        #expect((0.5...0.8).contains(paper.free - NoticeStickerPaper.dries))
        #expect(paper.free - Double(last + 1) / 120 > 0.15)
        #expect((0.6...0.85).contains(paper.end - paper.free))
    }

    /// Any size a notice has, either way round: it lets go, and it is off the screen in the end.
    @Test(arguments: [SIMD2(300, 65), SIMD2(420, 85), SIMD2(386, 200), SIMD2(386, 330)] as [SIMD2<Float>], [false, true])
    func everySizeGetsOffTheScreen(sheet: SIMD2<Float>, mirrored: Bool) {
        for seed in 1...4 as ClosedRange<UInt64> {
            let paper = paper(seed, sheet, mirrored: mirrored), end = paper.points(at: paper.end)
            #expect(paper.free > NoticeStickerPaper.dries && paper.end < 3.6)
            #expect(end.allSatisfy { $0.y > 740 && $0.x.isFinite && $0.z >= 0 })
            // Never far enough aside to be cut by its drawn area.
            #expect(paper.points.allSatisfy { abs($0.x) < sheet.x / 2 + 400 })
        }
    }

    @Test func pressedOnAgainItIsFlat() {
        let paper = paper(3), at = 1.2
        #expect(paper.points(at: at, laid: 1).indices.allSatisfy { simd_distance(paper.points(at: at, laid: 1)[$0], paper.flat[$0]) < 0.001 })
    }
}
