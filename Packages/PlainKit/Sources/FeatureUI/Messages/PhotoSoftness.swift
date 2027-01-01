import Accelerate
import BrowserCore
import CoreGraphics
import Foundation

/// How a photo on its way looks: a few soft pictures made once, the softest on top, each fading off
/// the next. A level counts how many have gone: 1.5 is the second one half gone. Off the main thread.
nonisolated enum PhotoSoftness {
    /// The preview's, softest first. The last is as clear as a preview gets.
    static func waiting(_ preview: CGImage) -> [CGImage] {
        FixedChoices.messagesSoftShares.compactMap { soften(preview, share: $0, texels: FixedChoices.messagesSoftTexels) }
    }

    /// The photo's own, from the preview's clearest down: what it clears through to sharp.
    static func clearing(_ picture: CGImage) -> [CGImage] {
        FixedChoices.messagesClearShares.compactMap { soften(picture, share: $0, texels: FixedChoices.messagesClearTexels) }
    }

    /// `picture` blurred by `share` of its long side, only as large as that blur needs: the GPU
    /// enlarges it with no edge to see. `texels`: the blur's radius (sigma) in the result's own pixels.
    static func soften(_ picture: CGImage, share: Double, texels: Double) -> CGImage? {
        let long = max(picture.width, picture.height)
        guard long > 0, share > 0 else { return nil }
        let scale = texels / share / Double(long)
        let width = max(1, Int((Double(picture.width) * scale).rounded())), height = max(1, Int((Double(picture.height) * scale).rounded()))
        // The picture's own colours (a phone's photo is Display P3), so nothing shifts as it clears.
        let own = picture.colorSpace.flatMap { $0.model == .rgb && $0.supportsOutput ? $0 : nil }
        guard let space = own ?? CGColorSpace(name: CGColorSpace.sRGB),
              let small = context(width, height, space), let blurred = context(width, height, space)
        else { return nil }
        small.interpolationQuality = .high
        small.draw(picture, in: CGRect(x: 0, y: 0, width: width, height: height))
        guard let from = small.data, let to = blurred.data else { return nil }
        var source = vImage_Buffer(data: from, height: vImagePixelCount(height), width: vImagePixelCount(width), rowBytes: small.bytesPerRow)
        var result = vImage_Buffer(data: to, height: vImagePixelCount(height), width: vImagePixelCount(width), rowBytes: blurred.bytesPerRow)
        let kernel = tent(sigma: texels)
        // The edge goes on past the border, so the blur never darkens or shows a frame there.
        guard vImageTentConvolve_ARGB8888(&source, &result, nil, 0, 0, kernel, kernel, nil, vImage_Flags(kvImageEdgeExtend)) == kvImageNoError
        else { return nil }
        return blurred.makeImage()
    }

    /// The odd tent as wide as a Gaussian of `sigma`: two boxes of w, whose variance is (w² − 1) / 6.
    static func tent(sigma: Double) -> UInt32 {
        let box = max(1, Int((6 * sigma * sigma + 1).squareRoot().rounded()))
        return UInt32(2 * box - 1)
    }

    private static func context(_ width: Int, _ height: Int, _ space: CGColorSpace) -> CGContext? {
        CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: space,
            bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        )
    }

    /// The opacity of the soft picture `index` at `level`.
    static func opacity(_ index: Int, at level: Double) -> Double { 1 - min(1, max(0, level - Double(index))) }

    /// When, in an even move between two levels, its opacity turns: 0, where it starts to go, where it is gone, 1.
    static func turns(_ index: Int, from: Double, to: Double) -> [Double] {
        guard to > from else { return [0, 1] }
        let times = [Double(index), Double(index + 1)].map { ($0 - from) / (to - from) }
        return [0] + times.filter { $0 > 0 && $0 < 1 } + [1]
    }
}

/// A level on its way: known at any moment without asking Core Animation, so a new report goes on
/// from what is on screen.
nonisolated struct SoftGlide: Equatable {
    var from: Double
    var to: Double
    var start: TimeInterval
    var duration: TimeInterval
    /// Slow at both ends (the clearing), or one even pace (the progress).
    var eases = false

    func share(_ time: Double) -> Double {
        let t = min(1, max(0, time))
        return eases ? t * t * (3 - 2 * t) : t
    }

    func level(at now: TimeInterval) -> Double {
        guard duration > 0 else { return to }
        return from + (to - from) * share((now - start) / duration)
    }
}

