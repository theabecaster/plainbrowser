@testable import BrowserCore
import Foundation
import Testing

@Suite("Short titles: the rules")
struct TitleShortenerTests {
    /// Every corpus row gives what it gave when the rules were tuned: a change that moves a row
    /// updates the corpus on purpose.
    @Test func corpusIsLocked() {
        for entry in TitleShortenerCorpus.entries {
            let short = TitleShortener.shorten(entry.title, host: entry.host, isSiteRoot: entry.root)
            #expect(short.core == entry.rules, "\(entry.title)")
        }
    }

    /// The corpus' score, as reported in docs/research/notes.md ("Short tab titles"): the rules
    /// alone write what a person would for most titles, and never make one longer.
    @Test func corpusScore() {
        let entries = TitleShortenerCorpus.entries
        #expect(entries.count >= 100)
        var exact = 0
        var shortened = 0
        for entry in entries {
            let short = TitleShortener.shorten(entry.title, host: entry.host, isSiteRoot: entry.root)
            if short.core == entry.ideal { exact += 1 }
            if short.core.count < entry.title.count { shortened += 1 }
            #expect(short.core.count <= entry.title.count, "\(entry.title)")
            #expect(!short.core.isEmpty)
        }
        #expect(exact * 100 >= entries.count * 78, "exact \(exact) of \(entries.count)")
        #expect(shortened * 100 >= entries.count * 80, "shortened \(shortened) of \(entries.count)")
    }

    @Test func siteNameComesOffAndIsKept() {
        let short = TitleShortener.shorten("Swift (programming language) - Wikipedia", host: "en.wikipedia.org")
        #expect(short == ShortTitle(core: "Swift (programming language)", site: "Wikipedia"))
        #expect(short.candidates(after: "Swift (programming language) - Wikipedia") == ["Swift (programming language)"])
    }

    @Test func storePrefixAndProductLine() {
        let title = "Amazon.com: Apple AirPods Pro (2nd Generation) Wireless Ear Buds with USB-C Charging, Up to 2X More"
        let short = TitleShortener.shorten(title, url: URL(string: "https://www.amazon.com/dp/B0D1XD1ZV3"))
        #expect(short.core == "Apple AirPods Pro (2nd Generation) Wireless Ear Buds")
        #expect(short.site == "Amazon")
        #expect(short.candidates(after: title) == ["Apple AirPods Pro (2nd Generation) Wireless Ear Buds – Amazon", short.core])
    }

    @Test func frontPageIsTheSiteName() {
        #expect(TitleShortener.shorten("Reddit - Dive into anything", url: URL(string: "https://www.reddit.com/")).core == "Reddit")
        // Not the front page: the slogan stays.
        #expect(TitleShortener.shorten("Reddit - Dive into anything", url: URL(string: "https://www.reddit.com/r/swift")).core == "Dive into anything")
    }

    @Test func oneWordLabelIsNotTheName() {
        let title = "Shop: Apple AirPods Pro (2nd Generation) Wireless Ear Buds with USB-C Charging, Up to 2X More : Electronics"
        #expect(TitleShortener.shorten(title, host: "localhost").core == "Shop: Apple AirPods Pro (2nd Generation) Wireless Ear Buds")
    }

    @Test func numberInFrontIsNotATag() {
        #expect(TitleShortener.shorten("1984 - George Orwell - Wikipedia", host: "en.wikipedia.org").core == "1984 – George Orwell")
        #expect(TitleShortener.shorten("ios - Cell not resizing after rotation - Stack Overflow", host: "stackoverflow.com").core == "Cell not resizing after rotation")
    }

    @Test func unreadCountAndWhitespace() {
        #expect(TitleShortener.normalized("(12)  Inbox\n\u{200B}Mail") == "Inbox Mail")
        #expect(TitleShortener.normalized("(3) 2024 Olympics") == "2024 Olympics")
    }

    @Test func titleThatIsOnlyTheSite() {
        let short = TitleShortener.shorten("YouTube", host: "m.youtube.com")
        #expect(short == ShortTitle(core: "YouTube", site: nil))
        #expect(short.candidates(after: "YouTube").isEmpty)
    }

    @Test func noHost() {
        #expect(TitleShortener.shorten("Notes | Draft", host: nil).core == "Notes")
        #expect(TitleShortener.shorten("   ", host: nil).core == "")
    }

    @Test func abbreviatedSiteNames() {
        #expect(SiteName(host: "www.nytimes.com").matches("The New York Times"))
        #expect(SiteName(host: "www.wsj.com").matches("The Wall Street Journal"))
        #expect(!SiteName(host: "www.apple.com").matches("Banana Bread Recipe"))
        #expect(!SiteName(host: "x.com").matches("Xbox"))
        #expect(SiteName(host: "x.com").matches("X"))
    }
}

@Suite("Short titles: the model's guard")
struct ShortTitleGuardTests {
    let title = "Amazon.com: Apple AirPods Pro (2nd Generation) Wireless Ear Buds with USB-C Charging"
    var rules: ShortTitle { TitleShortener.shorten(title, host: "www.amazon.com") }

