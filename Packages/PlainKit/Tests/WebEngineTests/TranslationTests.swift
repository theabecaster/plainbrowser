#if canImport(UIKit)
import Foundation
import Testing
import UIKit
import WebKit
@testable import WebEngine

/// A translator that marks text instead of translating it, and counts what it was asked.
@MainActor
final class FakeTranslator: PageTranslator {
    var userLanguage = Locale.Language(identifier: "en")
    var prepareAnswer = true
    var fails = false
    private(set) var requests: [[String]] = []
    /// Every unit the page sent, runs as sent (a block's sentence across its links).
    private(set) var units: [[String]] = []
    var characters: Int { requests.joined().reduce(0) { $0 + $1.count } }

    func translate(units: [[String]], from source: Locale.Language, to target: Locale.Language) async throws -> [[String]] {
        self.units += units
        return try await PageTranslationRuns.eachRunAlone(units) { try await translate($0, from: source, to: target) }
    }

    func target(for language: Locale.Language) async -> Locale.Language? {
        language.languageCode == userLanguage.languageCode ? nil : userLanguage
    }

    func prepare(from source: Locale.Language, to target: Locale.Language) async -> Bool {
        prepareAnswer
    }

    func translate(_ texts: [String], from source: Locale.Language, to target: Locale.Language) async throws -> [String] {
        requests.append(texts)
        if fails { throw CancellationError() }
        return texts.map { "EN \($0)" }
    }
}

/// Serves a reader-like page from the reader's scheme, so the engine's reader binding can be
/// tested without the Reader module.
@MainActor final class FakeReaderPages: NSObject, WKURLSchemeHandler {
    func webView(_ webView: WKWebView, start urlSchemeTask: any WKURLSchemeTask) {
        let html = "<!doctype html><html lang=fr><body><article><p id=a>Un article dans la vue de lecture</p></article></body></html>"
        let data = Data(html.utf8)
        urlSchemeTask.didReceive(URLResponse(
            url: urlSchemeTask.request.url!, mimeType: "text/html", expectedContentLength: data.count, textEncodingName: "utf-8"))
        urlSchemeTask.didReceive(data)
        urlSchemeTask.didFinish()
    }

    func webView(_ webView: WKWebView, stop urlSchemeTask: any WKURLSchemeTask) {}
}

@Suite(.serialized) @MainActor
struct TranslationTests {
    nonisolated static let french = """
        <h1 id=title>Bienvenue sur notre site</h1>
        <p id=intro>Nous sommes heureux de vous voir. <a id=link href="/b" class=lien>Lisez la suite</a> pour en savoir plus.</p>
        <p id=skip translate="no">Ne pas traduire</p><code id=code>let x = 1</code>
        <p class=notranslate id=skip2>Marque déposée</p>
        <input id=field placeholder="Votre nom" value="Jean">
        <p>La ville est belle au printemps, et les rues sont pleines de monde.</p>
        """

