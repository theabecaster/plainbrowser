#if canImport(UIKit)
import BrowserCore
import NaturalLanguage
import os
import PerfSignposts
import WebKit

/// One page's translation state, kept on its slot.
struct SlotTranslation {
    /// Bumped for every new document, so answers about an older page are dropped.
    var page = 0
    /// The pair the page is being translated with.
    var pair: (source: Locale.Language, target: Locale.Language)?
    /// The pair is ready (downloaded): the translator may start in the page and the reader.
    var isReady = false
    /// Bumped by every Translate Page, so an older attempt's download answer can't start it.
    var attempt = 0
    /// The page itself (not the reader over it) reported its first pass for this attempt; until
    /// then `FixedChoices.translateFirstPassTimeout` runs, even if the reader finished first.
    var pageReported = false
    var interval: OSSignpostIntervalState?
    /// The reader view over this tab's page, while it shows (`WebViewPool.setReader(_:for:)`).
    weak var reader: WKWebView?
    /// The reader document the translator was started in, so each reader page starts it once.
    var readerDocument: URL?
    /// Tests only: stands in for Screen Time's answer (`WebViewPool.isBlockedByScreenTime`),
    /// which only a parent's real limit can give.
    var screenTimeForTests: Bool?
    /// Tests only: runs in place of the translator's start script (one that throws).
    var startSourceForTests: String?
    /// Tests only: stands in for `FixedChoices.translateFirstPassTimeout`.
    var firstPassTimeoutForTests: Duration?
}

// MARK: - Translate Page (PageTranslation)

extension WebViewPool {
    /// A new main-frame document: its language is unknown again and it shows the site's text.
    func translationPageDidCommit(_ slot: Slot) {
        slot.translation.page += 1
        slot.translation.pair = nil
        slot.translation.isReady = false
        restoreReader(of: slot)
        endTranslateInterval(slot, "new page")
        guard let tab = slot.tab else { return }
        tab.set(\.pageLanguage, nil)
        tab.set(\.translationTarget, nil)
        tab.set(\.translation, .original)
        tab.set(\.pagePackageCodes, [])
        tab.set(\.pagePackageCodesURL, nil)
    }

    /// The page's pieces of text with six digits in a row: its package codes, strong forms only
    /// (a page has no cue a chat has), recognized off the main thread. Never in a private tab.
    func receivePageCodes(_ text: String, in slot: Slot) {
        guard let tab = slot.tab, !tab.isPrivate else { return }
        let page = slot.translation.page
        let document = slot.webView.url
        guard PackageCodes.mightContain(text) else {
            tab.set(\.pagePackageCodes, [])
            tab.set(\.pagePackageCodesURL, nil)
            return
        }
        Task { [weak slot, weak tab] in
            let codes = await Task.detached(priority: .utility) {
                var seen = Set<String>()
                return PackageCodes.recognize(text).filter { $0.isStrong && seen.insert($0.key).inserted }
            }.value
            guard let slot, let tab, slot.translation.page == page, slot.tab === tab else { return }
            tab.set(\.pagePackageCodes, codes)
            tab.set(\.pagePackageCodesURL, document)
        }
    }

    /// The language check reported. Recognized off the main thread, then the shell's translator
    /// says whether the user needs it translated. A tab that is following a translation
    /// (`FixedChoices.translationFollowsTab`) translates a page in the same language at once.
    func receivePageLanguage(declared: String, sample: String, in slot: Slot) {
        guard let translator, let tab = slot.tab else { return }
        let page = slot.translation.page
        Task { [weak self, weak slot, weak tab] in
            let language = await Task.detached(priority: .utility) {
                PageLanguageRecognizer.recognize(sample: sample, declared: declared)
            }.value
            guard let slot, let tab, slot.translation.page == page, slot.tab === tab else { return }
            tab.set(\.pageLanguage, language)
            guard let language else { return }
            let target = await translator.target(for: language)
            guard slot.translation.page == page, slot.tab === tab else { return }
            tab.set(\.translationTarget, target)
            Signposts.signposter.emitEvent(
                Signposts.pageLanguage, "\(target == nil ? "read" : "foreign", privacy: .public)"
            )
            if let target, let follow = tab.followsTranslation,
               follow.source.languageCode == language.languageCode, follow.target == target {
                self?.translate(tab)
            }
        }
    }