/// What is known of a photo on its way, kept for as long as it is, whichever tile shows it.
nonisolated struct PhotoWait: Equatable {
    var since: TimeInterval
    /// The most that has come, 0 to 1: a try that starts over never softens the picture again.
    private(set) var reached = 0.0
    private(set) var reportedAt: TimeInterval?

    init(since: TimeInterval) { self.since = since }

    /// How long the picture takes to get there: as long as the report took to come, so it moves
    /// evenly and is always behind what is here. Nil: nothing new.
    mutating func report(_ fraction: Double, at now: TimeInterval) -> TimeInterval? {
        let fraction = min(1, max(0, fraction))
        guard fraction > reached else { return nil }
        let gap = now - (reportedAt ?? since)
        reached = fraction
        reportedAt = now
        return min(FixedChoices.messagesSoftGlide.upperBound, max(FixedChoices.messagesSoftGlide.lowerBound, gap))
    }
}

/// The words under a message's photos on their way: what they say comes only from what is here, and
/// never goes back. One for all of the message's photos.
nonisolated struct PhotoComing: Equatable {
    enum Words: Equatable {
        /// 0 to `messagesComingStages.count`.
        case stage(Int)
        /// The one in front is here: how many more come.
        case rest(Int)
        /// Nothing has come for a while.
        case waiting
    }

    struct Line: Equatable {
        var words: Words
        /// Whole percents, once it takes long enough to ask.
        var percent: Int?
    }

    let since: TimeInterval
    private(set) var share = 0.0
    private var movedAt: TimeInterval
    private var rest: Int?
    private var isClear = false
    private var words: Words?
    private var wordsAt: TimeInterval = 0

    init(since: TimeInterval) {
        self.since = since
        movedAt = since
    }

    /// - Parameter rest: how many are still to come, once the one in front is here.
    /// - Parameter isClear: a middle version shows already, which looks sharp.
    mutating func report(_ share: Double, rest: Int? = nil, isClear: Bool = false, at now: TimeInterval) {
        self.rest = rest
        self.isClear = isClear
        guard share > self.share else { return }
        self.share = min(1, share)
        movedAt = now
    }

    private func due(at now: TimeInterval, heardAt: TimeInterval) -> Words {
        if now - max(movedAt, heardAt) >= FixedChoices.messagesComingSilence { return .waiting }
        if let rest { return .rest(rest) }
        // "Getting clearer…" at least: a picture that looks sharp is not taking shape.
        return .stage(max(isClear ? 2 : 0, FixedChoices.messagesComingStages.count { share >= $0 }))
    }

    /// Nil: too early to say anything.
    /// - Parameter heardAt: when bytes last came for any photo on screen. One that waits its turn behind
    ///   the others does not wait for signal.
    mutating func line(at now: TimeInterval, heardAt: TimeInterval = 0) -> Line? {
        guard now - since >= FixedChoices.messagesComingAfter else { return nil }
        let due = due(at: now, heardAt: heardAt)
        if words != due, words == nil || now - wordsAt >= FixedChoices.messagesComingHolds {
            words = due
            wordsAt = now
        }
        let shows = words == .waiting || now - since >= FixedChoices.messagesComingShareAfter
        return words.map { Line(words: $0, percent: shows ? Int(share * 100) : nil) }
    }

    /// When the line may change with nothing coming.
    func nextChange(after now: TimeInterval, heardAt: TimeInterval = 0) -> TimeInterval? {
        var times = [
            since + FixedChoices.messagesComingAfter, since + FixedChoices.messagesComingShareAfter, max(movedAt, heardAt) + FixedChoices.messagesComingSilence,
        ]
        if let words, words != due(at: now, heardAt: heardAt) { times.append(wordsAt + FixedChoices.messagesComingHolds) }
        return times.filter { $0 > now }.min()
    }
}
