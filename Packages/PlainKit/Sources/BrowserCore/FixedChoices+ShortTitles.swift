import Foundation

// Short tab titles: a cut title row shows the page's own words instead of the start of a long
// title (docs/decisions.md, "Short tab titles"). No setting: a row that fits shows the full title,
// a row that doesn't gets the shortest true version Plain can make.
extension FixedChoices {
    /// Between the page's words and the site's name when a row has room for both ("AirPods Pro –
    /// Amazon"): the en dash Apple's own apps put there.
    public static let shortTitleSiteSeparator = "–"
    /// Segments that are only the site's furniture, never the page: they drop when other words
    /// remain. Lowercased.
    public static let shortTitleBoilerplate: Set<String> = [
        "home", "homepage", "home page", "official site", "official website", "the official site",
        "welcome", "start", "startseite", "inicio", "accueil", "index", "main page", "untitled",
    ]
    /// News labels in front of a headline ("Opinion | …", "Live updates: …"): the headline is the
    /// page. Lowercased.
    public static let shortTitleLabels: Set<String> = [
        "opinion", "analysis", "live", "live updates", "markets live", "breaking", "breaking news",
        "watch", "video", "exclusive", "review", "explainer", "podcast", "newsletter", "sponsored",
    ]
    /// Words that mark a parenthesis at a title's end as selling, not naming ("(Official Music
    /// Video)", "(with Pictures)", "(updated prices 2025)"). Lowercased.
    public static let shortTitleFillerWords: Set<String> = [
        "official", "video", "audio", "lyrics", "lyric", "visualizer", "pictures", "photos",
        "updated", "prices", "free", "hd", "4k", "remastered", "easy", "best", "delicious", "new",
    ]
    /// A piece of a title this short (in words) that starts or ends with the site's name is the
    /// site's name ("Google Search", "BBC News Online"); longer pieces are the page's words.
    public static let shortTitleSiteWords = 4
    /// A title over this many words is a product line or a headline with its dek: it keeps its
    /// first clause. Ten keeps every ordinary headline whole.
    public static let shortTitleLongWords = 10
    /// The first clause of a long title is kept only when it has at least this many words, so a
    /// cut never leaves a fragment ("Apple, …").
    public static let shortTitleMinimumWords = 3

    // MARK: Apple's model

    /// Short titles use only Apple's on-device model, never Private Cloud Compute: a title is
    /// what the person is reading, and it never leaves the phone.
    public static let shortTitlesOnDeviceOnly = true
    /// The model runs only for a title the rules left too long for its row, and only while the
    /// phone is not in Low Power Mode or under thermal pressure (serious or worse): it is polish,
    /// never worth battery or heat. The rules' result shows meanwhile.
    public static let shortTitleModelSkipsLowPower = true
    /// The model's answer cap, in tokens: a short title is under 10 words; the cap is only a guard
    /// against a runaway answer (a tight cap cuts a good answer mid-word).
    public static let shortTitleResponseTokens = 32
    /// An answer longer than this (characters) is not a short title.
    public static let shortTitleModelMaximumLength = 48
    /// The model's answer is at most this many runs of the title's words, less one (so one or
    /// two): "LEGO Millennium Falcon" from "LEGO Star Wars Millennium Falcon" is one cut, three
    /// pieces is a rewrite.
    public static let shortTitleModelRuns = 3
    /// The model runs only when the rules' result has at least this many words: a shorter one
    /// has nothing to drop (measured: on 1 to 3 words the model only rewrites or leaks its
    /// instructions).
    public static let shortTitleModelMinimumWords = 4
    /// Small words a clean cut keeps: an answer never ends on one, and two runs are never split
    /// only by them (the model's telegraph style: "Apply for Passport"). Lowercased; the
    /// languages Apple's model writes most.
    public static let shortTitleSmallWords: Set<String> = [
        "a", "an", "the", "of", "to", "in", "on", "at", "for", "from", "by", "with", "and", "or",
        "as", "that", "is", "are", "be", "this", "it", "its", "into", "how", "what", "why",
        "el", "la", "los", "las", "de", "del", "y", "en", "un", "una", "para", "por", "con",
        "le", "les", "des", "du", "et", "une", "pour", "der", "die", "das", "und", "für", "mit", "von", "im",
    ]
    /// Words this long in the rules' result are the title's point: the model's answer keeps at
    /// least one, so "Pro – Amazon" for an AirPods page is refused.
    public static let shortTitleKeyWordLength = 4
    /// Short titles kept in memory (each is a few dozen bytes): far more than the open tabs. The
    /// oldest go first. Nothing is written to disk: the rules' result is instant, and a disk copy
    /// of page titles would have to follow history's Clear and each profile.
    public static let shortTitleCacheLimit = 512
}
