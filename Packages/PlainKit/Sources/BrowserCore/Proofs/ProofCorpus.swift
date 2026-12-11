#if DEBUG
import Foundation

/// One link of the embed and card proofs' corpus (docs/research/messages-proofs.md), with the
/// kind it was checked to be.
public struct ProofLink: Hashable, Sendable, Codable {
    public enum Kind: String, Hashable, Sendable, Codable {
        case post, reel, carousel, deleted, `private`, ageRestricted, video, short
    }

    public let platform: SocialLink.Platform
    public let kind: Kind
    public let url: URL
    /// Whose post and how it was checked.
    public let note: String

    init(_ platform: SocialLink.Platform, _ kind: Kind, _ url: String, _ note: String) {
        self.platform = platform
        self.kind = kind
        self.url = URL(string: url)!
        self.note = note
    }

    /// Whether the proof expects the embed to show the post (not a fallback).
    public var expectsEmbed: Bool {
        switch kind {
        case .deleted, .private, .ageRestricted: false
        default: true
        }
    }

    /// Whether the post is a video, so "played inline after one tap" applies.
    public var expectsVideo: Bool {
        switch kind {
        case .reel, .video, .short: true
        default: platform == .tiktok
        }
    }
}

/// The corpus: 30 Instagram links (10 posts, 8 reels, 6 carousels, 2 deleted, 2 private, 2
/// age-restricted, from accounts in several regions), 4 TikTok, 4 YouTube (one a Short) and 3 X
/// posts. Collected and checked logged out on 2026-12-04 (Open Graph, the embed page, YouTube and
/// X oEmbed, TikTok's video page). The private and age-restricted ones are hidden logged out;
/// why (private, age gate or deleted) could not be told without an account.
public enum ProofCorpus {
    public static let links: [ProofLink] = [
        ProofLink(.instagram, .post, "https://www.instagram.com/p/BJBGjUSDf2T/", "@natgeo: Randy Olson photo, Aug 2016 (cited by natgeo.com)."),
        ProofLink(.instagram, .post, "https://www.instagram.com/p/DYhqaremniv/", "@nasa: Milky Way from space."),
        ProofLink(.instagram, .post, "https://www.instagram.com/p/CUyGAcRJBLx/", "@nasa: Hubble 'It takes two to tango', Oct 2021."),
        ProofLink(.instagram, .post, "https://www.instagram.com/p/CU_WR-_lnyT/", "@nasagoddard: Goddard photo, Oct 2021."),
        ProofLink(.instagram, .post, "https://www.instagram.com/p/CUpgRiSNbLS/", "@nasahubble: #HubbleClassic image, Oct 2021."),
        ProofLink(.instagram, .post, "https://www.instagram.com/p/CUfRskdFcen/", "@spacex: Dragon reentry photo, Sep 2021."),
        ProofLink(.instagram, .post, "https://www.instagram.com/p/CUfd1wpKW0F/", "@europeanspaceagency: ESA (Europe, non-US region), Sep 2021."),
        ProofLink(.instagram, .post, "https://www.instagram.com/p/CUzONgagix8/", "@roscosmosofficial: Roscosmos (Russia, non-US region, Russian caption), Oct 2021."),
        ProofLink(.instagram, .post, "https://www.instagram.com/p/BsOGulcndj-/", "@world_record_egg: World record egg, Jan 2019, one of the most-liked posts ever (Wikipedia list)."),
        ProofLink(.instagram, .post, "https://www.instagram.com/p/ClJqW1ZtmIl/", "@cristiano: Ronaldo/Messi chess photo, Nov 2022 (Wikipedia most-liked list)."),
        ProofLink(.instagram, .reel, "https://www.instagram.com/reel/DfWzUuNAeGd/", "@cristiano: Ronaldo reel (Wikipedia most-liked list)."),
        ProofLink(.instagram, .reel, "https://www.instagram.com/reel/DUNGKnBCSdC/", "@justinflom: Las Vegas funhouse reel, cited as most-liked reel (Wikipedia, Epidemic Sound)."),
        ProofLink(.instagram, .reel, "https://www.instagram.com/reel/DJf0_RmSd-T/", "@insta360: Insta360 brand reel (Wikipedia most-liked list)."),
        ProofLink(.instagram, .reel, "https://www.instagram.com/reel/C9GAp84SPWW/", "@xpogohenry: Viral reel (Wikipedia most-liked list)."),
        ProofLink(.instagram, .reel, "https://www.instagram.com/reel/C_qU9qyo9_M/", "@emilio.piano: Viral piano reel (Wikipedia most-liked list)."),
        ProofLink(.instagram, .reel, "https://www.instagram.com/reel/DITBVk3z6pJ/", "@kishore_mondal_official: Indian creator (non-US region) reel (Wikipedia/Epidemic Sound lists)."),
        ProofLink(.instagram, .reel, "https://www.instagram.com/reel/DDmBy_zRria/", "@sunshinenateastro: Jupiter & Moon astrophotography reel, Dec 2024, ~3M likes."),
        ProofLink(.instagram, .reel, "https://www.instagram.com/reel/CYEu6P6M323/", "@nasawebb: NASA Webb video, Dec 2021; served at /reel/ but product_type=feed (older feed video, not a native c"),
        ProofLink(.instagram, .carousel, "https://www.instagram.com/p/CmUv48DLvxd/", "@leomessi: World Cup 'CAMPEONES DEL MUNDO' (Argentina, non-US), most-liked post ever."),
        ProofLink(.instagram, .carousel, "https://www.instagram.com/p/DN02niAXMM-/", "@taylorswift: Engagement announcement, Aug 2025."),
        ProofLink(.instagram, .carousel, "https://www.instagram.com/p/B4A3Fsup8q0/", "@nasa: 'That's here. That's home.' Earth images."),
        ProofLink(.instagram, .carousel, "https://www.instagram.com/p/CUKrhxINjpu/", "@iss: Earth's horizon at night, Sep 2021."),
        ProofLink(.instagram, .carousel, "https://www.instagram.com/p/CVQZJyjqhZw/", "@thom_astro: Thomas Pesquet (France, non-US, French caption), Oct 2021."),
        ProofLink(.instagram, .carousel, "https://www.instagram.com/p/CZKQ9reOgcm/", "@natgeo: Paul Nicklen photos (cited by natgeo.com)."),
        ProofLink(.instagram, .deleted, "https://www.instagram.com/p/CU5Ok8WhUNm/", "Was @astronomy_eye, linked in es.digitaltrends.com astronomy-accounts article (Oct 2021)."),
        ProofLink(.instagram, .deleted, "https://www.instagram.com/p/eaBLaGmWtr/", "Embedded in digitaltrends.com Sept 2013 Antares launch article; owner unknown."),
        ProofLink(.instagram, .private, "https://www.instagram.com/p/DNCa6ZbRED3/", "Linked by nylon.com 2026 finsta article as Audrey Hobert's finsta post ('Poot memes')"),
        ProofLink(.instagram, .private, "https://www.instagram.com/p/DXrxiLEFFTK/", "Linked by nylon.com 2026 finsta article as Addison Rae's secondary account post ('nondescript still lifes')"),
        ProofLink(.instagram, .ageRestricted, "https://www.instagram.com/p/DTk2kj5EqlZ/", "@budweiserusa post (Jan 2026), code from gondola.cc mirror of the account"),
        ProofLink(.instagram, .ageRestricted, "https://www.instagram.com/p/DTge53ajvO4/", "@budweiserusa post (Jan 2026), code from gondola.cc mirror of the account"),
        ProofLink(.tiktok, .video, "https://www.tiktok.com/@nba/video/7255379108241198378", "@nba Summer League clip, 15M plays."),
        ProofLink(.tiktok, .video, "https://www.tiktok.com/@zachking/video/6768504823336815877", "@zachking Hogwarts broom illusion, one of the most-liked TikToks."),
        ProofLink(.tiktok, .video, "https://www.tiktok.com/@khaby.lame/video/6948740634060639493", "@khaby.lame (Italy, non-US), 249.8M plays."),
        ProofLink(.tiktok, .video, "https://www.tiktok.com/@billieeilish/video/6894081763379924229", "@billieeilish #TimeWarpScan, 400.5M plays."),
        ProofLink(.youtube, .video, "https://www.youtube.com/watch?v=9bZkp7q19f0", "PSY - Gangnam Style M/V (officialpsy)."),
        ProofLink(.youtube, .video, "https://www.youtube.com/watch?v=kJQP7kiw5Fk", "Luis Fonsi - Despacito ft. Daddy Yankee (LuisFonsiVEVO)."),
        ProofLink(.youtube, .short, "https://www.youtube.com/shorts/YlvcFJOE-OE", "MrBeast 'Giving iPhones Instead Of Candy on Halloween', top most-viewed Shorts lists."),
        ProofLink(.youtube, .video, "https://youtu.be/dQw4w9WgXcQ", "Rick Astley - Never Gonna Give You Up (Official Video)."),
        ProofLink(.x, .post, "https://x.com/NASA/status/1383221042504638464", "@NASA, Apr 2021, Mars Helicopter spin test (cited on Wikipedia)."),
        ProofLink(.x, .post, "https://x.com/NASA/status/1970856953640530375", "@NASA, Sep 2025, Artemis II crew names Orion 'Integrity'."),
        ProofLink(.x, .post, "https://x.com/NASAWebb/status/1489319970324496386", "@NASAWebb, Feb 2022, NIRCam first photons."),
    ]

    public static var instagram: [ProofLink] { links.filter { $0.platform == .instagram } }
    /// The embed proof's links: the platforms whose posts open in the post frame and have an
    /// embed here (Instagram, TikTok; X has none in the proofs). YouTube opens its own page
    /// (docs/research/messages.md §4, owner decision of 2026-12-05): `ownPages`.
    public static var embeds: [ProofLink] { links.filter { $0.platform == .instagram || $0.platform == .tiktok } }
    /// The own-page proof's links: the platforms whose cards open the platform's own mobile page.
    public static var ownPages: [ProofLink] { links.filter { $0.platform == .youtube } }
    /// Platforms that still have the post frame, looked at for a move to their own page (it
    /// needs a device run that shows the page plays signed out with no wall or app prompt).
    public static var ownPageCandidates: [ProofLink] { links.filter { $0.platform == .tiktok } }
    /// The card proof's links: §14 asks for Instagram, YouTube and X under 1.5 s.
    public static var cards: [ProofLink] {
        links.filter { $0.platform != .tiktok && $0.expectsEmbed }
    }
}
#endif
