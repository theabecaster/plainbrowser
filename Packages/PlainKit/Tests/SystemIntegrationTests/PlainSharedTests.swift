import Foundation
@testable import PlainShared
import Synchronization
import Testing

@Suite struct PlainLinkTests {
    @Test(arguments: [
        PlainCommand.focusSearch, .search("swift & co = 1+1 #tag"), .open(URL(string: "https://example.com/a?b=c#d")!),
        .newTab, .newPrivateTab, .showTabs,
        .openChat(conversationID: "00000000-0000-4000-8000-000000000113", messageID: "00000000-0000-4000-8000-000000009005"),
        .openChat(conversationID: "00000000-0000-4000-8000-000000000113", messageID: nil),
        .openChat(conversationID: "00000000-0000-4000-8000-000000000113", messageID: "00000000-0000-4000-8000-000000009005", accountTag: "AbC-12_x"),
        .openMessages,
    ])
    func everyCommandRoundTrips(_ command: PlainCommand) {
        let url = PlainLink.url(for: command)
        #expect(url.scheme == "plainbrowser")
        #expect(PlainLink.command(from: url) == command)
    }

    /// A countdown card's tap names its account; a tag of any other shape opens the list, never
    /// the chat unchecked (countdown-card-closed).
    @Test func aCardsTapCarriesItsAccount() {
        let chat = "00000000-0000-4000-8000-000000000113"
        let url = PlainLink.url(for: .openChat(conversationID: chat, messageID: nil, accountTag: "tag_1"))
        #expect(PlainLink.command(from: url) == .openChat(conversationID: chat, messageID: nil, accountTag: "tag_1"))
        #expect(PlainLink.command(from: URL(string: "\(PlainLink.scheme)://chat?c=\(chat)&a=../x")!) == .openMessages)
        #expect(PlainLink.command(from: URL(string: "\(PlainLink.scheme)://chat?c=\(chat)&a=")!) == .openMessages)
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
        // Bug audit M12: an https link with no host skipped the intro for a dead tab.
        #expect(PlainLink.command(from: URL(string: "plainbrowser://open?url=https:///x")!) == nil)
        #expect(PlainLink.command(from: URL(string: "plainbrowser://open?url=http:")!) == nil)
        #expect(PlainLink.command(from: URL(string: "https:///x")!) == nil)
        #expect(PlainLink.command(from: URL(string: "plainbrowser://elsewhere")!) == nil)
        #expect(PlainLink.command(from: URL(string: "mailto:a@b.c")!) == nil)
    }

    @Test func chatLinksRequireValidUUIDs() throws {
        let chat = "00000000-0000-4000-8000-000000000113"
        let message = "00000000-0000-4000-8000-000000009005"

        let withMessage = PlainLink.url(for: .openChat(conversationID: chat, messageID: message))
        #expect(withMessage.scheme == PlainLink.scheme)
        #expect(withMessage.host == "chat")
        let withMessageItems = try #require(URLComponents(url: withMessage, resolvingAgainstBaseURL: false)?.queryItems)
        #expect(withMessageItems == [URLQueryItem(name: "c", value: chat), URLQueryItem(name: "m", value: message)])

        let withoutMessage = PlainLink.url(for: .openChat(conversationID: chat, messageID: nil))
        #expect(withoutMessage.host == "chat")
        let withoutMessageItems = try #require(URLComponents(url: withoutMessage, resolvingAgainstBaseURL: false)?.queryItems)
        #expect(withoutMessageItems == [URLQueryItem(name: "c", value: chat)])

        let list = PlainLink.url(for: .openMessages)
        #expect(list.scheme == PlainLink.scheme)
        #expect(list.host == "messages")
        #expect(PlainLink.command(from: URL(string: "PLAINBROWSER://MESSAGES")!) == .openMessages)
        #expect(PlainLink.command(from: URL(string: "PLAINBROWSER://CHAT?c=\(chat)&m=\(message)")!) == .openChat(conversationID: chat, messageID: message))

        // Missing or non-UUID ids and foreign schemes are ignored.
        #expect(PlainLink.command(from: URL(string: "plainbrowser://chat")!) == nil)
        #expect(PlainLink.command(from: URL(string: "plainbrowser://chat?c=")!) == nil)
        #expect(PlainLink.command(from: URL(string: "plainbrowser://chat?c=not-a-uuid")!) == nil)
        #expect(PlainLink.command(from: URL(string: "plainbrowser://chat?m=\(message)")!) == nil)
        #expect(PlainLink.command(from: URL(string: "plainbrowser://chat?c=\(chat)&m=")!) == nil)
        #expect(PlainLink.command(from: URL(string: "plainbrowser://chat?c=\(chat)&m")!) == nil)
        #expect(PlainLink.command(from: URL(string: "plainbrowser://chat?c=\(chat)&m=not-a-uuid")!) == nil)
        #expect(PlainLink.command(from: URL(string: "otherapp://chat?c=\(chat)&m=\(message)")!) == nil)
        #expect(PlainLink.command(from: URL(string: "otherapp://messages")!) == nil)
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

    /// Bug audit W13: a file that is there but does not read is a failure the widget retries,
    /// not an empty list; no file yet is an empty list.
    @Test func aWidgetTellsAFailedReadFromAnEmptyList() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "widget-read-\(UUID().uuidString)")
        let file = SharedFavoritesFile(url: folder.appending(path: "favorites.json"))
        defer { try? FileManager.default.removeItem(at: folder) }
        #expect(!SearchWidgetContent(file: file).readFailed, "no file yet")
        try file.write([])
        #expect(!SearchWidgetContent(file: file).readFailed, "an empty list")
        try Data("{damaged".utf8).write(to: file.url)
        let damaged = SearchWidgetContent(file: file)
        #expect(damaged.readFailed && damaged.favorites.isEmpty)
        #expect(!SearchWidgetContent(file: nil).readFailed)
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

/// The countdown card's ring start (owner's ring finding, 2026-12-15): a card the server started
/// with no record yet starts at its first stamp, not ten minutes before the end.
@Suite struct CountdownRingStartTests {
    let now = Date(timeIntervalSince1970: 1_000_000)
    let end = 1_000_000.0 + 300