    @Sendable nonisolated static func route(_ request: TestServer.Request) -> TestServer.Response {
        switch request.path {
        case "/fr": return .html(Pages.page(title: "Accueil", body: french).replacingOccurrences(of: "<html>", with: "<html lang=fr>"))
        case "/fr2": return .html(Pages.page(title: "Deux", body: "<p id=two>Une autre page en français, avec beaucoup de mots pour la reconnaître.</p>"))
        case "/en": return .html(Pages.page(title: "Home", body: "<p>Welcome to our site. We are happy to see you here today, read on.</p>"))
        case "/fr-attrs":
            let body = """
                <p>Remplissez le formulaire ci-dessous pour recevoir notre lettre chaque semaine.</p>
                <input id=name placeholder="Votre nom" value="Jean">
                <textarea id=note placeholder="Un petit mot"></textarea>
                <img id=pic alt="Une photo du marché" width=20 height=20 src="data:image/gif;base64,R0lGODlhAQABAAAAACw=">
                <button id=send title="Envoyer le formulaire" aria-label="Envoyer la lettre">Envoyer</button>
                <input id=go type=submit value="Valider">
                <input id=named type=submit name=action value="Supprimer">
                <input id=reset type=reset value="Effacer">
                <input id=keep type=text value="Valeur saisie">
                <span id=marked translate=no title="Ne pas toucher">x</span>
                """
            return .html(Pages.page(title: "Formulaire", body: body).replacingOccurrences(of: "<html>", with: "<html lang=fr>"))
        case "/fr-frames":
            let body = """
                <p id=main>Le texte principal de la page, en français, avec assez de mots.</p>
                <div id=host></div>
                <script>document.getElementById('host').attachShadow({ mode: 'open' }).innerHTML =
                  '<p id=shadow>Un texte dans une ombre ouverte</p><span id=inner-host></span>';
                  document.getElementById('host').shadowRoot.getElementById('inner-host').attachShadow({ mode: 'open' })
                    .innerHTML = '<b id=deep>Plus profond encore</b>';</script>
                <div id=bare></div>
                <script>document.getElementById('bare').attachShadow({ mode: 'open' }).textContent = 'Du texte nu dans une ombre';</script>
                <iframe id=frame src="/fr-frame" style="width:300px;height:120px"></iframe>
                """
            return .html(Pages.page(title: "Cadres", body: body).replacingOccurrences(of: "<html>", with: "<html lang=fr>"))
        case "/fr-hidden":
            // The page's text is all in a part that is not shown (a menu, a closed panel).
            let body = "<div style='display:none'><p id=hidden>Un long texte en français, caché dans un panneau fermé, avec beaucoup de mots.</p></div>"
            return .html(Pages.page(title: "Caché", body: body).replacingOccurrences(of: "<html>", with: "<html lang=fr>"))
        case "/fr-frame":
            return .html(Pages.page(title: "Cadre", body: "<p id=inner>Un texte dans un cadre</p>"))
        case "/fr-huge":
            let sentence = "Une phrase assez longue pour remplir la page en français. "
            return .html(Pages.page(title: "Énorme", body: "<p id=huge>\(String(repeating: sentence, count: 80))</p>"))
        case "/fr-long":
            var body = "<p id=first>Le premier paragraphe de cette longue page en français.</p>"
            for i in 0..<3_000 { body += "<p id=p\(i)>Paragraphe numéro \(i), avec <a href='#\(i)'>un lien</a> et quelques mots.</p>" }
            return .html(Pages.page(title: "Longue", body: body))
        default:
            return Pages.route(request)
        }
    }

    func makeHarness(_ translator: FakeTranslator) async throws -> (Harness, Tab) {
        let harness = try await Harness(translator: translator, route: Self.route)
        let tab = harness.pool.makeTab()
        harness.pool.attach(tab, to: harness.container)
        return (harness, tab)
    }

    func text(_ id: String, in harness: Harness, tab: Tab) async throws -> String? {
        try await harness.evaluate("document.getElementById('\(id)').textContent", in: tab) as? String
    }

    @Test func recognizesAForeignPage() async throws {
        let translator = FakeTranslator()
        let (harness, tab) = try await makeHarness(translator)
        defer { harness.cleanUp() }
        try await harness.load("/fr", in: tab)
        try await waitUntil("language") { tab.translationTarget != nil }
        #expect(tab.pageLanguage?.languageCode == "fr")
        #expect(tab.translationTarget?.languageCode == "en")
        try await harness.load("/en", in: tab)
        try await waitUntil("english") { tab.pageLanguage != nil }
        #expect(tab.pageLanguage?.languageCode == "en")
        #expect(tab.translationTarget == nil, "a page the user reads is not offered")
    }

