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

    @Test func theCoverFollowsTheChatsVisit() {
        #expect(ChatGalleryRules.cover(hidesMedia: true, visitShows: false) == .covered)
        #expect(ChatGalleryRules.cover(hidesMedia: true, visitShows: true) == .open(includeHidden: true))
        #expect(ChatGalleryRules.cover(hidesMedia: false, visitShows: false) == .open(includeHidden: false))
        #expect(ChatGalleryRules.cover(hidesMedia: false, visitShows: true) == .open(includeHidden: true))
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
    /// A Hide Media chat's gallery reads nothing, decodes nothing and prefetches nothing until the
    /// visit shows (lead's review, point 7).
    @MainActor @Test func aCoveredGalleryReadsAndDecodesNothing() async throws {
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
        #expect(model.galleryReads == 0)
        #expect(controller.decodesStarted == 0)
        // The visit shows: the gallery reads (waited for, bounded).
        host.shows = true
        host.changed?()
        let deadline = Date().addingTimeInterval(30)
        while model.galleryReads == 0, Date() < deadline { await Task.yield() }
        #expect(model.galleryReads > 0)
        window.isHidden = true
    }

    @MainActor final class StubHost: ChatGalleryHost {
        var shows = false
        var changed: (@MainActor () -> Void)?
        var galleryVisitShows: Bool { shows }
        func galleryShowAll(granted: @escaping @MainActor () -> Void) {
            shows = true
            granted()
        }
        func galleryObserveVisit(_ changed: @escaping @MainActor () -> Void) { self.changed = changed }
        func galleryShowInChat(_ message: UUID) {}
        func galleryOpen(_ link: ChatGalleryLink, message: UUID) {}
    }
    #endif
}
