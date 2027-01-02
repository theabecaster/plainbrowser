import AVFoundation
import BrowserCore
import Foundation

/// Writes a video again at a given bitrate (`VideoFit`): H.264 and AAC in an MP4, at most 30 frames
/// a second, with none of the source's metadata.
@available(macOS 26.0, *)
enum VideoShrinker {
    static func shrink(
        _ asset: AVURLAsset, to out: URL, fit: VideoFit, progress: @escaping @Sendable (Double) -> Void
    ) async throws {
        guard let track = try await asset.loadTracks(withMediaType: .video).first else { throw MediaPreparer.Failure.unreadable }
        let (natural, transform) = try await track.load(.naturalSize, .preferredTransform)
        let length = CMTimeGetSeconds(try await asset.load(.duration))
        let size = size(of: natural, longSide: fit.longSide)

        let reader = try AVAssetReader(asset: asset)
        let writer = try AVAssetWriter(outputURL: out, fileType: .mp4)
        writer.shouldOptimizeForNetworkUse = true
        writer.metadata = []

        let frames = AVAssetReaderTrackOutput(
            track: track, outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange]
        )
        let picture = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: size.width, AVVideoHeightKey: size.height,
            AVVideoScalingModeKey: AVVideoScalingModeResizeAspectFill,
            AVVideoColorPropertiesKey: [
                AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2, AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
                AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2,
            ],
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: fit.bitrate, AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel,
                AVVideoMaxKeyFrameIntervalDurationKey: 2, AVVideoAllowFrameReorderingKey: true,
            ] as [String: Any],
        ])
        picture.transform = transform
        guard reader.canAdd(frames), writer.canAdd(picture) else { throw MediaPreparer.Failure.unreadable }
        let shown = reader.outputProvider(for: frames)
        let drawn = writer.inputReceiver(for: picture)

        // Every sound track, mixed: a clip with two (a voice over it) keeps both.
        let sounds = try await asset.loadTracks(withMediaType: .audio)
        let sound = sounds.isEmpty ? nil : AVAssetReaderAudioMixOutput(audioTracks: sounds, audioSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 44_100, AVNumberOfChannelsKey: 2, AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false, AVLinearPCMIsNonInterleaved: false,
        ])
        let voice = AVAssetWriterInput(mediaType: .audio, outputSettings: [
            AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 44_100, AVNumberOfChannelsKey: 2,
            AVEncoderBitRateKey: FixedChoices.messagesVideoSoundBitrate,
        ])
        // A sound that can't be read or written is an error, never a silent video.
        if let sound, !reader.canAdd(sound) || !writer.canAdd(voice) { throw MediaPreparer.Failure.unreadable }
        let heard: Source? = if let sound { reader.outputProvider(for: sound) } else { nil }
        let written: AVAssetWriterInput.SampleBufferReceiver? = if sound != nil { writer.inputReceiver(for: voice) } else { nil }

        try reader.start()
        try writer.start()
        writer.startSession(atSourceTime: .zero)
        do {
            // Both at once: the writer weaves them, and waits for the one that is behind. So each
            // ends its own input however it stops (`copy`), or the other would wait for samples
            // that never come. Neither the reader nor the writer may be cancelled while one of them
            // is in it.
            async let pictures: Void = copy(shown, to: drawn, length: length, progress: progress)
            if let heard, let written { try await copy(heard, to: written) }
            try await pictures
            try Task.checkCancellation()
            if reader.status == .failed { throw reader.error ?? MediaPreparer.Failure.unreadable }
            await writer.finishWriting()
            if writer.status != .completed { throw writer.error ?? MediaPreparer.Failure.unreadable }
            try Task.checkCancellation()
        } catch {
            reader.cancelReading()
            writer.cancelWriting()
            try? FileManager.default.removeItem(at: out)
            throw error
        }
    }

    private typealias Source = AVAssetReaderOutput.Provider<CMReadySampleBuffer<CMSampleBuffer.DynamicContent>>

    private static func copy(
        _ source: sending Source, to target: sending AVAssetWriterInput.SampleBufferReceiver, length: Double, progress: @Sendable (Double) -> Void
    ) async throws {
        try await withTaskExecutorPreference(OwnQueue()) {
            defer { target.finish() }
            var next: Double?
            var told = 0.0
            while let sample = try await source.next() {
                try Task.checkCancellation()
                let time = CMTimeGetSeconds(sample.presentationTimeStamp)
                // At a long video's bitrate, 60 frames a second only halve what each one gets.
                if let next, time < next - 0.004 { continue }
                next = max(next ?? time, time - 1 / 30) + 1 / 30
                try await target.append(sample)
                if length > 0, time / length - told >= 0.01 {
                    told = time / length
                    progress(min(1, told))
                }
            }
        }
    }

    private static func copy(_ source: sending Source, to target: sending AVAssetWriterInput.SampleBufferReceiver) async throws {
        try await withTaskExecutorPreference(OwnQueue()) {
            defer { target.finish() }
            while let sample = try await source.next() {
                try Task.checkCancellation()
                try await target.append(sample)
            }
        }
    }

    /// Runs one side of a video on a queue of its own: the reader's `next()` holds its thread until
    /// a sample is there, and Swift's shared pool has only about a thread per core.
    private final class OwnQueue: TaskExecutor {
        private let queue = DispatchQueue(label: "Plain.Messages.video")

        func enqueue(_ job: consuming ExecutorJob) {
            let qos = DispatchQoS.QoSClass(rawValue: qos_class_t(rawValue: UInt32(job.priority.rawValue))) ?? .utility
            let job = UnownedJob(job)
            queue.async(qos: DispatchQoS(qosClass: qos, relativePriority: 0)) { job.runSynchronously(on: self.asUnownedTaskExecutor()) }
        }
    }

    /// Never larger than the source, both sides even as H.264 asks.
    static func size(of natural: CGSize, longSide: Int) -> (width: Int, height: Int) {
        let long = max(abs(natural.width), abs(natural.height), 1)
        let scale = min(1, Double(longSide) / long)
        func even(_ side: Double) -> Int { max(2, Int((side * scale / 2).rounded()) * 2) }
        return (even(abs(natural.width)), even(abs(natural.height)))
    }
}