    @Test func translatesInPlaceAndShowsTheOriginal() async throws {
        let translator = FakeTranslator()
        let (harness, tab) = try await makeHarness(translator)
        defer { harness.cleanUp() }
        try await harness.load("/fr", in: tab)
        try await waitUntil("language") { tab.translationTarget != nil }
        let before = try await harness.evaluate("document.body.innerHTML", in: tab) as? String
        // Mark the link element: it must be the same element afterwards (no nodes replaced).
        _ = try await harness.evaluate("document.getElementById('link').__mark = 1", in: tab)

        let start = ContinuousClock.now
        tab.translate()
        try await waitUntil("translated") { tab.translation == .translated }
        report("translate small page: first text after \(ContinuousClock.now - start)")
        try await waitUntil("title translated") {
            translator.requests.joined().contains("Bienvenue sur notre site")
        }
        try await waitUntilAsync("title and link written") {
            try await [text("title", in: harness, tab: tab), text("link", in: harness, tab: tab)]
                == ["EN Bienvenue sur notre site", "EN Lisez la suite"]
        }
        #expect(try await text("title", in: harness, tab: tab) == "EN Bienvenue sur notre site")
        #expect(try await text("link", in: harness, tab: tab) == "EN Lisez la suite")
        #expect(try await harness.evaluate("document.getElementById('link').__mark === 1 && document.getElementById('link').getAttribute('href') === '/b'", in: tab) as? Bool == true)
        #expect(try await text("skip", in: harness, tab: tab) == "Ne pas traduire")
        #expect(try await text("skip2", in: harness, tab: tab) == "Marque déposée")
        #expect(try await text("code", in: harness, tab: tab) == "let x = 1")
        #expect(try await harness.evaluate("document.getElementById('field').value", in: tab) as? String == "Jean")

        // The reader copies the page from its own world between two events: the copy has the
        // site's words, the page keeps its translation (ReaderExtractor.originalCopy).
        let copy = try await harness.pool.existingWebView(for: tab)!.evaluateJavaScript("""
            (() => { document.dispatchEvent(new Event('plain-translate-original'));
              let copy; try { copy = document.cloneNode(true); }
              finally { document.dispatchEvent(new Event('plain-translate-translated')); }
              return copy.getElementById('title').textContent + '|' + document.getElementById('title').textContent; })()
            """, in: nil, contentWorld: .world(name: "PlainReaderTest")) as? String
        #expect(copy == "Bienvenue sur notre site|EN Bienvenue sur notre site")

        tab.showOriginal()
        #expect(tab.translation == .original)
        try await waitUntilAsync("every original text back") {
            try await harness.evaluate("document.body.innerHTML", in: tab) as? String == before
        }
        let after = try await harness.evaluate("document.body.innerHTML", in: tab) as? String
        #expect(after == before, "every original text is back exactly")
    }

    @Test func translatesWhatThePageAdds() async throws {
        let translator = FakeTranslator()
        let (harness, tab) = try await makeHarness(translator)
        defer { harness.cleanUp() }
        try await harness.load("/fr", in: tab)
        try await waitUntil("language") { tab.translationTarget != nil }
        tab.translate()
        try await waitUntil("translated") { tab.translation == .translated }
        _ = try await harness.evaluate("""
            const p = document.createElement('p'); p.id = 'late'; p.textContent = 'Un nouveau paragraphe arrive';
            document.body.prepend(p);
            document.getElementById('intro').firstChild.nodeValue = 'Le texte a changé. ';
            const keep = document.createElement('span'); keep.id = 'keep'; keep.textContent = 'Toujours en français';
            document.getElementById('skip').append(keep);
            """, in: tab)
        try await waitUntil("late text translated") {
            translator.requests.joined().contains("Un nouveau paragraphe arrive")
        }
        try await waitUntilAsync("late text written") {
            try await text("late", in: harness, tab: tab) == "EN Un nouveau paragraphe arrive"
        }
        #expect(try await text("late", in: harness, tab: tab) == "EN Un nouveau paragraphe arrive")
        try await waitUntil("changed text translated") {
            translator.requests.joined().contains("Le texte a changé.")
        }
        #expect(try await text("keep", in: harness, tab: tab) == "Toujours en français", "added inside translate=no stays")
        #expect(!translator.requests.joined().contains("Toujours en français"))
    }

    @Test func aFailureBringsThePageBack() async throws {
        let translator = FakeTranslator()
        translator.fails = true
        let (harness, tab) = try await makeHarness(translator)
        defer { harness.cleanUp() }
        var failed: Tab?
        harness.pool.onTranslationFailed = { failed = $0 }
        try await harness.load("/fr", in: tab)
        try await waitUntil("language") { tab.translationTarget != nil }
        tab.translate()
        try await waitUntil("failed") { failed != nil }
        #expect(tab.translation == .original)
        #expect(try await text("title", in: harness, tab: tab) == "Bienvenue sur notre site")
    }

    /// W5: a page whose text is all hidden has nothing near the screen to translate: the first
    /// pass ends at its first check, and the tab leaves Translating (Show Original works).
    @Test func aPageWithOnlyHiddenTextLeavesTranslating() async throws {
        let translator = FakeTranslator()
        let (harness, tab) = try await makeHarness(translator)
        defer { harness.cleanUp() }
        try await harness.load("/fr-hidden", in: tab)
        try await waitUntil("language") { tab.translationTarget != nil }
        tab.translate()
        try await waitUntil("first pass done") { tab.translation == .translated }
        tab.showOriginal()
        #expect(tab.translation == .original)
    }