    @Test func aStampBeforeTheEndAndNowIsTheStart() {
        let state = CountdownActivityAttributes.ContentState(e: end, z: 0, w: 1_000_000 - 60)
        #expect(state.ringStart(for: nil, now: now) == Date(timeIntervalSince1970: 1_000_000 - 60))
    }

    @Test func aStampAfterTheEndOrNowIsNotTheStart() {
        let after = CountdownActivityAttributes.ContentState(e: end, z: 0, w: Int64(end) + 5)
        #expect(after.ringStart(for: nil, now: now) == Date(timeIntervalSince1970: end - 600))
        // A card Plain started: its stamp lies ahead of now on purpose.
        let ahead = CountdownActivityAttributes.ContentState(e: end, z: 0, w: 1_000_000 + 59)
        #expect(ahead.ringStart(for: nil, now: now) == Date(timeIntervalSince1970: end - 600))
    }

    @Test func noStampIsTenMinutesBeforeTheEnd() {
        let state = CountdownActivityAttributes.ContentState(e: end, z: 0, w: nil)
        #expect(state.ringStart(for: nil, now: now) == Date(timeIntervalSince1970: end - 600))
    }

    @Test func aRecordAlwaysWins() {
        let state = CountdownActivityAttributes.ContentState(e: end, z: 0, w: 1_000_000 - 60)
        let record = CountdownActivityRecord(
            key: "k", conversationID: "c", messageID: "m", label: nil, sender: nil, start: 1_000_000 - 120, canAnswer: false, answer: nil
        )
        #expect(state.ringStart(for: record, now: now) == Date(timeIntervalSince1970: 1_000_000 - 120))
    }
}

/// The card draws nothing from a record once its countdown is over, and Plain asks to be woken
/// when the next record is (privacy policy: deleted after the countdown ends).
@Suite struct CountdownRecordOverTests {
    let attributes = CountdownActivityAttributes(c: "k", a: "acct", o: CountdownActivityAttributes.originPushed)
    func record(offset: Double = 0, over: Double? = nil) -> CountdownActivityRecord {
        var r = CountdownActivityRecord(
            key: "k", conversationID: "c", messageID: "m", label: "L", sender: "S", start: 0, canAnswer: true, answer: nil,
            offset: offset, accountTag: "acct"
        )
        r.over = over
        return r
    }

    @Test func overAfterTheEndAndTheNowMinutes() {
        let state = CountdownActivityAttributes.ContentState(e: 1_000, z: 0, w: nil)
        let settle = 15.0 * 60 // FixedChoices.messagesCountdownSettle
        #expect(!record().isOver(state, attributes: attributes, now: Date(timeIntervalSince1970: 1_000 + settle - 1)))
        #expect(record().isOver(state, attributes: attributes, now: Date(timeIntervalSince1970: 1_000 + settle)))
        // The phone runs 60 s behind the server: over 60 s sooner on its own clock.
        #expect(record(offset: 60).isOver(state, attributes: attributes, now: Date(timeIntervalSince1970: 1_000 + settle - 60)))
    }

    @Test func nextOverIsTheSoonestStillAhead() {
        let now = Date(timeIntervalSince1970: 500)
        let records = ["a": record(over: 400), "b": record(over: 900), "c": record(offset: 100, over: 800), "d": record()]
        #expect(CountdownActivityRecords.nextOver(in: records, now: now) == Date(timeIntervalSince1970: 700))
        #expect(CountdownActivityRecords.nextOver(in: ["a": record(over: 400)], now: now) == nil)
    }

    /// Bug audit M5: the Live Activity decoded the whole file on every render. Now once per
    /// version of the file: the same file reads from the cache, a rewrite decodes again.
    @Test func theRecordsFileDecodesOncePerVersion() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "countdown-cache-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appending(path: "countdowns.json")
        try JSONEncoder().encode(["k": record(over: 10)]).write(to: url, options: .atomic)

        let start = CountdownActivityRecords.decodes.load(ordering: .relaxed)
        #expect(CountdownActivityRecords.read(at: url)["k"]?.over == 10)
        #expect(CountdownActivityRecords.read(at: url)["k"]?.over == 10)
        #expect(CountdownActivityRecords.decodes.load(ordering: .relaxed) == start + 1)

        // The app writes a new set (atomically, as `write` does): the next read sees it.
        try JSONEncoder().encode(["k": record(over: 20), "j": record()]).write(to: url, options: .atomic)
        let next = CountdownActivityRecords.read(at: url)
        #expect(next["k"]?.over == 20 && next.count == 2)
        #expect(CountdownActivityRecords.decodes.load(ordering: .relaxed) == start + 2)

        // Gone: nothing, not the cached set.
        try FileManager.default.removeItem(at: url)
        #expect(CountdownActivityRecords.read(at: url).isEmpty)
    }

    @Test func theNewFieldsRoundTrip() throws {
        var r = record(over: 12.5)
        r.senderID = "s"
        r.extendSeqs = [3]
        let back = try JSONDecoder().decode(CountdownActivityRecord.self, from: JSONEncoder().encode(r))
        #expect(back == r)
    }
}
