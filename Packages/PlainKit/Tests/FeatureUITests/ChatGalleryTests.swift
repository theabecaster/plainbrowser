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
        let groupKinds = groups.map(\.0)
        #expect(groupKinds == [.pinned, .month(.init(year: 2026, month: 12)), .month(.init(year: 2026, month: 11))])
        let groupIDs = groups.map { $0.1.map(\.id) }
        #expect(groupIDs == [["b"], ["a"], ["c"]])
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
        let groupKinds = groups.map(\.0)
        #expect(groupKinds == [.month(.init(year: 2026, month: 12)), .month(.init(year: 2026, month: 11))])
        let groupIDs = groups.map { $0.1.map(\.id) }
        #expect(groupIDs == [["a", "c"], ["b"]])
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
        let mixedIDs = mixed.items.map(\.id)
        #expect(mixed.pinned.isEmpty && mixedIDs == ["shown"] && mixed.coverRow)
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
    /// The gallery and the chat agree on what is covered, in random visits (lead): both ask the
    /// one rule, `HiddenCoverRule`, the chat through `HiddenVisitState`, the gallery through its
    /// list's plan (`ChatInfoViewController.shown`, worked out off the main thread).
    @MainActor @Test(arguments: [0, 1, 2, 3] as [UInt64])
    func theGalleryAndTheChatAgreeOnWhatIsCovered(_ seed: UInt64) {
        var random = SplitMix(seed: seed &+ 0x5eed)
        var covered = 0, open = 0
        for _ in 0..<250 {
            let hidesMedia = Bool.random(using: &random)
            let messages = (0..<8).map { i -> ChatMessage in
                var m = ChatMessage(id: UUID(), sender: Self.ana, isOwn: false, text: "m\(i)", date: Date())
                m.isHidden = Bool.random(using: &random)
                if Bool.random(using: &random) { m.file = ChatFile(name: "f.pdf", mimeType: "application/pdf", byteSize: 1) }
                return m
            }
            var visit = HiddenVisit()
            if Bool.random(using: &random) { visit.confirm() }
            for _ in 0..<Int.random(in: 0...6, using: &random) {
                let id = messages.randomElement(using: &random)!.id
                switch Int.random(in: 0..<5, using: &random) {
                case 0: visit.show([id], in: messages, hidesMedia: hidesMedia)
                case 1: visit.hide(id)
                case 2: visit.unhide(id)
                case 3: visit.showElsewhere([id: (Bool.random(using: &random), Bool.random(using: &random))])
                default: visit.show(messages.filter { _ in Bool.random(using: &random) }.map(\.id), in: messages, hidesMedia: hidesMedia)
                }
            }
            let state = HiddenVisitState()
            state.record(visit, hidesMedia: hidesMedia)
            let items = messages.map { m in
                let carries = HiddenMessages.carriesMedia(m)
                let file = ChatFile(name: "f.pdf", mimeType: "application/pdf", byteSize: 1)
                return ChatGalleryItem(
                    id: "\(m.id)/a0", message: m.id, sender: Self.ana, isOwn: false, date: m.date,
                    content: carries ? .file(file) : .link(ChatGalleryLink(url: URL(string: "https://example.com")!)),
                    messageCarriesMedia: carries, isHidden: m.isHidden
                )
            }
            // The chat's marks as the list of chats has them: the model's own.
            let cover = ChatInfoViewController.Cover(
                rule: state.coverRule, marks: Set(messages.filter(\.isHidden).map(\.id)), hidesMedia: hidesMedia
            )
            let shown = ChatInfoViewController.shown(ChatInfoViewController.TabData(items: items, loaded: true), cover: cover)
            let galleryCovers = Set(items.map(\.message)).subtracting(shown.items.map(\.message))
            let chatCovers = Set(messages.filter { state.isCovered($0) }.map(\.id))
            #expect(galleryCovers == chatCovers)
            for (m, item) in zip(messages, items) {
                #expect(cover.covers(item) == state.isCovered(m))
                #expect(state.isCovered(id: m.id, isHidden: m.isHidden, carriesMedia: HiddenMessages.carriesMedia(m)) == state.isCovered(m))
            }
            covered += chatCovers.count
            open += messages.count - chatCovers.count
        }
        // The states were mixed: both answers came up.
        #expect(covered > 100 && open > 100)
    }

    /// The visit is told only the gallery's items it needs (hidden now, or known to it), and
    /// that changes nothing: in random visits, telling it every item and telling it the filtered
    /// ones leave the same visit and cover the same quotes (review code-11).
    @MainActor @Test(arguments: [0, 1, 2, 3] as [UInt64])
    func theVisitsNotesLeaveOutOnlyWhatChangesNothing(_ seed: UInt64) {
        var random = SplitMix(seed: seed &+ 0x707e)
        let ids = (0..<10).map { _ in UUID() }
        func told(_ hidesMedia: Bool) -> [(id: UUID, marked: Bool, byChat: Bool)] {
            ids.filter { _ in Bool.random(using: &random) }.map { id in
                (id, Bool.random(using: &random), hidesMedia && Bool.random(using: &random))
            }
        }
        for _ in 0..<300 {
            let hidesMedia = Bool.random(using: &random)
            var visit = HiddenVisit()
            visit.confirm()
            for _ in 0..<Int.random(in: 0...5, using: &random) {
                let id = ids.randomElement(using: &random)!
                switch Int.random(in: 0..<4, using: &random) {
                case 0: visit.hide(id)
                case 1: visit.unhide(id)
                case 2: visit.showElsewhere([id: (Bool.random(using: &random), Bool.random(using: &random))])
                default: visit.noteElsewhere(told(hidesMedia))
                }
            }
            let items = told(hidesMedia)
            let filter = ChatGalleryNoteFilter(hidesMedia: hidesMedia, known: visit.knownElsewhere)
            // What the gallery asks per item: `byChat` is Hide Media over what carries media.
            let kept = items.filter { item in
                let carries = item.byChat || (!hidesMedia && Bool.random(using: &random))
                return filter.keeps(ChatGalleryCoverQuery(message: item.id, isMarked: item.marked, carriesMedia: carries))
            }
            var all = visit, some = visit
            let coveredAll = all.noteElsewhere(items)
            let coveredSome = some.noteElsewhere(kept)
            #expect(all == some)
            #expect(coveredAll == coveredSome)
        }
    }

    /// A small seeded generator: the random states are the same on every run.
    nonisolated struct SplitMix: RandomNumberGenerator {
        var state: UInt64
        init(seed: UInt64) { state = seed }
        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
    }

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
        let afterIDs = ChatInfoViewController.after(given, in: order).map(\.media.id)
        #expect(afterIDs == ["d"])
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
        let window = makeWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
        window.rootViewController = controller
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }
        // The first page read and told to the visit: what follows checks what came of it, not a
        // pause (review code-10).
        try await until(controller, "the first page is read and noted", each: { controller.view.layoutIfNeeded() }) {
            controller.coverListed && !host.noted.isEmpty
        }
        controller.collectionView.contentOffset.y = 600
        controller.view.layoutIfNeeded()
        // "Nothing happens" check: a pause lets a decode that should not start show itself; a
        // slow Mac only makes it pass (docs/testing.md).
        try await Task.sleep(for: .milliseconds(300))
        #expect(controller.listedMedia == 0)
        #expect(controller.decodesStarted == 0)
        #expect(controller.coverListed, "Show All fills the tab")
        // The visit is told every item loaded, one per message, the chat's marks included.
        let loadedMessages = Set((await model.galleryPage(.media, in: chat, after: nil, includeHidden: true)).items.map(\.message))
        let notedMessages = Set(host.noted.map(\.message))
        #expect(loadedMessages.isSubset(of: notedMessages))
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
    }

    /// Info asks its host which items the visit needs and tells it only those: the host's own
    /// filter is reached through `any ChatGalleryHost`, not the protocol's default (review
    /// code-12, independent 9).
    @MainActor @Test func theVisitIsToldOnlyTheItemsItsFilterKeeps() async throws {
        let model = MessagesFixtureModel(.gallery)
        let chat = MessagesFixtureModel.MediaConversation.ivy
        let page = await model.galleryPage(.media, in: chat, after: nil, includeHidden: true)
        let messages = Set(page.items.map(\.message))
        try #require(messages.count > 1)
        let known = try #require(page.items.first?.message)
        let host = StubHost()
        host.hidesMedia = false
        let filter = ChatGalleryNoteFilter(hidesMedia: false, known: [known])
        host.noteFilter = filter
        let (controller, window) = try await openInfo(model, chat, host: host)
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }
        try await until(controller, "the visit is told") { !host.noted.isEmpty }
        let marks = model.summary(chat)?.hiddenMessageIDs ?? []
        // Loaded items the default would tell and the filter leaves out.
        try #require(!messages.subtracting(marks).subtracting([known]).isEmpty)
        let allKept = host.noted.allSatisfy(filter.keeps)
        #expect(allKept, "only what the filter keeps")
        let containsKnown = host.noted.contains { $0.message == known }
        #expect(containsKnown, "the known one is told")
    }

    struct TimedOut: Error { let what: String }

    /// Waits for `start`'s callback, or fails after `seconds` (a guard against a hang only).
    @MainActor private func bounded(
        _ what: String, seconds: Double = 30, _ start: (@escaping @Sendable () -> Void) -> Void
    ) async throws {
        let (answered, signal) = AsyncStream<Bool>.makeStream()
        start {
            signal.yield(true)
            signal.finish()
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds) {
            signal.yield(false)
            signal.finish()
        }
        for await came in answered {
            if came { return }
            break
        }
        Issue.record("timed out: \(what)")
        throw TimedOut(what: what)
    }

    /// Waits until `condition` holds, checked at each change Info reports (`changesForTest`: an
    /// apply, a tab's data, a close): a wait for the event, never for time. `seconds` only guards
    /// against a hang. `each` runs at every change first (a layout, so cells come and go).
    @MainActor private func until(
        _ controller: ChatInfoViewController, _ what: @autoclosure () -> String, seconds: Double = 30, each: () -> Void = {},
        _ condition: () -> Bool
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
        let message = what()
        Issue.record("timed out: \(message)")
        throw TimedOut(what: message)
    }

    /// Stand-in for `UIActivityViewController` in the package-test host (where UIKit refuses the
    /// real share sheet), presented through the same `ChatInfoOpenLease.open` call.
    final class ShareStandIn: UIViewController {
        let item: Any

        init(item: Any) {
            self.item = item
            super.init(nibName: nil, bundle: nil)
            modalPresentationStyle = .popover
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError() }
    }

    /// Stand-in for `QLPreviewController` in the package-test host (where UIKit refuses Quick
    /// Look), presented through the same `ChatInfoOpenLease.open` call.
    final class QuickLookStandIn: UIViewController {
        let url: URL

        init(url: URL) {
            self.url = url
            super.init(nibName: nil, bundle: nil)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError() }
    }

    @MainActor private func makeWindow(frame: CGRect) -> UIWindow {
        if let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first {
            let window = UIWindow(windowScene: scene)
            window.frame = frame
            return window
        }
        return UIWindow(frame: frame)
    }

    /// Info over a window, its first page read, with nothing covered. The made-up store's
    /// pictures and files are written first: written later, they change the chat mid-test (a
    /// read again, an action held), which is not what the test is about (tier1-m: the first
    /// tests of a run found no photo on disk yet).
    @MainActor private func openInfo(_ model: MessagesFixtureModel, _ chat: UUID, host: StubHost) async throws -> (ChatInfoViewController, UIWindow) {
        await model.picturesWritten()
        let controller = ChatInfoViewController(state: ChatInfoState(model: model, conversation: chat), host: host, onFold: nil)
        controller.shareSheetForTest = { ShareStandIn(item: $0) }
        controller.quickLookForTest = { QuickLookStandIn(url: $0) }
        let window = makeWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
        window.rootViewController = controller
        window.makeKeyAndVisible()
        do {
            try await until(controller, "the first page is listed", each: { controller.view.layoutIfNeeded() }) {
                !controller.listedForTest.isEmpty && !controller.readingForTest
            }
        } catch {
            window.isHidden = true
            window.rootViewController = nil
            throw error
        }
        return (controller, window)
    }

    /// Brings the Links tab's rows under Info's header on screen: the first rows (a pin, the
    /// chat's own addresses) have no picture, Trail Crew's cards below do (tier1-n: no decode
    /// began with only the first rows on screen). Waits until their pictures are being decoded:
    /// a decode starts as its row is configured.
    @MainActor private func showPicturedLinks(_ controller: ChatInfoViewController) async throws {
        let list = controller.collectionView!
        list.contentOffset.y = min(max(0, list.contentSize.height - list.bounds.height), list.contentOffset.y + list.bounds.height * 0.6)
        try await until(controller, "link pictures are being decoded", each: { controller.view.layoutIfNeeded() }) {
            controller.linkDecodes > 0
        }
    }

    enum Opened: String, CaseIterable, Sendable { case share, viewer, quickLook, saveAskingPhotos }

    /// Photos' question in a test: Save waits on it until the test answers.
    @MainActor final class PhotosQuestion {
        var answer: CheckedContinuation<Void, Never>?
        var asked: (@Sendable () -> Void)?
        func ask() async {
            await withCheckedContinuation { answer = $0; asked?() }
        }
    }

    /// Whatever is open over Info closes once its item is covered (a Hide from another phone,
    /// Hide Media): the share sheet, the viewer, Quick Look; a Save still waiting on Photos'
    /// question saves nothing (review code-9, independent 6 and 9).
    @MainActor @Test(arguments: Opened.allCases)
    func whatIsOpenClosesWhenItsItemIsCovered(_ opened: Opened) async throws {
        let model = MessagesFixtureModel(.hidden)
        let chat = MessagesFixtureModel.MediaConversation.ivy
        let host = StubHost()
        host.hidesMedia = false
        let (controller, window) = try await openInfo(model, chat, host: host)
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }
        let readyPhoto = controller.listedForTest.first { $0.media?.state == .ready && $0.media?.file != nil }
        let photo = try #require(readyPhoto)
        var item = photo
        var saved: Bool?
        let photos = PhotosQuestion()
        switch opened {
        case .share:
            controller.shareForTest(item.id)
            // The sheet is presented on a later turn: waited for as Info reports it shown.
            try await until(controller, "Share opens (\(controller.shareOutcomeForTest))") { controller.presentedViewController is ShareStandIn }
            let sheet = try #require(controller.presentedViewController as? ShareStandIn)
            #expect(sheet.item as? URL == item.media?.file)
        case .viewer:
            controller.tapForTest(item.id)
            try await until(controller, "the viewer opens") { controller.presentedViewController is MediaViewerController }
        case .quickLook:
            controller.pickForTest(.files)
            try await until(controller, "Files is listed", each: { controller.view.layoutIfNeeded() }) {
                controller.selectedTab == .files && !controller.readingForTest && controller.listedForTest.contains { $0.file != nil }
            }
            let readyFile = controller.listedForTest.first { $0.file?.state == .ready && $0.file?.file != nil }
            item = try #require(readyFile)
            controller.tapForTest(item.id)
            try await until(controller, "Quick Look opens") { controller.presentedViewController is QuickLookStandIn }
            let preview = try #require(controller.presentedViewController as? QuickLookStandIn)
            #expect(preview.url == item.file?.file)
        case .saveAskingPhotos:
            try await bounded("Photos asks") { done in
                photos.asked = done
                controller.saveForTest(item.id, photos: { await photos.ask() }) { saved = $0 }
            }
        }
        host.covered = [item.message]
        host.changed?()
        let stillListed = controller.listedForTest.contains { $0.message == item.message }
        #expect(!stillListed)
        if opened == .saveAskingPhotos {
            // Photos says yes after the cover: the gate refuses, nothing is saved.
            photos.answer?.resume()
            try await until(controller, "Save is answered") { saved != nil }
            #expect(saved == false)
        } else {
            try await until(controller, "what is open closes") { controller.presentedViewController == nil }
        }
    }

    /// A second open while one is opening is dropped, and a cover that lands while Share is
    /// still being presented hides it in the same turn, then closes it (review code-14,
    /// independent 11).
    @MainActor @Test func aCoverWhileShareOpensHidesItAtOnce() async throws {
        let model = MessagesFixtureModel(.hidden)
        let chat = MessagesFixtureModel.MediaConversation.ivy
        let host = StubHost()
        host.hidesMedia = false
        let (controller, window) = try await openInfo(model, chat, host: host)
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }
        let photos = controller.listedForTest.filter { $0.media?.state == .ready && $0.media?.file != nil }
        let first = try #require(photos.first)
        let secondPhoto = photos.first { $0.message != first.message }
        let second = try #require(secondPhoto)
        controller.shareForTest(first.id)
        #expect(controller.shareOutcomeForTest == "presented")
        controller.shareForTest(second.id)
        #expect(controller.shareOutcomeForTest == "something else is open", "one open at a time")
        host.covered = [first.message]
        host.changed?()
        let hiddenInTurn = controller.presentedViewController.map { $0.view.alpha == 0 } ?? true
        #expect(hiddenInTurn, "hidden in the turn the cover lands")
        try await until(controller, "Share closes") { controller.presentedViewController == nil }
    }

    /// One owner for what acts on or stays open over an item (lead, 2026-12-11; findings class A,
    /// ten rounds): random runs of taps, Share, Save, Pin, Quick Look, closes by hand, Undo
    /// Sends, covers and uncovers, with the model's reads held and let go at random. After every
    /// step that settles: nothing is open for an item gone or covered, and no action issued on an
    /// item already gone or covered ran (a Save saved nothing, a Pin pinned nothing).
    @MainActor @Test(arguments: [1, 2, 3, 4, 5, 6] as [UInt64])
    func nothingActsOnOrStaysOpenForAGoneItem(_ seed: UInt64) async throws {
        var random = SplitMix(seed: seed &* 0x9e37_79b9)
        let model = MessagesFixtureModel(.hidden)
        let chat = MessagesFixtureModel.MediaConversation.ivy
        let host = StubHost()
        host.hidesMedia = false
        let (controller, window) = try await openInfo(model, chat, host: host)
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }
        var unsent = Set<UUID>()
        // What each action was issued on, and the item's state then.
        let saves = SaveLog()
        var pins: [(id: String, goneThen: Bool)] = []
        func gone(_ message: UUID) -> Bool { unsent.contains(message) || host.covered.contains(message) }
        func pick() -> ChatGalleryItem? {
            let listed = controller.listedForTest.sorted { $0.id < $1.id }
            return listed.isEmpty ? nil : listed[Int.random(in: 0..<listed.count, using: &random)]
        }
        func settle(_ step: Int) async throws {
            model.holdsGalleryReads = false
            try await until(
                controller,
                "seed \(seed) step \(step) settles (reading=\(controller.readingForTest) held=\(controller.heldForTest) presenting=\(controller.leaseForTest.presenting) unansweredSaves=\(saves.entries.filter { $0.answer == nil }.count))",
                each: { controller.view.layoutIfNeeded() }
            ) {
                !controller.readingForTest && controller.heldForTest == 0 && !controller.leaseForTest.presenting
                    && saves.entries.allSatisfy { $0.answer != nil }
            }
            // Nothing open over Info that the lease does not own (an orphan skips no check).
            if let presented = controller.presentedViewController, !presented.isBeingDismissed, presented.view.alpha > 0 {
                #expect(controller.leaseForTest.isOpen && controller.leaseForTest.holds != nil, "seed \(seed) step \(step): \(type(of: presented)) open with no lease")
            }
            // Nothing open for an item gone or covered.
            if controller.leaseForTest.isOpen, let holds = controller.leaseForTest.holds {
                switch holds {
                case .item(let id):
                    let listedItem = controller.listedForTest.first { $0.id == id }
                    let item = try #require(listedItem, "seed \(seed) step \(step): open for an unlisted item")
                    #expect(!gone(item.message), "seed \(seed) step \(step): open for a gone or covered item")
                case .viewer:
                    let held = controller.viewerForTest?.messages ?? []
                    let allPresent = held.allSatisfy { !gone($0) }
                    #expect(allPresent, "seed \(seed) step \(step): the viewer holds a gone or covered photo")
                    // Its pages are the list's, as it stands (no photo gone before it opened).
                    let listedMedia = Set(controller.listedForTest.compactMap { $0.media?.id })
                    #expect(controller.viewerForTest?.mediaIDs.isSubset(of: listedMedia) ?? true, "seed \(seed) step \(step): the viewer pages to an unlisted photo")
                }
            }
            // No action issued on a gone item ran.
            for save in saves.entries where save.goneThen { #expect(save.answer == false, "seed \(seed) step \(step): saved \(save.id) after it went") }
            for pin in pins where pin.goneThen {
                #expect(model.galleryPins[chat]?.contains(pin.id) != true, "seed \(seed) step \(step): pinned \(pin.id) after it went")
            }
        }
        for step in 0..<60 {
            switch Int.random(in: 0..<12, using: &random) {
            case 0, 1:
                if let item = pick() { controller.tapForTest(item.id) }
            case 2:
                if let item = pick() { controller.shareForTest(item.id) }
            case 3:
                if let item = pick(), item.media?.file != nil {
                    let at = saves.entries.count
                    saves.entries.append((item.id, gone(item.message), nil))
                    controller.saveForTest(item.id) { saves.entries[at].answer = $0 }
                }
            case 4:
                if let item = pick(), !item.isPinned, model.galleryPins[chat]?.contains(item.id) != true {
                    pins.append((item.id, gone(item.message)))
                    controller.pinForTest(item.id, true)
                }
            case 5:
                if let item = pick(), !gone(item.message) {
                    unsent.insert(item.message)
                    model.unsend(item.message, in: chat)
                }
            case 6:
                if let item = pick() {
                    host.covered.insert(item.message)
                    host.changed?()
                    // A cover takes effect in its own turn: whatever holds it is hidden at once.
                    if case .item(let id)? = controller.leaseForTest.holds, id == item.id {
                        Issue.record("seed \(seed) step \(step): the lease still holds a covered item")
                    }
                    if let presented = controller.presentedViewController, presented.view.alpha > 0, let viewer = presented as? MediaViewerController,
                       viewer.messages.contains(item.message) {
                        Issue.record("seed \(seed) step \(step): the viewer still shows a covered photo")
                    }
                }
            case 7:
                if let message = host.covered.randomElement(using: &random) {
                    host.covered.remove(message)
                    host.changed?()
                }
            case 8:
                model.holdsGalleryReads.toggle()
            case 9:
                // Closed by hand.
                controller.presentedViewController?.dismiss(animated: false)
            case 10:
                controller.pickForTest([ChatGalleryTab.media, .files][Int.random(in: 0..<2, using: &random)])
            default:
                try await settle(step)
            }
        }
        try await settle(60)
    }

    /// A photo the visit covers before Info hears of it (the visit's change reaches Info on a
    /// later turn) has no stand-in, tile, or viewer full-size picture made: each decode path asks
    /// `mayStart` as it begins (independent review 13; review round 1, 3.3–3.4).
    @MainActor @Test func aDecodeAsksTheVisitAsItBegins() async throws {
        let model = MessagesFixtureModel(.media)
        let chat = MessagesFixtureModel.MediaConversation.photos
        let host = StubHost()
        host.hidesMedia = false
        let (controller, window) = try await openInfo(model, chat, host: host)
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }
        let openCandidate = controller.listedForTest.first {
            $0.media?.kind == .photo && $0.media?.state == .ready && $0.media?.file != nil && controller.cellForTest($0.id) != nil
        }
        let openItem = try #require(openCandidate)
        let openMedia = try #require(openItem.media)
        let coveredCandidate = controller.listedForTest
            .filter {
                $0.message != openItem.message && $0.media?.kind == .photo && $0.media?.state == .ready
                    && $0.media?.file != nil && $0.media?.thumb != nil && controller.cellForTest($0.id) == nil
            }
            .min { $0.date < $1.date }
        let coveredItem = try #require(coveredCandidate)
        let coveredMedia = try #require(coveredItem.media)
        #expect(controller.mayDecodeForTest(coveredMedia.id), "listed and shown: its picture may be made")
        let before = controller.decodesStartedForTest(coveredMedia.id)
        let attemptsBefore = controller.decodeAttemptsForTest(coveredMedia.id)
        #expect(before == .init(), "below the fold: no decode started yet")

        // Covered in the visit; Info not told yet.
        host.covered = [coveredItem.message]
        #expect(!controller.mayDecodeForTest(coveredMedia.id), "covered before Info heard: no picture")
        #expect(!controller.mayDecodeForTest("not-listed"), "never listed: no picture")
        #expect(controller.mayDecodeForTest(openMedia.id), "uncovered item may still decode")

        // Tile path: bring the covered tile on screen so `ChatMediaTile.show` asks thumb and load.
        #expect(controller.scrollToItemForTest(coveredItem.id), "covered tile scrolled on screen")
        try await until(controller, "tile thumb and picture decodes checked mayStart") {
            let attempts = controller.decodeAttemptsForTest(coveredMedia.id)
            return attempts.thumb > attemptsBefore.thumb && attempts.load > attemptsBefore.load
        }
        #expect(controller.decodesStartedForTest(coveredMedia.id) == before, "covered tile started neither stand-in nor tile picture decode")

        // Viewer path: open on an uncovered photo and page to the still-listed covered photo.
        #expect(controller.scrollToItemForTest(openItem.id))
        controller.tapForTest(openItem.id)
        try await until(controller, "the viewer opens") {
            controller.viewerForTest != nil && !controller.leaseForTest.presenting
        }
        let viewer = try #require(controller.viewerForTest)
        #expect(viewer.pageToForTest(openMedia.id), "viewer shows uncovered photo")
        #expect(controller.decodesStartedForTest(openMedia.id).viewerFull > 0, "viewer starts full decode for uncovered photo")
        #expect(viewer.pageToForTest(coveredMedia.id), "paged viewer to covered item")
        try await until(controller, "viewer full decode checked mayStart") {
            controller.decodeAttemptsForTest(coveredMedia.id).viewerFull > attemptsBefore.viewerFull
        }
        #expect(controller.decodesStartedForTest(coveredMedia.id) == before, "covered viewer page started no stand-in or full decode")
        viewer.dismiss(animated: false)
    }

    /// A remote photo covered in the visit before Info observes the change neither starts
    /// downloading nor gets marked requested when its tile scrolls on screen (review round 1, 3.2).
    @MainActor @Test func aRemotePhotoCoveredBeforeInfoHearsDoesNotDownload() async throws {
        let model = MessagesFixtureModel(.media)
        let chat = MessagesFixtureModel.MediaConversation.photos
        await model.picturesWritten()
        var messages = model.messages(in: chat)
        let foundTargetIndex = messages.indices.first { messages[$0].media.contains { $0.kind == .photo } }
        let targetIndex = try #require(foundTargetIndex)
        let foundMediaIndex = messages[targetIndex].media.firstIndex { $0.kind == .photo }
        let mediaIndex = try #require(foundMediaIndex)
        messages[targetIndex].media[mediaIndex].state = .remote
        messages[targetIndex].media[mediaIndex].file = nil
        let targetMessage = messages[targetIndex].id
        model.replaceHistory(messages, in: chat)

        let host = StubHost()
        host.hidesMedia = false
        let (controller, window) = try await openInfo(model, chat, host: host)
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }
        let remoteCandidate = controller.listedForTest.first {
            $0.message == targetMessage && $0.media?.kind == .photo && $0.media?.state == .remote
        }
        let remotePhoto = try #require(remoteCandidate)
        #expect(controller.cellForTest(remotePhoto.id) == nil, "remote photo starts below the fold")
        #expect(!model.galleryItemLoadsForTest.contains(remotePhoto.id))

        // Covered in the visit without telling Info yet; scroll the tile on screen.
        host.covered = [remotePhoto.message]
        #expect(controller.scrollToItemForTest(remotePhoto.id), "remote photo scrolled on screen")
        #expect(!model.galleryItemLoadsForTest.contains(remotePhoto.id), "covered photo must not auto-download")

        // Uncover and re-display: since it was not marked requested while covered, it downloads now.
        host.covered = []
        controller.collectionView.contentOffset.y = 0
        controller.collectionView.layoutIfNeeded()
        #expect(controller.scrollToItemForTest(remotePhoto.id), "uncovered photo scrolled back on screen")
        #expect(model.galleryItemLoadsForTest.contains(remotePhoto.id), "uncovered photo downloads once shown again")
    }

    /// The viewer's next page returns even when the page's list apply lands before the viewer
    /// registers its continuation (review round 1, 3.5).
    @MainActor @Test func theViewersNextPageArrivesWhenTheListAppliesFirst() async throws {
        let model = MessagesFixtureModel(.gallery)
        let chat = MessagesFixtureModel.GalleryConversation.crew
        let host = StubHost()
        host.hidesMedia = false
        let (controller, window) = try await openInfo(model, chat, host: host)
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }
        let firstPhotoCandidate = controller.listedForTest.first {
            $0.isPinned && $0.media?.state == .ready && $0.media?.file != nil
        }
        let firstPhoto = try #require(firstPhotoCandidate)
        controller.tapForTest(firstPhoto.id)
        try await until(controller, "the viewer opens") {
            controller.viewerForTest != nil && !controller.leaseForTest.presenting
        }
        let viewer = try #require(controller.viewerForTest)
        let loadMore = try #require(viewer.loadMore)
        let listedBefore = controller.listedForTest.count
        let appliesBefore = controller.listAppliesCountForTest
        // Hold nothing; let the page's list apply finish before the provider calls `nextListApply`.
        controller.beforeViewerWaitsForApplyForTest = { [weak controller] in
            guard let controller else { return }
            try? await self.until(controller, "the page's apply landed first") {
                controller.listAppliesCountForTest > appliesBefore && controller.listedForTest.count > listedBefore
            }
        }
        var fresh: [MediaViewerItem]?
        try await bounded("viewer's next page arrives without hanging", seconds: 5) { done in
            Task { @MainActor in
                fresh = await loadMore()
                done()
            }
        }
        let arrived = try #require(fresh)
        #expect(!arrived.isEmpty, "the new page's photos arrived")
        #expect(controller.listedForTest.count > listedBefore)
        viewer.dismiss(animated: false)
    }

    /// Saves issued in a random run, and their answers.
    @MainActor final class SaveLog {
        var entries: [(id: String, goneThen: Bool, answer: Bool?)] = []
    }

    enum GateAction: String, CaseIterable, Sendable { case tap, save, share, pin }
    enum ReadPhase: String, CaseIterable, Sendable { case settled, changeNotTakenIn, readUnderWay }

    /// Every action on an item goes through Info's one gate (lead, review code-10): a tap, Save's
    /// permission, Share and Pin, at each phase of a read. Settled, it runs at once. While a
    /// change the model published is not taken in yet, or a read again is under way, it is held,
    /// then runs once the read lands, on the item as it is then: an item whose message was
    /// unsent meanwhile is refused and nothing of the action happens.
    @MainActor @Test(arguments: GateAction.allCases, ReadPhase.allCases)
    func anActionWaitsForTheReadAndRunsOnlyOnWhatIsStillThere(_ action: GateAction, _ phase: ReadPhase) async throws {
        for itemGoes in [false, true] {
            let model = MessagesFixtureModel(.hidden)
            let chat = MessagesFixtureModel.MediaConversation.ivy
            let host = StubHost()
            host.hidesMedia = false
            let (controller, window) = try await openInfo(model, chat, host: host)
            defer {
                window.isHidden = true
                window.rootViewController = nil
            }
            let media = controller.listedForTest.filter { $0.media != nil }
            // Save needs the photo here (its file), as the menu offers it only then.
            let readyMedia = media.first { $0.media?.state == .ready && $0.media?.file != nil }
            let item = try #require(readyMedia)
            let otherItem = controller.listedForTest.first { $0.message != item.message }
            let other = try #require(otherItem)
            let what = "\(action) \(phase) \(itemGoes ? "gone" : "kept")"
            // The change: the item's message unsent, or another item pinned (the item stays).
            let change = {
                if itemGoes { model.unsend(item.message, in: chat) } else { model.setGalleryPinned(true, item: other, in: chat) }
            }
            switch phase {
            case .settled:
                change()
                try await until(controller, "the change is read") { !controller.readingForTest }
                let itemListed = controller.listedForTest.contains { $0.id == item.id }
                #expect(itemListed != itemGoes, "\(what): the list has the change")
            case .changeNotTakenIn:
                change()
                #expect(controller.changeUnreadForTest, "\(what): Info has not taken the change in yet")
            case .readUnderWay:
                model.holdsGalleryReads = true
                change()
                try await until(controller, "the read again starts") { controller.refreshingForTest }
                #expect(!controller.changeUnreadForTest && controller.readingForTest, "\(what): a read again is under way")
            }
            let traced = controller.gateTraceForTest.count
            var saved: Bool?
            switch action {
            case .tap: controller.tapForTest(item.id)
            case .save: controller.saveForTest(item.id) { saved = $0 }
            case .share: controller.shareForTest(item.id)
            case .pin: controller.pinForTest(item.id, true)
            }
            if phase != .settled {
                #expect(controller.heldForTest == 1, "\(what): held at the gate")
                #expect(controller.gateTraceForTest.count == traced && saved == nil, "\(what): nothing ran yet")
                model.holdsGalleryReads = false
                try await until(controller, "the read lands and the gate lets go") {
                    controller.heldForTest == 0 && controller.gateTraceForTest.count > traced
                }
            }
            // Save then asks its permission through `gated`: its answer comes on a later turn.
            if action == .save { try await until(controller, "\(what): Save answered") { saved != nil } }
            let trace = try #require(controller.gateTraceForTest.last)
            #expect(trace.id == item.id && trace.ran == !itemGoes, "\(what): \(trace.ran ? "ran" : "refused")")
            // What the action does, only when it ran.
            switch action {
            case .tap:
                #expect((controller.presentedViewController != nil || controller.openWhenHereForTest == item.id) == !itemGoes, "\(what)")
            case .save:
                #expect(saved == !itemGoes, "\(what)")
            case .share:
                if !itemGoes {
                    try await until(controller, "\(what): Share opens (\(controller.shareOutcomeForTest))") { controller.presentedViewController is ShareStandIn }
                    #expect((controller.presentedViewController as? ShareStandIn)?.item as? URL == item.media?.file, "\(what)")
                } else {
                    #expect(controller.presentedViewController == nil, "\(what)")
                }
            case .pin:
                #expect((model.galleryPins[chat]?.contains(item.id) ?? false) == !itemGoes, "\(what)")
            }
            controller.presentedViewController?.dismiss(animated: false)
        }
    }

    /// Share's sheet is anchored to the item's cell where it is when the sheet opens, brought on
    /// screen when it is listed but scrolled away (an iPad's sheet needs its place; independent
    /// review 7).
    @MainActor @Test func shareAnchorsToTheItemsCellAsItIsNow() async throws {
        let model = MessagesFixtureModel(.gallery)
        let chat = MessagesFixtureModel.GalleryConversation.crew
        let host = StubHost()
        host.hidesMedia = false
        let (controller, window) = try await openInfo(model, chat, host: host)
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }
        // The Links tab (an address is always here to share), one listed but not on screen.
        controller.pickForTest(.links)
        try await until(controller, "the Links tab is listed", each: { controller.view.layoutIfNeeded() }) {
            controller.selectedTab == .links && !controller.readingForTest && controller.listedForTest.count > 20
                && controller.listedForTest.allSatisfy { $0.link != nil }
        }
        let offscreenItem = controller.listedForTest.first { controller.cellForTest($0.id) == nil }
        let away = try #require(offscreenItem)
        controller.shareForTest(away.id)
        try await until(controller, "Share opens (\(controller.shareOutcomeForTest))") { controller.presentedViewController is ShareStandIn }
        let sheet = try #require(controller.presentedViewController as? ShareStandIn)
        let cell = try #require(controller.cellForTest(away.id), "brought on screen")
        let popover = try #require(sheet.popoverPresentationController)
        #expect(popover.sourceView === cell)
        let expectedURL = away.link.map { LinkTracking.cleaned($0.url, for: .sharing) }
        #expect(sheet.item as? URL == expectedURL)
        sheet.dismiss(animated: false)
    }

    /// A link's tap hands the chat a check that the item is still there, asked once Info has
    /// closed: an edit that takes the address out meanwhile opens nothing (independent review 9).
    @MainActor @Test func aLinkEditedOutWhileInfoClosesDoesNotOpen() async throws {
        let model = MessagesFixtureModel(.gallery)
        let chat = MessagesFixtureModel.GalleryConversation.crew
        let host = StubHost()
        host.hidesMedia = false
        let (controller, window) = try await openInfo(model, chat, host: host)
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }
        controller.pickForTest(.links)
        let address = "https://alltrails.com/trail/tam"
        try await until(controller, "the chat's own link is listed", each: { controller.view.layoutIfNeeded() }) {
            controller.selectedTab == .links && !controller.readingForTest
                && controller.listedForTest.contains { $0.link?.url.absoluteString == address }
        }
        let matchingItem = controller.listedForTest.first { $0.link?.url.absoluteString == address }
        let item = try #require(matchingItem)
        controller.tapForTest(item.id)
        let opened = try #require(host.opened, "the tap hands the link to the chat")
        #expect(opened.link.url.absoluteString == address)
        #expect(await opened.stillThere(), "there as Info closes")
        #expect(await model.edit(item.message, text: "Bringing the map", mentions: [], in: chat))
        #expect(await !opened.stillThere(), "edited out: nothing opens")
    }

    /// An edit that takes the address out while the link's check is reading opens nothing: the
    /// check reads again when the model changed under it, as the gate does (independent review
    /// 10).
    @MainActor @Test func aLinkEditedOutDuringItsCheckDoesNotOpen() async throws {
        let model = MessagesFixtureModel(.gallery)
        let chat = MessagesFixtureModel.GalleryConversation.crew
        let host = StubHost()
        host.hidesMedia = false
        let (controller, window) = try await openInfo(model, chat, host: host)
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }
        controller.pickForTest(.links)
        let address = "https://alltrails.com/trail/tam"
        try await until(controller, "the chat's own link is listed", each: { controller.view.layoutIfNeeded() }) {
            controller.selectedTab == .links && !controller.readingForTest
                && controller.listedForTest.contains { $0.link?.url.absoluteString == address }
        }
        let matchingItem = controller.listedForTest.first { $0.link?.url.absoluteString == address }
        let item = try #require(matchingItem)
        controller.tapForTest(item.id)
        let opened = try #require(host.opened, "the tap hands the link to the chat")
        // The check's first read finds the address, then its answer is held; the edit lands
        // while it waits, so that answer is stale.
        model.holdsGalleryReads = true
        let reads = model.galleryItemReads
        var checking: Task<Bool, Never>?
        try await bounded("the check's read is under way") { done in
            model.itemReadHeld = done
            checking = Task { @MainActor in await opened.stillThere() }
        }
        model.itemReadHeld = nil
        #expect(await model.edit(item.message, text: "Bringing the map", mentions: [], in: chat))
        model.holdsGalleryReads = false
        let check = try #require(checking)
        try await bounded("the check answers") { done in
            Task { @MainActor in
                _ = await check.value
                done()
            }
        }
        #expect(await check.value == false, "edited out during the check: nothing opens")
        #expect(model.galleryItemReads == reads + 2, "the stale answer was read again")
    }

    /// Captures a link or card's late opener synchronously at `tapped(_:)`, before `gate(id)`
    /// finishes its read, and routes the open after Info closes through that opener rather than
    /// the plain `onOpenLink` / `onOpenPost` callbacks (side-pane intent gate).
    @MainActor final class OpenerLog {
        var takenCount = 0
        var plainLinks: [URL] = []
        var plainPosts: [MessagesPost] = []
        var lateLinks: [URL] = []
        var latePosts: [MessagesPost] = []
        var onLateLink: (@MainActor () -> Void)?
        var onLatePost: (@MainActor () -> Void)?
    }

    @MainActor @Test func linkTapTakesOpenerBeforeGateReadAndOpensThroughIt() async throws {
        let model = MessagesFixtureModel(.gallery)
        let chat = MessagesFixtureModel.GalleryConversation.crew
        let address = "https://alltrails.com/trail/tam"
        let cardMessage = MessagesFixtureModel.id(3204)
        let host = StubHost()
        host.hidesMedia = false
        let (controller, window) = try await openInfo(model, chat, host: host)
        defer {
            model.holdsGalleryReads = false
            window.isHidden = true
            window.rootViewController = nil
        }
        controller.pickForTest(.links)
        try await until(controller, "the chat's link and card are listed", each: { controller.view.layoutIfNeeded() }) {
            controller.selectedTab == .links && !controller.readingForTest
                && controller.listedForTest.contains { $0.link?.url.absoluteString == address }
                && controller.listedForTest.contains { $0.message == cardMessage && $0.link?.isCard == true }
        }
        let foundLinkItem = controller.listedForTest.first { $0.link?.url.absoluteString == address }
        let linkItem = try #require(foundLinkItem)
        let foundCardItem = controller.listedForTest.first { $0.message == cardMessage && $0.link?.isCard == true }
        let cardItem = try #require(foundCardItem)
        let foundOther = controller.listedForTest.first { $0.id != linkItem.id && $0.id != cardItem.id && !$0.isPinned }
        let other = try #require(foundOther)

        // Hold gallery reads and publish a change so `gate(id)` must await a store read.
        model.holdsGalleryReads = true
        model.setGalleryPinned(true, item: other, in: chat)
        #expect(host.openerTakenCount == 0)

        controller.tapForTest(linkItem.id)
        // Taken synchronously during `tapped(_:)`, before the held gate read completes.
        #expect(host.openerTakenCount == 1, "opener is captured at the tap, before the gate read finishes")
        #expect(controller.heldForTest == 1, "tap is held at the gate while the read waits")
        #expect(host.opened == nil, "galleryOpen waits until the gate read completes")

        model.holdsGalleryReads = false
        try await until(controller, "the tap opens the link") { host.opened != nil }
        #expect(host.openerTakenCount == 1, "no second opener is captured after the gate read")
        let openedLink = try #require(host.opened)
        #expect(openedLink.link.url.absoluteString == address)
        openedLink.opener.openLink(openedLink.link.url)
        let openedURLs = host.openedViaOpenerLinks.map(\.absoluteString)
        #expect(openedURLs == [address])

        // Same synchronous pre-gate capture for a post card tap.
        host.opened = nil
        try await until(controller, "the pin refresh settles") { !controller.readingForTest }
        model.holdsGalleryReads = true
        model.setGalleryPinned(false, item: other, in: chat)
        controller.tapForTest(cardItem.id)
        #expect(host.openerTakenCount == 2, "card tap captures its opener before the gate read finishes")
        #expect(host.opened == nil)
        model.holdsGalleryReads = false
        try await until(controller, "the tap opens the card") { host.opened != nil }
        #expect(host.openerTakenCount == 2)
        #expect(host.opened?.link.isCard == true)
        window.isHidden = true
        window.rootViewController = nil

        // End-to-end through `MessagesViewController` + `ChatGalleryBridge` + `ConversationViewController`:
        // the link and post opens after Info closes go through `takeLateOpener`, never `onOpenLink`/`onOpenPost`.
        let model2 = MessagesFixtureModel(.gallery)
        defer { model2.holdsGalleryReads = false }
        await model2.picturesWritten()
        let log = OpenerLog()
        let messages = MessagesViewController(model: model2, style: .pane)
        messages.onOpenLink = { log.plainLinks.append($0) }
        messages.onOpenPost = { log.plainPosts.append($0) }
        messages.takeLateOpener = {
            log.takenCount += 1
            return MessagesLateOpener(
                openLink: { url in
                    log.lateLinks.append(url)
                    log.onLateLink?()
                },
                openPost: { post in
                    log.latePosts.append(post)
                    log.onLatePost?()
                }
            )
        }
        let messagesWindow = makeWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
        messagesWindow.rootViewController = messages
        messagesWindow.makeKeyAndVisible()
        defer {
            messagesWindow.isHidden = true
            messagesWindow.rootViewController = nil
        }

        let conversation = ConversationViewController(conversation: chat, model: model2, host: messages)
        conversation.loadViewIfNeeded()
        conversation.view.frame = messagesWindow.bounds
        conversation.view.layoutIfNeeded()
        let bridge = ChatGalleryBridge(messages: messages, conversation: conversation)

        let linkInfo = ChatInfoViewController(state: ChatInfoState(model: model2, conversation: chat), host: bridge, onFold: nil)
        messages.present(linkInfo, animated: false)
        linkInfo.pickForTest(.links)
        try await until(linkInfo, "link is listed in presented Info", each: { linkInfo.view.layoutIfNeeded() }) {
            linkInfo.selectedTab == .links && !linkInfo.readingForTest
                && linkInfo.listedForTest.contains { $0.link?.url.absoluteString == address }
        }
        let foundLinkItem2 = linkInfo.listedForTest.first { $0.link?.url.absoluteString == address }
        let linkItem2 = try #require(foundLinkItem2)
        let foundOther2 = linkInfo.listedForTest.first { $0.id != linkItem2.id && $0.message != cardMessage && !$0.isPinned }
        let other2 = try #require(foundOther2)
        model2.holdsGalleryReads = true
        model2.setGalleryPinned(true, item: other2, in: chat)
        linkInfo.tapForTest(linkItem2.id)
        #expect(log.takenCount == 1, "MessagesViewController.takeLateOpener is called during tap before gate read completes")
        #expect(log.lateLinks.isEmpty && log.plainLinks.isEmpty)
        try await bounded("gallery link opens through late opener after Info closes") { done in
            log.onLateLink = { done() }
            model2.holdsGalleryReads = false
        }
        log.onLateLink = nil
        #expect(log.takenCount == 1)
        let lateLinkURLs = log.lateLinks.map(\.absoluteString)
        #expect(lateLinkURLs == [address])
        #expect(log.plainLinks.isEmpty, "link open must go through the captured opener, not plain onOpenLink")

        let cardInfo = ChatInfoViewController(state: ChatInfoState(model: model2, conversation: chat), host: bridge, onFold: nil)
        messages.present(cardInfo, animated: false)
        cardInfo.pickForTest(.links)
        try await until(cardInfo, "card is listed in presented Info", each: { cardInfo.view.layoutIfNeeded() }) {
            cardInfo.selectedTab == .links && !cardInfo.readingForTest
                && cardInfo.listedForTest.contains { $0.message == cardMessage && $0.link?.isCard == true }
        }
        let foundCardItem2 = cardInfo.listedForTest.first { $0.message == cardMessage && $0.link?.isCard == true }
        let cardItem2 = try #require(foundCardItem2)
        model2.holdsGalleryReads = true
        model2.setGalleryPinned(false, item: other2, in: chat)
        cardInfo.tapForTest(cardItem2.id)
        #expect(log.takenCount == 2, "card tap calls takeLateOpener during tap before gate read completes")
        #expect(log.latePosts.isEmpty && log.plainPosts.isEmpty)
        try await bounded("gallery post opens through late opener after Info closes") { done in
            log.onLatePost = { done() }
            model2.holdsGalleryReads = false
        }
        log.onLatePost = nil
        #expect(log.takenCount == 2)
        let latePostURLs = log.latePosts.map(\.card.url)
        #expect(latePostURLs == [MessagesFixtureModel.cards[1].url])
        #expect(log.plainPosts.isEmpty, "post open must go through the captured opener, not plain onOpenPost")
    }

    /// Share open for one address closes when an edit takes that address out, though its message
    /// stays listed with another (independent review 10: what is open follows its item, not its
    /// message).
    @MainActor @Test func shareClosesWhenItsAddressIsEditedOut() async throws {
        let model = MessagesFixtureModel(.gallery)
        let chat = MessagesFixtureModel.GalleryConversation.crew
        let host = StubHost()
        host.hidesMedia = false
        let (controller, window) = try await openInfo(model, chat, host: host)
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }
        let first = "https://alltrails.com/trail/tam", second = "https://example.org/route"
        controller.pickForTest(.links)
        try await until(controller, "the chat's own link is listed", each: { controller.view.layoutIfNeeded() }) {
            controller.selectedTab == .links && !controller.readingForTest
                && controller.listedForTest.contains { $0.link?.url.absoluteString == first }
        }
        let foundMessage = controller.listedForTest.first { $0.link?.url.absoluteString == first }?.message
        let message = try #require(foundMessage)
        #expect(await model.edit(message, text: "Map \(first) and \(second)", mentions: [], in: chat))
        try await until(controller, "both addresses are listed", each: { controller.view.layoutIfNeeded() }) {
            !controller.readingForTest && controller.listedForTest.filter { $0.message == message && $0.link != nil }.count == 2
        }
        let sharedItem = controller.listedForTest.first { $0.link?.url.absoluteString == first }
        let shared = try #require(sharedItem)
        controller.shareForTest(shared.id)
        try await until(controller, "Share opens (\(controller.shareOutcomeForTest))") { controller.presentedViewController is ShareStandIn }
        #expect((controller.presentedViewController as? ShareStandIn)?.item as? URL == URL(string: first))
        #expect(await model.edit(message, text: "Map \(second)", mentions: [], in: chat))
        try await until(controller, "Share closes with its address") { controller.presentedViewController == nil }
        let hasSecondAddress = controller.listedForTest.contains { $0.message == message && $0.link?.url.absoluteString == second }
        #expect(hasSecondAddress, "the message stays, with its other address")
        let stillHasShared = controller.listedForTest.contains { $0.id == shared.id }
        #expect(!stillHasShared)
    }

    /// A tile scrolled away before its stand-in was decoded (the decode cancelled) asks for it
    /// again when it comes back, never staying blank (review indep-8).
    @MainActor @Test func aTileBackOnScreenGetsItsStandIn() async throws {
        let pictures = ChatMediaPictures(maxPixels: 120, limit: 2, cacheBytes: 1_000_000, decodeSignpost: "messages.gallery.decode")
        var media = ChatMedia(id: UUID().uuidString, index: 0, kind: .photo, aspect: 1, file: nil, state: .remote)
        media.thumb = try #require(FixturePictures.jpeg(index: 0, aspect: 1, width: 24))
        let tile = ChatMediaTile(frame: CGRect(x: 0, y: 0, width: 100, height: 100))
        tile.show(media, pictures: pictures, radius: 0)
        // Scrolled away before the stand-in came: its decode is cancelled.
        pictures.cancel(media)
        // Back on screen: the same item.
        tile.show(media, pictures: pictures, radius: 0)
        // One decode per stand-in: this ask waits on the tile's, and answers after it.
        try await bounded("the stand-in's decode answers") { done in pictures.thumb(media) { _ in done() } }
        #expect(tile.imageView.image != nil, "the tile shows its stand-in")
    }

    /// The viewer's Save asks the gallery's gate, as the menu's Save does: held while the photo
    /// is read, then let through, or refused once its message is gone (review code-11).
    @MainActor @Test(arguments: [false, true])
    func theViewersSaveAsksTheGalleryGate(_ itemGoes: Bool) async throws {
        let model = MessagesFixtureModel(.hidden)
        let chat = MessagesFixtureModel.MediaConversation.ivy
        let host = StubHost()
        host.hidesMedia = false
        let (controller, window) = try await openInfo(model, chat, host: host)
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }
        let readyItem = controller.listedForTest.first { $0.media?.state == .ready && $0.media?.file != nil }
        let item = try #require(readyItem)
        let otherItem = controller.listedForTest.first { $0.message != item.message }
        let other = try #require(otherItem)
        controller.tapForTest(item.id)
        try await until(controller, "the viewer opens") {
            controller.presentedViewController is MediaViewerController && !controller.leaseForTest.presenting
        }
        let viewer = try #require(controller.presentedViewController as? MediaViewerController)
        try #require(viewer.view.window != nil, "the viewer is on screen")
        model.holdsGalleryReads = true
        if itemGoes { model.unsend(item.message, in: chat) } else { model.setGalleryPinned(true, item: other, in: chat) }
        #expect(controller.changeUnreadForTest)
        var answer: Bool?
        let asking = Task { @MainActor in answer = await viewer.saveAllowedForTest() }
        try await until(controller, "Save's permission is held at the gate") { controller.heldForTest == 1 }
        #expect(answer == nil)
        model.holdsGalleryReads = false
        try await bounded("Save's permission is answered") { done in
            Task { @MainActor in
                await asking.value
                done()
            }
        }
        #expect(answer == !itemGoes)
        controller.presentedViewController?.dismiss(animated: false)
    }

    /// The chat going while Info shows it (deleted here or on another phone) ends everything at
    /// once (lead, independent review 7): what is open over Info closes, every link picture
    /// decode stops, an action held at the gate is refused, the list empties, and nothing more
    /// is read or told to the visit.
    @MainActor @Test func aChatThatGoesEndsEverythingInInfo() async throws {
        let model = MessagesFixtureModel(.gallery)
        let chat = MessagesFixtureModel.GalleryConversation.crew
        let host = StubHost()
        host.hidesMedia = false
        let (controller, window) = try await openInfo(model, chat, host: host)
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }
        controller.holdsLinkDecodesForTest = true
        controller.pickForTest(.links)
        try await until(controller, "the links are listed", each: { controller.view.layoutIfNeeded() }) {
            controller.listedForTest.contains { $0.link != nil } && !controller.readingForTest
        }
        try await showPicturedLinks(controller)
        // Not one of Trail Crew's pins: the held Pin must be what would pin it.
        let visibleLink = controller.listedForTest.first { $0.link != nil && !$0.isPinned && controller.cellForTest($0.id) != nil }
        let link = try #require(visibleLink)
        try #require(model.galleryPins[chat]?.contains(link.id) != true)
        controller.shareForTest(link.id)
        try await until(controller, "Share opens (\(controller.shareOutcomeForTest))") { controller.presentedViewController is ShareStandIn }
        // A read again held, and an action waiting at the gate for it.
        model.holdsGalleryReads = true
        let otherLink = controller.listedForTest.first { $0.id != link.id }
        let other = try #require(otherLink)
        model.setGalleryPinned(true, item: other, in: chat)
        let gateReads = controller.gateReadsEndedForTest
        try await bounded("the held Pin's item read is under way") { done in
            model.itemReadHeld = done
            controller.pinForTest(link.id, true)
        }
        model.itemReadHeld = nil
        #expect(controller.heldForTest == 1)
        let itemReads = model.galleryItemReads
        let noted = host.noted.count

        model.delete(chat)
        try await until(controller, "Info ends everything") {
            controller.closedForTest && controller.presentedViewController == nil && controller.heldForTest == 0
        }
        #expect(controller.linkDecodes == 0, "no decode left")
        #expect(controller.listedForTest.isEmpty, "the list is empty")
        #expect(controller.pageReadsForTest == 0, "no page on its way")
        let pinRefused = controller.gateTraceForTest.last.map { $0.id == link.id && !$0.ran } == true
        #expect(pinRefused, "the held Pin is refused")
        #expect(model.galleryPins[chat]?.contains(link.id) != true)
        #expect(host.noted.isEmpty && noted > 0, "the visit is told the gallery holds nothing")
        // The held decodes and reads let go find nothing to keep.
        let started = controller.linkDecodesStartedForTest
        controller.holdsLinkDecodesForTest = false
        model.holdsGalleryReads = false
        try await until(controller, "every decode came to its end") { controller.linkDecodesEndedForTest == started }
        #expect(!controller.hasLinkPictureForTest(link))
        #expect(controller.listedForTest.isEmpty, "a read that lands after is dropped")
        // The refused Pin's read, let go into a changed model, reads nothing more (review code-13).
        try await until(controller, "the held Pin's read ends") { controller.gateReadsEndedForTest > gateReads }
        #expect(model.galleryItemReads == itemReads, "no read after the chat went")
    }

    /// Every item of every tab is reachable: scrolling to the end reads page after page until
    /// the tab's last, and the list then holds each item once, pins included (independent
    /// review 7).
    @MainActor @Test(arguments: [ChatGalleryTab.media, .links, .files])
    func everyItemIsReachableAcrossPages(_ tab: ChatGalleryTab) async throws {
        let model = MessagesFixtureModel(.gallery)
        let chat = MessagesFixtureModel.GalleryConversation.crew
        let host = StubHost()
        host.hidesMedia = false
        let (controller, window) = try await openInfo(model, chat, host: host)
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }
        if tab != .media { controller.pickForTest(tab) }
        try await until(controller, "the tab's first page", each: { controller.view.layoutIfNeeded() }) {
            controller.selectedTab == tab && !controller.listedForTest.isEmpty && !controller.readingForTest
                && controller.listedForTest.allSatisfy { item in
                    switch (tab, item.content) {
                    case (.media, .media), (.links, .link), (.files, .file): true
                    default: false
                    }
                }
        }
        // Every item the model has for the tab, page by page.
        var expected = Set((await model.galleryPinned(tab, in: chat, includeHidden: true)).map(\.id))
        var cursor: ChatGalleryCursor?
        repeat {
            let page = await model.galleryPage(tab, in: chat, after: cursor, includeHidden: true)
            expected.formUnion(page.items.map(\.id))
            cursor = page.next
        } while cursor != nil
        #expect(expected.count > MessagesFixtureModel.galleryPageSize, "more than one page")
        var pages = 0
        while !controller.tabAtEndForTest {
            let before = controller.listedForTest.count
            let list = controller.collectionView!
            list.contentOffset.y = max(0, list.contentSize.height - list.bounds.height)
            try await until(controller, "the next page joins", each: { controller.view.layoutIfNeeded() }) {
                controller.listedForTest.count > before || controller.tabAtEndForTest
            }
            pages += 1
            try #require(pages <= expected.count / MessagesFixtureModel.galleryPageSize + 2, "no more pages than the tab has")
        }
        let listed = controller.listedForTest.map(\.id)
        #expect(listed.count == Set(listed).count, "each item once")
        #expect(Set(listed) == expected, "every item listed")
    }

    /// A tap during a read again never feels slow, and no landing or pin move holds a scroll frame
    /// (lead): with 2,400+ of Trail Crew's photos and videos loaded, pins and unpins go through
    /// `pinForTest` (the menu's path, driving `pinMotion` and `movePinned` through animation
    /// application and layout), covering a page that brings an older month, a last unpin, a first
    /// pin (pinned section empty before), a held media tap that opens the viewer during a landing,
    /// an unsend that empties a month, and random pin, unpin and download rounds. Through every
    /// round no pass over the whole list runs on the main thread, and the worst hold and worst
    /// landing main-thread CPU (pin moves included) stay under 8.3 ms.
    @MainActor @Test(arguments: [7, 8] as [UInt64])
    func aHeldTapAndAReadAgainStayUnderAFrameOnTheLargeGallery(_ seed: UInt64) async throws {
        var random = SplitMix(seed: seed &* 0x2545_f491)
        let model = MessagesFixtureModel(.gallery)
        let chat = MessagesFixtureModel.GalleryConversation.crew
        let host = StubHost()
        host.hidesMedia = false
        await model.picturesWritten()
        // One own photo in its own month (January 2027, newer than Trail Crew's 18 months):
        // already loaded before the rounds so unsending it empties an existing month section.
        let soloFile = try #require(model.galleryPhotoFiles.first)
        let soloDate = try #require(Calendar.current.date(from: DateComponents(year: 2027, month: 1, day: 15, hour: 12)))
        let soloMessageID = UUID()
        let soloMedia = ChatMedia(id: "\(soloMessageID.uuidString)/0", index: 0, kind: .photo, aspect: 1, file: soloFile, state: .ready)
        var history = model.messages(in: chat)
        var soloMessage = ChatMessage(
            id: soloMessageID, sender: model.me, isOwn: true, text: "", date: soloDate, canUnsend: true
        )
        soloMessage.media = [soloMedia]
        history.append(soloMessage)
        model.replaceHistory(history, in: chat)

        let (controller, window) = try await openInfo(model, chat, host: host)
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }
        controller.measuresLayoutForTest = true

        // Load most pages (~2,040+ items), leaving the tail pages so the first measured round
        // brings a brand-new older month onto an already-large gallery.
        var pages = 0
        while controller.listedForTest.count < 2_040 && !controller.tabAtEndForTest {
            let before = controller.listedForTest.count
            let list = controller.collectionView!
            list.contentOffset.y = max(0, list.contentSize.height - list.bounds.height)
            try await until(controller, "the next page joins", each: { controller.view.layoutIfNeeded() }) {
                controller.listedForTest.count > before || controller.tabAtEndForTest
            }
            pages += 1
            try #require(pages <= 40, "no more pages than the tab has")
        }
        try #require(!controller.tabAtEndForTest, "at least one older-month page remains")
        controller.collectionView.contentOffset.y = 0
        controller.view.layoutIfNeeded()
        try await until(controller, "setup settles before measured rounds", each: { controller.view.layoutIfNeeded() }) {
            !controller.readingForTest && controller.pageReadsForTest == 0
                && !controller.listedForTest.contains { $0.media?.state == .loading }
        }

        let passesStart = controller.wholeListPassesForTest
        let appliesStart = controller.readAgainAppliesForTest.count
        let holdsStart = controller.holdsForTest.count
        let listAppliesStart = controller.listAppliesForTest.count

        // Structural round 1: a page that brings an older month onto the large gallery.
        let monthsBefore = Set(controller.listedForTest.map { ChatGalleryRules.month(of: $0.date) })
        while !controller.tabAtEndForTest {
            let before = controller.listedForTest.count
            let list = controller.collectionView!
            list.contentOffset.y = max(0, list.contentSize.height - list.bounds.height)
            try await until(controller, "older-month page joins", each: { controller.view.layoutIfNeeded() }) {
                controller.listedForTest.count > before || controller.tabAtEndForTest
            }
            pages += 1
            try #require(pages <= 40, "no more pages than the tab has")
        }
        try await until(controller, "older-month page settles", each: { controller.view.layoutIfNeeded() }) {
            !controller.readingForTest && controller.pageReadsForTest == 0
                && !controller.listedForTest.contains { $0.media?.state == .loading }
        }
        let monthsAfter = Set(controller.listedForTest.map { ChatGalleryRules.month(of: $0.date) })
        #expect(monthsAfter.count > monthsBefore.count, "page brought at least one older month")
        #expect(controller.wholeListPassesForTest == passesStart, "older-month page: no whole-list pass on main")

        // Scroll back to the top so pinned items and top tiles are on screen during pin moves,
        // exercising `stepFadeOut` and `Motion.contentSpring` as well as off-screen moves.
        controller.collectionView.contentOffset.y = 0
        controller.view.layoutIfNeeded()
        try await until(controller, "top tiles settle", each: { controller.view.layoutIfNeeded() }) {
            !controller.readingForTest && !controller.listedForTest.contains { $0.media?.state == .loading }
        }

        let listed = controller.listedForTest
        try #require(listed.count >= 2_400, "the whole gallery listed")
        // Save's targets: photos and videos here to save (review code-12).
        let saveable = listed.filter {
            $0.message != soloMessageID && $0.media?.state == .ready && $0.media?.file != nil
        }.sorted { $0.id < $1.id }
        var remote = listed.filter {
            $0.message != soloMessageID && $0.media?.state == .remote
        }.sorted { $0.id < $1.id }
        let pinnable = listed.filter {
            $0.message != soloMessageID && !$0.isPinned && $0.media?.state != .unavailable
        }.sorted { $0.id < $1.id }
        try #require(saveable.count >= 12 && pinnable.count >= 12)

        // Structural round 2: unpin every pinned item through `pinForTest`, ending with the last unpin.
        let initialPins = listed.filter(\.isPinned).sorted { $0.id < $1.id }
        try #require(!initialPins.isEmpty)
        for item in initialPins {
            let movesBefore = controller.pinMovesAppliedForTest
            let passes = controller.wholeListPassesForTest
            controller.pinForTest(item.id, false)
            #expect(controller.readingForTest, "unpin \(item.id): read is due")
            try await until(controller, "unpin \(item.id) move applies", each: { controller.view.layoutIfNeeded() }) {
                !controller.readingForTest && controller.pinMovesAppliedForTest > movesBefore
            }
            #expect(controller.wholeListPassesForTest == passes, "unpin \(item.id): no whole-list pass on main")
        }
        let hasNoPinned = !controller.listedForTest.contains(where: \.isPinned)
        #expect(hasNoPinned, "pinned section is empty after last unpin")

        // Structural round 3: first pin (pinned section empty before) through `pinForTest`, with a held Save.
        let firstPin = pinnable.first { controller.cellForTest($0.id) != nil } ?? pinnable[0]
        var pinnedHere = [ChatGalleryItem]()
        do {
            let movesBefore = controller.pinMovesAppliedForTest
            let passes = controller.wholeListPassesForTest
            controller.pinForTest(firstPin.id, true)
            #expect(controller.readingForTest, "first pin: read is due")
            let target = saveable[Int.random(in: 0..<saveable.count, using: &random)].id
            var answer: Bool?
            controller.saveForTest(target) { answer = $0 }
            #expect(controller.heldForTest == 1, "first pin: Save is held")
            try await until(controller, "first pin move applies and Save runs", each: { controller.view.layoutIfNeeded() }) {
                answer != nil && !controller.readingForTest && controller.heldForTest == 0
                    && controller.pinMovesAppliedForTest > movesBefore
            }
            #expect(answer == true)
            let firstPinIsPinned = controller.listedForTest.contains { $0.id == firstPin.id && $0.isPinned }
            #expect(firstPinIsPinned)
            #expect(controller.wholeListPassesForTest == passes, "first pin: no whole-list pass on main")
            pinnedHere.append(firstPin)
        }

        // Structural round 4: held media tap that opens the viewer during a landing.
        do {
            let pinCandidate = pinnable.first { candidate in
                !pinnedHere.contains { $0.id == candidate.id } && controller.cellForTest(candidate.id) != nil
            } ?? pinnable.first { candidate in
                !pinnedHere.contains { $0.id == candidate.id }
            }
            let pinItem = try #require(pinCandidate)
            let tapCandidate = saveable.first { $0.id != pinItem.id }
            let tapTarget = try #require(tapCandidate)
            let movesBefore = controller.pinMovesAppliedForTest
            let passes = controller.wholeListPassesForTest
            controller.pinForTest(pinItem.id, true)
            #expect(controller.readingForTest, "held viewer tap: read is due")
            controller.tapForTest(tapTarget.id)
            #expect(controller.heldForTest == 1, "held viewer tap: tap is held")
            try await until(controller, "held media tap opens viewer during landing", each: { controller.view.layoutIfNeeded() }) {
                controller.viewerForTest != nil && !controller.leaseForTest.presenting
                    && !controller.readingForTest && controller.heldForTest == 0
                    && controller.pinMovesAppliedForTest > movesBefore
            }
            let viewer = try #require(controller.viewerForTest)
            #expect(viewer.collectionViewItemCount >= 2_000, "viewer opened with the full gallery order")
            #expect(controller.wholeListPassesForTest == passes, "held media tap landing: no whole-list pass on main")
            try await bounded("viewer closes") { done in
                viewer.dismiss(animated: false) { done() }
            }
            pinnedHere.append(pinItem)
        }

        // Structural round 5: an unsend that empties a month section, with a held Save.
        do {
            let hasSolo = controller.listedForTest.contains { $0.message == soloMessageID }
            try #require(hasSolo)
            let appliesBefore = controller.readAgainAppliesForTest.count
            let passes = controller.wholeListPassesForTest
            model.unsend(soloMessageID, in: chat)
            #expect(controller.readingForTest, "unsend emptying month: read is due")
            let target = saveable[Int.random(in: 0..<saveable.count, using: &random)].id
            var answer: Bool?
            controller.saveForTest(target) { answer = $0 }
            #expect(controller.heldForTest == 1, "unsend emptying month: Save is held")
            try await until(controller, "unsend emptying month lands", each: { controller.view.layoutIfNeeded() }) {
                answer != nil && !controller.readingForTest && controller.heldForTest == 0
                    && controller.readAgainAppliesForTest.count > appliesBefore
            }
            #expect(answer == true)
            let stillHasSolo = controller.listedForTest.contains { $0.message == soloMessageID }
            #expect(!stillHasSolo)
            #expect(controller.wholeListPassesForTest == passes, "unsend emptying month: no whole-list pass on main")
        }

        // Random rounds: pins and unpins through `pinForTest`, plus downloads landing.
        let rounds = 10
        var downloads = 0
        for round in 0..<rounds {
            let passes = controller.wholeListPassesForTest
            let movesBefore = controller.pinMovesAppliedForTest
            var expectsPinMove = false
            var downloadID: String?
            switch Int.random(in: 0..<3, using: &random) {
            case 0 where !pinnedHere.isEmpty:
                expectsPinMove = true
                controller.pinForTest(pinnedHere.removeLast().id, false)
            case 1 where !remote.isEmpty && downloads < 2:
                downloads += 1
                let item = remote.removeLast()
                downloadID = item.id
                model.loadGalleryItem(item, in: chat)
                // The download starts and later lands on its own; wait for the read to begin.
                try await until(controller, "round \(round): the download starts") { controller.readingForTest }
            default:
                expectsPinMove = true
                var at = Int.random(in: 0..<pinnable.count, using: &random)
                while pinnedHere.contains(where: { $0.id == pinnable[at].id }) { at = (at + 1) % pinnable.count }
                let other = pinnable[at]
                pinnedHere.append(other)
                controller.pinForTest(other.id, true)
            }
            #expect(controller.readingForTest, "round \(round): a read is due")
            let target = saveable[Int.random(in: 0..<saveable.count, using: &random)].id
            var answer: Bool?
            controller.saveForTest(target) { answer = $0 }
            #expect(controller.heldForTest == 1, "round \(round): the action is held")
            try await until(controller, "round \(round): the action ran and the landing applied", each: { controller.view.layoutIfNeeded() }) {
                answer != nil && !controller.readingForTest && controller.heldForTest == 0
                    && (!expectsPinMove || controller.pinMovesAppliedForTest > movesBefore)
                    && (downloadID.map { id in controller.listedForTest.first { $0.id == id }?.media?.state == .ready } ?? true)
            }
            #expect(answer == true, "round \(round): the item is still there")
            #expect(controller.wholeListPassesForTest == passes, "round \(round): no pass over the whole list on the main thread")
        }

        let frame = Duration.microseconds(8_300)
        let holds = Array(controller.holdsForTest.dropFirst(holdsStart))
        let holdsCPU = Array(controller.holdsCPUForTest.dropFirst(holdsStart))
        let applies = Array(controller.readAgainAppliesForTest.dropFirst(appliesStart))
        let appliesCPU = Array(controller.readAgainCPUForTest.dropFirst(appliesStart))
        let listApplies = Array(controller.listAppliesForTest.dropFirst(listAppliesStart))
        let bySection = listApplies.filter(\.bySection).map(\.cost)
        #expect(!bySection.isEmpty, "landings apply section by section")
        let allBySection = listApplies.allSatisfy(\.bySection)
        #expect(allBySection, "no landing fell back to a whole-list apply")
        #expect(controller.wholeListPassesForTest == passesStart, "wholeListPassesForTest unchanged across all rounds")
        #expect(controller.pinMovesAppliedForTest >= initialPins.count + 2, "pin moves went through movePinned")
        #expect(holds.count >= rounds + 2)
        #expect(!applies.isEmpty)
        let worstHold = holds.max() ?? .zero
        let worstApply = applies.max() ?? .zero
        let worstHoldCPU = holdsCPU.max() ?? .zero
        let worstApplyCPU = appliesCPU.max() ?? .zero
        print("gallery 3000 list (seed \(seed)): \(bySection.count) section-by-section applies, worst \(bySection.max() ?? .zero); whole-list applies \(listApplies.filter { !$0.bySection }.map(\.cost))")
        print("gallery 3000 gate (seed \(seed)): \(holds.count) held actions, worst hold CPU \(worstHoldCPU) (wall \(worstHold)); \(applies.count) landings (\(controller.pinMovesAppliedForTest) pin moves) over \(listed.count) items, worst landing CPU \(worstApplyCPU) (wall \(worstApply))")
        // Under one frame at 120 Hz (< 8.3 ms), in the main thread's own CPU time, its layout pass included.
        #expect(worstHoldCPU < frame, "worst hold CPU \(worstHoldCPU)")
        #expect(worstApplyCPU < frame, "worst landing CPU \(worstApplyCPU)")
    }

    /// First-page, inactive-tab and stale-page landings compute the visit's notes off the main
    /// thread rather than scanning all previously loaded tabs in synchronous `noteItems()`
    /// (review round 1, 3.1).
    @MainActor @Test func noteItemsRunsOffMainOnEveryLanding() async throws {
        let model = MessagesFixtureModel(.gallery)
        let chat = MessagesFixtureModel.GalleryConversation.crew
        let host = StubHost()
        host.hidesMedia = false
        let (controller, window) = try await openInfo(model, chat, host: host)
        defer {
            model.holdsGalleryReads = false
            window.isHidden = true
            window.rootViewController = nil
        }
        var pages = 0
        while !controller.tabAtEndForTest {
            let before = controller.listedForTest.count
            let list = controller.collectionView!
            list.contentOffset.y = max(0, list.contentSize.height - list.bounds.height)
            try await until(controller, "media page joins", each: { controller.view.layoutIfNeeded() }) {
                controller.listedForTest.count > before || controller.tabAtEndForTest
            }
            pages += 1
            try #require(pages <= 40, "no more pages than the tab has")
        }
        try #require(controller.listedForTest.count >= 2_400, "all 2,400 media loaded")
        controller.collectionView.contentOffset.y = 0
        controller.view.layoutIfNeeded()
        try await until(controller, "media tab settles", each: { controller.view.layoutIfNeeded() }) {
            !controller.readingForTest && controller.pageReadsForTest == 0
                && !controller.listedForTest.contains { $0.media?.state == .loading }
        }

        // Switch to Files and let its first page land: no synchronous `noteItems()` or whole-list pass.
        model.holdsGalleryReads = true
        controller.pickForTest(.files)
        let passesBeforeFilesFirstPage = controller.wholeListPassesForTest
        model.holdsGalleryReads = false
        try await until(controller, "Files first page lands and notes", each: { controller.view.layoutIfNeeded() }) {
            controller.selectedTab == .files
                && !controller.readingForTest
                && !controller.listedForTest.isEmpty
                && controller.listedForTest.allSatisfy { $0.file != nil }
                && host.noted.contains { noted in controller.listedForTest.contains { $0.message == noted.message } }
        }
        #expect(controller.wholeListPassesForTest == passesBeforeFilesFirstPage, "Files first-page landing ran off main")
        try #require(!controller.tabAtEndForTest, "Files has a second page")

        // Start Files' second page, switch back to Media so Files is inactive, then let that page
        // land: `noteItems` runs off main and `wholeListPassesForTest` does not grow.
        model.holdsGalleryReads = true
        let list = controller.collectionView!
        try await until(controller, "Files second page read starts", each: {
            controller.view.layoutIfNeeded()
            list.contentOffset.y = max(0, list.contentSize.height - list.bounds.height)
            controller.view.layoutIfNeeded()
        }) {
            controller.pageReadsForTest > 0
        }
        controller.pickForTest(.media)
        let passesBeforeInactivePage = controller.wholeListPassesForTest
        let notedBeforeInactivePage = host.noted.count
        model.holdsGalleryReads = false
        try await until(controller, "inactive Files page lands and notes off main") {
            controller.pageReadsForTest == 0 && host.noted.count > notedBeforeInactivePage
        }
        #expect(controller.wholeListPassesForTest == passesBeforeInactivePage, "inactive tab page landing ran noteItems off main")

        // Stale-page landing: switch to Links, let its first page land, start its second page and
        // mutate the chat while that page is in flight so it lands stale.
        model.holdsGalleryReads = true
        controller.pickForTest(.links)
        let passesBeforeLinksFirstPage = controller.wholeListPassesForTest
        model.holdsGalleryReads = false
        try await until(controller, "Links first page lands and notes", each: { controller.view.layoutIfNeeded() }) {
            controller.selectedTab == .links
                && !controller.readingForTest
                && !controller.listedForTest.isEmpty
                && controller.listedForTest.allSatisfy { $0.link != nil }
        }
        #expect(controller.wholeListPassesForTest == passesBeforeLinksFirstPage, "Links first-page landing ran off main")
        try #require(!controller.tabAtEndForTest, "Links has more pages")

        model.holdsGalleryReads = true
        try await until(controller, "Links second page read starts", each: {
            controller.view.layoutIfNeeded()
            list.contentOffset.y = max(0, list.contentSize.height - list.bounds.height)
            controller.view.layoutIfNeeded()
        }) {
            controller.pageReadsForTest > 0
        }
        let unpinnedLink = controller.listedForTest.first { !$0.isPinned }
        let linkToPin = try #require(unpinnedLink)
        let passesBeforeStalePage = controller.wholeListPassesForTest
        model.setGalleryPinned(true, item: linkToPin, in: chat)
        try await until(controller, "Links observes the change while page 2 is held") {
            !controller.changeUnreadForTest
        }
        model.holdsGalleryReads = false
        try await until(controller, "stale Links page lands and refreshes off main", each: { controller.view.layoutIfNeeded() }) {
            !controller.readingForTest && controller.pageReadsForTest == 0
                && controller.listedForTest.count > MessagesFixtureModel.galleryPageSize
                && controller.listedForTest.contains { $0.id == linkToPin.id && $0.isPinned }
        }
        #expect(controller.wholeListPassesForTest == passesBeforeStalePage, "stale page landing ran noteItems and refresh off main")
    }

    /// A landing's section-by-section change, applied step by step from the old list, never
    /// holds an item twice and ends at the new list: a pin moving between sections, a reorder,
    /// an item new to the list and one that left, appended older months, and kept empty sections;
    /// a removed section or a new month before an existing one returns nil (whole apply).
    @Test func aLandingsStepsHoldEachItemOnceAndEndAtTheNewList() throws {
        typealias S = ChatInfoViewController.Section
        typealias I = ChatInfoViewController.Item
        let feb = ChatGalleryRules.Month(year: 2026, month: 2), march = ChatGalleryRules.Month(year: 2026, month: 3)
        let april = ChatGalleryRules.Month(year: 2026, month: 4), may = ChatGalleryRules.Month(year: 2026, month: 5)
        func list(_ sections: [(S, [String])]) -> NSDiffableDataSourceSnapshot<S, I> {
            var snapshot = NSDiffableDataSourceSnapshot<S, I>()
            for (section, ids) in sections {
                snapshot.appendSections([section])
                snapshot.appendItems(ids.map { I.gallery($0) }, toSection: section)
            }
            return snapshot
        }
        func applySteps(
            from old: NSDiffableDataSourceSnapshot<S, I>, to new: NSDiffableDataSourceSnapshot<S, I>
        ) throws {
            let steps = try #require(ChatInfoViewController.steps(from: old, to: new))
            var sectionOrder = old.sectionIdentifiers
            var now = Dictionary(uniqueKeysWithValues: old.sectionIdentifiers.map { ($0, old.itemIdentifiers(inSection: $0)) })
            for step in steps {
                if !sectionOrder.contains(step.section) { sectionOrder.append(step.section) }
                now[step.section] = step.items
                let all = now.values.flatMap { $0 }
                #expect(all.count == Set(all).count, "each item once after \(step.section)")
            }
            #expect(sectionOrder == new.sectionIdentifiers, "section order matches new snapshot")
            for section in new.sectionIdentifiers { #expect(now[section] == new.itemIdentifiers(inSection: section)) }
        }
        let old = list([(.tabs, []), (.pinned(.media), ["p1"]), (.month(.media, april), ["a1", "a2", "a3"]), (.month(.media, march), ["m1", "m2"])])
        // a2 pinned (leaves April for the pins), p1 unpinned (back to March), April reordered, m2
        // gone, n1 new.
        let new = list([(.tabs, []), (.pinned(.media), ["a2"]), (.month(.media, april), ["a3", "a1", "n1"]), (.month(.media, march), ["p1", "m1"])])
        try applySteps(from: old, to: new)
        #expect(ChatInfoViewController.steps(from: old, to: old)?.isEmpty == true, "nothing changed: no step")
        // Appended older month at the end, plus emptied pinned and month sections kept in place.
        let appendedAndEmptied = list([
            (.tabs, []), (.pinned(.media), []), (.month(.media, april), ["a1", "a2", "a3", "p1"]),
            (.month(.media, march), []), (.month(.media, feb), ["f1", "f2"]),
        ])
        try applySteps(from: old, to: appendedAndEmptied)
        // First pin from an empty pinned section.
        let firstPin = list([
            (.tabs, []), (.pinned(.media), ["a1"]), (.month(.media, april), ["a2", "a3", "p1"]),
            (.month(.media, march), []), (.month(.media, feb), ["f1", "f2"]),
        ])
        try applySteps(from: appendedAndEmptied, to: firstPin)
        // Appended empty pinned section followed by a month (first page after loading status).
        var loading = NSDiffableDataSourceSnapshot<S, I>()
        loading.appendSections([.tabs, .status])
        loading.appendItems([.loading], toSection: .status)
        var loaded = NSDiffableDataSourceSnapshot<S, I>()
        loaded.appendSections([.tabs, .status, .pinned(.files), .month(.files, april)])
        loaded.appendItems([.gallery("d1")], toSection: .month(.files, april))
        try applySteps(from: loading, to: loaded)
        // Removed section or a new month at the top: nil (whole apply).
        let otherSections = list([(.tabs, []), (.pinned(.media), ["p1"]), (.month(.media, april), ["a1", "a2", "a3"])])
        #expect(ChatInfoViewController.steps(from: old, to: otherSections) == nil, "section removed: whole list")
        let newMonthAtTop = list([
            (.tabs, []), (.pinned(.media), ["p1"]), (.month(.media, may), ["y1"]),
            (.month(.media, april), ["a1", "a2", "a3"]), (.month(.media, march), ["m1", "m2"]),
        ])
        #expect(ChatInfoViewController.steps(from: old, to: newMonthAtTop) == nil, "new month at top: whole list")
    }

    /// A scroll to the end while the tab is read again finds the list busy: the next page is read
    /// once the read again lands, without waiting for another scroll (tier1-m: a page asked for
    /// then was lost and the list stopped growing).
    @MainActor @Test func aPageAskedForDuringAReadAgainIsReadWhenItLands() async throws {
        let model = MessagesFixtureModel(.gallery)
        let chat = MessagesFixtureModel.GalleryConversation.crew
        let host = StubHost()
        host.hidesMedia = false
        let (controller, window) = try await openInfo(model, chat, host: host)
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }
        try #require(!controller.tabAtEndForTest)
        let before = controller.listedForTest.count
        model.holdsGalleryReads = true
        let unpinnedItem = controller.listedForTest.first { !$0.isPinned }
        let other = try #require(unpinnedItem)
        model.setGalleryPinned(true, item: other, in: chat)
        try await until(controller, "the read again starts") { controller.refreshingForTest }
        // The end on screen: its cells ask for the next page while the tab is read again.
        let list = controller.collectionView!
        list.contentOffset.y = max(0, list.contentSize.height - list.bounds.height)
        controller.view.layoutIfNeeded()
        #expect(controller.pageReadsForTest == 0, "no page joins a list being read again")
        #expect(controller.moreAskedForTest, "the ask is kept for the landing")
        model.holdsGalleryReads = false
        try await until(controller, "the asked page joins") {
            // A page of 120, less any of its items that show among the pins instead.
            controller.listedForTest.count > before + MessagesFixtureModel.galleryPageSize / 2
        }
        #expect(controller.pagesReadOnLandingForTest == 1, "the landing read the page it was asked for")
        #expect(!controller.moreAskedForTest)
    }

    /// A link picture still being decoded for an item that is covered stops with it: none is
    /// left running for an item no longer listed (independent review 6).
    @MainActor @Test func aCoveredLinksPictureStops() async throws {
        let model = MessagesFixtureModel(.gallery)
        let chat = MessagesFixtureModel.GalleryConversation.crew
        let host = StubHost()
        host.hidesMedia = false
        let (controller, window) = try await openInfo(model, chat, host: host)
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }
        // Decodes wait before they begin, so they are under way when the links are covered.
        controller.holdsLinkDecodesForTest = true
        controller.pickForTest(.links)
        try await until(controller, "the links are listed", each: { controller.view.layoutIfNeeded() }) {
            !controller.listedForTest.allSatisfy { $0.link == nil } && !controller.readingForTest
        }
        try await showPicturedLinks(controller)
        let links = controller.listedForTest.filter { $0.link != nil }
        #expect(!links.isEmpty)
        host.covered = Set(links.map(\.message))
        host.changed?()
        #expect(controller.linkDecodesForUnlisted == 0)
        let noLinksListed = controller.listedForTest.allSatisfy { $0.link == nil }
        #expect(noLinksListed)
        // Every decode of what left stops with the same apply: none runs on for what is covered.
        #expect(controller.linkDecodes == 0, "nothing decodes for what is covered")
        // Let go, each ends without keeping a picture for what is covered.
        let started = controller.linkDecodesStartedForTest
        controller.holdsLinkDecodesForTest = false
        try await until(controller, "every decode came to its end") { controller.linkDecodesEndedForTest == started }
        let noLinkPicturesKept = links.allSatisfy { !controller.hasLinkPictureForTest($0) }
        #expect(noLinkPicturesKept, "no picture kept for what is covered")
    }

    /// A link that leaves (covered) and comes back before its cancelled decode ends asks for its
    /// picture again, and gets it (independent review 9).
    @MainActor @Test func aLinkBackBeforeItsCancelledDecodeEndsGetsItsPicture() async throws {
        let model = MessagesFixtureModel(.gallery)
        let chat = MessagesFixtureModel.GalleryConversation.crew
        let host = StubHost()
        host.hidesMedia = false
        let (controller, window) = try await openInfo(model, chat, host: host)
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }
        controller.holdsLinkDecodesForTest = true
        controller.pickForTest(.links)
        try await until(controller, "the links are listed", each: { controller.view.layoutIfNeeded() }) {
            !controller.listedForTest.allSatisfy { $0.link == nil } && !controller.readingForTest
        }
        try await showPicturedLinks(controller)
        let scrollY = controller.collectionView.contentOffset.y
        let links = controller.listedForTest.filter { $0.link != nil }
        let first = controller.linkDecodesStartedForTest
        host.covered = Set(links.map(\.message))
        host.changed?()
        #expect(controller.linkDecodes == 0, "the decodes stop with their items")
        // Back while those decodes are still held. Covering every link collapsed the list's height
        // and clamped the scroll back to the top; once the rows return, scroll back to them.
        host.covered = []
        host.changed?()
        try await until(controller, "the links ask again", each: {
            controller.view.layoutIfNeeded()
            let list = controller.collectionView!
            let target = min(max(0, list.contentSize.height - list.bounds.height), scrollY)
            if abs(list.contentOffset.y - target) > 1 {
                list.contentOffset.y = target
                controller.view.layoutIfNeeded()
            }
        }) {
            controller.linkDecodesStartedForTest > first && controller.linkDecodes > 0
        }
        let started = controller.linkDecodesStartedForTest
        controller.holdsLinkDecodesForTest = false
        try await until(controller, "every decode came to its end") { controller.linkDecodesEndedForTest == started }
        let hasLinkPicture = links.contains { controller.hasLinkPictureForTest($0) }
        #expect(hasLinkPicture, "the pictures are there")
    }

    /// When UIKit refuses to present Share (`lease.open` returns false), `shareOutcomeForTest`
    /// never claims "presented" and the lease holds nothing and is not presenting.
    @MainActor @Test func aShareUIKitRefusesIsNotReportedAsOpen() async throws {
        let model = MessagesFixtureModel(.hidden)
        let chat = MessagesFixtureModel.MediaConversation.ivy
        let host = StubHost()
        host.hidesMedia = false
        let (controller, window) = try await openInfo(model, chat, host: host)
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }
        controller.view.layoutIfNeeded()
        let visibleReadyItem = controller.listedForTest.first {
            $0.media?.state == .ready && $0.media?.file != nil && controller.cellForTest($0.id) != nil
        }
        let item = try #require(visibleReadyItem)
        // Detach Info from the window (not a dismissal, so Info stays open and its cell stays
        // loaded): `lease.canOpen` is true, and UIKit refuses `host.present(...)` cleanly.
        window.rootViewController = nil
        try #require(!controller.closedForTest && controller.view.window == nil && controller.cellForTest(item.id) != nil)
        controller.shareForTest(item.id)
        #expect(controller.shareOutcomeForTest != "presented")
        #expect(controller.shareOutcomeForTest == "refused by UIKit")
        #expect(controller.presentedViewController == nil)
        #expect(controller.leaseForTest.holds == nil && !controller.leaseForTest.isOpen && !controller.leaseForTest.presenting)
    }

    /// Two Saves held at the gate together both answer once the read lands: each keeps its own
    /// callback rather than overwriting one shared test hook.
    @MainActor @Test func twoHeldSavesBothAnswerThroughTheGate() async throws {
        let model = MessagesFixtureModel(.hidden)
        let chat = MessagesFixtureModel.MediaConversation.ivy
        let host = StubHost()
        host.hidesMedia = false
        let (controller, window) = try await openInfo(model, chat, host: host)
        defer {
            model.holdsGalleryReads = false
            window.isHidden = true
            window.rootViewController = nil
        }
        let photos = controller.listedForTest.filter { $0.media?.state == .ready && $0.media?.file != nil }
        let kept = try #require(photos.first)
        let gonePhoto = photos.first { $0.message != kept.message }
        let gone = try #require(gonePhoto)
        model.holdsGalleryReads = true
        model.unsend(gone.message, in: chat)
        #expect(controller.changeUnreadForTest)
        var firstAnswer: Bool?
        var secondAnswer: Bool?
        controller.saveForTest(kept.id) { firstAnswer = $0 }
        controller.saveForTest(gone.id) { secondAnswer = $0 }
        #expect(controller.heldForTest == 2)
        model.holdsGalleryReads = false
        try await until(controller, "both held Saves answer") {
            firstAnswer != nil && secondAnswer != nil && controller.heldForTest == 0 && !controller.readingForTest
        }
        #expect(firstAnswer == true)
        #expect(secondAnswer == false)
    }

    /// Switching tabs closes what was open from the tab leaving, so nothing stays open without its
    /// tab monitoring covers or unsends.
    @MainActor @Test func switchingTabsClosesWhatWasOpenForTheOldTab() async throws {
        let model = MessagesFixtureModel(.hidden)
        let chat = MessagesFixtureModel.MediaConversation.ivy
        let host = StubHost()
        host.hidesMedia = false
        let (controller, window) = try await openInfo(model, chat, host: host)
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }
        let readyPhoto = controller.listedForTest.first { $0.media?.state == .ready && $0.media?.file != nil }
        let photo = try #require(readyPhoto)
        controller.shareForTest(photo.id)
        try await until(controller, "Share opens (\(controller.shareOutcomeForTest))") {
            controller.presentedViewController is ShareStandIn && !controller.leaseForTest.presenting
        }
        controller.pickForTest(.files)
        #expect(controller.leaseForTest.holds == nil, "the lease lets go in the same turn")
        try await until(controller, "Share closes when switching tabs") { controller.presentedViewController == nil }
    }

    /// While a Pin's move waits for its fade before applying the fresh list, `reading` stays true
    /// so an action on a photo unsent in that same refresh is still gated and refused.
    @MainActor @Test func anActionDuringAPinMoveStillWaitsAtTheGate() async throws {
        let model = MessagesFixtureModel(.hidden)
        let chat = MessagesFixtureModel.MediaConversation.ivy
        let host = StubHost()
        host.hidesMedia = false
        let (controller, window) = try await openInfo(model, chat, host: host)
        defer {
            model.holdsGalleryReads = false
            window.isHidden = true
            window.rootViewController = nil
        }
        controller.view.layoutIfNeeded()
        let visible = controller.listedForTest.filter {
            $0.media?.state == .ready && $0.media?.file != nil && !$0.isPinned && controller.cellForTest($0.id) != nil
        }
        let pinned = try #require(visible.first)
        let goneItem = visible.first { $0.message != pinned.message }
        let gone = try #require(goneItem)
        controller.pinForTest(pinned.id, true)
        model.holdsGalleryReads = true
        model.unsend(gone.message, in: chat)
        try await until(controller, "the pin refresh starts") { controller.refreshingForTest }
        model.holdsGalleryReads = false
        try await until(controller, "the pin refresh reads finish") { !controller.refreshingForTest }
        var saved: Bool?
        controller.saveForTest(gone.id) { saved = $0 }
        try await until(controller, "Save settles") { saved != nil && !controller.readingForTest }
        #expect(saved == false, "never saves an item unsent before the pin move applied")
    }

    /// A covered photo closes the viewer and signals completion even when the viewer has its own
    /// sheet presented over it (one dismissal from Info closes the whole chain).
    @MainActor @Test func aCoveredViewerWithAChildSheetStillClosesAndSignals() async throws {
        let model = MessagesFixtureModel(.hidden)
        let chat = MessagesFixtureModel.MediaConversation.ivy
        let host = StubHost()
        host.hidesMedia = false
        let (controller, window) = try await openInfo(model, chat, host: host)
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }
        let readyPhoto = controller.listedForTest.first { $0.media?.state == .ready && $0.media?.file != nil }
        let photo = try #require(readyPhoto)
        controller.tapForTest(photo.id)
        try await until(controller, "the viewer opens") {
            controller.presentedViewController is MediaViewerController && !controller.leaseForTest.presenting
        }
        let viewer = try #require(controller.presentedViewController as? MediaViewerController)
        let child = UIViewController()
        try await bounded("child sheet presents over viewer") { done in
            viewer.present(child, animated: false) { done() }
        }
        try #require(viewer.presentedViewController === child)
        host.covered = [photo.message]
        host.changed?()
        #expect(viewer.view.alpha == 0 && child.view.alpha == 0, "whole chain hidden in the cover's turn")
        try await until(controller, "the viewer and its child close") { controller.presentedViewController == nil }
    }

    /// A link covered in the visit before Info hears starts no picture decode, and once uncovered
    /// visible link rows ask for their pictures.
    @MainActor @Test func aLinkCoveredBeforeInfoHearsStartsNoDecode() async throws {
        let model = MessagesFixtureModel(.gallery)
        let chat = MessagesFixtureModel.GalleryConversation.crew
        let host = StubHost()
        host.hidesMedia = false
        let (controller, window) = try await openInfo(model, chat, host: host)
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }
        controller.holdsLinkDecodesForTest = true
        controller.pickForTest(.links)
        try await until(controller, "the links are listed", each: { controller.view.layoutIfNeeded() }) {
            controller.selectedTab == .links && !controller.readingForTest && controller.listedForTest.contains { $0.link != nil }
        }
        // Cover every link in the visit without telling Info yet, then scroll pictured rows on screen.
        let links = controller.listedForTest.filter { $0.link != nil }
        let beforeCover = controller.linkDecodesStartedForTest
        host.covered = Set(links.map(\.message))
        let list = controller.collectionView!
        let scrollY = min(max(0, list.contentSize.height - list.bounds.height), list.contentOffset.y + list.bounds.height * 0.6)
        list.contentOffset.y = scrollY
        controller.view.layoutIfNeeded()
        #expect(controller.linkDecodesStartedForTest == beforeCover && controller.linkDecodes == 0, "covered in live visit: no decode starts")
        // Cover all pictured links (leaving plain links so scroll does not collapse) and tell Info,
        // then uncover: the uncovered visible links ask for their pictures.
        let pictured = links.filter { $0.link?.thumb != nil || $0.link?.imageFile != nil }
        let hasVisiblePictured = pictured.contains { controller.cellForTest($0.id) != nil }
        try #require(hasVisiblePictured)
        host.covered = Set(pictured.map(\.message))
        host.changed?()
        #expect(controller.linkDecodes == 0)
        host.covered = []
        host.changed?()
        try await until(controller, "the uncovered visible links ask for their pictures", each: { controller.view.layoutIfNeeded() }) {
            controller.linkDecodesStartedForTest > beforeCover && controller.linkDecodes > 0
        }
        let started = controller.linkDecodesStartedForTest
        controller.holdsLinkDecodesForTest = false
        try await until(controller, "every decode came to its end") { controller.linkDecodesEndedForTest == started }
        let picturedLoaded = pictured.contains { controller.hasLinkPictureForTest($0) }
        #expect(picturedLoaded)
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
        /// The chat's own rule: `covered` as the visit's marks (a Hide), never shown.
        func galleryCoverRule() -> HiddenCoverRule {
            HiddenCoverRule(
                marks: Dictionary(uniqueKeysWithValues: covered.map { ($0, true) }), shown: shown.union(shownByShowAll).subtracting(covered),
                hidesMedia: hidesMedia
            )
        }
        func galleryShowAll(_ loaded: Set<UUID>) {
            shownByShowAll.formUnion(loaded)
            changed?()
        }
        func galleryObserveVisit(_ changed: @escaping @MainActor () -> Void) { self.changed = changed }
        var noted: [ChatGalleryCoverQuery] = []
        func galleryNote(_ items: [ChatGalleryCoverQuery]) { noted = items }
        /// The visit's filter, as the chat's bridge gives it; nil tells every item.
        var noteFilter: ChatGalleryNoteFilter?
        func galleryNoteFilter() -> ChatGalleryNoteFilter? { noteFilter }
        func galleryShowInChat(_ item: ChatGalleryCoverQuery) {}
        var openerTakenCount = 0
        var openedViaOpenerLinks: [URL] = []
        var openedViaOpenerPosts: [MessagesPost] = []
        func galleryTakeOpener() -> MessagesLateOpener {
            openerTakenCount += 1
            return MessagesLateOpener(
                openLink: { [weak self] url in self?.openedViaOpenerLinks.append(url) },
                openPost: { [weak self] post in self?.openedViaOpenerPosts.append(post) }
            )
        }
        /// The last link opened, with the opener captured at the tap and its check that the item is still there.
        var opened: (link: ChatGalleryLink, opener: MessagesLateOpener, stillThere: @MainActor () async -> Bool)?
        func galleryOpen(
            _ link: ChatGalleryLink, item: ChatGalleryCoverQuery, opener: MessagesLateOpener,
            stillThere: @escaping @MainActor () async -> Bool
        ) {
            opened = (link, opener, stillThere)
        }
    }
    #endif
}