    /// Translate Page: makes the language pair ready (the system may ask to download it), then
    /// injects the translator and starts it, in the page and in the reader over it. The page
    /// reports when the first text is translated.
    /// A page a parent's Screen Time limit covers is never translated: its text would leave the
    /// page for the translator, as Reader's and summaries' would (they offer nothing either).
    func translate(_ tab: Tab) {
        guard let translator, let slot = slot(for: tab), let source = tab.pageLanguage,
              let target = tab.translationTarget, tab.translation == .original,
              !(slot.translation.screenTimeForTests ?? isBlockedByScreenTime(tab))
        else { return }
        let page = slot.translation.page
        slot.translation.attempt += 1
        slot.translation.pageReported = false
        let attempt = slot.translation.attempt
        tab.set(\.translation, .translating)
        tab.followsTranslation = (source, target)
        slot.translation.pair = (source, target)
        slot.translation.isReady = false
        endTranslateInterval(slot, "restarted")
        slot.translation.interval = Signposts.signposter.beginInterval(Signposts.translatePage)
        Task { [weak self, weak slot, weak tab] in
            let ready = await translator.prepare(from: source, to: target)
            guard let self, let slot, let tab, slot.translation.page == page, slot.translation.attempt == attempt,
                  tab.translation == .translating
            else { return }
            guard ready else {
                tab.set(\.translation, .original)
                tab.followsTranslation = nil
                slot.translation.pair = nil
                self.endTranslateInterval(slot, "not ready")
                return
            }
            slot.translation.isReady = true
            // Ends on a value, so only a start that threw comes back as a failure.
            let start = slot.translation.startSourceForTests ?? PageTranslation.translatorSource + PageTranslation.startSource
            let script = start + "\ntrue;"
            slot.webView.evaluateJavaScript(script, in: nil, in: PageTranslation.world) { [weak self, weak slot] result in
                // A start that threw never reports: the tab would stay Translating for good.
                guard case .failure(let error) = result, (error as? WKError)?.code != .javaScriptResultTypeIsUnsupported,
                      let self, let slot, slot.translation.page == page,
                      slot.translation.attempt == attempt, slot.tab?.translation == .translating
                else { return }
                // A start that threw part way may have left the translator running: it stops and
                // puts the page back, so a later Translate Page starts afresh.
                slot.webView.evaluateJavaScript(PageTranslation.restoreSource, in: nil, in: PageTranslation.world) { _ in }
                self.translationFailed(in: slot, fromReader: false)
            }
            self.startReaderTranslation(slot)
            self.failTranslation(of: slot, page: page, attempt: attempt, ifStillTranslatingAfter:
                slot.translation.firstPassTimeoutForTests ?? FixedChoices.translateFirstPassTimeout)
        }
    }

    /// A first pass that never reports (`FixedChoices.translateFirstPassTimeout`): this attempt,
    /// on the same page and not shown original after `timeout`, whose page has not reported
    /// (a reader over it that did is not enough: closing it would show an untranslated page
    /// marked translated), stops and fails, so a later Translate Page starts afresh.
    private func failTranslation(of slot: Slot, page: Int, attempt: Int, ifStillTranslatingAfter timeout: Duration) {
        Task { [weak self, weak slot] in
            try? await Task.sleep(for: timeout)
            guard let self, let slot, slot.translation.page == page, slot.translation.attempt == attempt,
                  !slot.translation.pageReported, slot.translation.pair != nil,
                  let tab = slot.tab, tab.translation != .original
            else { return }
            slot.webView.evaluateJavaScript(PageTranslation.restoreSource, in: nil, in: PageTranslation.world) { _ in }
            self.translationFailed(in: slot, fromReader: false)
        }
    }

