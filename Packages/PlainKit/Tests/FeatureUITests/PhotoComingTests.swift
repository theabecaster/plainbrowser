import BrowserCore
import CoreGraphics
import Foundation
import Testing
#if os(iOS)
import UIKit
#endif
@testable import FeatureUI

/// The words under a photo on its way, and how its picture clears.
struct PhotoComingTests {
    private func words(_ coming: inout PhotoComing, _ now: TimeInterval) -> PhotoComing.Words? { coming.line(at: now)?.words }

    @Test func aQuickPhotoSaysNothing() {
        var coming = PhotoComing(since: 100)
        coming.report(0.9, at: 100.5)
        let early = coming.line(at: 100.9)
        #expect(early == nil)
        #expect(coming.nextChange(after: 100.5) == 101)
    }

    @Test func theWordsFollowWhatIsHereAndNeverGoBack() {
        var coming = PhotoComing(since: 0)
        let atFirst = words(&coming, 1)
        #expect(atFirst == .stage(0))
        coming.report(0.4, at: 3)
        let further = words(&coming, 3)
        #expect(further == .stage(1))
        // A try that starts over.
        coming.report(0.1, at: 5)
        #expect(coming.share == 0.4)
        let again = words(&coming, 5)
        #expect(again == .stage(1))
        coming.report(0.95, at: 8)
        let nearly = words(&coming, 8)
        #expect(nearly == .stage(3))
    }

    @Test func aLineStaysLongEnoughToRead() {
        var coming = PhotoComing(since: 0)
        let atFirst = words(&coming, 1)
        #expect(atFirst == .stage(0))
        coming.report(0.5, at: 1.5)
        let tooSoon = words(&coming, 1.5)
        #expect(tooSoon == .stage(0))
        #expect(coming.nextChange(after: 1.5) == 2.5)
        let further = words(&coming, 2.5)
        #expect(further == .stage(1))
    }

    @Test func theShareComesWithALongWait() {
        var coming = PhotoComing(since: 0)
        coming.report(0.456, at: 9)
        let before = coming.line(at: 9.9)
        #expect(before?.percent == nil)
        let after = coming.line(at: 10)
        #expect(after?.percent == 45)
    }

    @Test func stillnessIsSaidAndEndsWithTheNextBytes() {
        var coming = PhotoComing(since: 0)
        coming.report(0.45, at: 8)
        _ = words(&coming, 9)
        let patient = words(&coming, 22.9)
        #expect(patient == .stage(1))
        let still = coming.line(at: 23)
        #expect(still == .init(words: .waiting, percent: 45))
        coming.report(0.47, at: 40)
        let onward = coming.line(at: 40)
        #expect(onward == .init(words: .stage(1), percent: 47))
    }

    @Test func onceTheOneInFrontIsHereItSpeaksOfTheRest() {
        var coming = PhotoComing(since: 0)
        coming.report(0.2, at: 2)
        let front = words(&coming, 2)
        #expect(front == .stage(0))
        coming.report(0.4, rest: 3, at: 5)
        let rest = words(&coming, 5)
        #expect(rest == .rest(3))
        // Swiped to one that is not here.
        coming.report(0.4, at: 7)
        let swiped = coming.line(at: 11)
        #expect(swiped == .init(words: .stage(1), percent: 40))
        coming.report(0.7, rest: 2, at: 13)
        let fewer = coming.line(at: 13)
        #expect(fewer == .init(words: .rest(2), percent: 70))
        let still = words(&coming, 28)
        #expect(still == .waiting)
    }

    @Test func oneBehindTheOthersDoesNotWaitForSignal() {
        var coming = PhotoComing(since: 0)
        let itsTurn = coming.line(at: 20, heardAt: 18)?.words
        #expect(itsTurn == .stage(0) && coming.nextChange(after: 20, heardAt: 18) == 33)
        let silent = coming.line(at: 33, heardAt: 18)?.words
        #expect(silent == .waiting)
    }

