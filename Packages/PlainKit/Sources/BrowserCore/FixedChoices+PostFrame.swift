import Foundation

/// What the post frame decides (docs/research/messages.md §4 and §6).
extension FixedChoices {
    /// The platforms whose posts show in Post View (the post frame): their own pages wall a
    /// signed-out visitor or push their app, and their official embeds do not. YouTube joined on
    /// 2026-12-08 (owner: "show properly and allow me to play it"): its mobile page plays, but
    /// under "Open App" banners and with its own feed around the video; its privacy-enhanced
    /// embed (`youtube-nocookie.com`) is the video alone, and a video whose owner turned
    /// embedding off falls back to the page by itself. Reddit, Facebook (videos and reels), Threads
    /// and Spotify joined on 2026-12-08 (post-view-2): their embeds show a public post signed out,
    /// where their pages put a sign-in sheet, an app prompt or a bot check over it; Spotify's plays
    /// the same preview its page does, without the sign-in card. Apple Music stays its page: its
    /// links are universal links the Music app takes (docs/research/post-viewing.md, "Post View,
    /// more sites").
    public static let postFramePlatforms: Set<SocialLink.Platform> = [
        .instagram, .tiktok, .x, .youtube, .reddit, .facebook, .threads, .spotify,
    ]
    /// Embed web views alive at once: the one on screen and one more (two panes side by side
    /// now, the next video of a conversation in phase 3). A third takes the oldest one's place.
    /// Each is a web content process of 60 to 150 MB with a video in it (the memory proof).
    public static let postFrameMaxLiveEmbeds = 2
    /// An embed that has shown nothing after this long is not coming: the fallback takes its
    /// place. The slowest embed measured on LTE first painted in under 5 s; three times that.
    public static let postFrameLoadWait: Duration = .seconds(15)
    /// A post that sizes itself says its height within a second of its frame's load; Instagram's
    /// page for a post it will not show (removed, private, age-gated) never does. Past this the
    /// fallback shows (the embed proof's rule, checked on 30 Instagram links).
    public static let postFrameMeasureWait: Duration = .seconds(3)
}
