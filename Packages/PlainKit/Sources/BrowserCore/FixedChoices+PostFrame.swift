import Foundation

/// What the post frame decides.
extension FixedChoices {
    /// The platforms whose posts show in Post View (the post frame): their own pages wall a
    /// signed-out visitor or push their app, and their official embeds do not. A YouTube video
    /// whose owner turned embedding off falls back to the page by itself. Apple Music stays its
    /// page: its links are universal links the Music app takes.
    public static let postFramePlatforms: Set<SocialLink.Platform> = [
        .instagram, .tiktok, .x, .youtube, .reddit, .facebook, .threads, .spotify,
    ]
    /// Embed web views alive at once: the one on screen and one more. A third takes the oldest
    /// one's place. Each is a web content process of 60 to 150 MB with a video in it.
    public static let postFrameMaxLiveEmbeds = 2
    /// An embed that has shown nothing after this long is not coming: the fallback takes its place.
    /// Three times the slowest embed measured on LTE.
    public static let postFrameLoadWait: Duration = .seconds(15)
    /// A post that sizes itself says its height within a second of its frame's load; Instagram's
    /// page for a post it will not show (removed, private, age-gated) never does. Past this the
    /// fallback shows.
    public static let postFrameMeasureWait: Duration = .seconds(3)
}