    @Test func aMiddleVersionIsNotTakingShape() {
        var coming = PhotoComing(since: 0)
        coming.report(0.1, at: 1)
        let atFirst = words(&coming, 1)
        #expect(atFirst == .stage(0))
        coming.report(0.35, isClear: true, at: 4)
        let clear = words(&coming, 4)
        #expect(clear == .stage(2))
        coming.report(0.95, isClear: true, at: 8)
        let nearly = words(&coming, 8)
        #expect(nearly == .stage(3))
    }

    // MARK: The picture

    @Test func theBlurIsNeverAheadOfTheBytesAndNeverGoesBack() {
        var wait = PhotoWait(since: 0)
        let first = wait.report(0.3, at: 1)
        #expect(first == 1)
        let less = wait.report(0.2, at: 2)
        #expect(less == nil)
        #expect(wait.reached == 0.3)
        let slow = wait.report(0.32, at: 60)
        #expect(slow == FixedChoices.messagesSoftGlide.upperBound)
        for eases in [false, true] {
            let glide = SoftGlide(from: 0.4, to: 1.2, start: 10, duration: 2, eases: eases)
            var last = 0.4
            for step in 0...40 {
                let level = glide.level(at: 10 + Double(step) / 10)
                #expect(level >= last && level <= 1.2)
                last = level
            }
            #expect(last == 1.2)
        }
    }

