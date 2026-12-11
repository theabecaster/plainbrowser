import Foundation

// Link tracking parameters (docs/decisions.md, "Link tracking parameters"). The one list Plain
// strips from links, in a file of its own so the lanes that edit FixedChoices.swift never meet here.
extension FixedChoices {
    /// Ad click identifiers: a value made for one click on an ad, so the ad network can tie the
    /// visit to the person who clicked. Nothing on the page needs them. Plain removes them from
    /// links it copies and shares, and from links other apps open in Plain and addresses pasted or
    /// typed into the field.
    ///
    /// Source: Brave's query filter (brave-core `query_filter`, the list Firefox's and DuckDuckGo's
    /// match closely), the same parameters Safari's Link Tracking Protection removes in Mail,
    /// Messages and Private Browsing. Names match exactly as the source writes them.
    public static let linkAdClickIdentifiers: Set<String> = [
        // Google Ads, Display & Video 360, and Google's iOS and web-to-app click ids.
        "gclid", "gclsrc", "dclid", "gbraid", "wbraid",
        // Meta: Facebook and Instagram.
        "fbclid", "igshid",
        // Microsoft Advertising, X (Twitter), TikTok, LinkedIn, Yandex.
        "msclkid", "twclid", "ttclid", "li_fat_id", "yclid", "ysclid",
    ]

    /// Email and affiliate identifiers: who opened which email, or which affiliate sent them. The
    /// same source. They can name the reader to the page: an unsubscribe or preference page (HubSpot,
    /// Mailchimp, MailerLite) and a deep link (Branch) need them, so a link loads with them as
    /// written; a link someone copies or shares goes without, since it would hand their identity
    /// to everyone who opens it. `mkt_tok` (Marketo) is left out even there: Brave keeps it too.
    public static let linkMessageIdentifiers: Set<String> = [
        // Mailchimp, HubSpot, MailerLite, Vero, Blueshift, Olytics.
        "mc_eid", "_hsenc", "_hsmi", "__hssc", "__hstc", "__hsfp", "hsCtaTracking",
        "ml_subscriber", "ml_subscriber_hash", "vero_conv", "vero_id", "bsft_clkid", "bsft_uid",
        "oly_anon_id", "oly_enc_id",
        // Affiliate and attribution networks: Impact, Rakuten, Wicked Reports, Branch, Openstat.
        "irclickid", "rb_clickid", "wickedid", "_branch_match_id", "_openstat",
    ]

    /// Campaign tags: which newsletter, ad or post a link came from. Not tied to the person, so a
    /// navigation keeps them (sites read them for their own counts), but a link someone copies or
    /// shares carries them to everyone who opens it, and they make it long and unreadable.
    /// Removed from copied and shared links only. Google Analytics' own `utm_` names, listed one by
    /// one (a page's own `utm_zone`, a map's Universal Transverse Mercator zone, stays); Mailchimp's
    /// campaign, Matomo's and Piwik's, Adobe's, and Google Analytics' cross-domain linker (`_gl`).
    /// Source: Firefox's "Copy Clean Link" list and Google Analytics' documentation.
    public static let linkCampaignParameters: Set<String> = [
        "utm_source", "utm_medium", "utm_campaign", "utm_term", "utm_content", "utm_id", "utm_name",
        "utm_cid", "utm_reader", "utm_referrer", "utm_social", "utm_social-type",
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

    /// Names that mean the address is signed: a download link from cloud storage (Amazon S3,
    /// Google Cloud, CloudFront, Azure), an OAuth request, a payment or sign-in callback. The
    /// signature covers the query as written, so removing anything breaks the link: Plain leaves
    /// such an address exactly as it is. Matched in any case.
    public static let linkSignatureParameters: Set<String> = [
        "signature", "sig", "x-amz-signature", "x-goog-signature", "oauth_signature", "hmac",
        "token", "key-pair-id",
    ]
}
