import Foundation

/// How a video is made small enough to send: the size and the bitrate its length leaves room for
/// (media-send-feel, 2026-12-23). The system's exporter picks its own bitrate and does not keep to
/// a file limit (measured: 8 minutes asked to stay under 99 MB came out at 111), so a long video's
/// is chosen here, once, and the export runs once.
public struct VideoFit: Sendable, Equatable {
    /// The picture's long side, in pixels.
    public var longSide: Int
    /// Bits a second for the picture; the sound has `FixedChoices.messagesVideoSoundBitrate`.
    public var bitrate: Int

    public init(longSide: Int, bitrate: Int) {
        self.longSide = longSide
        self.bitrate = bitrate
    }

    /// Bits a second a picture may use so that `seconds` of it, with sound, stay in the limit.
    static func room(seconds: Double) -> Double {
        guard seconds > 0 else { return .infinity }
        let bits = Double(FixedChoices.messagesVideoMaxBytes) * 8 * FixedChoices.messagesVideoFill
        return bits / seconds - Double(FixedChoices.messagesVideoSoundBitrate)
    }

    /// The largest picture that still looks right at the bitrate the length leaves, nil when none does.
    public static func plan(seconds: Double) -> VideoFit? {
        let room = room(seconds: seconds)
        for step in FixedChoices.messagesVideoSteps where room >= Double(step.least) {
            return VideoFit(longSide: step.longSide, bitrate: Int(min(room, Double(step.most))))
        }
        return nil
    }

    /// Whether a picked video can be sent at all. One that is small enough already always can.
    public static func canSend(seconds: Double?, bytes: Int64) -> Bool {
        if bytes <= Int64(FixedChoices.messagesVideoMaxBytes) - FixedChoices.messagesSealingRoom { return true }
        guard let seconds, seconds > 0 else { return true }
        return plan(seconds: seconds) != nil
    }
}

extension FixedChoices {
    /// The sizes a long video is made in, largest first: `least` is where that size starts to show
    /// blocks in motion, so a smaller picture looks better from there down; `most` is what more
    /// bits no longer improve. The last `least` is also the end: about 14 minutes. Past it a video
    /// would arrive as a smear, and is refused where it is picked.
    public static let messagesVideoSteps: [(longSide: Int, least: Int, most: Int)] = [
        (1280, 2_400_000, 8_000_000), (960, 1_400_000, 5_000_000), (640, 850_000, 2_500_000),
    ]
    /// A video's sound: speech and phone recordings lose nothing at 96 kbit/s AAC.
    public static let messagesVideoSoundBitrate = 96_000
    /// How much of the limit a chosen bitrate aims for: encoders run a few percent over.
    public static let messagesVideoFill = 0.92
    /// What encrypting adds to the largest file that fits: 16 bytes for each of its 1,600 chunks
    /// (`AttachmentCipher.sealedLength`; a test holds the two together).
    public static let messagesSealingRoom: Int64 = 25_600
}