    /// Show Original: the page's own text comes back at once, without a reload, and the tab stops
    /// following the translation. The reader over it, if any, shows its original too.
    func showOriginal(_ tab: Tab) {
        guard let slot = slot(for: tab) else { return }
        Signposts.signposter.emitEvent(Signposts.showOriginal)
        tab.followsTranslation = nil
        slot.translation.pair = nil
        slot.translation.isReady = false
        endTranslateInterval(slot, "show original")
        tab.set(\.translation, .original)
        slot.webView.evaluateJavaScript(PageTranslation.restoreSource, in: nil, in: PageTranslation.world) { _ in }
        restoreReader(of: slot)
    }

    // MARK: The reader

    /// The reader view now over `tab`'s page, or nil once it closes. The reader is a view of the
    /// page, so it follows the tab's translation: while the page is translated (or being
    /// translated), each reader page gets the same translator, and Translate Page and Show
    /// Original under the reader act on both. Its messages come to the pool like the page's.
    /// Cheap to call on every chrome update: it acts only when the reader or its page changed.
    public func setReader(_ webView: WKWebView?, for tab: Tab) {
        guard let slot = slot(for: tab) else { return }
        if slot.translation.reader !== webView {
            restoreReader(of: slot)
            slot.translation.reader = webView
            if let webView {
                // One reader, one tab: another slot that held this view lets it go.
                for other in attachedSlots() where other !== slot && other.translation.reader === webView {
                    other.translation.reader = nil
                    other.translation.readerDocument = nil
                }
                let controller = webView.configuration.userContentController
                controller.removeScriptMessageHandler(forName: PageTranslation.handlerName, contentWorld: PageTranslation.world)
                controller.addScriptMessageHandler(
                    TranslationMessageHandler(slot: slot, reader: webView),
                    contentWorld: PageTranslation.world, name: PageTranslation.handlerName
                )
            }
        }
        startReaderTranslation(slot)
    }

    /// Starts the translator in the reader page once it has loaded, while the tab's page is
    /// translated with a ready pair. Once per reader page.
    private func startReaderTranslation(_ slot: Slot) {
        guard let reader = slot.translation.reader, slot.translation.pair != nil, slot.translation.isReady,
              let tab = slot.tab, tab.translation != .original,
              !reader.isLoading, let url = reader.url, url.scheme == Self.readerScheme,
              slot.translation.readerDocument != url
        else { return }
        slot.translation.readerDocument = url
        let page = slot.translation.page
        reader.evaluateJavaScript(
            PageTranslation.translatorSource + PageTranslation.startSource + "\ntrue;", in: nil, in: PageTranslation.world
        ) { [weak self, weak slot, weak reader] result in
            // A start in the reader that threw: half a translation is worse than none.
            guard case .failure(let error) = result, (error as? WKError)?.code != .javaScriptResultTypeIsUnsupported,
                  let self, let slot, let reader, slot.translation.page == page, slot.translation.reader === reader
            else { return }
            reader.evaluateJavaScript(PageTranslation.restoreSource, in: nil, in: PageTranslation.world) { _ in }
            self.translationFailed(in: slot, fromReader: true)
        }
    }

    /// The reader's page scheme (`ReaderRenderer.scheme`; WebEngine doesn't import Reader).
    nonisolated static let readerScheme = "plain-reader"

    /// The reader shows its article's own text again; its next page starts afresh.
    private func restoreReader(of slot: Slot) {
        slot.translation.readerDocument = nil
        slot.translation.reader?.evaluateJavaScript(
            PageTranslation.restoreSource, in: nil, in: PageTranslation.world
        ) { _ in }
    }

