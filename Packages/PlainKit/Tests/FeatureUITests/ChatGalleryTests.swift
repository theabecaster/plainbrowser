import BrowserCore
import Foundation
import Testing
@testable import FeatureUI
#if os(iOS)
import UIKit
#endif

/// A chat's gallery in Info (docs/research/chat-gallery-design.md): its columns, its groups, what
/// it may show, an item's menu, and nothing read or decoded behind the cover.
@Suite struct ChatGalleryTests {
    static let ana = ChatPerson(id: UUID(), name: "Ana", handle: "ana")

    static func item(
        _ id: String, _ content: ChatGalleryItem.Content, date: Date = Date(), pinned: Bool = false, own: Bool = false, unsend: Bool = false
    ) -> ChatGalleryItem {
        ChatGalleryItem(id: id, message: UUID(), sender: ana, isOwn: own, date: date, content: content, isPinned: pinned, canUnsend: unsend)
    }

    static func photo(_ state: ChatMedia.State = .ready) -> ChatGalleryItem.Content {
        .media(ChatMedia(id: UUID().uuidString, index: 0, kind: .photo, aspect: 1, file: state == .ready ? URL(fileURLWithPath: "/tmp/p.jpg") : nil, state: state))
    }

    // MARK: Columns

    /// From the width only (design §5.3): SE 3, most phones 4, a form sheet 5 or more.
    @Test func columnsFollowTheWidth() {
        #expect(ChatGalleryRules.columns(forWidth: 375) == 3)
        #expect(ChatGalleryRules.columns(forWidth: 402) == 4)
        #expect(ChatGalleryRules.columns(forWidth: 440) == 4)
        #expect(ChatGalleryRules.columns(forWidth: 466) == 4)
        #expect(ChatGalleryRules.columns(forWidth: 580) == 5)
        #expect(ChatGalleryRules.columns(forWidth: 704) == 6)
        #expect(ChatGalleryRules.columns(forWidth: 0) == 3)
        for width in stride(from: 320.0, through: 1400, by: 7) {
            let columns = ChatGalleryRules.columns(forWidth: width)
            let side = ChatGalleryRules.tileSide(forWidth: width, columns: columns)
            #expect(side <= FixedChoices.messagesGalleryTileMaxWidth, "\(width)")
            #expect(Double(columns) * side + Double(columns - 1) * FixedChoices.messagesGalleryTileGap <= width, "\(width)")
        }
    }

    // MARK: Groups

