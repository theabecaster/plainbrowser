import AVFoundation
import BrowserCore
import Foundation
@testable import Messages
import MessagesCore
import Synchronization
import Testing

/// One after another: a simulator decodes only so many videos at once.
@Suite(.serialized) struct VideoPreparingTests {
    private struct Clip: ~Copyable {
        let folder = FileManager.default.temporaryDirectory.appending(path: "video-preparing-\(UUID().uuidString)", directoryHint: .isDirectory)
        var file: URL { folder.appending(path: "clip.mov") }

        /// `seconds` of moving noise at 60 frames a second, the hardest thing to make small, with a
        /// tone, held upright as a phone's films are. `block`: the side of the noise's squares, in
        /// pixels. Of single pixels no encoder makes 600 kbit/s; of larger squares it can, with
        /// work.
        init(seconds: Int, side: Int = 640, block: Int = 1) async throws {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let writer = try AVAssetWriter(outputURL: folder.appending(path: "clip.mov"), fileType: .mov)
            // Its index comes first, so a file with a broken end still opens.
            writer.shouldOptimizeForNetworkUse = true
            let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
                AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: side, AVVideoHeightKey: side / 2,
            ])
            let pixels = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA, kCVPixelBufferWidthKey as String: side,
                kCVPixelBufferHeightKey as String: side / 2,
            ])
            input.transform = CGAffineTransform(rotationAngle: .pi / 2)
            writer.add(input)
            let sound = AVAssetWriterInput(mediaType: .audio, outputSettings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 44_100, AVNumberOfChannelsKey: 1, AVEncoderBitRateKey: 64_000,
            ])
            writer.add(sound)
            try #require(writer.startWriting())
            writer.startSession(atSourceTime: .zero)
            // All of it first, so the pictures never wait for it.
            try #require(sound.append(Self.tone(seconds: seconds)))
            sound.markAsFinished()
            for frame in 0 ..< seconds * 60 {
                while !input.isReadyForMoreMediaData, writer.status == .writing { await Task.yield() }
                var made: CVPixelBuffer?
                CVPixelBufferCreate(nil, side, side / 2, kCVPixelFormatType_32BGRA, nil, &made)
                let buffer = try #require(made)
                CVPixelBufferLockBaseAddress(buffer, [])
                if let base = CVPixelBufferGetBaseAddress(buffer) {
                    if block == 1 {
                        arc4random_buf(base, CVPixelBufferGetDataSize(buffer))
                    } else {
                        let row = CVPixelBufferGetBytesPerRow(buffer)
                        for top in stride(from: 0, to: side / 2, by: block) {
                            let line = base + top * row
                            for left in stride(from: 0, to: side, by: block) {
                                var color = UInt32.random(in: 0 ... .max)
                                memset_pattern4(line + left * 4, &color, min(block, side - left) * 4)
                            }
                            for y in top + 1 ..< min(top + block, side / 2) { memcpy(base + y * row, line, side * 4) }
                        }
                    }
                }
                CVPixelBufferUnlockBaseAddress(buffer, [])
                try #require(pixels.append(buffer, withPresentationTime: CMTime(value: Int64(frame), timescale: 60)))
            }
            input.markAsFinished()
            await writer.finishWriting()
            try #require(writer.status == .completed)
        }

        private static func tone(seconds: Int) throws -> CMSampleBuffer {
            let count = seconds * 44_100
            let wave = (0 ..< count).map { Int16(8_000 * sin(Double($0) * 2 * .pi * 440 / 44_100)) }
            let bytes = count * 2
            var block: CMBlockBuffer?
            CMBlockBufferCreateWithMemoryBlock(
                allocator: nil, memoryBlock: nil, blockLength: bytes, blockAllocator: nil, customBlockSource: nil, offsetToData: 0,
                dataLength: bytes, flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &block
            )
            let data = try #require(block)
            _ = wave.withUnsafeBytes { CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: data, offsetIntoDestination: 0, dataLength: bytes) }
            var kind = AudioStreamBasicDescription(
                mSampleRate: 44_100, mFormatID: kAudioFormatLinearPCM, mFormatFlags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked,
                mBytesPerPacket: 2, mFramesPerPacket: 1, mBytesPerFrame: 2, mChannelsPerFrame: 1, mBitsPerChannel: 16, mReserved: 0
            )
            var format: CMAudioFormatDescription?
            CMAudioFormatDescriptionCreate(
                allocator: nil, asbd: &kind, layoutSize: 0, layout: nil, magicCookieSize: 0, magicCookie: nil, extensions: nil,
                formatDescriptionOut: &format
            )
            var made: CMSampleBuffer?
            CMAudioSampleBufferCreateReadyWithPacketDescriptions(
                allocator: nil, dataBuffer: data, formatDescription: try #require(format), sampleCount: count, presentationTimeStamp: .zero,
                packetDescriptions: nil, sampleBufferOut: &made
            )
            return try #require(made)
        }

        deinit { try? FileManager.default.removeItem(at: folder) }
    }

    @Test func aShrunkVideoKeepsItsLengthItsSoundAndItsBitrate() async throws {
        guard #available(macOS 26.0, *) else { return }
        let clip = try await Clip(seconds: 4, block: 32)
        let out = clip.folder.appending(path: "out.mp4")
        try await VideoShrinker.shrink(AVURLAsset(url: clip.file), to: out, fit: VideoFit(longSide: 320, bitrate: 600_000)) { _ in }
        let made = AVURLAsset(url: out)
        let track = try #require(try await made.loadTracks(withMediaType: .video).first)
        #expect(try await track.load(.naturalSize) == CGSize(width: 320, height: 160))
        #expect(abs(CMTimeGetSeconds(try await made.load(.duration)) - 4) < 0.1)
        #expect(try await track.load(.nominalFrameRate) < 31)
        let way = try await track.load(.preferredTransform)
        #expect(abs(way.a) < 0.01 && abs(way.b - 1) < 0.01)
        let voice = try #require(try await made.loadTracks(withMediaType: .audio).first)
        #expect(abs(CMTimeGetSeconds(try await voice.load(.timeRange).duration) - 4) < 0.2)
        // A little over is what `messagesVideoFill` and the second try in `MediaPreparer` are for.
        let rate = try await track.load(.estimatedDataRate)
        #expect(rate < 600_000 * 1.25 && rate > 600_000 * 0.4, "asked for 600,000 bits a second, made \(rate)")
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

    /// The sound waits for the pictures in the writer: it must stop too, and leave no half file.
    @Test(.timeLimit(.minutes(1))) func whatStopsHalfWayStopsWhole() async throws {
        guard #available(macOS 26.0, *) else { return }
        let clip = try await Clip(seconds: 4)
        let out = clip.folder.appending(path: "half.mp4")
        await #expect(throws: CancellationError.self) {
            try await VideoShrinker.shrink(AVURLAsset(url: clip.file), to: out, fit: VideoFit(longSide: 320, bitrate: 600_000)) { done in
                if done > 0.3 { withUnsafeCurrentTask { $0?.cancel() } }
            }
        }
        #expect(!FileManager.default.fileExists(atPath: out.path))
    }

    /// Before macOS 27.2 the system's `append` can miss that its input is ready, and wait for good.
    private static let writerIsDependable = if #available(macOS 27.2, *) { true } else { false }

    /// Each side of a video runs on a queue of its own, so a wait for a sample takes no thread of
    /// the shared pool. Detached and counted: a task that waits for good can't be ended.
    @Test(.enabled(if: writerIsDependable)) func asManyVideosAtOnceAsThereAreCoresAllEnd() async throws {
        guard #available(macOS 26.0, *) else { return }
        let clip = try await Clip(seconds: 1, block: 32)
        let count = ProcessInfo.processInfo.activeProcessorCount
        let (ends, end) = AsyncStream.makeStream(of: (any Error)?.self)
        for number in 0 ..< count {
            let file = clip.file, out = clip.folder.appending(path: "out-\(number).mp4")
            Task.detached(priority: .utility) {
                do {
                    try await VideoShrinker.shrink(AVURLAsset(url: file), to: out, fit: VideoFit(longSide: 320, bitrate: 600_000)) { _ in }
                    end.yield(nil)
                } catch { end.yield(error) }
            }
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + 60) { end.finish() }
        var ended = 0, errors: [any Error] = []
        for await error in ends {
            ended += 1
            if let error { errors.append(error) }
            if ended == count { break }
        }
        #expect(ended == count)
        #expect(errors.isEmpty)
    }

    @Test(.enabled(if: writerIsDependable), .timeLimit(.minutes(1)), arguments: [0, 0.95])
    func whatStopsAtTheStartOrTheEndStopsWhole(after share: Double) async throws {
        guard #available(macOS 26.0, *) else { return }
        let clip = try await Clip(seconds: 2, block: 32)
        let out = clip.folder.appending(path: "stopped.mp4")
        let asset = AVURLAsset(url: clip.file)
        let caller = Mutex<Task<Void, any Error>?>(nil)
        let work = caller.withLock { held in
            let work = Task {
                try await VideoShrinker.shrink(asset, to: out, fit: VideoFit(longSide: 320, bitrate: 600_000)) { done in
                    if done > share { caller.withLock { $0?.cancel() } }
                }
            }
            held = work
            return work
        }
        await #expect(throws: CancellationError.self) { try await work.value }
        #expect(!FileManager.default.fileExists(atPath: out.path))
    }

    @Test(.enabled(if: writerIsDependable), .timeLimit(.minutes(1))) func aReadThatFailsHalfWayIsAnErrorAndLeavesNoFile() async throws {
        guard #available(macOS 26.0, *) else { return }
        let clip = try await Clip(seconds: 2, block: 32)
        let out = clip.folder.appending(path: "out.mp4")
        let file = try FileHandle(forWritingTo: clip.file), size = MediaPreparer.size(of: clip.file)
        try file.seek(toOffset: UInt64(size / 2))
        try file.write(contentsOf: Data(repeating: 0xFF, count: size - size / 2))
        try file.close()
        let reached = Mutex(0.0)
        await #expect(throws: (any Error).self) {
            try await VideoShrinker.shrink(AVURLAsset(url: clip.file), to: out, fit: VideoFit(longSide: 320, bitrate: 600_000)) { done in
                reached.withLock { $0 = done }
            }
        }
        #expect(reached.withLock { $0 } > 0)
        #expect(!FileManager.default.fileExists(atPath: out.path))
    }

    /// Half way, the writer's file takes no more bytes. Only files open for writing in this test's own
    /// folder are touched, and the writer keeps those open while it is asked for more.
    @Test(.enabled(if: writerIsDependable), .timeLimit(.minutes(1))) func aWriteThatFailsHalfWayIsAnErrorAndLeavesNoFile() async throws {
        guard #available(macOS 26.0, *) else { return }
        let clip = try await Clip(seconds: 2, block: 32)
        let out = clip.folder.appending(path: "out.mp4"), name = clip.folder.lastPathComponent
        let closed = Mutex(0)
        await #expect(throws: (any Error).self) {
            try await VideoShrinker.shrink(AVURLAsset(url: clip.file), to: out, fit: VideoFit(longSide: 320, bitrate: 600_000)) { done in
                guard done > 0.3, closed.withLock({ $0 }) == 0 else { return }
                let readOnly = open("/dev/null", O_RDONLY)
                defer { close(readOnly) }
                for file in 3 ..< Int32(getdtablesize()) where file != readOnly && fcntl(file, F_GETFL) & O_ACCMODE != O_RDONLY {
                    var path = [CChar](repeating: 0, count: Int(MAXPATHLEN))
                    guard fcntl(file, F_GETPATH, &path) == 0, String(cString: path).contains(name) else { continue }
                    if dup2(readOnly, file) == file { closed.withLock { $0 += 1 } }
                }
            }
        }
        #expect(closed.withLock { $0 } > 0)
        #expect(!FileManager.default.fileExists(atPath: out.path))
    }

    @Test func theRoomForSealingIsWhatSealingTakes() {
        let largest = FixedChoices.messagesVideoMaxBytes - Int(FixedChoices.messagesSealingRoom)
        #expect(AttachmentCipher.sealedLength(plaintextLength: largest) == FixedChoices.messagesVideoMaxBytes)
        #expect(VideoFit.canSend(seconds: 3600, bytes: Int64(largest)))
        #expect(!VideoFit.canSend(seconds: 3600, bytes: Int64(largest) + 1))
    }

    /// Never "too large".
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
        let interrupted = -11847
        func error(_ code: Int, under: NSError? = nil) -> NSError {
            NSError(domain: AVFoundationErrorDomain, code: code, userInfo: under.map { [NSUnderlyingErrorKey: $0] } ?? [:])
        }
        #expect(MediaPreparer.isInterruption(error(interrupted)))
        #expect(MediaPreparer.isInterruption(error(AVError.Code.unknown.rawValue, under: error(interrupted))))
        let several = NSError(domain: "export", code: 1, userInfo: [NSMultipleUnderlyingErrorsKey: [error(interrupted)]])
        #expect(MediaPreparer.isInterruption(several))
        #expect(!MediaPreparer.isInterruption(error(AVError.Code.decodeFailed.rawValue)))
        #expect(!MediaPreparer.isInterruption(MediaPreparer.Failure.tooLarge))
        #expect(!MediaPreparer.isInterruption(CancellationError()))
    }
}
