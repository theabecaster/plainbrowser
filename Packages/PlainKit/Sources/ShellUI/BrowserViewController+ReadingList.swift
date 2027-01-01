#if canImport(UIKit)
import BrowserCore
import DesignSystem
import PerfSignposts
import Reader
import Storage
import UIKit
import WebEngine

// MARK: - Reading list

extension BrowserViewController {
    /// `url` is the address the menu acts on (`pageAddress`).
    func readLaterMenuItem(for tab: Tab, url: URL, isSaved: Bool) -> UIAction {
        let title = tab.title
        let item = UIAction(
            title: isSaved ? String(localized: "Remove from Reading List") : String(localized: "Read Later"),
            image: UIImage(systemName: "eyeglasses")
        ) { [weak self, weak tab] _ in
            guard let self, let tab else { return }
            if isSaved { self.removeFromReadingList(url) } else { self.saveForLater(tab, url: url, title: title) }
        }
        item.accessibilityIdentifier = "menu.readLater"
        if isSaved { item.state = .on }
        return item
    }

    func readingListMenuItem() -> UIAction {
        // Its own key: five places share the row, so a language may need a shorter word here.
        let title = String(localized: "menu.readingList", defaultValue: "Reading List", comment: "Page menu row of five places: Reading List, as short as the language can say it")
        let item = UIAction(title: title, image: UIImage(systemName: "eyeglasses")) { [weak self] _ in
            self?.showReadingList()
        }
        item.accessibilityIdentifier = "menu.readingList"
        return item
    }

    /// With its article as a reader copy when it has one, else as a link. The extraction runs in the web content process
    /// and the encoding off the main thread.
    func saveForLater(_ tab: Tab, url: URL, title: String) {
        let signposter = Signposts.signposter
        let state = signposter.beginInterval(Signposts.readingListSave)
        // Only a page whose readerable check said yes is parsed: Readability is a heavy script.
        let page = currentRules().reader != .hidden ? session.pool.webView(for: tab) : nil
        Haptic.success.prepare()
        Task { [weak self, session, data] in
            // The article must be this address's: the page may navigate before or while the extraction runs.
            var article: ReaderArticle?
            if let page, page.url == url {
                article = try? await session.reader.article(in: page)
                if page.url != url || article?.url.map({ AddressBarSuggestions.addressKey($0) != AddressBarSuggestions.addressKey(url) }) == true {
                    article = nil
                }
            }
            let saved = await Self.savedPage(url: url, title: title, article: article)
            let ok = await data.saveForLater(saved)
            if saved.copy == nil {
                signposter.endInterval(Signposts.readingListSave, state, "link")
            } else {
                signposter.endInterval(Signposts.readingListSave, state, "copy")
            }
            if ok { Haptic.success.play() } else { Haptic.nothingThere.play() }
            if ok, self?.lastPageMarks?.url == url { self?.lastPageMarks?.isSaved = true }
            if ok { self?.refreshFocusContent() }
        }
    }

    /// Encoding a long article takes a few milliseconds.
    @concurrent
    nonisolated private static func savedPage(url: URL, title: String, article: ReaderArticle?) async -> SavedPage {
        guard let article, let copy = try? JSONEncoder().encode(article) else {
            return SavedPage(url: url, title: title.isEmpty ? nil : title)
        }
        return SavedPage(
            url: url, title: title.isEmpty ? article.title : title, siteName: article.siteName,
            excerpt: article.excerpt, copy: copy, copyLength: article.textLength
        )
    }

    func removeFromReadingList(_ url: URL) {
        Signposts.signposter.emitEvent(Signposts.readingListRemove)
        Task { [weak self, data] in
            if await data.removeFromReadingList(url: url) {
                Haptic.success.play()
                if self?.lastPageMarks?.url == url { self?.lastPageMarks?.isSaved = false }
                self?.refreshFocusContent()
            } else {
                Haptic.nothingThere.play()
            }
        }
    }

    func showReadingList() {
        let list = sheets.readingList(
            onOpen: { [weak self] url in
                self?.closeSheet { self?.load(url) }
            },
            onDone: { [weak self] in self?.closeSheet() }
        )
        present(list, signpost: Signposts.readingListShow)
    }
}

extension BrowserViewController {
    /// Pages kept from another app's share sheet reached the store.
    public func shareSavesArrived() {
        refreshFocusContent()
        sheets.shareSavesArrived()
    }
}
#endif