    /// W5: a start script that throws never reports: the tab goes back to its original and the
    /// shell hears of the failure, so a later Translate Page can run.
    @Test func aStartThatThrowsFails() async throws {
        let translator = FakeTranslator()
        let (harness, tab) = try await makeHarness(translator)
        defer { harness.cleanUp() }
        var failed: Tab?
        harness.pool.onTranslationFailed = { failed = $0 }
        try await harness.load("/fr", in: tab)
        try await waitUntil("language") { tab.translationTarget != nil }
        let slot = try #require(harness.pool.slot(for: tab))
        slot.translation.startSourceForTests = "throw new Error('start failed');"
        tab.translate()
        try await waitUntil("failed") { failed != nil }
        #expect(tab.translation == .original)
        #expect(tab.followsTranslation == nil)

        slot.translation.startSourceForTests = nil
        tab.translate()
        try await waitUntil("translated") { tab.translation == .translated }
    }

    /// W5: a first pass that never reports (the start script runs, but neither `translated` nor
    /// `failed` comes) times out: the tab is back on its original, says it failed, and a later
    /// Translate Page works.
    @Test func aFirstPassThatNeverReportsTimesOut() async throws {
        let translator = FakeTranslator()
        let (harness, tab) = try await makeHarness(translator)
        defer { harness.cleanUp() }
        var failed: Tab?
        harness.pool.onTranslationFailed = { failed = $0 }
        try await harness.load("/fr", in: tab)
        try await waitUntil("language") { tab.translationTarget != nil }
        let slot = try #require(harness.pool.slot(for: tab))
        slot.translation.startSourceForTests = "void 0;"
        slot.translation.firstPassTimeoutForTests = .milliseconds(300)
        tab.translate()
        #expect(tab.translation == .translating)
        try await waitUntil("timed out") { failed != nil }
        #expect(tab.translation == .original)
        #expect(tab.followsTranslation == nil)

        slot.translation.startSourceForTests = nil
        slot.translation.firstPassTimeoutForTests = nil
        tab.translate()
        try await waitUntil("translated") { tab.translation == .translated }
    }

    /// A page a parent's Screen Time limit covers is never translated: nothing is asked of the
    /// translator and the tab stays on its original. Once the cover is gone, it translates.
    @Test func aPageScreenTimeBlocksIsNotTranslated() async throws {
        let translator = FakeTranslator()
        let (harness, tab) = try await makeHarness(translator)
        defer { harness.cleanUp() }
        try await harness.load("/fr", in: tab)
        try await waitUntil("language") { tab.translationTarget != nil }
        let slot = try #require(harness.pool.slot(for: tab))
        slot.translation.screenTimeForTests = true
        tab.translate()
        try await Task.sleep(for: .milliseconds(300))
        #expect(tab.translation == .original)
        #expect(tab.followsTranslation == nil, "a refused translation is not followed to the next page")
        #expect(translator.requests.isEmpty)
        #expect(try await text("title", in: harness, tab: tab) == "Bienvenue sur notre site")

        slot.translation.screenTimeForTests = false
        tab.translate()
        try await waitUntil("translated") { tab.translation == .translated }
    }

    @Test func aDeclinedDownloadLeavesThePage() async throws {
        let translator = FakeTranslator()
        translator.prepareAnswer = false
        let (harness, tab) = try await makeHarness(translator)
        defer { harness.cleanUp() }
        try await harness.load("/fr", in: tab)
        try await waitUntil("language") { tab.translationTarget != nil }
        tab.translate()
        try await waitUntil("back to original") { tab.translation == .original }
        #expect(translator.requests.isEmpty)
    }