    @Test func pinnedFirstThenMonthsNewestFirstWithNoRepeat() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try #require(TimeZone(identifier: "UTC"))
        func day(_ y: Int, _ m: Int, _ d: Int) -> Date { calendar.date(from: DateComponents(year: y, month: m, day: d)) ?? Date() }
        let a = Self.item("a", Self.photo(), date: day(2026, 12, 3))
        let b = Self.item("b", Self.photo(), date: day(2026, 12, 1), pinned: true)
        let c = Self.item("c", Self.photo(), date: day(2026, 11, 20))
        let groups = ChatGalleryRules.groups(pinned: [b], items: [a, b, c], calendar: calendar)
        #expect(groups.map(\.0) == [.pinned, .month(.init(year: 2026, month: 12)), .month(.init(year: 2026, month: 11))])
        #expect(groups.map { $0.1.map(\.id) } == [["b"], ["a"], ["c"]])
        #expect(ChatGalleryRules.groups(pinned: [], items: [], calendar: calendar).isEmpty)
    }

    /// The chat's order and the senders' dates need not agree (a wrong clock): a month that comes
    /// back joins its group, so no month is two sections (the list's sections are unique).
    @Test func aMonthThatComesBackJoinsItsGroup() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try #require(TimeZone(identifier: "UTC"))
        func day(_ y: Int, _ m: Int, _ d: Int) -> Date { calendar.date(from: DateComponents(year: y, month: m, day: d)) ?? Date() }
        let a = Self.item("a", Self.photo(), date: day(2026, 12, 3))
        let b = Self.item("b", Self.photo(), date: day(2026, 11, 20))
        let c = Self.item("c", Self.photo(), date: day(2026, 12, 9))
        let groups = ChatGalleryRules.groups(pinned: [], items: [a, b, c], calendar: calendar)
        #expect(groups.map(\.0) == [.month(.init(year: 2026, month: 12)), .month(.init(year: 2026, month: 11))])
        #expect(groups.map { $0.1.map(\.id) } == [["a", "c"], ["b"]])
    }

    // MARK: What may show

    /// Per item (lead, 2026-12-10): what the visit covers is absent, the rest is listed; Show All
    /// sits above them while anything is covered, or while a Hide Media chat's Show All has not run.
    @Test func coveredItemsAreAbsentAndShowAllSitsAbove() throws {
        let url = try #require(URL(string: "https://example.com/a"))
        let shownPhoto = Self.item("shown", Self.photo())
        let coveredPhoto = Self.item("covered", Self.photo())
        let pinnedCovered = Self.item("pin", Self.photo(), pinned: true)
        let words = Self.item("words", .link(ChatGalleryLink(url: url)))
        let card = Self.item("card", .link(ChatGalleryLink(url: url, isCard: true)))
        let covered: Set<String> = ["covered", "pin"]
        let mixed = ChatGalleryRules.shown(pinned: [pinnedCovered], items: [shownPhoto, coveredPhoto], hidesMedia: false) {
            covered.contains($0.id)
        }
        #expect(mixed.pinned.isEmpty && mixed.items.map(\.id) == ["shown"] && mixed.coverRow)
        let open = ChatGalleryRules.shown(pinned: [], items: [shownPhoto], hidesMedia: false) { _ in false }
        #expect(open.items.count == 1 && !open.coverRow)
        // Hide Media: Show All stays until it ran, even over an empty tab (an empty one would tell).
        let none = ChatGalleryRules.shown(pinned: [], items: [], hidesMedia: true) { _ in false }
        #expect(none.isEmpty && none.coverRow)
        // Hide Media on with media shown: the row stays above it (lead, 2026-12-10).
        let some = ChatGalleryRules.shown(pinned: [], items: [shownPhoto], hidesMedia: true) { _ in false }
        #expect(some.coverRow && some.items.count == 1)
        // What Hide Media covers: photos, videos, files and cards; an address in words is not.
        #expect(ChatGalleryRules.carriesMedia(shownPhoto) && ChatGalleryRules.carriesMedia(card))
        #expect(!ChatGalleryRules.carriesMedia(words))
        // A link in a photo's caption: Hide Media covers it with its photo (review round 4).
        let caption = ChatGalleryItem(id: "c", message: UUID(), sender: Self.ana, isOwn: false, date: Date(), content: .link(ChatGalleryLink(url: url)), messageCarriesMedia: true)
        #expect(ChatGalleryRules.carriesMedia(caption))
        #expect(ChatGalleryRules.query(card).message == card.message)
    }

    // MARK: The menu

    /// Pin or Unpin, Show in Chat, then what the chat offers; never Delete (lead's review, point 5).
    @Test func theMenuMirrorsTheChats() throws {
        let url = try #require(URL(string: "https://example.com/a"))
        #expect(ChatGalleryRules.actions(for: Self.item("p", Self.photo())) == [.pin, .showInChat, .save, .share])
        #expect(ChatGalleryRules.actions(for: Self.item("p", Self.photo(.remote), pinned: true)) == [.unpin, .showInChat])
        #expect(ChatGalleryRules.actions(for: Self.item("l", .link(ChatGalleryLink(url: url)))) == [.pin, .showInChat, .copyLink, .share])
        let file = ChatFile(name: "a.pdf", mimeType: "application/pdf", byteSize: 1, file: URL(fileURLWithPath: "/tmp/a.pdf"))
        #expect(ChatGalleryRules.actions(for: Self.item("f", .file(file), own: true, unsend: true)) == [.pin, .showInChat, .share, .undoSend])
        #expect(ChatGalleryRules.actions(for: Self.item("f", .file(file), own: false, unsend: true)) == [.pin, .showInChat, .share])
        // Undo Send as the window is when the menu opens, not when the page was read.
        let sent = Date()
        let own = Self.item("o", .file(file), date: sent, own: true, unsend: true)
        #expect(ChatGalleryRules.actions(for: own, now: sent.addingTimeInterval(FixedChoices.messagesUnsendWindow + 1)) == [.pin, .showInChat, .share])
        // A gone item can be unpinned, never pinned.
        #expect(ChatGalleryRules.actions(for: Self.item("g", Self.photo(.unavailable))) == [.showInChat])
    }

    // MARK: The made-up world's gallery

    @MainActor @Test func theFixturesGalleryPagesAndPins() async throws {
        let model = MessagesFixtureModel(.gallery)
        let crew = MessagesFixtureModel.GalleryConversation.crew
        var count = 0
        var cursor: ChatGalleryCursor?
        repeat {
            let page = await model.galleryPage(.media, in: crew, after: cursor, includeHidden: false)
            count += page.items.count
            cursor = page.next
        } while cursor != nil
        #expect(count == 2_400)
        let pinned = await model.galleryPinned(.media, in: crew, includeHidden: false)
        #expect(pinned.count == 3)
        let first = try #require(pinned.first)
        model.setGalleryPinned(false, item: first, in: crew)
        #expect(await model.galleryPinned(.media, in: crew, includeHidden: false).count == 2)
    }

    #if os(iOS)
    /// The chat's marks decide over a page's old flag, both ways (an Unhide or a Hide from
    /// another phone, before the page is read again); a page's flag only without them.
    @MainActor @Test func theChatsMarksDecide() {
        var flagged = Self.item("f", Self.photo())
        flagged.isHidden = true
        let plain = Self.item("p", Self.photo())
        #expect(!ChatInfoViewController.isMarked(flagged, marks: []))
        #expect(ChatInfoViewController.isMarked(plain, marks: [plain.message]))
        #expect(ChatInfoViewController.isMarked(flagged, marks: nil))
    }

    /// A tile on its way shows the chat's ring (design §5.2); a tile that is here, or waits for
    /// its tap, shows none.
    @MainActor @Test func aDownloadingTileShowsTheRing() throws {
        let cell = ChatGalleryTileCell(frame: CGRect(x: 0, y: 0, width: 100, height: 100))
        let pictures = ChatMediaPictures()
        func ringShows() -> Bool { cell.contentView.subviews.contains { $0 is ChatProgressRing && !$0.isHidden } }
        for (state, shows) in [(ChatMedia.State.loading, true), (.ready, false), (.remote, false), (.unavailable, false)] {
            let item = Self.item("t", Self.photo(state))
            guard let media = item.media else { continue }
            cell.show(item, media: media, pictures: pictures, hidden: false, transfer: state == .loading ? 0.4 : nil)
            #expect(ringShows() == shows, "\(state)")
        }
        // Under the viewer (its tile lent to the zoom) the ring hides with the tile.
        let loading = Self.item("t", Self.photo(.loading))
        cell.show(loading, media: try #require(loading.media), pictures: pictures, hidden: true, transfer: nil)
        #expect(!ringShows())
    }

    /// The viewer only grows at its end, in the gallery's order: a photo that became ready
    /// earlier in the order stays out (independent review 1).
    @MainActor @Test func theViewerTakesWhatComesAfterItsLast() throws {
        func viewer(_ id: String) -> MediaViewerItem {
            MediaViewerItem(media: ChatMedia(id: id, index: 0, kind: .photo, aspect: 1, file: URL(fileURLWithPath: "/tmp/\(id).jpg"), state: .ready),
                            message: UUID(), sender: "Ana", date: Date())
        }
        let order = ["a", "b", "late", "c", "d"].map(viewer)
        let given = ViewerDelivered(["a", "b", "c"])
        #expect(ChatInfoViewController.after(given, in: order).map(\.media.id) == ["d"])
        #expect(ChatInfoViewController.after(ViewerDelivered([]), in: order).count == 5)
    }

    /// A Hide Media chat's covered items are never listed, decoded or prefetched (lead's review,
    /// point 7); Show All lists them.
    @MainActor @Test func aCoveredItemIsNeitherListedNorDecoded() async throws {
        let model = MessagesFixtureModel(.hidden)
        let chat = MessagesFixtureModel.MediaConversation.ivy
        #expect(model.summary(chat)?.hidesMedia == true)
        let host = StubHost()
        let controller = ChatInfoViewController(state: ChatInfoState(model: model, conversation: chat), host: host, onFold: nil)
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
        window.rootViewController = controller
        window.makeKeyAndVisible()
        controller.view.layoutIfNeeded()
        // "Nothing happens" checks: a pause lets a read or decode that should not start show
        // itself; a slow Mac only makes them pass (docs/testing.md).
        try await Task.sleep(for: .milliseconds(300))
        controller.view.layoutIfNeeded()
        controller.collectionView.contentOffset.y = 600
        controller.view.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(300))
        #expect(controller.listedMedia == 0)
        #expect(controller.decodesStarted == 0)
        #expect(controller.coverListed, "Show All fills the tab")
        // The visit is told every item loaded, one per message, the chat's marks included.
        let loadedMessages = Set((await model.galleryPage(.media, in: chat, after: nil, includeHidden: true)).items.map(\.message))
        #expect(loadedMessages.isSubset(of: Set(host.noted.map(\.message))))
        // One message shown in the chat (a tap on its cover): only its items are listed, Show All
        // above them.
        let page = await model.galleryPage(.media, in: chat, after: nil, includeHidden: true)
        let one = try #require(page.items.first?.message)
        let itsItems = page.items.filter { $0.message == one }.count
        host.shown = [one]
        host.changed?()
        #expect(controller.listedMedia == itsItems)
        #expect(controller.coverListed, "Show All stays above for the rest")
        // Show All (the row's button): every photo and video loaded is listed; with Hide Media on
        // the row stays, for pages read later (lead, 2026-12-10).
        controller.showAllForTest()
        try await until(controller, "Show All lists them") { controller.listedMedia > itsItems }
        #expect(controller.listedMedia == page.items.count)
        #expect(controller.coverListed, "the row stays while Hide Media is on")
        // The visit covers them again (Hide Again, a Hide elsewhere): they leave at once, the
        // one shown in the chat stays.
        host.shownByShowAll = []
        host.changed?()
        #expect(controller.listedMedia == itsItems)
        window.isHidden = true
    }

    struct TimedOut: Error { let what: String }

    /// Waits until `condition` holds, checked at each change Info reports (`changesForTest`: an
    /// apply, a tab's data, a close): a wait for the event, never for time. `seconds` only guards
    /// against a hang. `each` runs at every change first (a layout, so cells come and go).
    @MainActor private func until(
        _ controller: ChatInfoViewController, _ what: String, seconds: Double = 30, each: () -> Void = {}, _ condition: () -> Bool
    ) async throws {
        each()
        if condition() { return }
        let (changes, end) = controller.changesForTest()
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { end.finish() }
        for await _ in changes {
            each()
            if condition() {
                end.finish()
                return
            }
        }
        Issue.record("timed out: \(what)")
        throw TimedOut(what: what)
    }

    /// Info over a window, its first page read, with nothing covered.
    @MainActor private func openInfo(_ model: MessagesFixtureModel, _ chat: UUID, host: StubHost) async throws -> (ChatInfoViewController, UIWindow) {
        let controller = ChatInfoViewController(state: ChatInfoState(model: model, conversation: chat), host: host, onFold: nil)
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
        window.rootViewController = controller
        window.makeKeyAndVisible()
        try await until(controller, "the first page is listed", each: { controller.view.layoutIfNeeded() }) {
            !controller.listedForTest.isEmpty && !controller.readingForTest
        }
        return (controller, window)
    }

    /// Something open over Info (the share sheet here; Quick Look and the viewer close the same
    /// way, `closeIfGone`) closes once its item is covered: a Hide from another phone, Hide Media
    /// (review code-9, independent 6).
    @MainActor @Test func whatIsOpenClosesWhenItsItemIsCovered() async throws {
        let model = MessagesFixtureModel(.hidden)
        let chat = MessagesFixtureModel.MediaConversation.ivy
        let host = StubHost()
        host.hidesMedia = false
        let (controller, window) = try await openInfo(model, chat, host: host)
        defer { window.isHidden = true }
        let item = try #require(controller.listedForTest.first { $0.media?.file != nil } ?? controller.listedForTest.first)
        controller.shareForTest(item.id)
        #expect(controller.presentedViewController is UIActivityViewController)
        host.covered = [item.message]
        host.changed?()
        try await until(controller, "the sheet closes") { controller.presentedViewController == nil }
        #expect(!controller.listedForTest.contains { $0.message == item.message })
    }

    /// A tap during a read again waits for it: an item whose message was unsent meanwhile opens
    /// nothing, and Save refuses it (review code-9: the cached list alone let it through).
    @MainActor @Test func aTapOrSaveDuringAReadAgainWaitsForIt() async throws {
        let model = MessagesFixtureModel(.hidden)
        let chat = MessagesFixtureModel.MediaConversation.ivy
        let host = StubHost()
        host.hidesMedia = false
        let (controller, window) = try await openInfo(model, chat, host: host)
        defer { window.isHidden = true }
        let item = try #require(controller.listedForTest.first { $0.media?.state == .ready && $0.media?.file != nil } ?? controller.listedForTest.first)
        #expect(await controller.saveAllowedForTest(item.id), "listed and not covered: allowed")
        model.unsend(item.message, in: chat)
        // The change reaches Info: the tab is read again.
        try await until(controller, "the change reaches Info") {
            controller.readingForTest || !controller.listedForTest.contains { $0.id == item.id }
        }
        controller.tapForTest(item.id)
        #expect(await controller.saveAllowedForTest(item.id) == false, "gone once the read landed")
        #expect(controller.presentedViewController == nil, "the tap opened nothing")
        #expect(!controller.listedForTest.contains { $0.id == item.id })
    }

    /// A link picture still being decoded for an item that is covered stops with it: none is
    /// left running for an item no longer listed (independent review 6).
    @MainActor @Test func aCoveredLinksPictureStops() async throws {
        let model = MessagesFixtureModel(.gallery)
        let chat = MessagesFixtureModel.GalleryConversation.crew
        let host = StubHost()
        host.hidesMedia = false
        let (controller, window) = try await openInfo(model, chat, host: host)
        defer { window.isHidden = true }
        controller.pickForTest(.links)
        try await until(controller, "the links are listed", each: { controller.view.layoutIfNeeded() }) {
            !controller.listedForTest.allSatisfy { $0.link == nil } && !controller.readingForTest
        }
        let links = controller.listedForTest.filter { $0.link != nil }
        #expect(!links.isEmpty)
        host.covered = Set(links.map(\.message))
        host.changed?()
        #expect(controller.linkDecodesForUnlisted == 0)
        #expect(controller.listedForTest.allSatisfy { $0.link == nil })
        // Every decode of what left stops with the same apply: none runs on for what is covered.
        #expect(controller.linkDecodes == 0, "nothing decodes for what is covered")
    }

    /// A visit: Hide Media covers what carries media and marked messages, until Show All.
    @MainActor final class StubHost: ChatGalleryHost {
        var hidesMedia = true
        var shown: Set<UUID> = []
        /// What Show All was given (the gallery's covered items at the tap).
        var shownByShowAll: Set<UUID> = []
        /// Messages covered whatever they carry (a Hide from another phone).
        var covered: Set<UUID> = []
        var changed: (@MainActor () -> Void)?
        func galleryIsCovered(_ item: ChatGalleryCoverQuery) -> Bool {
            if covered.contains(item.message) { return true }
            return !shown.contains(item.message) && !shownByShowAll.contains(item.message) && (item.isMarked || (hidesMedia && item.carriesMedia))
        }
        func galleryShowAll(_ loaded: Set<UUID>) {
            shownByShowAll.formUnion(loaded)
            changed?()
        }
        func galleryObserveVisit(_ changed: @escaping @MainActor () -> Void) { self.changed = changed }
        var noted: [ChatGalleryCoverQuery] = []
        func galleryNote(_ items: [ChatGalleryCoverQuery]) { noted = items }
        func galleryShowInChat(_ item: ChatGalleryCoverQuery) {}
        func galleryOpen(_ link: ChatGalleryLink, item: ChatGalleryCoverQuery) {}
    }
    #endif
}
