import AVFoundation
import BrowserCore
import Foundation

/// Writes a video again at a bitrate of our choice (`VideoFit`): H.264 and AAC in an MP4, standard
/// colors, at most 30 frames a second, with none of the source's metadata.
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
        frames.alwaysCopiesSampleData = false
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
            ],
        ])
        picture.transform = transform
        picture.expectsMediaDataInRealTime = false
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
        voice.expectsMediaDataInRealTime = false
        let heard = sound.map { reader.outputProvider(for: $0) }
        let written = sound == nil ? nil : writer.inputReceiver(for: voice)

        try reader.start()
        try writer.start()
        writer.startSession(atSourceTime: .zero)
        do {
            // Both at once: the writer weaves them, and waits for the one that is behind.
            async let pictures: Void = copy(shown, to: drawn, length: length, progress: progress)
            if let heard, let written { try await copy(heard, to: written) }
            try await pictures
            try Task.checkCancellation()
            await writer.finishWriting()
            if writer.status != .completed { throw writer.error ?? MediaPreparer.Failure.unreadable }
        } catch {
            reader.cancelReading()
            writer.cancelWriting()
            throw error
        }
    }

    private typealias Source = AVAssetReaderOutput.Provider<CMReadySampleBuffer<CMSampleBuffer.DynamicContent>>

    private static func copy(
        _ source: sending Source, to target: sending AVAssetWriterInput.SampleBufferReceiver, length: Double, progress: @Sendable (Double) -> Void
    ) async throws {
        var next = -Double.infinity
        var told = 0.0
        while let sample = try await source.next() {
            try Task.checkCancellation()
            let time = CMTimeGetSeconds(sample.presentationTimeStamp)
            // 60 frames a second at a long video's bitrate only halve what each one gets.
            guard time >= next - 0.004 else { continue }
            next = max(next, time - 1 / 30) + 1 / 30
            try await target.append(sample)
            if length > 0, time / length - told >= 0.01 {
                told = time / length
                progress(min(1, told))
            }
        }
        target.finish()
    }

    private static func copy(_ source: sending Source, to target: sending AVAssetWriterInput.SampleBufferReceiver) async throws {
        while let sample = try await source.next() {
            try Task.checkCancellation()
            try await target.append(sample)
        }
        target.finish()
    }

    /// Never larger than the source, both sides even as H.264 asks.
    static func size(of natural: CGSize, longSide: Int) -> (width: Int, height: Int) {
        let long = max(abs(natural.width), abs(natural.height), 1)
        let scale = min(1, Double(longSide) / long)
        func even(_ side: Double) -> Int { max(2, Int((side * scale / 2).rounded()) * 2) }
        return (even(abs(natural.width)), even(abs(natural.height)))
    }
}
