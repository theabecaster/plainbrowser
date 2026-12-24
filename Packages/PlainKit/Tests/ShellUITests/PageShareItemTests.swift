#if canImport(UIKit)
import LinkPresentation
import SafariServices
@testable import ShellUI
import Testing
import UIKit

/// The page's share item: every activity still gets the plain URL (Copy, Messages, Plain's Print and
/// Save as PDF), and the sheet's header and a mail's subject get the title when there is one.
@MainActor
struct PageShareItemTests {
    let url = URL(string: "https://example.com/a")!

    @Test func everyActivityGetsTheURL() {
        let item = PageShareItem(url: url, title: "Example")
        let sheet = UIActivityViewController(activityItems: [item], applicationActivities: nil)
        #expect(item.activityViewControllerPlaceholderItem(sheet) as? URL == url)
        #expect(item.activityViewController(sheet, itemForActivityType: .copyToPasteboard) as? URL == url)
        #expect(item.activityViewController(sheet, itemForActivityType: PageActivity.printType) as? URL == url)
    }

    @Test func theTitleHeadsTheSheetAndTheMail() {
        let item = PageShareItem(url: url, title: "Example")
        let sheet = UIActivityViewController(activityItems: [item], applicationActivities: nil)
        let metadata = item.activityViewControllerLinkMetadata(sheet)
        #expect(metadata?.title == "Example")
        #expect(metadata?.url == url)
        #expect(item.activityViewController(sheet, subjectForActivityType: .mail) == "Example")
    }

    @Test func aPageWithoutATitleSharesOnlyItsAddress() {
        let item = PageShareItem(url: url, title: nil)
        let sheet = UIActivityViewController(activityItems: [item], applicationActivities: nil)
        #expect(item.activityViewControllerLinkMetadata(sheet)?.title == nil)
        #expect(item.activityViewController(sheet, subjectForActivityType: .mail) == "")
    }
}

/// Add to Home Screen (docs/decisions.md, "Add to Home Screen"): offered for a web page in a
/// regular tab, named for the page, and never for a private tab or an address that is not a web
/// page.
@MainActor
struct HomeScreenItemTests {
    @Test func aWebPageIsOfferedUnderItsTitle() throws {
        let url = URL(string: "https://www.example.com/a")!
        let item = try #require(HomeScreenItem.make(url: url, title: "  Example Page ", isPrivate: false, icon: nil))
        let activityItem: any SFAddToHomeScreenActivityItem = item
        #expect(activityItem.url == url)
        #expect(activityItem.title == "Example Page")
        #expect(item.iconItemProvider == nil, "no icon to load: the system draws its own")
    }

    @Test func aPageWithoutATitleIsNamedForItsSite() throws {
        let item = try #require(HomeScreenItem.make(url: URL(string: "http://www.example.com/")!, title: nil, isPrivate: false, icon: nil))
        #expect(item.title == "example.com")
    }

    @Test func aPrivateTabIsNotOffered() {
        #expect(HomeScreenItem.make(url: URL(string: "https://example.com")!, title: "Example", isPrivate: true, icon: nil) == nil)
    }

    @Test func onlyWebAddressesAreOffered() {
        for address in ["file:///tmp/a.html", "about:blank", "data:text/plain,hi", "plain://start"] {
            #expect(HomeScreenItem.make(url: URL(string: address)!, title: "A", isPrivate: false, icon: nil) == nil, "\(address)")
        }
    }

    @Test func theIconLoadsWhenTheSheetAsksForIt() async throws {
        let image = UIGraphicsImageRenderer(size: CGSize(width: 8, height: 8)).image { _ in }
        let asked = Counter()
        let item = try #require(HomeScreenItem.make(url: URL(string: "https://example.com")!, title: "Example", isPrivate: false) {
            asked.count += 1
            return image
        })
        #expect(asked.count == 0, "nothing loads until the sheet asks")
        let provider = try #require(item.iconItemProvider)
        #expect(provider.canLoadObject(ofClass: UIImage.self))
        let loaded: UIImage? = await withCheckedContinuation { continuation in
            _ = provider.loadObject(ofClass: UIImage.self) { object, _ in continuation.resume(returning: object as? UIImage) }
        }
        #expect(loaded != nil)
        #expect(asked.count == 1)
    }

    @MainActor private final class Counter {
        var count = 0
    }
}
#endif