    /// A message from the page's translation scripts (or the reader's). Only `translate` has a
    /// reply: the translations, or nil when they failed (the page then puts its text back and
    /// reports).
    func receiveTranslationMessage(_ body: [String: Any], in slot: Slot, fromReader: Bool = false) async -> Any? {
        switch body["type"] as? String {
        case "language":
            guard !fromReader else { return nil }
            receivePageLanguage(declared: body["lang"] as? String ?? "", sample: body["sample"] as? String ?? "", in: slot)
            receivePageCodes(body["codes"] as? String ?? "", in: slot)
            return nil
        case "translate":
            guard let translator, let pair = slot.translation.pair, let units = body["units"] as? [[String]] else { return nil }
            let page = slot.translation.page
            let translations = try? await translator.translate(units: units, from: pair.source, to: pair.target)
            guard slot.translation.page == page, slot.translation.pair != nil else { return nil }
            return translations
        case "translated":
            guard let tab = slot.tab, slot.translation.pair != nil else { return nil }
            if !fromReader { slot.translation.pageReported = true }
            tab.set(\.translation, .translated)
            endTranslateInterval(slot, "translated")
            return nil
        case "failed":
            translationFailed(in: slot, fromReader: fromReader)
            return nil
        default:
            return nil
        }
    }

    /// The translation failed in the page (or the reader): both show their own text again, the
    /// tab stops following it, and the shell says so.
    private func translationFailed(in slot: Slot, fromReader: Bool) {
        guard let tab = slot.tab, slot.translation.pair != nil else { return }
        tab.set(\.translation, .original)
        tab.followsTranslation = nil
        slot.translation.pair = nil
        slot.translation.isReady = false
        endTranslateInterval(slot, "failed")
        // Half a translation is worse than none: the other view goes back too.
        if fromReader {
            // The reader put itself back; a later Translate Page starts it again.
            slot.translation.readerDocument = nil
            slot.webView.evaluateJavaScript(PageTranslation.restoreSource, in: nil, in: PageTranslation.world) { _ in }
        } else {
            restoreReader(of: slot)
        }
        onTranslationFailed?(tab)
    }

    private func endTranslateInterval(_ slot: Slot, _ outcome: StaticString) {
        guard let interval = slot.translation.interval else { return }
        slot.translation.interval = nil
        Signposts.signposter.endInterval(Signposts.translatePage, interval, "\(outcome)")
    }

    /// Receives the translation scripts' messages, with replies: the page's, or, with `reader`,
    /// the reader view's over it. The controller keeps it strongly, so it holds both weakly.
    final class TranslationMessageHandler: NSObject, WKScriptMessageHandlerWithReply {
        private weak var slot: Slot?
        private weak var reader: WKWebView?
        private let isReader: Bool

        init(slot: Slot, reader: WKWebView? = nil) {
            self.slot = slot
            self.reader = reader
            isReader = reader != nil
        }

        func userContentController(
            _ userContentController: WKUserContentController, didReceive message: WKScriptMessage
        ) async -> (Any?, String?) {
            guard message.frameInfo.isMainFrame, let slot, let pool = slot.tab?.pool,
                  let body = message.body as? [String: Any]
            else { return (nil, nil) }
            // A reader that no longer shows over this tab's page has nothing to ask.
            if isReader, reader == nil || message.webView !== reader || slot.translation.reader !== reader {
                return (nil, nil)
            }
            return (await pool.receiveTranslationMessage(body, in: slot, fromReader: isReader), nil)
        }
    }
}

/// Recognizes a page's language from a sample of its text, with its `<html lang>` as the fallback
/// (docs/research/translate.md, section 2). Off the main thread.
nonisolated enum PageLanguageRecognizer {
    /// Shorter samples say too little for the recognizer; the declared language decides.
    static let minimumSample = 40

    static func recognize(sample: String, declared: String) -> Locale.Language? {
        let declaredCode = PageLanguage.declared(declared)
        if sample.count >= minimumSample {
            let recognizer = NLLanguageRecognizer()
            recognizer.processString(sample)
            if let (language, confidence) = recognizer.languageHypotheses(withMaximum: 1).first,
               language != .undetermined, confidence >= FixedChoices.translateDetectionConfidence {
                return Locale.Language(identifier: language.rawValue)
            }
        }
        return declaredCode.map { Locale.Language(identifier: $0) }
    }
}
#endif
