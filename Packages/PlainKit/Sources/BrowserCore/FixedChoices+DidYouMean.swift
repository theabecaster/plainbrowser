import Foundation

// A typed address whose site can't be found (owner, 2026-12-07: "fix it, we just can't open").
// docs/decisions.md, "An address that can't be found: correct, suggest or search".
extension FixedChoices {
    /// Endings people mistype for `.com`, `.org`, `.net` and `.edu`, with the one they meant.
    /// None of the typed endings is a real top-level domain, so a host that ends in one can't
    /// exist, and the fix keeps every other label exactly as typed: the same site under its real
    /// ending. Plain goes there straight, as Safari and Chrome do (`HostCorrection.Confidence.go`).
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

    /// Real endings that are often `.com` cut short or mistyped: Colombia's `.co`, Cameroon's
    /// `.cm`, Oman's `.om`, Niger's `.ne`. A name under one of them can exist, so a fix to `.com`
    /// is only offered on the "Did you mean" page, never taken by itself.
    public static let maybeMistypedEndings: [String: String] = [
        "co": "com", "cm": "com", "om": "com", "ne": "net",
    ]

    /// Big sites people type by name. A host one key away from one of them (`gogle.com`,
    /// `developer.aple.com`) is offered on the "Did you mean" page, never opened by itself: Plain
    /// never decides on its own that a typed name meant another one it hasn't seen the person use.
    /// Short names (`x.com`) are left out, since one key from them is too many other names.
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

    /// A name is compared with visited and well-known sites only from this length (the host
    /// without `www.` and its ending: `ebay` in `ebay.com`): one key from a three-letter name
    /// (`bbc`, `cnn`) is another real name as often as a typo.
    public static let correctionMinimumLength = 4

    /// Generic endings of the public internet that a typed name may be corrected under or searched
    /// for (with every two-letter country ending). A name under any other ending may be a private
    /// network's own (`build.team`), so it keeps the error page: a search can't find it, and its
    /// name would go to the engine.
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

    /// Endings for names on the person's own network (a printer, a NAS, a Tailscale machine) or
    /// reserved for tests. A name like these that can't be found is never corrected or sent to the
    /// search engine: it is private, and a search can't find it either. The error page says so.
    public static let privateNameEndings: [String] = [
        "local", "localhost", "localdomain", "internal", "intranet", "corp", "lan", "home",
        "home.arpa", "arpa", "test", "example", "invalid", "onion", "ts.net",
    ]

    /// How long the check of the suggested names may take (one lookup each, in parallel, off the
    /// main thread). A name that resolves answers in tens of milliseconds, a cached one at once;
    /// past this Plain treats it as not there and moves on, so the page is never stuck waiting.
    public static let correctionLookupTimeout: Duration = .milliseconds(1500)

    /// At most this many sites on the "Did you mean" page, so it stays a short choice.
    public static let didYouMeanMaxSuggestions = 3

    /// The visited sites a typed name is compared with: the most used pages in history, read in
    /// one bounded query (the frecency index), plus every favorite. The few thousand comparisons
    /// take well under a millisecond, off the main thread.
    public static let correctionHistoryPages = 3000
}
