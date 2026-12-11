import Foundation
import PlainShared
import Testing

@Suite struct PlainLinkTests {
    @Test(arguments: [
        PlainCommand.focusSearch, .search("swift & co = 1+1 #tag"), .open(URL(string: "https://example.com/a?b=c#d")!),
        .newTab, .newPrivateTab, .showTabs,
    ])
    func everyCommandRoundTrips(_ command: PlainCommand) {
        let url = PlainLink.url(for: command)
        #expect(url.scheme == "plainbrowser")
        #expect(PlainLink.command(from: url) == command)
    }

    @Test func webLinksOpen() {
        let page = URL(string: "https://example.com")!
        // A web link is another app's: it may go to the app that claims it. A Plain link's page is
        // the user's ask for Plain.
        #expect(PlainLink.command(from: page) == .open(page, from: .otherApp))
        #expect(PlainLink.command(from: PlainLink.url(for: .open(page, from: .otherApp))) == .open(page, from: .system))
        #expect(PlainLink.command(from: URL(string: "HTTP://example.com")!) != nil)
    }

    @Test func anEmptySearchFocusesTheField() {
        #expect(PlainLink.command(from: URL(string: "plainbrowser://search?q=%20%20")!) == .focusSearch)
        #expect(PlainLink.command(from: URL(string: "plainbrowser://search")!) == .focusSearch)
    }

    @Test func onlyWebPagesOpen() {
        #expect(PlainLink.command(from: URL(string: "plainbrowser://open?url=javascript:alert(1)")!) == nil)
        #expect(PlainLink.command(from: URL(string: "plainbrowser://open?url=file:///etc/hosts")!) == nil)
        #expect(PlainLink.command(from: URL(string: "plainbrowser://open")!) == nil)
        #expect(PlainLink.command(from: URL(string: "plainbrowser://elsewhere")!) == nil)
        #expect(PlainLink.command(from: URL(string: "mailto:a@b.c")!) == nil)
    }
}

@Suite struct SharedFavoritesTests {
    private func temporaryFile() -> SharedFavoritesFile {
        SharedFavoritesFile(url: FileManager.default.temporaryDirectory
            .appending(path: "PlainShared-\(UUID().uuidString)/favorites.json"))
    }

    @Test func writesAndReadsInOrder() throws {
        let file = temporaryFile()
        #expect(file.read().isEmpty)
        let favorites = [
            SharedFavorite(url: URL(string: "https://b.example")!, title: "B"),
            SharedFavorite(url: URL(string: "https://a.example")!, title: "A"),
        ]
        try file.write(favorites)
        #expect(file.read() == favorites)
        try FileManager.default.removeItem(at: file.url.deletingLastPathComponent())
    }

    @Test func aDamagedFileReadsAsEmpty() throws {
        let file = temporaryFile()
        try FileManager.default.createDirectory(at: file.url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("not json".utf8).write(to: file.url)
        #expect(file.read().isEmpty)
        try FileManager.default.removeItem(at: file.url.deletingLastPathComponent())
    }

    @Test func untitledFavoritesTakeTheSiteName() {
        let favorite = SharedFavorite(url: URL(string: "https://www.apple.com/iphone")!, title: "  ")
        #expect(favorite.title == "apple.com")
        #expect(favorite.monogram == "A")
        #expect(SharedFavorite(url: URL(string: "https://x.example")!, title: "“9to5Mac”").monogram == "9")
    }

    /// A favorite's icon goes into the shared folder under a name made from its content, comes
    /// back for the widget, and goes once no favorite names it.
    @Test func iconsRoundTripWithTheList() throws {
        let file = temporaryFile()
        let png = Data([0x89, 0x50, 0x4e, 0x47, 1, 2, 3])
        let name = try file.writeIcon(png)
        #expect(try file.writeIcon(png) == name, "the same icon is one file")
        let favorites = [
            SharedFavorite(url: URL(string: "https://www.a.example/x")!, title: "A", icon: name),
            SharedFavorite(url: URL(string: "https://b.example")!, title: "B"),
        ]
        try file.write(favorites)
        let read = file.read()
        #expect(read == favorites)
        #expect(read[0].iconSite == "a.example")
        #expect(file.iconData(for: read[0]) == png)
        #expect(file.iconData(for: read[1]) == nil)
        #expect(file.iconData(for: SharedFavorite(url: read[0].url, title: "A", icon: "../favorites.json")) == nil)

        let content = SearchWidgetContent(file: file)
        #expect(content.icons == [read[0].id: png])

        // A list written before icons existed still reads.
        try Data(#"[{"url":"https://c.example","title":"C"}]"#.utf8).write(to: file.url)
        #expect(file.read() == [SharedFavorite(url: URL(string: "https://c.example")!, title: "C")])

        file.removeIcons(except: [])
        #expect(file.iconData(for: read[0]) == nil)
        try FileManager.default.removeItem(at: file.url.deletingLastPathComponent())
    }

    @Test func theWidgetShowsTheFirstFour() {
        let six = (0 ..< 6).map { SharedFavorite(url: URL(string: "https://\($0).example")!, title: "\($0)") }
        #expect(SearchWidgetContent(favorites: six).favorites.map(\.title) == ["0", "1", "2", "3"])
        #expect(SearchWidgetContent(file: nil).favorites.isEmpty)
    }
}

@MainActor @Suite struct CommandInboxTests {
    @Test func commandsWaitForTheHandlerThenArriveInOrder() {
        let inbox = CommandInbox()
        var received: [PlainCommand] = []
        inbox.send(.newTab)
        inbox.send(.search("a"))
        #expect(received.isEmpty)
        inbox.handler = { received.append($0) }
        #expect(received == [.newTab, .search("a")])
        inbox.send(.showTabs)
        #expect(received == [.newTab, .search("a"), .showTabs])
    }
}
