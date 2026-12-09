import Foundation

// Link tracking parameters (docs/decisions.md, "Link tracking parameters"). The one list Plain
// strips from links, in a file of its own so the lanes that edit FixedChoices.swift never meet here.
extension FixedChoices {
    /// Click identifiers: a value made for one click on an ad, an email or a share, so the site the
    /// link goes to (and the ad network behind it) can tie the visit to the person who clicked.
    /// Nothing on the page needs them. Plain removes them from links it copies and shares, and
    /// from links other apps open in Plain and addresses pasted or typed into the field.
    ///
    /// Source: Brave's query filter (brave-core `query_filter`, the list Firefox's and DuckDuckGo's
    /// match closely), the same parameters Safari's Link Tracking Protection removes in Mail,
    /// Messages and Private Browsing. Left out on purpose: `mkt_tok` (Marketo's unsubscribe and
    /// email-preference pages need it; Brave keeps it there too) and any name a site could use for
    /// its own content.
    public static let linkClickIdentifiers: Set<String> = [
        // Google Ads, Display & Video 360, and Google's iOS and web-to-app click ids.
        "gclid", "gclsrc", "dclid", "gbraid", "wbraid",
        // Meta: Facebook and Instagram.
        "fbclid", "igshid",
        // Microsoft Advertising, X (Twitter), TikTok, LinkedIn, Yandex.
        "msclkid", "twclid", "ttclid", "li_fat_id", "yclid", "ysclid",
        // Email marketing: Mailchimp, HubSpot, MailerLite, Vero, Blueshift, Olytics.
        "mc_eid", "_hsenc", "_hsmi", "__hssc", "__hstc", "__hsfp", "hsctatracking",
        "ml_subscriber", "ml_subscriber_hash", "vero_conv", "vero_id", "bsft_clkid", "bsft_uid",
        "oly_anon_id", "oly_enc_id",
        // Affiliate and attribution networks: Impact, Rakuten, Wicked Reports, Branch, Openstat.
        "irclickid", "rb_clickid", "wickedid", "_branch_match_id", "_openstat",
    ]

    /// Campaign tags: which newsletter, ad or post a link came from. Not tied to the person, so
    /// a navigation keeps them (sites read them for their own counts), but a link someone copies
    /// or shares carries them to everyone who opens it, and they make it long and unreadable.
    /// Removed from copied and shared links only. Source: Firefox's "Copy Clean Link" list.
    public static let linkCampaignPrefixes: [String] = ["utm_"]
    /// Campaign tags that are whole names, not prefixes: Mailchimp's campaign, Matomo's and
    /// Piwik's, Adobe's, and Google Analytics' cross-domain linker (`_gl`, the visitor's id).
    public static let linkCampaignParameters: Set<String> = [
        "mc_cid", "mtm_campaign", "mtm_source", "mtm_medium", "mtm_cid", "pk_campaign", "pk_source",
        "pk_medium", "pk_cid", "s_cid", "_gl",
    ]

    /// A share id that only means "who shared this" on its own sites: a generic name elsewhere,
    /// so it goes only there, from copied and shared links. YouTube's and Spotify's `si` and
    /// Instagram's `igsh` name the account that pressed Share.
    public static let linkShareIdentifiers: [String: Set<String>] = [
        "youtube.com": ["si"], "youtu.be": ["si"], "music.youtube.com": ["si"],
        "open.spotify.com": ["si"], "instagram.com": ["igsh"],
    ]
}