    @Test func acceptsACleanCut() {
        #expect(ShortTitleGuard.accept("AirPods Pro", original: title, rules: rules) == "AirPods Pro")
        #expect(ShortTitleGuard.accept("\"AirPods Pro.\"", original: title, rules: rules) == "AirPods Pro")
        #expect(ShortTitleGuard.accept("Title: AirPods Pro", original: title, rules: rules) == "AirPods Pro")
    }

    @Test func refusesInventedWords() {
        #expect(ShortTitleGuard.accept("Apple Earbuds", original: title, rules: rules) == nil)
        #expect(ShortTitleGuard.accept("AirPods Pro review", original: title, rules: rules) == nil)
        #expect(ShortTitleGuard.accept("the product article subject", original: title, rules: rules) == nil)
    }

    @Test func refusesTwoLinesLongerAndEmpty() {
        #expect(ShortTitleGuard.accept("AirPods\nPro", original: title, rules: rules) == nil)
        #expect(ShortTitleGuard.accept("", original: title, rules: rules) == nil)
        #expect(ShortTitleGuard.accept(rules.core + " with USB-C", original: title, rules: rules) == nil)
    }

    @Test func refusesTelegraphStyleAndReordering() {
        let headline = "Why cities should ban cars from downtown - The Washington Post"
        let rules = TitleShortener.shorten(headline, host: "www.washingtonpost.com")
        #expect(ShortTitleGuard.accept("Ban cars downtown", original: headline, rules: rules) == nil)
        let science = "Scientists map the entire brain of a fruit fly | Science | The Guardian"
        let scienceRules = TitleShortener.shorten(science, host: "www.theguardian.com")
        #expect(ShortTitleGuard.accept("Fruit fly brain map", original: science, rules: scienceRules) == nil)
        #expect(ShortTitleGuard.accept("Index of", original: "Index of /pub/ files and more", rules: ShortTitle(core: "Index of /pub/ files and more", site: nil)) == nil)
    }

    @Test func allowsOneSkip() {
        let lego = "LEGO Star Wars Millennium Falcon 75375 Building Set : Target"
        let rules = TitleShortener.shorten(lego, host: "www.target.com")
        #expect(ShortTitleGuard.accept("LEGO Millennium Falcon", original: lego, rules: rules) == "LEGO Millennium Falcon")
        // Three pieces is a rewrite.
        #expect(ShortTitleGuard.accept("LEGO Falcon Set", original: lego, rules: rules) == nil)
    }

    @Test func keepsALeadingNumberAndTheSiteAloneIsNothing() {
        let address = "123 Main St, Springfield, IL 62701 | MLS #12345 | Zillow"
        let rules = TitleShortener.shorten(address, host: "www.zillow.com")
        #expect(ShortTitleGuard.accept("Main St, Springfield", original: address, rules: rules) == nil)
        #expect(ShortTitleGuard.accept("Zillow", original: address, rules: rules) == nil)
    }

    @Test func punctuationInNamesCounts() {
        let title = "C programming language reference manual"
        let rules = ShortTitle(core: title, site: nil)
        #expect(ShortTitleGuard.accept("C++ reference", original: title, rules: rules) == nil)
    }

    @Test func runsFindTheFewestPieces() {
        let source = ShortTitleGuard.words(of: "iPhone 17 Pro and iPhone 17 Pro Max")
        #expect(ShortTitleGuard.runs(of: ["iphone", "17", "pro", "max"], in: source)?.isEmpty == true)
        #expect(ShortTitleGuard.runs(of: ["max", "iphone"], in: source) == nil)
    }
}

@Suite("Short titles: the cache and the model queue")
struct ShortTitlesTests {
    /// Answers from a script, counting requests.
    final class ScriptedWriter: ShortTitleWriter, @unchecked Sendable {
        let answer: String?
        private let lock = NSLock()
        private var _calls: [String] = []
        var calls: [String] { lock.withLock { _calls } }

        init(answer: String?) { self.answer = answer }

        func shortTitle(for title: String, host: String?) async -> String? {
            lock.withLock { _calls.append(title) }
            return answer
        }
    }

    let title = "Amazon.com: Apple AirPods Pro (2nd Generation) Wireless Ear Buds with USB-C Charging"
    let url = URL(string: "https://www.amazon.com/dp/B0D1XD1ZV3")

    private func waitFor(_ condition: () -> Bool) async {
        for _ in 0..<200 where !condition() { try? await Task.sleep(for: .milliseconds(10)) }
    }

    @Test func rulesThenModel() async {
        let writer = ScriptedWriter(answer: "AirPods Pro")
        let titles = ShortTitles(writer: writer, conditions: { true })
        let key = ShortTitleKey(url: url, title: title)
        #expect(titles.cached(key) == nil)
        titles.prepare(title: title, url: url, isPrivate: false)
        await waitFor { titles.cached(key) != nil }
        #expect(titles.cached(key)?.source == .rules)
        titles.improve(title: title, url: url, isPrivate: false)
        await waitFor { titles.cached(key)?.source == .model }
        #expect(titles.cached(key) == ShortTitle(core: "AirPods Pro", site: "Amazon", source: .model))
        // Asked once per title.
        titles.improve(title: title, url: url, isPrivate: false)
        try? await Task.sleep(for: .milliseconds(50))
        #expect(writer.calls.count == 1)
    }