    @Test func theTabKeepsTranslatingThenStopsAtShowOriginal() async throws {
        let translator = FakeTranslator()
        let (harness, tab) = try await makeHarness(translator)
        defer { harness.cleanUp() }
        try await harness.load("/fr", in: tab)
        try await waitUntil("language") { tab.translationTarget != nil }
        tab.translate()
        try await waitUntil("translated") { tab.translation == .translated }
        try await harness.load("/fr2", in: tab)
        try await waitUntil("next page translated") { tab.translation == .translated }
        try await waitUntilAsync("next page written") { try await text("two", in: harness, tab: tab)?.hasPrefix("EN ") == true }
        #expect(try await text("two", in: harness, tab: tab)?.hasPrefix("EN ") == true)
        tab.showOriginal()
        try await harness.load("/fr", in: tab)
        try await waitUntil("language") { tab.translationTarget != nil }
        try await Task.sleep(for: .milliseconds(300))
        #expect(tab.translation == .original)
    }

    /// A long page: only text near the screen is translated at first; the rest follows as it
    /// scrolls near.
    @Test func longPageTranslatesWhatIsNearTheScreen() async throws {
        let translator = FakeTranslator()
        let (harness, tab) = try await makeHarness(translator)
        defer { harness.cleanUp() }
        try await harness.load("/fr-long", in: tab)
        try await waitUntil("language") { tab.translationTarget != nil }
        let start = ContinuousClock.now
        tab.translate()
        try await waitUntil("translated") { tab.translation == .translated }
        let firstText = ContinuousClock.now - start
        try await waitUntilAsync("first text written") { try await text("first", in: harness, tab: tab)?.hasPrefix("EN ") == true }
        // Time for the rest of the near-screen batches before the budget is read: an eager
        // translator would ask for far text meanwhile. A slow Mac asks for less in this time, so
        // the pause can make the check easier, never fail it.
        try await Task.sleep(for: .milliseconds(500))
        let nearCharacters = translator.characters
        let nearRequests = translator.requests.count
        report("translate 3,000 paragraphs: first text after \(firstText); near the screen \(nearRequests) requests, \(nearCharacters) characters")
        #expect(try await text("first", in: harness, tab: tab)?.hasPrefix("EN ") == true)
        #expect(try await text("p2900", in: harness, tab: tab)?.hasPrefix("EN ") == false, "far below waits")
        #expect(nearCharacters < 20_000)
        // Scroll to the end: that text is translated next.
        _ = try await harness.evaluate("document.getElementById('p2900').scrollIntoView()", in: tab)
        try await waitUntil("far text translated") {
            translator.requests.joined().contains { $0.hasPrefix("Paragraphe numéro 2900,") }
        }
        // What the page script costs in the page's process: the collection pass on start.
        let collect = try await harness.evaluate("""
            (() => { const t = performance.now(); let n = 0;
              const w = document.createTreeWalker(document.body, NodeFilter.SHOW_TEXT);
              while (w.nextNode()) n++; return performance.now() - t; })()
            """, in: tab) as? Double ?? 0
        report(String(format: "walk of the long page's text nodes in the page: %.1f ms", collect))
        let restart = try await harness.pool.existingWebView(for: tab)!.evaluateJavaScript(
            "(() => { __plainTranslate.restore(); const t = performance.now(); __plainTranslate.start(); return performance.now() - t; })()",
            in: nil, contentWorld: PageTranslation.world) as? Double ?? -1
        report(String(format: "translator start (collect and watch) on the long page: %.1f ms", restart))
    }

    @Test func aVeryLongTextGoesInPieces() async throws {
        let translator = FakeTranslator()
        let (harness, tab) = try await makeHarness(translator)
        defer { harness.cleanUp() }
        try await harness.load("/fr-huge", in: tab)
        try await waitUntil("language") { tab.translationTarget != nil }
        tab.translate()
        try await waitUntil("translated") { tab.translation == .translated }
        try await waitUntilAsync("huge written") { try await text("huge", in: harness, tab: tab)?.hasPrefix("EN Une phrase") == true }
        #expect(translator.requests.joined().allSatisfy { $0.count <= 1_500 }, "each piece fits a batch")
        #expect(translator.requests.joined().count > 1)
        #expect(try await text("huge", in: harness, tab: tab)?.hasPrefix("EN Une phrase") == true)
    }

