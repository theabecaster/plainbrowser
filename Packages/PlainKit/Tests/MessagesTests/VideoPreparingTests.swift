import AVFoundation
import BrowserCore
import Foundation
@testable import Messages
import Testing

/// A picked video made into what is sent (media-send-feel, part B).
struct VideoPreparingTests {
    private struct Clip: ~Copyable {
        let folder = FileManager.default.temporaryDirectory.appending(path: "video-preparing-\(UUID().uuidString)", directoryHint: .isDirectory)
        var file: URL { folder.appending(path: "clip.mov") }

        /// `seconds` of moving noise at 60 frames a second: the hardest thing to make small.
        init(seconds: Int, side: Int = 640) async throws {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let writer = try AVAssetWriter(outputURL: folder.appending(path: "clip.mov"), fileType: .mov)
            let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
                AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: side, AVVideoHeightKey: side / 2,
            ])
            let pixels = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA, kCVPixelBufferWidthKey as String: side,
                kCVPixelBufferHeightKey as String: side / 2,
            ])
            writer.add(input)
            #expect(writer.startWriting())
            writer.startSession(atSourceTime: .zero)
            for frame in 0 ..< seconds * 60 {
                while !input.isReadyForMoreMediaData { await Task.yield() }
                var made: CVPixelBuffer?
                CVPixelBufferCreate(nil, side, side / 2, kCVPixelFormatType_32BGRA, nil, &made)
                let buffer = try #require(made)
                CVPixelBufferLockBaseAddress(buffer, [])
                if let base = CVPixelBufferGetBaseAddress(buffer) {
                    arc4random_buf(base, CVPixelBufferGetDataSize(buffer))
                }
                CVPixelBufferUnlockBaseAddress(buffer, [])
                pixels.append(buffer, withPresentationTime: CMTime(value: Int64(frame), timescale: 60))
            }
            input.markAsFinished()
            await writer.finishWriting()
        }

        deinit { try? FileManager.default.removeItem(at: folder) }
    }

    @Test func aShrunkVideoKeepsItsLengthAndItsBitrate() async throws {
        guard #available(macOS 26.0, *) else { return }
        let clip = try await Clip(seconds: 4)
        let out = clip.folder.appending(path: "out.mp4")
        try await VideoShrinker.shrink(AVURLAsset(url: clip.file), to: out, fit: VideoFit(longSide: 320, bitrate: 600_000)) { _ in }
        let made = AVURLAsset(url: out)
        let track = try #require(try await made.loadTracks(withMediaType: .video).first)
        #expect(try await track.load(.naturalSize) == CGSize(width: 320, height: 160))
        #expect(abs(CMTimeGetSeconds(try await made.load(.duration)) - 4) < 0.1)
        #expect(try await track.load(.nominalFrameRate) < 31)
        // Noise is the worst there is: a real clip runs closer to what was asked.
        #expect(try await track.load(.estimatedDataRate) < 600_000 * 1.25)
        #expect(MediaPreparer.size(of: out) < MediaPreparer.size(of: clip.file))
    }

    @Test func aFileThatIsNoVideoSaysSoAndLeavesNothing() async throws {
        let clip = try await Clip(seconds: 1)
        let words = clip.folder.appending(path: "words.mp4"), out = clip.folder.appending(path: "out")
        try Data("only words".utf8).write(to: words)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        await #expect(throws: MediaPreparer.Failure.unreadable) { _ = try await MediaPreparer.prepareVideo(words, into: out) }
        #expect(try FileManager.default.contentsOfDirectory(atPath: out.path).isEmpty)
    }

    /// The × on a video being made smaller: the work ends as cancelled, never as "too large".
    @Test func aCancelledPreparingIsACancel() async throws {
        let clip = try await Clip(seconds: 4)
        let out = clip.folder.appending(path: "out")
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        let file = clip.file
        let work = Task { try await MediaPreparer.prepareVideo(file, into: out) }
        work.cancel()
        await #expect(throws: CancellationError.self) { _ = try await work.value }
        #expect(try FileManager.default.contentsOfDirectory(atPath: out.path).isEmpty)
    }

    @Test func onlyWhatPassesIsTriedAgain() {
        func error(_ code: Int, under: NSError? = nil) -> NSError {
            NSError(domain: AVFoundationErrorDomain, code: code, userInfo: under.map { [NSUnderlyingErrorKey: $0] } ?? [:])
        }
        #expect(MediaPreparer.isInterruption(error(AVError.Code.operationInterrupted.rawValue)))
        #expect(MediaPreparer.isInterruption(error(AVError.Code.unknown.rawValue, under: error(AVError.Code.operationInterrupted.rawValue))))
        #expect(!MediaPreparer.isInterruption(error(AVError.Code.decodeFailed.rawValue)))
        #expect(!MediaPreparer.isInterruption(MediaPreparer.Failure.tooLarge))
        #expect(!MediaPreparer.isInterruption(CancellationError()))
    }
}
