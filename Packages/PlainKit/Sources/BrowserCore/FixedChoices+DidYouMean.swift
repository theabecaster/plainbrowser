import Foundation

// A typed address whose site can't be found (docs/decisions.md, "An address that can't be found:
// correct, suggest or search").
extension FixedChoices {
    /// Endings people mistype for `.com`, `.org`, `.net` and `.edu`, with the one they meant. None
    /// of the typed endings is a real top-level domain, so such a host can't exist and Plain goes
    /// to the fix straight (`HostCorrection.Confidence.go`).
    public static let mistypedEndings: [String: String] = [
        // .com: a key beside one of its letters, two letters swapped, one doubled or one extra.
        "clm": "com", "con": "com", "cpm": "com", "xom": "com", "vom": "com", "cim": "com",
        "cmo": "com", "ocm": "com", "comm": "com", "coom": "com", "ccom": "com", "comn": "com",
        "conm": "com", "cokm": "com", "coim": "com",
        // .org
        "ogr": "org", "rog": "org", "prg": "org", "irg": "org", "otg": "org", "orh": "org",
        "orgg": "org", "oorg": "org", "or": "org",
        // .net
        "nte": "net", "ent": "net", "ner": "net", "nwt": "net", "nrt": "net", "nett": "net",
        "neet": "net",
        // .edu
        "eud": "edu", "edy": "edu", "deu": "edu",
    ]

    /// Real endings that are often `.com` cut short or mistyped. A name under one of them can
    /// exist, so a fix to `.com` is only offered on the "Did you mean" page, never taken by itself.
    public static let maybeMistypedEndings: [String: String] = [
        "co": "com", "cm": "com", "om": "com", "ne": "net",
    ]

    /// Big sites people type by name. A host one key away from one of them (`gogle.com`) is offered
    /// on the "Did you mean" page, never opened by itself. Short names (`x.com`) are left out: one
    /// key from them is too many other names.
    public static let wellKnownSites: [String] = [
        "google.com", "youtube.com", "facebook.com", "instagram.com", "wikipedia.org", "amazon.com",
        "apple.com", "icloud.com", "twitter.com", "reddit.com", "netflix.com", "linkedin.com",
        "microsoft.com", "github.com", "yahoo.com", "duckduckgo.com", "whatsapp.com", "tiktok.com",
        "pinterest.com", "ebay.com", "nytimes.com", "theguardian.com", "twitch.tv", "spotify.com",
        "paypal.com", "dropbox.com", "outlook.com", "office.com", "imdb.com", "etsy.com",
        "walmart.com", "target.com", "stackoverflow.com", "medium.com", "quora.com",
        "craigslist.org", "weather.com", "booking.com", "airbnb.com", "openai.com", "chatgpt.com",
        "mozilla.org", "espn.com", "bbc.co.uk", "bbc.com", "cnn.com", "discord.com", "notion.so",
        "figma.com", "shopify.com", "wordpress.com", "tumblr.com", "vimeo.com", "zillow.com",
    ]

    /// A name is compared with visited and well-known sites only from this length (without `www.`
    /// and its ending): one key from a three-letter name is another real name as often as a typo.
    public static let correctionMinimumLength = 4

    /// Generic endings of the public internet that a typed name may be corrected under or searched
    /// for (with every two-letter country ending). A name under any other ending may be a private
    /// network's own, and a search would send it to the engine.
    public static let publicEndings: Set<String> = [
        "com", "org", "net", "edu", "gov", "mil", "int", "info", "biz", "name", "pro", "app", "dev",
        "page", "xyz", "online", "site", "store", "shop", "tech", "blog", "news", "cloud", "design",
        "art", "games", "media", "live", "life", "world", "today", "space", "website", "agency",
        "studio", "digital", "email", "social", "club", "fun", "wiki", "link", "one", "top", "nyc",
        "london", "berlin", "paris", "tokyo", "travel", "museum", "aero", "coop", "jobs", "mobi",
        "tel", "asia", "cat", "post", "google", "apple", "amazon", "microsoft", "gay", "bank",
        "insurance", "health", "law", "music", "film", "photo", "photography", "codes", "software",
        "systems", "network", "education", "academy", "school", "university", "church", "city",
        "community", "company", "group", "inc", "llc", "ltd", "solutions", "services", "support",
    ]

    /// Endings for names on the person's own network or reserved for tests. A name like these that
    /// can't be found is never corrected or sent to the search engine: it is private.
    public static let privateNameEndings: [String] = [
        "local", "localhost", "localdomain", "internal", "intranet", "corp", "lan", "home",
        "home.arpa", "arpa", "test", "example", "invalid", "onion", "ts.net",
    ]

    /// How long the check of the suggested names may take (one lookup each, in parallel, off the
    /// main thread); past this Plain treats a name as not there.
    public static let correctionLookupTimeout: Duration = .milliseconds(1500)

    /// At most this many sites on the "Did you mean" page, so it stays a short choice.
    public static let didYouMeanMaxSuggestions = 3

    /// The visited sites a typed name is compared with: the most used pages in history, read in one
    /// bounded query, plus every favorite.
    public static let correctionHistoryPages = 3000
}
