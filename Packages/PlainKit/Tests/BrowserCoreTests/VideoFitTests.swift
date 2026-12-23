@testable import BrowserCore
import Testing

/// The size and bitrate a long video is sent at (media-send-feel, part B).
struct VideoFitTests {
    @Test func whateverIsPlannedFitsTheLimit() throws {
        for seconds in stride(from: 5.0, through: 815, by: 10) {
            let fit = try #require(VideoFit.plan(seconds: seconds), "\(seconds) s")
            let bytes = Double(fit.bitrate + FixedChoices.messagesVideoSoundBitrate) * seconds / 8
            #expect(bytes <= Double(FixedChoices.messagesVideoMaxBytes) * FixedChoices.messagesVideoFill + 1, "\(seconds) s")
        }
    }

    @Test func aLongerVideoIsNeverLargerOrFiner() throws {
        var last = try #require(VideoFit.plan(seconds: 10))
        #expect(last.longSide == 1280)
        for seconds in stride(from: 15.0, through: 815, by: 10) {
            let fit = try #require(VideoFit.plan(seconds: seconds))
            #expect(fit.longSide <= last.longSide)
            #expect(fit.longSide < last.longSide || fit.bitrate <= last.bitrate)
            last = fit
        }
    }

    @Test func onlyAVideoNoSizeFitsIsRefused() {
        // Where it ends: a little over 13 and a half minutes.
        #expect(VideoFit.plan(seconds: 815) != nil)
        #expect(VideoFit.plan(seconds: 816) == nil)
        let hour = 3600.0
        #expect(VideoFit.plan(seconds: hour) == nil)
        #expect(!VideoFit.canSend(seconds: hour, bytes: 2_000_000_000))
        #expect(VideoFit.canSend(seconds: 600, bytes: 2_000_000_000))
        // Small enough already: never refused for its length.
        #expect(VideoFit.canSend(seconds: hour, bytes: 60_000_000))
        // A length nobody could read is not a reason either.
        #expect(VideoFit.canSend(seconds: nil, bytes: 2_000_000_000))
    }
}