    @Test func privatePagesNeverReachTheModel() async {
        let writer = ScriptedWriter(answer: "AirPods Pro")
        let titles = ShortTitles(writer: writer, conditions: { true })
        let key = ShortTitleKey(url: url, title: title, isPrivate: true)
        titles.prepare(title: title, url: url, isPrivate: true)
        await waitFor { titles.cached(key) != nil }
        titles.improve(title: title, url: url, isPrivate: true)
        try? await Task.sleep(for: .milliseconds(50))
        #expect(writer.calls.isEmpty)
        #expect(titles.cached(key)?.source == .rules)
        titles.removePrivate()
        #expect(titles.cached(key) == nil)
    }

    /// A clear while the rules still run drops their result: a private title never comes back
    /// after its session ends.
    @Test func clearDropsWorkInFlight() async {
        let titles = ShortTitles(writer: nil, conditions: { true })
        let key = ShortTitleKey(url: url, title: title, isPrivate: true)
        titles.prepare(title: title, url: url, isPrivate: true)
        titles.removePrivate()
        try? await Task.sleep(for: .milliseconds(100))
        #expect(titles.cached(key) == nil)
    }

    /// The same page in a regular and a private tab: two entries, the private one never the model's.
    @Test func privateAndRegularDoNotShare() async {
        let writer = ScriptedWriter(answer: "AirPods Pro")
        let titles = ShortTitles(writer: writer, conditions: { true })
        let regular = ShortTitleKey(url: url, title: title)
        let secret = ShortTitleKey(url: url, title: title, isPrivate: true)
        titles.prepare(title: title, url: url, isPrivate: false)
        await waitFor { titles.cached(regular) != nil }
        titles.improve(title: title, url: url, isPrivate: false)
        await waitFor { titles.cached(regular)?.source == .model }
        titles.prepare(title: title, url: url, isPrivate: true)
        await waitFor { titles.cached(secret) != nil }
        #expect(titles.cached(secret)?.source == .rules)
    }

    @Test func lowPowerKeepsTheRules() async {
        let writer = ScriptedWriter(answer: "AirPods Pro")
        let titles = ShortTitles(writer: writer, conditions: { false })
        let key = ShortTitleKey(url: url, title: title)
        titles.prepare(title: title, url: url, isPrivate: false)
        await waitFor { titles.cached(key) != nil }
        titles.improve(title: title, url: url, isPrivate: false)
        try? await Task.sleep(for: .milliseconds(50))
        #expect(writer.calls.isEmpty)
    }

    @Test func badAnswerKeepsTheRules() async {
        let writer = ScriptedWriter(answer: "Best earbuds ever")
        let titles = ShortTitles(writer: writer, conditions: { true })
        let key = ShortTitleKey(url: url, title: title)
        titles.prepare(title: title, url: url, isPrivate: false)
        await waitFor { titles.cached(key) != nil }
        titles.improve(title: title, url: url, isPrivate: false)
        await waitFor { writer.calls.count == 1 }
        try? await Task.sleep(for: .milliseconds(50))
        #expect(titles.cached(key)?.source == .rules)
    }

    @Test func shortRulesSkipTheModel() async {
        let writer = ScriptedWriter(answer: "Ada")
        let titles = ShortTitles(writer: writer, conditions: { true })
        let short = "Ada Lovelace - Wikipedia"
        let page = URL(string: "https://en.wikipedia.org/wiki/Ada_Lovelace")
        titles.prepare(title: short, url: page, isPrivate: false)
        await waitFor { titles.cached(ShortTitleKey(url: page, title: short)) != nil }
        titles.improve(title: short, url: page, isPrivate: false)
        try? await Task.sleep(for: .milliseconds(50))
        #expect(writer.calls.isEmpty)
    }

    @Test func cacheIsBoundedAndClears() async {
        let titles = ShortTitles(writer: nil, conditions: { true })
        let count = FixedChoices.shortTitleCacheLimit + 20
        for index in 0..<count {
            titles.prepare(title: "Page \(index) - Example", url: URL(string: "https://example.com/\(index)"), isPrivate: false)
        }
        let last = ShortTitleKey(url: URL(string: "https://example.com/\(count - 1)"), title: "Page \(count - 1) - Example")
        await waitFor { titles.cached(last) != nil }
        try? await Task.sleep(for: .milliseconds(100))
        let kept = (0..<count).count { titles.cached(ShortTitleKey(url: URL(string: "https://example.com/\($0)"), title: "Page \($0) - Example")) != nil }
        #expect(kept == FixedChoices.shortTitleCacheLimit)
        titles.removeAll()
        #expect(titles.cached(last) == nil)
    }
}