    @Test func oneSoftPictureIsAlwaysWhole() {
        // Each lies on the next: at any level at most one is part gone, and the one under it is whole.
        for step in 0...30 {
            let level = Double(step) / 10
            let part = (0..<3).filter { (0.001..<0.999).contains(PhotoSoftness.opacity($0, at: level)) }
            #expect(part.count <= 1)
            if let index = part.first, index + 1 < 3 { #expect(PhotoSoftness.opacity(index + 1, at: level) == 1) }
        }
    }

    /// The few points an even move is drawn with say the same as the move itself.
    @Test func anEvenMoveNeedsOnlyItsTurns() {
        for (from, to) in [(0.0, 3.0), (0.2, 0.4), (0.5, 1.5), (1, 2), (2.9, 3)] {
            for index in 0..<3 {
                let times = PhotoSoftness.turns(index, from: from, to: to)
                #expect(times.first == 0 && times.last == 1 && times == times.sorted())
                let values = times.map { PhotoSoftness.opacity(index, at: from + (to - from) * $0) }
                for step in 0...40 {
                    let t = Double(step) / 40
                    let next = max(1, times.firstIndex { $0 >= t } ?? 1)
                    let drawn = values[next - 1] + (values[next] - values[next - 1]) * (t - times[next - 1]) / (times[next] - times[next - 1])
                    #expect(abs(drawn - PhotoSoftness.opacity(index, at: from + (to - from) * t)) < 1e-9)
                }
            }
        }
    }

    #if os(iOS)
    @Test @MainActor func aLineThatComesBackSaysOnlyTheNewWords() {
        let line = ChatComingLine(frame: CGRect(x: 0, y: 0, width: 200, height: 16)), font = UIFont.preferredFont(forTextStyle: .caption1)
        line.say("one", words: .stage(0), font: font, trailing: false, animated: false)
        let sheet = line.subviews.first
        line.say("two", words: .stage(1), font: font, trailing: false, animated: false)
        #expect(line.subviews.count == 1 && line.subviews.first !== sheet, "words in sight give way to others")
        line.hide(over: 0)
        #expect(line.isHidden && line.textForTest == nil && line.words == nil && !line.isLitForTest)
        let kept = line.subviews.first
        line.say("three", words: .rest(2), font: font, trailing: true, animated: false)
        #expect(line.subviews.count == 1 && line.subviews.first === kept, "made once")
        #expect(line.textForTest == "three" && line.subviews.first?.alpha == 1)
    }

    /// The same view for the next photo: nothing of the last one is in it, and it has its own number of pictures.
    @Test @MainActor func aSoftViewStandsForTheNextPhoto() throws {
        let images = try (0..<5).map { _ in UIImage(cgImage: try picture(8, 8) { $0.fill(CGRect(x: 0, y: 0, width: 8, height: 8)) }) }
        let soft = ChatSoftView()
        soft.stand(Array(images[0..<4]), reached: 0)
        #expect(soft.picturesForTest == [images[0]], "one covered whole has no sheet")
        soft.follow(0.5, over: 0)
        #expect(soft.levelForTest == 1.5 && soft.picturesForTest == Array(images[0..<3]))
        soft.follow(0.9, over: 0)
        #expect(soft.picturesForTest == [nil, images[1], images[2]], "one that is gone lets its picture go")
        soft.clear(through: [images[3], images[4]]) {}
        #expect(soft.isClearing && soft.picturesForTest == [nil, nil, images[2], images[3], images[4]])
        soft.rest()
        #expect(soft.isHidden && !soft.isClearing && soft.subviews.allSatisfy { ($0 as? UIImageView)?.image == nil })
        let before = soft.stands
        soft.stand([images[4], images[3], images[2]], reached: 0)
        #expect(soft.stands == before + 1 && !soft.isHidden)
        #expect(soft.subviews.count == 2 && soft.levelForTest == 0 && soft.picturesForTest == [images[4], nil])
        #expect(soft.subviews.last?.alpha == 1 && soft.subviews.allSatisfy { $0.layer.animationKeys() == nil })
    }
    #endif

    private func picture(_ width: Int, _ height: Int, _ draw: (CGContext) -> Void) throws -> CGImage {
        let context = try #require(CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ))
        draw(context)
        return try #require(context.makeImage())
    }

    private func pixels(_ image: CGImage) throws -> [[UInt8]] {
        var bytes = [UInt8](repeating: 0, count: image.width * image.height * 4)
        let context = try #require(CGContext(
            data: &bytes, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: image.width * 4,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ))
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        return stride(from: 0, to: bytes.count, by: 4).map { Array(bytes[$0..<$0 + 3]) }
    }

    @Test func aSoftPictureKeepsItsColourToTheEdge() throws {
        let plain = try picture(24, 32) { context in
            context.setFillColor(CGColor(srgbRed: 0.8, green: 0.4, blue: 0.2, alpha: 1))
            context.fill(CGRect(x: 0, y: 0, width: 24, height: 32))
        }
        for soft in PhotoSoftness.waiting(plain) + PhotoSoftness.clearing(plain) {
            for pixel in try pixels(soft) {
                #expect(abs(Int(pixel[0]) - 204) <= 2 && abs(Int(pixel[1]) - 102) <= 2 && abs(Int(pixel[2]) - 51) <= 2)
            }
        }
    }

    @Test func aSoftPictureIsSmall() throws {
        let preview = try picture(24, 32) { $0.fill(CGRect(x: 0, y: 0, width: 12, height: 32)) }
        let photo = try picture(600, 800) { $0.fill(CGRect(x: 0, y: 0, width: 300, height: 800)) }
        func bytes(_ images: [CGImage]) -> Int { images.reduce(0) { $0 + $1.bytesPerRow * $1.height } }
        let waiting = PhotoSoftness.waiting(preview), clearing = PhotoSoftness.clearing(photo)
        #expect(waiting.count == FixedChoices.messagesSoftShares.count)
        #expect(clearing.count == FixedChoices.messagesClearShares.count)
        #expect(bytes(waiting) < 128 * 1024)
        #expect(bytes(clearing) < 1024 * 1024 + 128 * 1024)
        print("[soft] waiting \(bytes(waiting)) bytes, clearing \(bytes(clearing)) bytes")
    }
}