    /// A sentence split by a link goes to the translator whole, a run per text node, and each
    /// run's translation goes back to its own node (the link stays the same element).
    @Test func aSentenceAcrossALinkIsTranslatedWhole() async throws {
        let translator = FakeTranslator()
        let (harness, tab) = try await makeHarness(translator)
        defer { harness.cleanUp() }
        try await harness.load("/fr", in: tab)
        try await waitUntil("language") { tab.translationTarget != nil }
        tab.translate()
        try await waitUntil("intro translated") {
            translator.units.contains { $0.contains("Lisez la suite") }
        }
        let unit = try #require(translator.units.first { $0.contains("Lisez la suite") })
        #expect(unit == ["Nous sommes heureux de vous voir. ", "Lisez la suite", " pour en savoir plus."], "\(unit)")
        try await waitUntilAsync("intro written") {
            try await text("intro", in: harness, tab: tab) == "EN Nous sommes heureux de vous voir. EN Lisez la suite EN pour en savoir plus."
        }
        #expect(try await harness.evaluate("document.getElementById('intro').firstChild.nodeValue", in: tab) as? String
            == "EN Nous sommes heureux de vous voir. ")
        #expect(try await text("link", in: harness, tab: tab) == "EN Lisez la suite")
        #expect(try await text("intro", in: harness, tab: tab)
            == "EN Nous sommes heureux de vous voir. EN Lisez la suite EN pour en savoir plus.")
        // Separate blocks stay separate units.
        #expect(translator.units.contains(["Bienvenue sur notre site"]))
    }

    /// The runs of a block, marked for a translator that keeps formatting, and read back in the
    /// source's order even when the translation reorders them.
    @Test func runsRoundTripThroughAnAttributedString() throws {
        let source = ["Le livre de ", "Jean", " est ici."]
        let marked = PageTranslationRuns.attributed(source)
        #expect(String(marked.characters) == "Le livre de Jean est ici.")
        #expect(PageTranslationRuns.runs(of: marked, source: source) == source)
        // The translation's spacing between runs is kept (a language without spaces has none).
        #expect(PageTranslationRuns.runs(of: PageTranslationRuns.attributed(["这是", "例子"]), source: ["This is an ", "example"])
            == ["这是", "例子"])
        // "Jean's book is here.": the link's run moved first. The nodes can't move, so the block
        // goes run by run instead.
        var reordered = PageTranslationRuns.attributed(["Jean", "'s book", " is here."])
        for run in reordered.runs {
            let index = Int(run.link!.absoluteString.dropFirst("x-plain-run:".count))!
            reordered[run.range].link = URL(string: "x-plain-run:\([1, 0, 2][index])")
        }
        #expect(PageTranslationRuns.runs(of: reordered, source: source) == nil)
        // Text outside every mark joins the run before it.
        var loose = PageTranslationRuns.attributed(["A ", "b"])
        loose.append(AttributedString(" c"))
        #expect(PageTranslationRuns.runs(of: loose, source: ["Un ", "b"]) == ["A ", "b c"])
        // A run with words that came back empty: the block goes run by run instead.
        let dropped = PageTranslationRuns.attributed(["All of it"])
        #expect(PageTranslationRuns.runs(of: dropped, source: ["Tout ", "ça"]) == nil)
    }

    /// Hints, tooltips, image descriptions, spoken names and button labels are translated, and
    /// Show Original puts each back. What the user typed never changes.
    @Test func translatesAttributesAndRestoresThem() async throws {
        let translator = FakeTranslator()
        let (harness, tab) = try await makeHarness(translator)
        defer { harness.cleanUp() }
        try await harness.load("/fr-attrs", in: tab)
        try await waitUntil("language") { tab.translationTarget != nil }
        func attribute(_ id: String, _ name: String) async throws -> String? {
            try await harness.evaluate("document.getElementById('\(id)').getAttribute('\(name)')", in: tab) as? String
        }
        tab.translate()
        try await waitUntil("attributes translated") {
            translator.requests.joined().contains("Valider") && translator.requests.joined().contains("Votre nom")
        }
        try await waitUntilAsync("attributes written") {
            try await [
                attribute("name", "placeholder"), attribute("note", "placeholder"), attribute("pic", "alt"), attribute("send", "title"),
                attribute("send", "aria-label"), attribute("go", "value"), attribute("reset", "value"),
            ] == [
                "EN Votre nom", "EN Un petit mot", "EN Une photo du marché", "EN Envoyer le formulaire",
                "EN Envoyer la lettre", "EN Valider", "EN Effacer",
            ]
        }
        #expect(try await attribute("name", "placeholder") == "EN Votre nom")
        #expect(try await attribute("note", "placeholder") == "EN Un petit mot")
        #expect(try await attribute("pic", "alt") == "EN Une photo du marché")
        #expect(try await attribute("send", "title") == "EN Envoyer le formulaire")
        #expect(try await attribute("send", "aria-label") == "EN Envoyer la lettre")
        #expect(try await attribute("go", "value") == "EN Valider")
        #expect(try await attribute("reset", "value") == "EN Effacer")
        #expect(try await attribute("named", "value") == "Supprimer", "a named submit sends its value: the site's")
        #expect(try await attribute("name", "value") == "Jean", "a text field's value is the user's")
        #expect(try await attribute("keep", "value") == "Valeur saisie")
        #expect(try await attribute("marked", "title") == "Ne pas toucher", "translate=no keeps its attributes")
        #expect(try await harness.evaluate("document.getElementById('name').value", in: tab) as? String == "Jean")

        // The page changes a hint: its new text is translated too.
        _ = try await harness.evaluate("document.getElementById('name').setAttribute('placeholder', 'Votre prénom')", in: tab)
        try await waitUntil("changed hint") { translator.requests.joined().contains("Votre prénom") }
        try await waitUntilAsync("changed hint written") { try await attribute("name", "placeholder") == "EN Votre prénom" }
        #expect(try await attribute("name", "placeholder") == "EN Votre prénom")

        tab.showOriginal()
        try await waitUntilAsync("attributes back") {
            try await [attribute("name", "placeholder"), attribute("pic", "alt"), attribute("send", "aria-label"), attribute("go", "value")]
                == ["Votre prénom", "Une photo du marché", "Envoyer la lettre", "Valider"]
        }
        #expect(try await attribute("name", "placeholder") == "Votre prénom")
        #expect(try await attribute("pic", "alt") == "Une photo du marché")
        #expect(try await attribute("send", "aria-label") == "Envoyer la lettre")
        #expect(try await attribute("go", "value") == "Valider")
    }

    /// Open shadow roots (nested too) and same-origin frames are translated, including a frame
    /// the page adds later, and Show Original restores them.
    @Test func translatesShadowRootsAndFrames() async throws {
        let translator = FakeTranslator()
        let (harness, tab) = try await makeHarness(translator)
        defer { harness.cleanUp() }
        try await harness.load("/fr-frames", in: tab)
        try await waitUntil("language") { tab.translationTarget != nil }
        let shadow = "document.getElementById('host').shadowRoot.getElementById('shadow').textContent"
        let deep = "document.getElementById('host').shadowRoot.getElementById('inner-host').shadowRoot.getElementById('deep').textContent"
        func inFrame(_ frame: String) -> String {
            "(() => { const d = document.getElementById('\(frame)').contentDocument; const p = d && d.getElementById('inner'); return p ? p.textContent : null; })()"
        }
        try await waitUntilAsync("the frame") { try await harness.evaluate(inFrame("frame"), in: tab) as? String != nil }
        tab.translate()
        try await waitUntil("frame and shadow text") {
            let asked = translator.requests.joined()
            return asked.contains("Un texte dans un cadre") && asked.contains("Un texte dans une ombre ouverte")
                && asked.contains("Plus profond encore")
        }
        try await waitUntilAsync("frame and shadow text written") {
            try await [
                harness.evaluate(shadow, in: tab) as? String, harness.evaluate(deep, in: tab) as? String,
                harness.evaluate("document.getElementById('bare').shadowRoot.textContent", in: tab) as? String,
                harness.evaluate(inFrame("frame"), in: tab) as? String,
            ] == ["EN Un texte dans une ombre ouverte", "EN Plus profond encore", "EN Du texte nu dans une ombre", "EN Un texte dans un cadre"]
        }
        #expect(try await harness.evaluate(shadow, in: tab) as? String == "EN Un texte dans une ombre ouverte")
        #expect(try await harness.evaluate(deep, in: tab) as? String == "EN Plus profond encore")
        #expect(try await harness.evaluate("document.getElementById('bare').shadowRoot.textContent", in: tab) as? String
            == "EN Du texte nu dans une ombre", "text right under a shadow root")
        #expect(try await harness.evaluate(inFrame("frame"), in: tab) as? String == "EN Un texte dans un cadre")

        // A frame added after Translate Page is translated once it loads.
        _ = try await harness.evaluate("""
            const f = document.createElement('iframe'); f.id = 'late'; f.src = '/fr-frame'; f.style.height = '80px';
            document.body.prepend(f);
            """, in: tab)
        try await waitUntilAsync("the late frame translated") {
            try await harness.evaluate(inFrame("late"), in: tab) as? String == "EN Un texte dans un cadre"
        }

        tab.showOriginal()
        try await waitUntilAsync("frames and shadows back") {
            try await [harness.evaluate(shadow, in: tab) as? String, harness.evaluate(inFrame("late"), in: tab) as? String]
                == ["Un texte dans une ombre ouverte", "Un texte dans un cadre"]
        }
        #expect(try await harness.evaluate(shadow, in: tab) as? String == "Un texte dans une ombre ouverte")
        #expect(try await harness.evaluate(deep, in: tab) as? String == "Plus profond encore")
        #expect(try await harness.evaluate(inFrame("frame"), in: tab) as? String == "Un texte dans un cadre")
        #expect(try await harness.evaluate(inFrame("late"), in: tab) as? String == "Un texte dans un cadre")
    }

    /// The reader is a view of the page: it follows the tab's translation (opened over a
    /// translated page, or translated while it shows), and Show Original restores both.
    @Test func theReaderFollowsTheTabsTranslation() async throws {
        let translator = FakeTranslator()
        let (harness, tab) = try await makeHarness(translator)
        defer { harness.cleanUp() }
        let pages = FakeReaderPages()
        // The pane's reader slot, as ReaderPresenter holds one.
        let slot = WebViewPool.AuxiliarySlot()
        defer { harness.pool.releaseAuxiliaryWebView(in: slot) }
        func openReader() async throws -> WKWebView {
            let reader = harness.pool.auxiliaryWebView(in: slot) { $0.setURLSchemeHandler(pages, forURLScheme: "plain-reader") }
            reader.frame = harness.container.bounds
            harness.container.addSubview(reader)
            harness.pool.setReader(reader, for: tab)
            reader.load(URLRequest(url: URL(string: "plain-reader://article/1")!))
            try await waitUntil("reader page") { reader.url?.scheme == "plain-reader" && !reader.isLoading }
            // The shell tells the pool again on each chrome update (the reader's load ending).
            harness.pool.setReader(reader, for: tab)
            return reader
        }
        func article(_ reader: WKWebView) async throws -> String? {
            try await reader.evaluateJavaScript("document.getElementById('a').textContent") as? String
        }
        try await harness.load("/fr", in: tab)
        try await waitUntil("language") { tab.translationTarget != nil }

        // Opened first, then translated: Translate Page acts on the reader too.
        let first = try await openReader()
        tab.translate()
        try await waitUntil("translated") { tab.translation == .translated }
        try await waitUntil("reader translated") {
            translator.requests.joined().contains("Un article dans la vue de lecture")
        }
        try await waitUntilAsync("reader written") { try await article(first) == "EN Un article dans la vue de lecture" }
        tab.showOriginal()
        try await waitUntilAsync("reader back") { try await article(first) == "Un article dans la vue de lecture" }
        #expect(try await article(first) == "Un article dans la vue de lecture")
        first.removeFromSuperview()
        harness.pool.setReader(nil, for: tab)

        // Translated first, then opened: the new reader is translated as it shows.
        tab.translate()
        try await waitUntil("translated again") { tab.translation == .translated }
        let second = try await openReader()
        try await waitUntilAsync("the new reader translated") { try await article(second) == "EN Un article dans la vue de lecture" }
        tab.showOriginal()
        try await waitUntilAsync("the new reader back") { try await article(second) == "Un article dans la vue de lecture" }
        #expect(try await article(second) == "Un article dans la vue de lecture")
        second.removeFromSuperview()
    }

    @Test func recognizerPrefersTheTextOverAWrongDeclaration() {
        let french = "Nous sommes heureux de vous voir. Lisez la suite pour en savoir plus sur notre ville."
        #expect(PageLanguageRecognizer.recognize(sample: french, declared: "en")?.languageCode == "fr")
        #expect(PageLanguageRecognizer.recognize(sample: "Hi", declared: "de")?.languageCode == "de")
        #expect(PageLanguageRecognizer.recognize(sample: "", declared: "") == nil)
    }
}
#endif
