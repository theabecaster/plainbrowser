import BrowserCore
import Foundation
import Testing
@testable import FeatureUI
#if os(iOS)
import UIKit
#endif

/// A chat's gallery in Info (docs/research/chat-gallery-design.md): its columns, its groups, what
/// it may show, an item's menu, and nothing read or decoded behind the cover.
@Suite(.serialized) struct ChatGalleryTests {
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

    /// Random sequences of full-set `noteElsewhere` calls and the equivalent incremental
    /// `noteElsewhereChanges` calls leave `HiddenVisit` in the exact same state and return the
    /// exact same covering sets (round-2 review 3.5).
    @MainActor @Test(arguments: [0, 1, 2, 3] as [UInt64])
    func noteElsewhereChangesMatchesFullSetNoteElsewhere(_ seed: UInt64) {
        var random = SplitMix(seed: seed &+ 0x6c65)
        var totalCovered = 0
        var totalStepCount = 0
        for _ in 0..<150 {
            let ids = (0..<12).map { _ in UUID() }
            let carries = Dictionary(uniqueKeysWithValues: ids.map { ($0, Bool.random(using: &random)) })
            let loadedHere = Set(ids.filter { _ in Int.random(in: 0..<4, using: &random) == 0 })
            var full = HiddenVisit()
            var incremental = HiddenVisit()
            var prev: [UUID: (marked: Bool, byChat: Bool)] = [:]
            var hidesMedia = Bool.random(using: &random)
            for _ in 0..<25 {
                switch Int.random(in: 0..<6, using: &random) {
                case 0:
                    full.confirm()
                    incremental.confirm()
                case 1:
                    // Mirror `ConversationViewController.reveal`: grant a subset of currently
                    // hidden gallery items that are not loaded in the conversation.
                    let candidates = prev.filter { !loadedHere.contains($0.key) && ($0.value.marked || $0.value.byChat) }
                    if !candidates.isEmpty {
                        let picked = candidates.filter { _ in Bool.random(using: &random) }
                        if !picked.isEmpty {
                            full.confirm()
                            incremental.confirm()
                            full.showElsewhere(picked)
                            incremental.showElsewhere(picked)
                        }
                    }
                case 2:
                    full.end()
                    incremental.end()
                case 3 where !loadedHere.isEmpty:
                    let id = loadedHere.randomElement(using: &random)!
                    if Bool.random(using: &random) {
                        full.hide(id)
                        incremental.hide(id)
                    } else {
                        full.unhide(id)
                        incremental.unhide(id)
                    }
                case 4:
                    hidesMedia.toggle()
                default:
                    break
                }
                var next: [UUID: (marked: Bool, byChat: Bool)]
                if Int.random(in: 0..<10, using: &random) == 0 {
                    // Gallery closed.
                    next = [:]
                } else {
                    next = Dictionary(uniqueKeysWithValues: prev.map { id, state in
                        (id, (marked: state.marked, byChat: hidesMedia && (carries[id] ?? false)))
                    })
                    for _ in 0..<Int.random(in: 0...3, using: &random) {
                        let id = ids.randomElement(using: &random)!
                        switch Int.random(in: 0..<3, using: &random) {
                        case 0:
                            next[id] = (marked: Bool.random(using: &random), byChat: hidesMedia && (carries[id] ?? false))
                        case 1:
                            if let existing = next[id] {
                                next[id] = (marked: !existing.marked, byChat: hidesMedia && (carries[id] ?? false))
                            }
                        default:
                            next.removeValue(forKey: id)
                        }
                    }
                }
                var changed = [(id: UUID, marked: Bool, byChat: Bool)]()
                for (id, state) in next {
                    if let had = prev[id] {
                        if had.marked != state.marked || had.byChat != state.byChat {
                            changed.append((id, state.marked, state.byChat))
                        }
                    } else {
                        changed.append((id, state.marked, state.byChat))
                    }
                }
                let removed = Set(prev.keys).subtracting(next.keys)
                let fullItems = next
                    .filter { !loadedHere.contains($0.key) }
                    .map { ($0.key, $0.value.marked, $0.value.byChat) }
                let coveredFull = full.noteElsewhere(fullItems, loadedHere: loadedHere)
                let coveredChanges = incremental.noteElsewhereChanges(
                    changed: changed, removed: removed, isLoadedHere: loadedHere.contains
                )
                #expect(full == incremental)
                #expect(coveredFull == coveredChanges)
                totalCovered += coveredFull.count
                totalStepCount += 1
                prev = next
            }
        }
        #expect(totalStepCount == 3_750 && totalCovered > 200)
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
        try await withWindow(root: controller) { _ in
            // The first page read and told to the visit: what follows checks what came of it, not a
            // pause (review code-10).
            try await until(controller, "the first page is read and noted", each: {
                controller.view.layoutIfNeeded()
                controller.collectionView.layoutIfNeeded()
            }) {
                controller.coverListed && !host.noted.isEmpty
            }
            controller.collectionView.contentOffset.y = 600
            controller.view.layoutIfNeeded()
            controller.collectionView.layoutIfNeeded()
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
        try await withOpenInfo(model, chat, host: host) { controller, _ in
            try await until(controller, "the visit is told") { !host.noted.isEmpty }
            let marks = model.summary(chat)?.hiddenMessageIDs ?? []
            // Loaded items the default would tell and the filter leaves out.
            try #require(!messages.subtracting(marks).subtracting([known]).isEmpty)
            let allKept = host.noted.allSatisfy(filter.keeps)
            #expect(allKept, "only what the filter keeps")
            let containsKnown = host.noted.contains { $0.message == known }
            #expect(containsKnown, "the known one is told")
        }
    }

    struct TimedOut: Error { let what: String }

    /// Waits for `start`'s callback, or fails after `seconds` (a guard against a hang only).
    @MainActor private func bounded(
        _ what: String, seconds: Double = 30, recordFailure: Bool = true, _ start: (@escaping @Sendable () -> Void) -> Void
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
        if recordFailure { Issue.record("timed out: \(what)") }
        throw TimedOut(what: what)
    }

    /// Waits until `condition` holds, checked at each change Info reports (`changesForTest`: an
    /// apply, a tab's data, a close): a wait for the event, never for time. `seconds` only guards
    /// against a hang. `each` runs at every change first (a layout, so cells come and go).
    @MainActor private func until(
        _ controller: ChatInfoViewController, _ what: @autoclosure () -> String, seconds: Double = 30,
        recordFailure: Bool = true, each: () -> Void = {}, _ condition: () -> Bool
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
        if recordFailure { Issue.record("timed out: \(message)") }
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
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let scene = scenes.first { $0.activationState == .foregroundActive }
            ?? scenes.first { $0.activationState == .foregroundInactive }
            ?? scenes.first
        let window = scene.map(UIWindow.init(windowScene:)) ?? UIWindow(frame: frame)
        window.frame = frame
        return window
    }

    @MainActor private func nextMainTurn() async {
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
    }

    @MainActor private func settleTransitions(from root: UIViewController, seconds: Double = 5) async {
        let deadline = ContinuousClock.now.advanced(by: .seconds(seconds))
        while ContinuousClock.now < deadline {
            var chain = [UIViewController]()
            var next: UIViewController? = root
            while let current = next {
                chain.append(current)
                next = current.presentedViewController
            }
            if let coordinator = chain.lazy.compactMap(\.transitionCoordinator).first {
                _ = try? await bounded("transition coordinator finishes", seconds: seconds, recordFailure: false) { done in
                    let scheduled = coordinator.animate(alongsideTransition: nil) { _ in done() }
                    if !scheduled { DispatchQueue.main.async { done() } }
                }
                await nextMainTurn()
                continue
            }
            if chain.contains(where: { $0.isBeingPresented || $0.isBeingDismissed }) {
                await nextMainTurn()
                continue
            }
            break
        }
    }

    @MainActor private func tearDownWindow(_ window: UIWindow) async {
        if let root = window.rootViewController {
            if let info = (root as? ChatInfoViewController) ?? (root.presentedViewController as? ChatInfoViewController),
               info.leaseForTest.presenting {
                _ = try? await until(info, "in-flight presentation settles before teardown", seconds: 5, recordFailure: false) {
                    !info.leaseForTest.presenting
                }
            }
            await settleTransitions(from: root)
            if root.presentedViewController != nil {
                _ = try? await bounded("teardown dismisses presented controller", seconds: 5, recordFailure: false) { done in
                    root.dismiss(animated: false) { done() }
                }
            }
        }
        window.isHidden = true
        window.rootViewController = nil
        window.windowScene = nil
        CATransaction.flush()
        await nextMainTurn()
    }

    /// Presents `root` in a key window attached to the active `UIWindowScene`, flushes its initial
    /// appearance turn before running `body`, and always settles/dismisses any presentations and
    /// detaches the window before returning.
    @MainActor private func withWindow(
        frame: CGRect = CGRect(x: 0, y: 0, width: 402, height: 874),
        root: UIViewController,
        _ body: @MainActor (UIWindow) async throws -> Void
    ) async throws {
        let window = makeWindow(frame: frame)
        window.rootViewController = root
        window.makeKeyAndVisible()
        window.layoutIfNeeded()
        CATransaction.flush()
        await nextMainTurn()
        do {
            try await body(window)
            await tearDownWindow(window)
        } catch {
            await tearDownWindow(window)
            throw error
        }
    }

    /// Presents `child` over `presenter` after settling any prior transition, awaiting UIKit's
    /// presentation completion so later dismissals or child presentations are never dropped.
    @MainActor private func presentOver(_ presenter: UIViewController, _ child: UIViewController) async throws {
        await settleTransitions(from: presenter)
        try await bounded("presented controller finishes opening", seconds: 30) { done in
            presenter.present(child, animated: false) { done() }
        }
        CATransaction.flush()
        child.view.layoutIfNeeded()
    }

    /// Info over a window, its first page read and appeared, with nothing covered. The made-up
    /// store's pictures and files are written first: written later, they change the chat mid-test
    /// (a read again, an action held), which is not what the test is about (tier1-m: the first
    /// tests of a run found no photo on disk yet).
    @MainActor private func withOpenInfo(
        _ model: MessagesFixtureModel,
        _ chat: UUID,
        host: StubHost,
        now: (@MainActor () -> Date)? = nil,
        _ body: @MainActor (ChatInfoViewController, UIWindow) async throws -> Void
    ) async throws {
        await model.picturesWritten()
        let controller = ChatInfoViewController(state: ChatInfoState(model: model, conversation: chat), host: host, onFold: nil)
        controller.nowForTest = now
        controller.shareSheetForTest = { ShareStandIn(item: $0) }
        controller.quickLookForTest = { QuickLookStandIn(url: $0) }
        try await withWindow(root: controller) { window in
            let expectsAppear = window.windowScene?.activationState == .foregroundActive
            try await until(controller, "the first page is listed", each: {
                controller.view.layoutIfNeeded()
                controller.collectionView.layoutIfNeeded()
            }) {
                (!expectsAppear || controller.hasAppearedForTest)
                    && !controller.listedForTest.isEmpty && !controller.readingForTest
            }
            controller.view.layoutIfNeeded()
            controller.collectionView.layoutIfNeeded()
            try await body(controller, window)
        }
    }

    /// Brings the Links tab's rows under Info's header on screen: the first rows (a pin, the
    /// chat's own addresses) have no picture, Trail Crew's cards below do (tier1-n: no decode
    /// began with only the first rows on screen). Waits until their pictures are being decoded:
    /// a decode starts as its row is configured.
    @MainActor private func showPicturedLinks(_ controller: ChatInfoViewController) async throws {
        let list = controller.collectionView!
        controller.view.layoutIfNeeded()
        list.layoutIfNeeded()
        list.contentOffset.y = min(max(0, list.contentSize.height - list.bounds.height), list.contentOffset.y + list.bounds.height * 0.6)
        list.layoutIfNeeded()
        try await until(controller, "link pictures are being decoded", each: {
            controller.view.layoutIfNeeded()
            list.layoutIfNeeded()
        }) {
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
        try await withOpenInfo(model, chat, host: host) { controller, _ in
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
                try await until(controller, "Files is listed", each: {
                    controller.view.layoutIfNeeded()
                    controller.collectionView.layoutIfNeeded()
                }) {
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
    }

    /// A second open while one is opening is dropped, and a cover that lands while Share is
    /// still being presented hides it in the same turn, then closes it (review code-14,
    /// independent 11).
    @MainActor @Test func aCoverWhileShareOpensHidesItAtOnce() async throws {
        let model = MessagesFixtureModel(.hidden)
        let chat = MessagesFixtureModel.MediaConversation.ivy
        let host = StubHost()
        host.hidesMedia = false
        try await withOpenInfo(model, chat, host: host) { controller, _ in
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
        try await withOpenInfo(model, chat, host: host) { controller, _ in
            defer { model.holdsGalleryReads = false }
            var unsent = Set<UUID>()
            // What each action was issued on, and the item's state then.
            let saves = SaveLog()
            var pins: [(id: String, goneThen: Bool)] = []
            @MainActor func gone(_ message: UUID) -> Bool { unsent.contains(message) || host.covered.contains(message) }
            @MainActor func pick() -> ChatGalleryItem? {
                let listed = controller.listedForTest.sorted { $0.id < $1.id }
                return listed.isEmpty ? nil : listed[Int.random(in: 0..<listed.count, using: &random)]
            }
            @MainActor func settle(_ step: Int) async throws {
                model.holdsGalleryReads = false
                try await until(
                    controller,
                    "seed \(seed) step \(step) settles (reading=\(controller.readingForTest) held=\(controller.heldForTest) presenting=\(controller.leaseForTest.presenting) unansweredSaves=\(saves.entries.filter { $0.answer == nil }.count))",
                    each: {
                        controller.view.layoutIfNeeded()
                        controller.collectionView.layoutIfNeeded()
                    }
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
    }

    /// A photo covered in the visit after its decode tasks have passed every main-actor check and
    /// entered their detached closures has its revocable tickets invalidated synchronously on the
    /// visit revision (`host.changed`), so tile stand-in, tile picture, and viewer full decodes
    /// enter no decoder, deliver and assign no image, and cache nothing (independent review 13;
    /// review round 1, 3.3–3.4; review round 2, 3.2–3.3; review round 3, 3.1).
    @MainActor @Test func aDecodeAsksTheVisitAsItBegins() async throws {
        let model = MessagesFixtureModel(.media)
        let chat = MessagesFixtureModel.MediaConversation.photos
        let host = StubHost()
        host.hidesMedia = false
        try await withOpenInfo(model, chat, host: host) { controller, _ in
            defer {
                controller.holdsDecodesForTest = false
                controller.heldDecodeMediaIDForTest = nil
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
            #expect(!controller.mayDecodeForTest("not-listed"), "never listed: no picture")
            #expect(controller.decodesStartedForTest(coveredMedia.id) == .init(), "below the fold: no decode scheduled yet")
            #expect(controller.decoderEntriesForTest(coveredMedia.id) == .init(), "below the fold: no decoder entry yet")
            #expect(!controller.hasCachedPictureForTest(coveredMedia), "below the fold: nothing cached yet")

            // Open the viewer on an uncovered photo first while decodes run freely.
            controller.tapForTest(openItem.id)
            try await until(controller, "the viewer opens") {
                controller.viewerForTest != nil && !controller.leaseForTest.presenting
            }
            let viewer = try #require(controller.viewerForTest)
            #expect(viewer.pageToForTest(openMedia.id), "viewer shows uncovered photo")
            #expect(controller.decodesStartedForTest(openMedia.id).viewerFull > 0, "viewer starts full decode for uncovered photo")

            // Hold accepted decode tasks inside their detached closures (past every main-actor check,
            // before checking `ticket.isValid` and entering the decoder), then request tile stand-in,
            // tile picture, and viewer full picture while still uncovered.
            controller.heldDecodeMediaIDForTest = coveredMedia.id
            controller.holdsDecodesForTest = true
            #expect(controller.scrollToItemForTest(coveredItem.id), "uncovered tile scrolled on screen")
            let tileCell = try #require(controller.cellForTest(coveredItem.id) as? ChatGalleryTileCell)
            #expect(viewer.pageToForTest(coveredMedia.id), "paged viewer to uncovered item")
            try await until(controller, "tile thumb, tile picture, and viewer full decodes are held inside detached closures") {
                let held = controller.decodesHeldForTest(coveredMedia.id)
                return held.thumb >= 2 && held.load >= 1 && held.viewerFull >= 1
            }
            #expect(controller.decoderEntriesForTest(coveredMedia.id) == .init(), "held before any decoder entry")
            #expect(controller.imagesDeliveredForTest(coveredMedia.id) == .init(), "no image delivered while held")

            // Cover the item in the live visit and signal the visit revision while every decode is
            // already inside its detached closure past every main-actor check: tickets are invalidated
            // synchronously on main.
            host.covered = [coveredItem.message]
            host.changed?()
            #expect(!controller.mayDecodeForTest(coveredMedia.id), "covered in live visit: gate refuses")
            #expect(controller.mayDecodeForTest(openMedia.id), "uncovered item may still decode")

            // Release the detached holds: every detached closure checks `ticket.isValid` at entry,
            // skips decoding, returns nil, and delivers/caches nothing.
            controller.holdsDecodesForTest = false
            try await until(controller, "all held detached decodes finish refused without entering any decoder") {
                let refused = controller.decodesRefusedForTest(coveredMedia.id)
                return controller.activeDecodesForTest(coveredMedia.id) == 0
                    && refused.thumb >= 2 && refused.load >= 1 && refused.viewerFull >= 1
                    && controller.presentedViewController == nil
            }
            #expect(controller.decoderEntriesForTest(coveredMedia.id) == .init(), "zero decoder entries after cover inside detached closure")
            #expect(controller.imagesDeliveredForTest(coveredMedia.id) == .init(), "zero images delivered for newly covered photo")
            #expect(!controller.hasCachedPictureForTest(coveredMedia), "nothing cached for newly covered photo")
            let leftList = !controller.listedForTest.contains { $0.id == coveredItem.id }
            #expect(leftList, "covered item left the list")
            if tileCell.tile.item?.id == coveredMedia.id {
                #expect(tileCell.tile.imageView.image == nil, "tile received no image")
            }
            #expect(viewer.pageImageForTest(coveredMedia.id) == nil, "viewer page received no image")
        }
    }

    /// A previously decoded and cached picture is never delivered to a tile or viewer page once
    /// the live visit covers its message, even before Info observes the visit change
    /// (review round 2, 3.2–3.3).
    @MainActor @Test func aCachedPictureIsNotDeliveredOnceCovered() async throws {
        let model = MessagesFixtureModel(.media)
        let chat = MessagesFixtureModel.MediaConversation.photos
        let host = StubHost()
        host.hidesMedia = false
        try await withOpenInfo(model, chat, host: host) { controller, _ in
            let openCandidate = controller.listedForTest.first {
                $0.media?.kind == .photo && $0.media?.state == .ready && $0.media?.file != nil && controller.cellForTest($0.id) != nil
            }
            let openItem = try #require(openCandidate)
            let openMedia = try #require(openItem.media)
            let targetCandidate = controller.listedForTest
                .filter {
                    $0.message != openItem.message && $0.media?.kind == .photo && $0.media?.state == .ready
                        && $0.media?.file != nil && $0.media?.thumb != nil && controller.cellForTest($0.id) == nil
                }
                .min { $0.date < $1.date }
            let targetItem = try #require(targetCandidate)
            let targetMedia = try #require(targetItem.media)

            // Decode and cache the photo on its tile while uncovered.
            #expect(controller.scrollToItemForTest(targetItem.id))
            try await until(controller, "uncovered photo decodes and caches its tile picture", each: {
                controller.view.layoutIfNeeded()
                controller.collectionView.layoutIfNeeded()
            }) {
                controller.decoderEntriesForTest(targetMedia.id).load > 0
                    && controller.activeDecodesForTest(targetMedia.id) == 0
                    && controller.hasCachedPictureForTest(targetMedia)
                    && (controller.cellForTest(targetItem.id) as? ChatGalleryTileCell)?.tile.imageView.image != nil
            }

            // Scroll back to top so the tile leaves the screen, open the viewer and decode the photo on
            // its viewer page while uncovered too, then page away so its viewer cell leaves the screen.
            controller.collectionView.contentOffset.y = 0
            controller.view.layoutIfNeeded()
            controller.collectionView.layoutIfNeeded()
            try #require(controller.cellForTest(targetItem.id) == nil, "tile left the screen before cover")

            controller.tapForTest(openItem.id)
            try await until(controller, "the viewer opens") {
                controller.viewerForTest != nil && !controller.leaseForTest.presenting
            }
            let viewer = try #require(controller.viewerForTest)
            #expect(viewer.pageToForTest(targetMedia.id))
            try await until(controller, "uncovered viewer page decodes its picture") {
                controller.decoderEntriesForTest(targetMedia.id).viewerFull > 0
                    && controller.activeDecodesForTest(targetMedia.id) == 0
                    && viewer.pageImageForTest(targetMedia.id) != nil
            }
            #expect(viewer.pageToForTest(openMedia.id))
            let entriesBeforeCover = controller.decoderEntriesForTest(targetMedia.id)

            // Cover the message in the live visit without telling Info.
            host.covered = [targetItem.message]
            #expect(!controller.mayDecodeForTest(targetMedia.id))
            #expect(controller.hasCachedPictureForTest(targetMedia), "cache still holds the earlier image")

            // Redisplay the tile and viewer page: cache delivery is gated, so no image is assigned and
            // no new decode enters.
            #expect(controller.scrollToItemForTest(targetItem.id))
            let redisplayedTile = try #require(controller.cellForTest(targetItem.id) as? ChatGalleryTileCell)
            #expect(redisplayedTile.tile.imageView.image == nil, "cached image is not delivered to newly covered tile")
            #expect(viewer.pageToForTest(targetMedia.id))
            #expect(viewer.pageImageForTest(targetMedia.id) == nil, "cached image is not delivered to newly covered viewer page")
            #expect(controller.decoderEntriesForTest(targetMedia.id) == entriesBeforeCover)
            try await bounded("viewer closes") { done in
                viewer.dismiss(animated: false) { done() }
            }
        }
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
        try await withOpenInfo(model, chat, host: host) { controller, _ in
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
    }

    /// The viewer's next page returns even when the page's list apply lands before the viewer
    /// registers its continuation (review round 1, 3.5).
    @MainActor @Test func theViewersNextPageArrivesWhenTheListAppliesFirst() async throws {
        let model = MessagesFixtureModel(.gallery)
        let chat = MessagesFixtureModel.GalleryConversation.crew
        let host = StubHost()
        host.hidesMedia = false
        try await withOpenInfo(model, chat, host: host) { controller, _ in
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
        }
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
            try await withOpenInfo(model, chat, host: host) { controller, _ in
                defer { model.holdsGalleryReads = false }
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
            }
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
        try await withOpenInfo(model, chat, host: host) { controller, _ in
            // The Links tab (an address is always here to share), one listed but not on screen.
            controller.pickForTest(.links)
            try await until(controller, "the Links tab is listed", each: {
                controller.view.layoutIfNeeded()
                controller.collectionView.layoutIfNeeded()
            }) {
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
        }
    }

    /// A link's tap hands the chat a check that the item is still there, asked once Info has
    /// closed: an edit that takes the address out meanwhile opens nothing (independent review 9).
    @MainActor @Test func aLinkEditedOutWhileInfoClosesDoesNotOpen() async throws {
        let model = MessagesFixtureModel(.gallery)
        let chat = MessagesFixtureModel.GalleryConversation.crew
        let host = StubHost()
        host.hidesMedia = false
        try await withOpenInfo(model, chat, host: host) { controller, _ in
            controller.pickForTest(.links)
            let address = "https://alltrails.com/trail/tam"
            try await until(controller, "the chat's own link is listed", each: {
                controller.view.layoutIfNeeded()
                controller.collectionView.layoutIfNeeded()
            }) {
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
    }

    /// An edit that takes the address out while the link's check is reading opens nothing: the
    /// check reads again when the model changed under it, as the gate does (independent review
    /// 10).
    @MainActor @Test func aLinkEditedOutDuringItsCheckDoesNotOpen() async throws {
        let model = MessagesFixtureModel(.gallery)
        let chat = MessagesFixtureModel.GalleryConversation.crew
        let host = StubHost()
        host.hidesMedia = false
        try await withOpenInfo(model, chat, host: host) { controller, _ in
            defer { model.holdsGalleryReads = false }
            controller.pickForTest(.links)
            let address = "https://alltrails.com/trail/tam"
            try await until(controller, "the chat's own link is listed", each: {
                controller.view.layoutIfNeeded()
                controller.collectionView.layoutIfNeeded()
            }) {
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
        try await withOpenInfo(model, chat, host: host) { controller, _ in
            defer { model.holdsGalleryReads = false }
            controller.pickForTest(.links)
            try await until(controller, "the chat's link and card are listed", each: {
                controller.view.layoutIfNeeded()
                controller.collectionView.layoutIfNeeded()
            }) {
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
        }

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
        try await withWindow(root: messages) { messagesWindow in
            let conversation = ConversationViewController(conversation: chat, model: model2, host: messages)
            conversation.loadViewIfNeeded()
            conversation.view.frame = messagesWindow.bounds
            conversation.view.layoutIfNeeded()
            let bridge = ChatGalleryBridge(messages: messages, conversation: conversation)

            let linkInfo = ChatInfoViewController(state: ChatInfoState(model: model2, conversation: chat), host: bridge, onFold: nil)
            try await presentOver(messages, linkInfo)
            linkInfo.pickForTest(.links)
            try await until(linkInfo, "link is listed in presented Info", each: {
                linkInfo.view.layoutIfNeeded()
                linkInfo.collectionView.layoutIfNeeded()
            }) {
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
            try await presentOver(messages, cardInfo)
            cardInfo.pickForTest(.links)
            try await until(cardInfo, "card is listed in presented Info", each: {
                cardInfo.view.layoutIfNeeded()
                cardInfo.collectionView.layoutIfNeeded()
            }) {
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
    }

    /// Share open for one address closes when an edit takes that address out, though its message
    /// stays listed with another (independent review 10: what is open follows its item, not its
    /// message).
    @MainActor @Test func shareClosesWhenItsAddressIsEditedOut() async throws {
        let model = MessagesFixtureModel(.gallery)
        let chat = MessagesFixtureModel.GalleryConversation.crew
        let host = StubHost()
        host.hidesMedia = false
        try await withOpenInfo(model, chat, host: host) { controller, _ in
            let first = "https://alltrails.com/trail/tam", second = "https://example.org/route"
            controller.pickForTest(.links)
            try await until(controller, "the chat's own link is listed", each: {
                controller.view.layoutIfNeeded()
                controller.collectionView.layoutIfNeeded()
            }) {
                controller.selectedTab == .links && !controller.readingForTest
                    && controller.listedForTest.contains { $0.link?.url.absoluteString == first }
            }
            let foundMessage = controller.listedForTest.first { $0.link?.url.absoluteString == first }?.message
            let message = try #require(foundMessage)
            #expect(await model.edit(message, text: "Map \(first) and \(second)", mentions: [], in: chat))
            try await until(controller, "both addresses are listed", each: {
                controller.view.layoutIfNeeded()
                controller.collectionView.layoutIfNeeded()
            }) {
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
        try await withOpenInfo(model, chat, host: host) { controller, _ in
            defer { model.holdsGalleryReads = false }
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
        }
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
        try await withOpenInfo(model, chat, host: host) { controller, _ in
            defer {
                model.holdsGalleryReads = false
                controller.holdsLinkDecodesForTest = false
            }
            controller.holdsLinkDecodesForTest = true
            controller.pickForTest(.links)
            try await until(controller, "the links are listed", each: {
                controller.view.layoutIfNeeded()
                controller.collectionView.layoutIfNeeded()
            }) {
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
        try await withOpenInfo(model, chat, host: host) { controller, _ in
            if tab != .media { controller.pickForTest(tab) }
            try await until(controller, "the tab's first page", each: {
                controller.view.layoutIfNeeded()
                controller.collectionView.layoutIfNeeded()
            }) {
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
                controller.view.layoutIfNeeded()
                list.layoutIfNeeded()
                list.contentOffset.y = max(0, list.contentSize.height - list.bounds.height)
                list.layoutIfNeeded()
                try await until(controller, "the next page joins", each: {
                    controller.view.layoutIfNeeded()
                    list.layoutIfNeeded()
                }) {
                    controller.listedForTest.count > before || controller.tabAtEndForTest
                }
                pages += 1
                try #require(pages <= expected.count / MessagesFixtureModel.galleryPageSize + 2, "no more pages than the tab has")
            }
            let listed = controller.listedForTest.map(\.id)
            #expect(listed.count == Set(listed).count, "each item once")
            #expect(Set(listed) == expected, "every item listed")
        }
    }

    /// A tap during a read again never feels slow, and no landing or pin move holds a scroll frame
    /// (lead): with 2,400+ of Trail Crew's photos and videos loaded, pins and unpins go through
    /// `pinForTest` (the menu's path, driving `pinMotion` and `movePinned` through animation
    /// application and layout), covering a page that brings an older month, a last unpin, a first
    /// pin (pinned section empty before), a held media tap that opens the viewer during a landing,
    /// a new month landing after midnight across a clock change, an unsend that empties a month,
    /// and random pin, unpin and download rounds. Through every round no pass over the whole list
    /// runs on the main thread, and the worst hold and worst landing main-thread CPU (pin moves
    /// included) stay under 8.3 ms.
    @MainActor @Test(arguments: [7, 8] as [UInt64])
    func aHeldTapAndAReadAgainStayUnderAFrameOnTheLargeGallery(_ seed: UInt64) async throws {
        var random = SplitMix(seed: seed &* 0x2545_f491)
        let model = MessagesFixtureModel(.gallery)
        let chat = MessagesFixtureModel.GalleryConversation.crew
        let host = StubHost()
        host.hidesMedia = false
        await model.picturesWritten()
        // One own photo in its own month (January 2027, newer than Trail Crew's 18 months):
        // already loaded before the rounds so unsending it empties an existing month section, and
        // advancing the clock into February 2027 inserts a brand-new month before January 2027.
        let soloFile = try #require(model.galleryPhotoFiles.first)
        let soloDate = try #require(Calendar.current.date(from: DateComponents(year: 2027, month: 1, day: 15, hour: 12)))
        var clockNow = try #require(Calendar.current.date(from: DateComponents(year: 2027, month: 1, day: 31, hour: 23, minute: 59)))
        let soloMessageID = UUID()
        let soloMedia = ChatMedia(id: "\(soloMessageID.uuidString)/0", index: 0, kind: .photo, aspect: 1, file: soloFile, state: .ready)
        var history = model.messages(in: chat)
        var soloMessage = ChatMessage(
            id: soloMessageID, sender: model.me, isOwn: true, text: "", date: soloDate, canUnsend: true
        )
        soloMessage.media = [soloMedia]
        history.append(soloMessage)
        model.replaceHistory(history, in: chat)

        try await withOpenInfo(model, chat, host: host, now: { clockNow }) { controller, _ in
            controller.measuresLayoutForTest = true

            // Load most pages (~2,040+ items), leaving the tail pages so the first measured round
            // brings a brand-new older month onto an already-large gallery.
            var pages = 0
            while controller.listedForTest.count < 2_040 && !controller.tabAtEndForTest {
                let before = controller.listedForTest.count
                let list = controller.collectionView!
                controller.view.layoutIfNeeded()
                list.layoutIfNeeded()
                list.contentOffset.y = max(0, list.contentSize.height - list.bounds.height)
                list.layoutIfNeeded()
                try await until(controller, "the next page joins", each: {
                    controller.view.layoutIfNeeded()
                    list.layoutIfNeeded()
                }) {
                    controller.listedForTest.count > before || controller.tabAtEndForTest
                }
                pages += 1
                try #require(pages <= 40, "no more pages than the tab has")
            }
            try #require(!controller.tabAtEndForTest, "at least one older-month page remains")
            controller.collectionView.contentOffset.y = 0
            controller.view.layoutIfNeeded()
            controller.collectionView.layoutIfNeeded()
            try await until(controller, "setup settles before measured rounds", each: {
                controller.view.layoutIfNeeded()
                controller.collectionView.layoutIfNeeded()
            }) {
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
                controller.view.layoutIfNeeded()
                list.layoutIfNeeded()
                list.contentOffset.y = max(0, list.contentSize.height - list.bounds.height)
                list.layoutIfNeeded()
                try await until(controller, "older-month page joins", each: {
                    controller.view.layoutIfNeeded()
                    list.layoutIfNeeded()
                }) {
                    controller.listedForTest.count > before || controller.tabAtEndForTest
                }
                pages += 1
                try #require(pages <= 40, "no more pages than the tab has")
            }
            try await until(controller, "older-month page settles", each: {
                controller.view.layoutIfNeeded()
                controller.collectionView.layoutIfNeeded()
            }) {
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
            controller.collectionView.layoutIfNeeded()
            try await until(controller, "top tiles settle", each: {
                controller.view.layoutIfNeeded()
                controller.collectionView.layoutIfNeeded()
            }) {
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
                try await until(controller, "unpin \(item.id) move applies", each: {
                    controller.view.layoutIfNeeded()
                    controller.collectionView.layoutIfNeeded()
                }) {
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
                try await until(controller, "first pin move applies and Save runs", each: {
                    controller.view.layoutIfNeeded()
                    controller.collectionView.layoutIfNeeded()
                }) {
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
                try await until(controller, "held media tap opens viewer during landing", each: {
                    controller.view.layoutIfNeeded()
                    controller.collectionView.layoutIfNeeded()
                }) {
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

            // Structural round 5: clock advances across midnight from January 2027 to February 2027
            // and a new February photo arrives on the 2,400-item gallery, inserting the new month
            // before January 2027 via steps under 8.3 ms with `wholeListPassesForTest` flat.
            let jan2027 = ChatGalleryRules.Month(year: 2027, month: 1)
            let feb2027 = ChatGalleryRules.Month(year: 2027, month: 2)
            try #require(!controller.sectionIdentifiersForTest.contains(.month(.media, feb2027)), "February 2027 not yet present")
            try #require(controller.sectionIdentifiersForTest.contains(.month(.media, jan2027)), "January 2027 present before rollover")
            do {
                let appliesBefore = controller.readAgainAppliesForTest.count
                let listAppliesBefore = controller.listAppliesForTest.count
                let passes = controller.wholeListPassesForTest
                let febMessageID = UUID()
                clockNow = try #require(Calendar.current.date(from: DateComponents(year: 2027, month: 2, day: 1, hour: 0, minute: 5)))
                let febMedia = ChatMedia(id: "\(febMessageID.uuidString)/0", index: 0, kind: .photo, aspect: 1, file: soloFile, state: .ready)
                var febMessage = ChatMessage(
                    id: febMessageID, sender: model.me, isOwn: true, text: "", date: clockNow, canUnsend: true
                )
                febMessage.media = [febMedia]
                var updatedHistory = model.messages(in: chat)
                updatedHistory.append(febMessage)
                model.replaceHistory(updatedHistory, in: chat)
                #expect(controller.readingForTest, "month rollover: read is due")
                let target = saveable[Int.random(in: 0..<saveable.count, using: &random)].id
                var answer: Bool?
                controller.saveForTest(target) { answer = $0 }
                #expect(controller.heldForTest == 1, "month rollover: Save is held")
                try await until(controller, "month rollover lands at 2,400+ items", each: {
                    controller.view.layoutIfNeeded()
                    controller.collectionView.layoutIfNeeded()
                }) {
                    answer != nil && !controller.readingForTest && controller.heldForTest == 0
                        && controller.readAgainAppliesForTest.count > appliesBefore
                }
                #expect(answer == true)
                let hasFebItem = controller.listedForTest.contains { $0.message == febMessageID }
                #expect(hasFebItem, "February 2027 photo listed after rollover")
                let sections = controller.sectionIdentifiersForTest
                let febIndex = try #require(sections.firstIndex(of: .month(.media, feb2027)), "February 2027 section inserted")
                let janIndex = try #require(sections.firstIndex(of: .month(.media, jan2027)), "January 2027 section kept")
                #expect(febIndex < janIndex, "February 2027 inserted before January 2027")
                #expect(controller.wholeListPassesForTest == passes, "month rollover: no whole-list pass on main")
                let rolloverBySection = controller.listAppliesForTest.dropFirst(listAppliesBefore).allSatisfy(\.bySection)
                #expect(rolloverBySection, "month rollover landed via steps")
                let rolloverCPU = try #require(controller.readAgainCPUForTest.last)
                #expect(rolloverCPU < Duration.microseconds(8_300), "month rollover CPU \(rolloverCPU) under 8.3 ms")
            }

            // Structural round 6: an unsend that empties a month section, with a held Save.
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
                try await until(controller, "unsend emptying month lands", each: {
                    controller.view.layoutIfNeeded()
                    controller.collectionView.layoutIfNeeded()
                }) {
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
                try await until(controller, "round \(round): the action ran and the landing applied", each: {
                    controller.view.layoutIfNeeded()
                    controller.collectionView.layoutIfNeeded()
                }) {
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
            #expect(controller.pinMoveCPUForTest.count == controller.pinMovesAppliedForTest, "every applied pin move recorded a CPU sample")
            #expect(controller.pinMovesDiscardedForTest == 0, "no pin move was discarded")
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
    }

    /// With Hide Media enabled on Trail Crew's 2,400-item gallery and connected through the real
    /// `ChatGalleryBridge` + `ConversationViewController` + `HiddenVisit.noteElsewhereChanges`,
    /// incremental notes keep every landing, pin move, and held action under 8.3 ms of main-thread
    /// CPU with zero whole-list passes on main (review round 2, 3.5).
    @MainActor @Test func aHeldTapAndAReadAgainStayUnderAFrameWithHideMedia() async throws {
        var random = SplitMix(seed: 0x2545_f499)
        let model = MessagesFixtureModel(.gallery)
        let chat = MessagesFixtureModel.GalleryConversation.crew
        await model.picturesWritten()
        model.setHidesMedia(true, for: chat)

        // One own photo in its own month (January 2027) so unsending it empties an existing month.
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
        try #require(model.summary(chat)?.hidesMedia == true)

        // Exact workload counts from Trail Crew's `.media` fixture (2,400 gallery-only items +
        // `soloMessage` = 2,401 listed; every distinct gallery-only media message tracked in
        // `mediaElsewhere`): require the full workload before taking any baseline or measurement.
        let loadedHere = Set(model.messages(in: chat).map(\.id))
        var expectedItems = [ChatGalleryItem]()
        var cursor: ChatGalleryCursor?
        repeat {
            let page = await model.galleryPage(.media, in: chat, after: cursor, includeHidden: true)
            expectedItems += page.items
            cursor = page.next
        } while cursor != nil
        let expectedListed = expectedItems.count
        let expectedTracked = Set(expectedItems.lazy.map(\.message).filter { !loadedHere.contains($0) })
        try #require(expectedListed == 2_401, "Trail Crew fixture has 2,400 gallery-only media plus soloMessage")
        // Full workload, not a loosened check: Trail Crew's 2,400 gallery-only media share 1,200
        // messages (two attachments each: `Self.id(400_000 + i / 2)` in `MessagesFixtures+Gallery.swift:267`),
        // and the visit tracks messages, not attachments, so 1,200 is every one. The 2,401 listed count
        // measures the 2,400 media, and later asserts require `mediaElsewhere == expectedTracked` exactly.
        try #require(expectedTracked.count >= 1_200, "Trail Crew fixture tracks all gallery-only media messages")

        let messages = MessagesViewController(model: model, style: .pane)
        try await withWindow(root: messages) { messagesWindow in
            let conversation = ConversationViewController(conversation: chat, model: model, host: messages)
            conversation.loadViewIfNeeded()
            conversation.view.frame = messagesWindow.bounds
            conversation.view.layoutIfNeeded()
            // Confirmed owner showing the chat's loaded media (`soloMessage`), so `mayShow` stays open
            // across synchronous `noteItems()` in `showAllForTest()` without prompting Face ID.
            conversation.hiddenVisit.confirm()
            conversation.showAllHidden()
            let bridge = ChatGalleryBridge(messages: messages, conversation: conversation)

            let controller = ChatInfoViewController(state: ChatInfoState(model: model, conversation: chat), host: bridge, onFold: nil)
            controller.shareSheetForTest = { ShareStandIn(item: $0) }
            controller.quickLookForTest = { QuickLookStandIn(url: $0) }
            try await presentOver(messages, controller)
            controller.measuresLayoutForTest = true

            // Wait for the initial covered page to land and note into the real visit, then Show All.
            try await until(controller, "Hide Media initial page settles and notes", each: {
                controller.view.layoutIfNeeded()
                controller.collectionView.layoutIfNeeded()
            }) {
                controller.coverListed && !controller.readingForTest && controller.pageReadsForTest == 0
                    && !conversation.hiddenVisit.mediaElsewhere.isEmpty
            }
            let initialListed = controller.listedForTest.count
            controller.showAllForTest()
            try await until(controller, "initial Show All lists loaded Hide Media items", each: {
                controller.view.layoutIfNeeded()
                controller.collectionView.layoutIfNeeded()
            }) {
                controller.listedForTest.count > initialListed && !controller.readingForTest
            }

            // Load and reveal every page of Trail Crew's `.media` tab so the full 2,400-item fixture is
            // listed and tracked in the real visit before any baseline or measurement.
            var pages = 0
            while !controller.tabAtEndForTest
                || controller.listedForTest.count < expectedListed
                || conversation.hiddenVisit.mediaElsewhere != expectedTracked {
                let list = controller.collectionView!
                if !controller.tabAtEndForTest {
                    let trackedBefore = conversation.hiddenVisit.mediaElsewhere.count
                    let listedBefore = controller.listedForTest.count
                    try await until(controller, "Hide Media page joins and notes", each: {
                        controller.view.layoutIfNeeded()
                        list.layoutIfNeeded()
                        if conversation.hiddenVisit.mediaElsewhere.count == trackedBefore
                            && controller.listedForTest.count == listedBefore
                            && controller.pageReadsForTest == 0 && !controller.tabAtEndForTest {
                            list.contentOffset.y = max(0, list.contentSize.height - list.bounds.height)
                            list.layoutIfNeeded()
                        }
                    }) {
                        (conversation.hiddenVisit.mediaElsewhere.count > trackedBefore
                            || controller.listedForTest.count > listedBefore
                            || controller.tabAtEndForTest)
                            && !controller.readingForTest && controller.pageReadsForTest == 0
                    }
                }
                if !conversation.hiddenVisit.mediaElsewhere.isSubset(of: conversation.hiddenVisit.shown) {
                    let listedBeforeShowAll = controller.listedForTest.count
                    controller.showAllForTest()
                    // `showAllHidden` updates `hiddenVisit.shown` synchronously while
                    // `ChatGalleryBridge.galleryObserveVisit` delivers `controller.update()` on a
                    // later turn; wait until the newly revealed items are actually listed.
                    try await until(controller, "Show All lists newly paged Hide Media items", each: {
                        controller.view.layoutIfNeeded()
                        controller.collectionView.layoutIfNeeded()
                    }) {
                        conversation.hiddenVisit.mediaElsewhere.isSubset(of: conversation.hiddenVisit.shown)
                            && controller.listedForTest.count > listedBeforeShowAll
                            && !controller.readingForTest
                    }
                }
                pages += 1
                try #require(pages <= 40, "no more pages than the tab has")
            }
            controller.collectionView.contentOffset.y = 0
            controller.view.layoutIfNeeded()
            controller.collectionView.layoutIfNeeded()
            try await until(controller, "full Hide Media gallery settles before measured rounds", each: {
                controller.view.layoutIfNeeded()
                controller.collectionView.layoutIfNeeded()
            }) {
                controller.tabAtEndForTest
                    && controller.listedForTest.count == expectedListed
                    && conversation.hiddenVisit.mediaElsewhere == expectedTracked
                    && !controller.readingForTest && controller.pageReadsForTest == 0
                    && !controller.listedForTest.contains { $0.media?.state == .loading }
            }
            try #require(controller.listedForTest.count == expectedListed, "all \(expectedListed) Hide Media items listed before measurement")
            try #require(conversation.hiddenVisit.mediaElsewhere == expectedTracked, "all \(expectedTracked.count) Hide Media messages tracked before measurement")

            let passesStart = controller.wholeListPassesForTest
            let appliesStart = controller.readAgainAppliesForTest.count
            let holdsStart = controller.holdsForTest.count
            let listAppliesStart = controller.listAppliesForTest.count

            let listed = controller.listedForTest
            let saveable = listed.filter {
                $0.message != soloMessageID && $0.media?.state == .ready && $0.media?.file != nil
            }.sorted { $0.id < $1.id }
            let pinnable = listed.filter {
                $0.message != soloMessageID && !$0.isPinned && $0.media?.state != .unavailable
            }.sorted { $0.id < $1.id }
            try #require(saveable.count >= 12 && pinnable.count >= 12)

            // Unpin every pinned item, then pin one with a held Save, then unsend `soloMessage`, then
            // random pin/unpin rounds with held Saves — all through the real bridge with Hide Media on.
            let initialPins = listed.filter(\.isPinned).sorted { $0.id < $1.id }
            try #require(!initialPins.isEmpty)
            for item in initialPins {
                let movesBefore = controller.pinMovesAppliedForTest
                controller.pinForTest(item.id, false)
                try await until(controller, "Hide Media unpin \(item.id) applies", each: {
                    controller.view.layoutIfNeeded()
                    controller.collectionView.layoutIfNeeded()
                }) {
                    !controller.readingForTest && controller.pinMovesAppliedForTest > movesBefore
                }
            }
            // Collapsing `.pinned(.media)` under Hide Media's `.coverRow` can pull a `.remote` photo
            // tile onto screen; wait for any auto-triggered download to settle (still measured) so
            // its completion does not race a later pin move's off-main plan.
            try await until(controller, "Hide Media auto-downloads settle after unpinning", each: {
                controller.view.layoutIfNeeded()
                controller.collectionView.layoutIfNeeded()
            }) {
                !controller.readingForTest && !controller.listedForTest.contains { $0.media?.state == .loading }
            }
            var pinnedHere = [ChatGalleryItem]()
            let firstPin = pinnable.first { controller.cellForTest($0.id) != nil } ?? pinnable[0]
            do {
                let movesBefore = controller.pinMovesAppliedForTest
                controller.pinForTest(firstPin.id, true)
                let target = saveable[Int.random(in: 0..<saveable.count, using: &random)].id
                var answer: Bool?
                controller.saveForTest(target) { answer = $0 }
                #expect(controller.heldForTest == 1)
                try await until(controller, "Hide Media first pin and Save apply", each: {
                    controller.view.layoutIfNeeded()
                    controller.collectionView.layoutIfNeeded()
                }) {
                    answer != nil && !controller.readingForTest && controller.heldForTest == 0
                        && controller.pinMovesAppliedForTest > movesBefore
                }
                #expect(answer == true)
                pinnedHere.append(firstPin)
            }
            do {
                let appliesBefore = controller.readAgainAppliesForTest.count
                model.unsend(soloMessageID, in: chat)
                let target = saveable[Int.random(in: 0..<saveable.count, using: &random)].id
                var answer: Bool?
                controller.saveForTest(target) { answer = $0 }
                #expect(controller.heldForTest == 1)
                try await until(controller, "Hide Media unsend lands", each: {
                    controller.view.layoutIfNeeded()
                    controller.collectionView.layoutIfNeeded()
                }) {
                    answer != nil && !controller.readingForTest && controller.heldForTest == 0
                        && controller.readAgainAppliesForTest.count > appliesBefore
                }
                #expect(answer == true)
            }
            let rounds = 6
            for round in 0..<rounds {
                let movesBefore = controller.pinMovesAppliedForTest
                if !pinnedHere.isEmpty, Bool.random(using: &random) {
                    controller.pinForTest(pinnedHere.removeLast().id, false)
                } else {
                    var at = Int.random(in: 0..<pinnable.count, using: &random)
                    while pinnedHere.contains(where: { $0.id == pinnable[at].id }) { at = (at + 1) % pinnable.count }
                    let other = pinnable[at]
                    pinnedHere.append(other)
                    controller.pinForTest(other.id, true)
                }
                let target = saveable[Int.random(in: 0..<saveable.count, using: &random)].id
                var answer: Bool?
                controller.saveForTest(target) { answer = $0 }
                #expect(controller.heldForTest == 1)
                try await until(controller, "Hide Media round \(round) lands", each: {
                    controller.view.layoutIfNeeded()
                    controller.collectionView.layoutIfNeeded()
                }) {
                    answer != nil && !controller.readingForTest && controller.heldForTest == 0
                        && controller.pinMovesAppliedForTest > movesBefore
                }
                #expect(answer == true)
            }

            let frame = Duration.microseconds(8_300)
            let holdsCPU = Array(controller.holdsCPUForTest.dropFirst(holdsStart))
            let appliesCPU = Array(controller.readAgainCPUForTest.dropFirst(appliesStart))
            let listApplies = Array(controller.listAppliesForTest.dropFirst(listAppliesStart))
            #expect(controller.listedForTest.count == expectedListed - 1, "all 2,400 gallery-only Hide Media items remain listed")
            #expect(conversation.hiddenVisit.mediaElsewhere == expectedTracked, "real visit tracks all \(expectedTracked.count) Hide Media messages")
            #expect(controller.wholeListPassesForTest == passesStart, "Hide Media rounds: zero whole-list passes on main")
            let allBySection = listApplies.allSatisfy(\.bySection)
            #expect(allBySection, "Hide Media rounds: no landing fell back to a whole-list apply")
            #expect(controller.pinMoveCPUForTest.count == controller.pinMovesAppliedForTest, "every applied pin move recorded a CPU sample")
            #expect(controller.pinMovesDiscardedForTest == 0)
            #expect(!holdsCPU.isEmpty && !appliesCPU.isEmpty)
            let worstHoldCPU = holdsCPU.max() ?? .zero
            let worstApplyCPU = appliesCPU.max() ?? .zero
            print("gallery 3000 hide-media bridge: \(holdsCPU.count) holds (worst CPU \(worstHoldCPU)); \(appliesCPU.count) landings (worst CPU \(worstApplyCPU)) over \(conversation.hiddenVisit.mediaElsewhere.count) tracked media")
            #expect(worstHoldCPU < frame, "Hide Media worst hold CPU \(worstHoldCPU)")
            #expect(worstApplyCPU < frame, "Hide Media worst landing CPU \(worstApplyCPU)")
        }
    }

    /// First-page, inactive-tab and stale-page landings compute the visit's notes off the main
    /// thread rather than scanning all previously loaded tabs in synchronous `noteItems()`
    /// (review round 1, 3.1).
    @MainActor @Test func noteItemsRunsOffMainOnEveryLanding() async throws {
        let model = MessagesFixtureModel(.gallery)
        let chat = MessagesFixtureModel.GalleryConversation.crew
        let host = StubHost()
        host.hidesMedia = false
        try await withOpenInfo(model, chat, host: host) { controller, _ in
            defer { model.holdsGalleryReads = false }
            var pages = 0
            while !controller.tabAtEndForTest {
                let before = controller.listedForTest.count
                let list = controller.collectionView!
                controller.view.layoutIfNeeded()
                list.layoutIfNeeded()
                list.contentOffset.y = max(0, list.contentSize.height - list.bounds.height)
                list.layoutIfNeeded()
                try await until(controller, "media page joins", each: {
                    controller.view.layoutIfNeeded()
                    list.layoutIfNeeded()
                }) {
                    controller.listedForTest.count > before || controller.tabAtEndForTest
                }
                pages += 1
                try #require(pages <= 40, "no more pages than the tab has")
            }
            try #require(controller.listedForTest.count >= 2_400, "all 2,400 media loaded")
            controller.collectionView.contentOffset.y = 0
            controller.view.layoutIfNeeded()
            controller.collectionView.layoutIfNeeded()
            try await until(controller, "media tab settles", each: {
                controller.view.layoutIfNeeded()
                controller.collectionView.layoutIfNeeded()
            }) {
                !controller.readingForTest && controller.pageReadsForTest == 0
                    && !controller.listedForTest.contains { $0.media?.state == .loading }
            }

            // Switch to Files and let its first page land: no synchronous `noteItems()` or whole-list pass.
            model.holdsGalleryReads = true
            controller.pickForTest(.files)
            let passesBeforeFilesFirstPage = controller.wholeListPassesForTest
            model.holdsGalleryReads = false
            try await until(controller, "Files first page lands and notes", each: {
                controller.view.layoutIfNeeded()
                controller.collectionView.layoutIfNeeded()
            }) {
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
                list.layoutIfNeeded()
                list.contentOffset.y = max(0, list.contentSize.height - list.bounds.height)
                list.layoutIfNeeded()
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
            try await until(controller, "Links first page lands and notes", each: {
                controller.view.layoutIfNeeded()
                controller.collectionView.layoutIfNeeded()
            }) {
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
                list.layoutIfNeeded()
                list.contentOffset.y = max(0, list.contentSize.height - list.bounds.height)
                list.layoutIfNeeded()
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
            try await until(controller, "stale Links page lands and refreshes off main", each: {
                controller.view.layoutIfNeeded()
                controller.collectionView.layoutIfNeeded()
            }) {
                !controller.readingForTest && controller.pageReadsForTest == 0
                    && controller.listedForTest.count > MessagesFixtureModel.galleryPageSize
                    && controller.listedForTest.contains { $0.id == linkToPin.id && $0.isPinned }
            }
            #expect(controller.wholeListPassesForTest == passesBeforeStalePage, "stale page landing ran noteItems and refresh off main")
        }
    }

    /// A landing's incremental change, applied step by step from the old list, never holds an item
    /// twice and ends at the new list: a pin moving between sections, a reorder, an item new to the
    /// list and one that left, appended older months, new sections inserted before existing months
    /// (such as advancing the clock from April to May across midnight) or between kept sections,
    /// `.coverRow` activating when an older page brings the first covered item, and kept empty
    /// sections; only a section removal or reorder returns nil (whole apply) (review round 2, 3.1;
    /// review round 3, 3.2).
    @Test func aLandingsStepsHoldEachItemOnceAndEndAtTheNewList() throws {
        typealias S = ChatInfoViewController.Section
        typealias I = ChatInfoViewController.Item
        let feb = ChatGalleryRules.Month(year: 2026, month: 2), march = ChatGalleryRules.Month(year: 2026, month: 3)
        let april = ChatGalleryRules.Month(year: 2026, month: 4), may = ChatGalleryRules.Month(year: 2026, month: 5)
        let june = ChatGalleryRules.Month(year: 2026, month: 6)
        func list(_ sections: [(S, [I])]) -> NSDiffableDataSourceSnapshot<S, I> {
            var snapshot = NSDiffableDataSourceSnapshot<S, I>()
            for (section, items) in sections {
                snapshot.appendSections([section])
                snapshot.appendItems(items, toSection: section)
            }
            return snapshot
        }
        func gallery(_ ids: [String]) -> [I] { ids.map { I.gallery($0) } }
        @discardableResult
        func applySteps(
            from old: NSDiffableDataSourceSnapshot<S, I>, to new: NSDiffableDataSourceSnapshot<S, I>
        ) throws -> [ChatInfoViewController.SectionStep] {
            let steps = try #require(ChatInfoViewController.steps(from: old, to: new))
            var sectionOrder = old.sectionIdentifiers
            var now = Dictionary(uniqueKeysWithValues: old.sectionIdentifiers.map { ($0, old.itemIdentifiers(inSection: $0)) })
            for step in steps {
                switch step {
                case .insertSection(let section, before: let anchor):
                    #expect(!sectionOrder.contains(section), "section \(section) inserted only once")
                    if let anchor {
                        let index = try #require(sectionOrder.firstIndex(of: anchor), "anchor \(anchor) exists before inserting \(section)")
                        sectionOrder.insert(section, at: index)
                    } else {
                        sectionOrder.append(section)
                    }
                    now[section] = []
                case .setItems(let section, let items):
                    #expect(sectionOrder.contains(section), "section \(section) exists before setting items")
                    now[section] = items
                }
                let all = now.values.flatMap { $0 }
                #expect(all.count == Set(all).count, "each item once after \(step)")
            }
            #expect(sectionOrder == new.sectionIdentifiers, "section order matches new snapshot")
            for section in new.sectionIdentifiers { #expect(now[section] == new.itemIdentifiers(inSection: section)) }
            return steps
        }
        // Reserved empty `.coverRow` and current month (`may`) stay at the top so first cover and
        // first current-month message land via section steps rather than a whole-list apply.
        let old = list([
            (.tabs, []), (.coverRow, []), (.pinned(.media), gallery(["p1"])),
            (.month(.media, may), []), (.month(.media, april), gallery(["a1", "a2", "a3"])), (.month(.media, march), gallery(["m1", "m2"])),
        ])
        // a2 pinned (leaves April for the pins), p1 unpinned (back to March), April reordered, m2
        // gone, n1 new.
        let new = list([
            (.tabs, []), (.coverRow, []), (.pinned(.media), gallery(["a2"])),
            (.month(.media, may), []), (.month(.media, april), gallery(["a3", "a1", "n1"])), (.month(.media, march), gallery(["p1", "m1"])),
        ])
        try applySteps(from: old, to: new)
        #expect(ChatInfoViewController.steps(from: old, to: old)?.isEmpty == true, "nothing changed: no step")
        // First item arriving in the current month (`may`) lands via section steps.
        let firstInCurrentMonth = list([
            (.tabs, []), (.coverRow, []), (.pinned(.media), gallery(["p1"])),
            (.month(.media, may), gallery(["y1"])), (.month(.media, april), gallery(["a1", "a2", "a3"])), (.month(.media, march), gallery(["m1", "m2"])),
        ])
        try applySteps(from: old, to: firstInCurrentMonth)
        // Older page brings the first covered item (activating `.coverRow`) plus an older month (`feb`).
        let appendedAndCovered = list([
            (.tabs, []), (.coverRow, [.cover(fills: false)]), (.pinned(.media), []),
            (.month(.media, may), gallery(["y1"])), (.month(.media, april), gallery(["a1", "a2", "a3", "p1"])),
            (.month(.media, march), []), (.month(.media, feb), gallery(["f1", "f2"])),
        ])
        try applySteps(from: firstInCurrentMonth, to: appendedAndCovered)
        // First pin from an empty pinned section.
        let firstPin = list([
            (.tabs, []), (.coverRow, [.cover(fills: false)]), (.pinned(.media), gallery(["a1"])),
            (.month(.media, may), gallery(["y1"])), (.month(.media, april), gallery(["a2", "a3", "p1"])),
            (.month(.media, march), []), (.month(.media, feb), gallery(["f1", "f2"])),
        ])
        try applySteps(from: appendedAndCovered, to: firstPin)
        // First page after loading status appends `.coverRow`, `.pinned`, current month and older month.
        let loading = list([(.tabs, []), (.status, [.loading])])
        let loaded = list([
            (.tabs, []), (.status, []), (.coverRow, []), (.pinned(.files), []),
            (.month(.files, may), []), (.month(.files, april), gallery(["d1"])),
        ])
        try applySteps(from: loading, to: loaded)

        // New month inserted BEFORE existing months (April -> May across midnight), with a pinned
        // item unpinning into the newly inserted month at the same time.
        let aprilOnly = list([
            (.tabs, []), (.coverRow, []), (.pinned(.media), gallery(["p1"])),
            (.month(.media, april), gallery(["a1", "a2"])), (.month(.media, march), gallery(["m1"])),
        ])
        let mayInserted = list([
            (.tabs, []), (.coverRow, []), (.pinned(.media), []),
            (.month(.media, may), gallery(["y1", "p1"])),
            (.month(.media, april), gallery(["a1", "a2"])), (.month(.media, march), gallery(["m1"])),
        ])
        let maySteps = try applySteps(from: aprilOnly, to: mayInserted)
        #expect(maySteps.contains(.insertSection(.month(.media, may), before: .month(.media, april))))

        // Multiple consecutive sections inserted before an existing month plus a middle month.
        let sparse = list([
            (.tabs, []), (.pinned(.media), []), (.month(.media, april), gallery(["a1"])), (.month(.media, feb), gallery(["f1"])),
        ])
        let dense = list([
            (.tabs, []), (.pinned(.media), []),
            (.month(.media, june), gallery(["j1"])), (.month(.media, may), []),
            (.month(.media, april), gallery(["a1"])), (.month(.media, march), gallery(["m1"])), (.month(.media, feb), gallery(["f1"])),
        ])
        let denseSteps = try applySteps(from: sparse, to: dense)
        #expect(denseSteps.contains(.insertSection(.month(.media, june), before: .month(.media, april))))
        #expect(denseSteps.contains(.insertSection(.month(.media, may), before: .month(.media, april))))
        #expect(denseSteps.contains(.insertSection(.month(.media, march), before: .month(.media, feb))))

        // A section reorder or removal returns nil (whole apply).
        let reorderedMonths = list([
            (.tabs, []), (.coverRow, []), (.pinned(.media), gallery(["p1"])),
            (.month(.media, may), []), (.month(.media, march), gallery(["m1", "m2"])), (.month(.media, april), gallery(["a1", "a2", "a3"])),
        ])
        #expect(ChatInfoViewController.steps(from: old, to: reorderedMonths) == nil, "section reorder: whole list")
        let removedMonth = list([
            (.tabs, []), (.coverRow, []), (.pinned(.media), gallery(["p1"])),
            (.month(.media, may), []), (.month(.media, april), gallery(["a1", "a2", "a3"])),
        ])
        #expect(ChatInfoViewController.steps(from: old, to: removedMonth) == nil, "section removal: whole list")

        // End-to-end through `ChatInfoViewController.plan(_:)`: start in April (`now: aprilDate`,
        // so May does not exist yet), then advance the clock across midnight to May (`now: mayDate`)
        // as a May item arrives. Require non-nil steps inserting May before April, items once each,
        // and final snapshot equal to a fresh whole apply (`applied: nil, now: mayDate`).
        let aprilDate = try #require(Calendar.current.date(from: DateComponents(year: 2026, month: 4, day: 30, hour: 23, minute: 59)))
        let mayDate = try #require(Calendar.current.date(from: DateComponents(year: 2026, month: 5, day: 1, hour: 0, minute: 5)))
        let marchDate = try #require(Calendar.current.date(from: DateComponents(year: 2026, month: 3, day: 10, hour: 12)))
        let structure = ChatInfoViewController.Structure(exists: true, isGroup: false, canEdit: false)
        let aprilItem = Self.item("april-1", Self.photo(), date: aprilDate)
        let mayItem = Self.item("may-1", Self.photo(), date: mayDate)
        let marchShown = Self.item("march-1", Self.photo(), date: marchDate)
        var marchCovered = Self.item("march-covered", Self.photo(), date: marchDate)
        marchCovered.isHidden = true
        let openCover = ChatInfoViewController.Cover(rule: HiddenCoverRule(hidesMedia: false), marks: [], hidesMedia: false)

        let initialPlan = ChatInfoViewController.plan(ChatInfoViewController.ListInputs(
            structure: structure, tab: .media, data: ChatInfoViewController.TabData(items: [aprilItem], loaded: true),
            cover: openCover, hidesMedia: false, marks: [], before: [:], shownItems: [:], applied: nil, basis: 0, now: aprilDate
        ))
        #expect(initialPlan.snapshot.sectionIdentifiers.suffix(3).elementsEqual([.coverRow, .pinned(.media), .month(.media, april)]))
        #expect(!initialPlan.snapshot.sectionIdentifiers.contains(.month(.media, may)), "May does not exist yet under April clock")
        #expect(initialPlan.snapshot.itemIdentifiers(inSection: .coverRow).isEmpty)
        #expect(initialPlan.snapshot.itemIdentifiers(inSection: .pinned(.media)).isEmpty)

        let nextMonthPlan = ChatInfoViewController.plan(ChatInfoViewController.ListInputs(
            structure: structure, tab: .media, data: ChatInfoViewController.TabData(items: [mayItem, aprilItem], loaded: true),
            cover: openCover, hidesMedia: false, marks: [], before: initialPlan.byID, shownItems: initialPlan.byID,
            applied: initialPlan.snapshot, basis: 1, now: mayDate
        ))
        let rolloverSteps = try #require(nextMonthPlan.steps, "April→May rollover lands via steps without a whole apply")
        #expect(rolloverSteps.contains(.insertSection(.month(.media, may), before: .month(.media, april))))
        try applySteps(from: initialPlan.snapshot, to: nextMonthPlan.snapshot)
        #expect(nextMonthPlan.snapshot.itemIdentifiers(inSection: .month(.media, may)) == [.gallery(mayItem.id)])

        let wholeMayPlan = ChatInfoViewController.plan(ChatInfoViewController.ListInputs(
            structure: structure, tab: .media, data: ChatInfoViewController.TabData(items: [mayItem, aprilItem], loaded: true),
            cover: openCover, hidesMedia: false, marks: [], before: [:], shownItems: [:], applied: nil, basis: 0, now: mayDate
        ))
        #expect(nextMonthPlan.snapshot.sectionIdentifiers == wholeMayPlan.snapshot.sectionIdentifiers, "April→May incremental snapshot matches whole apply sections")
        for section in wholeMayPlan.snapshot.sectionIdentifiers {
            #expect(
                nextMonthPlan.snapshot.itemIdentifiers(inSection: section) == wholeMayPlan.snapshot.itemIdentifiers(inSection: section),
                "April→May incremental snapshot matches whole apply items in \(section)"
            )
        }

        // Advancing April→May when April was reserved empty (only older March items present) also
        // stays non-nil steps by keeping empty April in place and inserting May before it.
        let emptyAprilPlan = ChatInfoViewController.plan(ChatInfoViewController.ListInputs(
            structure: structure, tab: .media, data: ChatInfoViewController.TabData(items: [marchShown], loaded: true),
            cover: openCover, hidesMedia: false, marks: [], before: [:], shownItems: [:], applied: nil, basis: 0, now: aprilDate
        ))
        let mayOverEmptyApril = ChatInfoViewController.plan(ChatInfoViewController.ListInputs(
            structure: structure, tab: .media, data: ChatInfoViewController.TabData(items: [mayItem, marchShown], loaded: true),
            cover: openCover, hidesMedia: false, marks: [], before: emptyAprilPlan.byID, shownItems: emptyAprilPlan.byID,
            applied: emptyAprilPlan.snapshot, basis: 1, now: mayDate
        ))
        let emptyAprilRolloverSteps = try #require(mayOverEmptyApril.steps, "May over reserved empty April still lands via steps")
        #expect(emptyAprilRolloverSteps.contains(.insertSection(.month(.media, may), before: .month(.media, april))))
        try applySteps(from: emptyAprilPlan.snapshot, to: mayOverEmptyApril.snapshot)

        let coverCover = ChatInfoViewController.Cover(
            rule: HiddenCoverRule(hidesMedia: false), marks: [marchCovered.message], hidesMedia: false
        )
        let olderCoverPlan = ChatInfoViewController.plan(ChatInfoViewController.ListInputs(
            structure: structure, tab: .media,
            data: ChatInfoViewController.TabData(items: [mayItem, aprilItem, marchShown, marchCovered], loaded: true),
            cover: coverCover, hidesMedia: false, marks: [marchCovered.message],
            before: nextMonthPlan.byID, shownItems: nextMonthPlan.byID,
            applied: nextMonthPlan.snapshot, basis: 2, now: mayDate
        ))
        _ = try #require(olderCoverPlan.steps, "older page with first covered item activates coverRow via section steps")
        try applySteps(from: nextMonthPlan.snapshot, to: olderCoverPlan.snapshot)
        #expect(olderCoverPlan.snapshot.itemIdentifiers(inSection: .coverRow) == [.cover(fills: false)])
    }

    /// Leaving Info open across an April→May month change applies the new May section before April
    /// through the live `UICollectionViewDiffableDataSource` via incremental steps with
    /// `wholeListPassesForTest` flat and a final snapshot equal to a fresh whole apply
    /// (review round 3, 3.2).
    @MainActor @Test func aNewMonthAfterMidnightLandsViaStepsWithoutAWholeApply() async throws {
        let model = MessagesFixtureModel(.media)
        let chat = MessagesFixtureModel.MediaConversation.photos
        await model.picturesWritten()
        let sampleFile = try #require(model.messages(in: chat).lazy.flatMap(\.media).compactMap(\.file).first)
        let april = ChatGalleryRules.Month(year: 2026, month: 4)
        let may = ChatGalleryRules.Month(year: 2026, month: 5)
        let aprilDate = try #require(Calendar.current.date(from: DateComponents(year: 2026, month: 4, day: 30, hour: 23, minute: 59)))
        let mayDate = try #require(Calendar.current.date(from: DateComponents(year: 2026, month: 5, day: 1, hour: 0, minute: 5)))
        var clockNow = aprilDate

        func makePhotoMessage(date: Date) -> ChatMessage {
            let id = UUID()
            var message = ChatMessage(id: id, sender: model.me, isOwn: true, text: "", date: date, canUnsend: true)
            message.media = [ChatMedia(id: "\(id.uuidString)/0", index: 0, kind: .photo, aspect: 1, file: sampleFile, state: .ready)]
            return message
        }
        let aprilMessage = makePhotoMessage(date: aprilDate)
        model.replaceHistory([aprilMessage], in: chat)

        let host = StubHost()
        host.hidesMedia = false
        try await withOpenInfo(model, chat, host: host, now: { clockNow }) { controller, _ in
            try #require(controller.sectionIdentifiersForTest.contains(.month(.media, april)))
            try #require(!controller.sectionIdentifiersForTest.contains(.month(.media, may)), "May not present before clock advances")

            let passesBefore = controller.wholeListPassesForTest
            let appliesBefore = controller.listAppliesForTest.count

            // Advance the clock from April to May and deliver a May photo.
            clockNow = mayDate
            let mayMessage = makePhotoMessage(date: mayDate)
            model.replaceHistory([aprilMessage, mayMessage], in: chat)
            try await until(controller, "May photo lands after April→May clock advance", each: {
                controller.view.layoutIfNeeded()
                controller.collectionView.layoutIfNeeded()
            }) {
                !controller.readingForTest
                    && controller.listedForTest.count == 2
                    && controller.sectionIdentifiersForTest.contains(.month(.media, may))
            }

            #expect(controller.wholeListPassesForTest == passesBefore, "April→May rollover ran zero whole-list passes")
            let landed = Array(controller.listAppliesForTest.dropFirst(appliesBefore))
            let allBySection = !landed.isEmpty && landed.allSatisfy(\.bySection)
            #expect(allBySection, "April→May rollover landed via incremental steps")

            // Compare live collection view snapshot against a fresh whole apply (`applied: nil`).
            let mayItems = await model.galleryPage(.media, in: chat, after: nil, includeHidden: true).items
            let structure = ChatInfoViewController.Structure(exists: model.summary(chat) != nil, isGroup: model.summary(chat)?.isGroup ?? false, canEdit: controller.state.canEdit)
            let wholeMayPlan = ChatInfoViewController.plan(ChatInfoViewController.ListInputs(
                structure: structure, tab: .media, data: ChatInfoViewController.TabData(items: mayItems, loaded: true),
                cover: ChatInfoViewController.Cover(rule: host.galleryCoverRule(), marks: model.summary(chat)?.hiddenMessageIDs, hidesMedia: false),
                hidesMedia: false, marks: model.summary(chat)?.hiddenMessageIDs, before: [:], shownItems: [:],
                applied: nil, basis: 0, now: mayDate
            ))
            // Drop the empty `.status` placeholder kept from initial loading when comparing sections.
            let liveSections = controller.sectionIdentifiersForTest.filter {
                !($0 == .status && controller.itemIdentifiersForTest(in: .status).isEmpty)
            }
            #expect(liveSections == wholeMayPlan.snapshot.sectionIdentifiers, "live April→May sections match whole apply")
            for section in wholeMayPlan.snapshot.sectionIdentifiers {
                #expect(
                    controller.itemIdentifiersForTest(in: section) == wholeMayPlan.snapshot.itemIdentifiers(inSection: section),
                    "live April→May items match whole apply in \(section)"
                )
            }
        }
    }

    /// A scroll to the end while the tab is read again finds the list busy: the next page is read
    /// once the read again lands, without waiting for another scroll (tier1-m: a page asked for
    /// then was lost and the list stopped growing).
    @MainActor @Test func aPageAskedForDuringAReadAgainIsReadWhenItLands() async throws {
        let model = MessagesFixtureModel(.gallery)
        let chat = MessagesFixtureModel.GalleryConversation.crew
        let host = StubHost()
        host.hidesMedia = false
        try await withOpenInfo(model, chat, host: host) { controller, _ in
            defer { model.holdsGalleryReads = false }
            try #require(!controller.tabAtEndForTest)
            let before = controller.listedForTest.count
            model.holdsGalleryReads = true
            let unpinnedItem = controller.listedForTest.first { !$0.isPinned }
            let other = try #require(unpinnedItem)
            model.setGalleryPinned(true, item: other, in: chat)
            try await until(controller, "the read again starts") { controller.refreshingForTest }
            // The end on screen: its cells ask for the next page while the tab is read again.
            let list = controller.collectionView!
            controller.view.layoutIfNeeded()
            list.layoutIfNeeded()
            list.contentOffset.y = max(0, list.contentSize.height - list.bounds.height)
            controller.view.layoutIfNeeded()
            list.layoutIfNeeded()
            #expect(controller.pageReadsForTest == 0, "no page joins a list being read again")
            #expect(controller.moreAskedForTest, "the ask is kept for the landing")
            model.holdsGalleryReads = false
            try await until(controller, "the asked page joins", each: {
                controller.view.layoutIfNeeded()
                list.layoutIfNeeded()
            }) {
                // A page of 120, less any of its items that show among the pins instead.
                controller.listedForTest.count > before + MessagesFixtureModel.galleryPageSize / 2
            }
            #expect(controller.pagesReadOnLandingForTest == 1, "the landing read the page it was asked for")
            #expect(!controller.moreAskedForTest)
        }
    }

    /// A link picture still being decoded for an item that is covered stops with it: none is
    /// left running for an item no longer listed (independent review 6).
    @MainActor @Test func aCoveredLinksPictureStops() async throws {
        let model = MessagesFixtureModel(.gallery)
        let chat = MessagesFixtureModel.GalleryConversation.crew
        let host = StubHost()
        host.hidesMedia = false
        try await withOpenInfo(model, chat, host: host) { controller, _ in
            defer { controller.holdsLinkDecodesForTest = false }
            // Decodes wait before they begin, so they are under way when the links are covered.
            controller.holdsLinkDecodesForTest = true
            controller.pickForTest(.links)
            try await until(controller, "the links are listed", each: {
                controller.view.layoutIfNeeded()
                controller.collectionView.layoutIfNeeded()
            }) {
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
    }

    /// A link that leaves (covered) and comes back before its cancelled decode ends asks for its
    /// picture again, and gets it (independent review 9).
    @MainActor @Test func aLinkBackBeforeItsCancelledDecodeEndsGetsItsPicture() async throws {
        let model = MessagesFixtureModel(.gallery)
        let chat = MessagesFixtureModel.GalleryConversation.crew
        let host = StubHost()
        host.hidesMedia = false
        try await withOpenInfo(model, chat, host: host) { controller, _ in
            defer { controller.holdsLinkDecodesForTest = false }
            controller.holdsLinkDecodesForTest = true
            controller.pickForTest(.links)
            try await until(controller, "the links are listed", each: {
                controller.view.layoutIfNeeded()
                controller.collectionView.layoutIfNeeded()
            }) {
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
                list.layoutIfNeeded()
                let target = min(max(0, list.contentSize.height - list.bounds.height), scrollY)
                if abs(list.contentOffset.y - target) > 1 {
                    list.contentOffset.y = target
                    controller.view.layoutIfNeeded()
                    list.layoutIfNeeded()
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
    }

    /// When UIKit refuses to present Share (`lease.open` returns false), `shareOutcomeForTest`
    /// never claims "presented" and the lease holds nothing and is not presenting.
    @MainActor @Test func aShareUIKitRefusesIsNotReportedAsOpen() async throws {
        let model = MessagesFixtureModel(.hidden)
        let chat = MessagesFixtureModel.MediaConversation.ivy
        let host = StubHost()
        host.hidesMedia = false
        try await withOpenInfo(model, chat, host: host) { controller, window in
            controller.view.layoutIfNeeded()
            controller.collectionView.layoutIfNeeded()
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
    }

    /// Two Saves held at the gate together both answer once the read lands: each keeps its own
    /// callback rather than overwriting one shared test hook.
    @MainActor @Test func twoHeldSavesBothAnswerThroughTheGate() async throws {
        let model = MessagesFixtureModel(.hidden)
        let chat = MessagesFixtureModel.MediaConversation.ivy
        let host = StubHost()
        host.hidesMedia = false
        try await withOpenInfo(model, chat, host: host) { controller, _ in
            defer { model.holdsGalleryReads = false }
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
    }

    /// Switching tabs closes what was open from the tab leaving, so nothing stays open without its
    /// tab monitoring covers or unsends.
    @MainActor @Test func switchingTabsClosesWhatWasOpenForTheOldTab() async throws {
        let model = MessagesFixtureModel(.hidden)
        let chat = MessagesFixtureModel.MediaConversation.ivy
        let host = StubHost()
        host.hidesMedia = false
        try await withOpenInfo(model, chat, host: host) { controller, _ in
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
    }

    /// While a Pin's move waits for its fade before applying the fresh list, `reading` stays true
    /// so an action on a photo unsent in that same refresh is still gated and refused.
    @MainActor @Test func anActionDuringAPinMoveStillWaitsAtTheGate() async throws {
        let model = MessagesFixtureModel(.hidden)
        let chat = MessagesFixtureModel.MediaConversation.ivy
        let host = StubHost()
        host.hidesMedia = false
        try await withOpenInfo(model, chat, host: host) { controller, _ in
            defer { model.holdsGalleryReads = false }
            controller.view.layoutIfNeeded()
            controller.collectionView.layoutIfNeeded()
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
    }

    /// A covered photo closes the viewer and signals completion even when the viewer has its own
    /// sheet presented over it (one dismissal from Info closes the whole chain).
    @MainActor @Test func aCoveredViewerWithAChildSheetStillClosesAndSignals() async throws {
        let model = MessagesFixtureModel(.hidden)
        let chat = MessagesFixtureModel.MediaConversation.ivy
        let host = StubHost()
        host.hidesMedia = false
        try await withOpenInfo(model, chat, host: host) { controller, _ in
            let readyPhoto = controller.listedForTest.first { $0.media?.state == .ready && $0.media?.file != nil }
            let photo = try #require(readyPhoto)
            controller.tapForTest(photo.id)
            try await until(controller, "the viewer opens") {
                controller.presentedViewController is MediaViewerController && !controller.leaseForTest.presenting
            }
            let viewer = try #require(controller.presentedViewController as? MediaViewerController)
            let child = UIViewController()
            try await presentOver(viewer, child)
            try #require(viewer.presentedViewController === child)
            host.covered = [photo.message]
            host.changed?()
            #expect(viewer.view.alpha == 0 && child.view.alpha == 0, "whole chain hidden in the cover's turn")
            try await until(controller, "the viewer and its child close") { controller.presentedViewController == nil }
        }
    }

    /// A link covered in the visit before Info hears starts no picture decode, and once uncovered
    /// visible link rows ask for their pictures.
    @MainActor @Test func aLinkCoveredBeforeInfoHearsStartsNoDecode() async throws {
        let model = MessagesFixtureModel(.gallery)
        let chat = MessagesFixtureModel.GalleryConversation.crew
        let host = StubHost()
        host.hidesMedia = false
        try await withOpenInfo(model, chat, host: host) { controller, _ in
            defer { controller.holdsLinkDecodesForTest = false }
            controller.holdsLinkDecodesForTest = true
            controller.pickForTest(.links)
            try await until(controller, "the links are listed", each: {
                controller.view.layoutIfNeeded()
                controller.collectionView.layoutIfNeeded()
            }) {
                controller.selectedTab == .links && !controller.readingForTest && controller.listedForTest.contains { $0.link != nil }
            }
            // Cover every link in the visit without telling Info yet, then scroll pictured rows on screen.
            let links = controller.listedForTest.filter { $0.link != nil }
            let beforeCover = controller.linkDecodesStartedForTest
            host.covered = Set(links.map(\.message))
            let list = controller.collectionView!
            controller.view.layoutIfNeeded()
            list.layoutIfNeeded()
            let scrollY = min(max(0, list.contentSize.height - list.bounds.height), list.contentOffset.y + list.bounds.height * 0.6)
            list.contentOffset.y = scrollY
            controller.view.layoutIfNeeded()
            list.layoutIfNeeded()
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
            try await until(controller, "the uncovered visible links ask for their pictures", each: {
                controller.view.layoutIfNeeded()
                list.layoutIfNeeded()
            }) {
                controller.linkDecodesStartedForTest > beforeCover && controller.linkDecodes > 0
            }
            let started = controller.linkDecodesStartedForTest
            controller.holdsLinkDecodesForTest = false
            try await until(controller, "every decode came to its end") { controller.linkDecodesEndedForTest == started }
            let picturedLoaded = pictured.contains { controller.hasLinkPictureForTest($0) }
            #expect(picturedLoaded)
        }
    }

    /// Unhiding and then rehiding a gallery-only message while the first asynchronous note is
    /// held off main delivers both transitions to the host in start order (none dropped), so the
    /// visit's previous Show All grant is cleared and the message covers again (review round 2, 3.4).
    @MainActor @Test func unhideThenRehideInFlightNotesPreserveOrderAndClearGrant() async throws {
        let model = MessagesFixtureModel(.gallery)
        let chat = MessagesFixtureModel.GalleryConversation.crew
        let host = StubHost()
        host.hidesMedia = false
        host.visit = HiddenVisit()
        try await withOpenInfo(model, chat, host: host) { controller, _ in
            defer { controller.holdsNotesForTest = false }
            let historyIDs = Set(model.messages(in: chat).map(\.id))
            let galleryOnlyCandidate = controller.listedForTest.first { !historyIDs.contains($0.message) }
            let target = try #require(galleryOnlyCandidate, "Trail Crew has gallery-only items")
            let targetMessage = target.message
            let carries = ChatGalleryRules.carriesMedia(target)

            // Hide the gallery-only message and let the note reach the visit.
            model.update(chat) { $0.hiddenMessageIDs.insert(targetMessage) }
            try await until(controller, "hidden gallery-only message is noted and covered") {
                host.visit?.markedElsewhere.contains(targetMessage) == true
                    && host.galleryIsCovered(ChatGalleryCoverQuery(message: targetMessage, isMarked: true, carriesMedia: carries))
            }

            // Show All grants the gallery-only message in this visit.
            controller.showAllForTest()
            try await until(controller, "Show All grants the hidden gallery-only message", each: {
                controller.view.layoutIfNeeded()
                controller.collectionView.layoutIfNeeded()
            }) {
                host.visit?.grantedElsewhere.contains(targetMessage) == true
                    && host.visit?.shown.contains(targetMessage) == true
                    && !controller.readingForTest
                    && controller.listedForTest.contains { $0.message == targetMessage }
            }

            let logBefore = host.noteLog.count
            let enqueuedBefore = controller.notesEnqueuedForTest
            let deliveredBefore = controller.notesDeliveredForTest
            let heldBefore = controller.notesHeldForTest

            // Hold the first off-main note (unhide), then rehide before it returns.
            controller.holdsNotesForTest = true
            model.update(chat) { $0.hiddenMessageIDs.remove(targetMessage) }
            try await until(controller, "unhide note is queued and held off main") {
                controller.notesEnqueuedForTest >= enqueuedBefore + 1 && controller.notesHeldForTest > heldBefore
            }
            model.update(chat) { $0.hiddenMessageIDs.insert(targetMessage) }
            try await until(controller, "rehide note is queued behind held unhide note") {
                controller.notesEnqueuedForTest >= enqueuedBefore + 2
            }
            #expect(controller.notesDeliveredForTest == deliveredBefore, "neither note delivered while first is held")

            controller.holdsNotesForTest = false
            try await until(controller, "both unhide and rehide notes deliver in order") {
                controller.notesDeliveredForTest >= deliveredBefore + 2
            }
            let transitions = host.noteLog.dropFirst(logBefore).compactMap { call in
                call.changed.first { $0.message == targetMessage }?.isMarked
            }
            #expect(transitions == [false, true], "unhide then rehide delivered in start order")
            #expect(host.visit?.shown.contains(targetMessage) == false, "Show All grant cleared after unhide + rehide")
            #expect(host.visit?.grantedElsewhere.contains(targetMessage) == false)
            #expect(host.galleryIsCovered(ChatGalleryCoverQuery(message: targetMessage, isMarked: true, carriesMedia: carries)))
        }
    }

    /// A newer page plan applying while a superseded pin move still holds `pinMoving` leaves a
    /// ready held tap queued in `openWhenHere`; when the discarded pin move clears `pinMoving`
    /// without another apply, the deferred open is retried and opens the viewer, while the
    /// discarded pin move counts as discarded (never applied, no CPU sample) (review round 2, 3.6–3.7).
    @MainActor @Test func aHeldTapDuringASupersededPinMoveStillOpensTheViewer() async throws {
        let model = MessagesFixtureModel(.gallery)
        let chat = MessagesFixtureModel.GalleryConversation.crew
        let host = StubHost()
        host.hidesMedia = false
        try await withOpenInfo(model, chat, host: host) { controller, _ in
            defer { controller.holdsPinMovePlanForTest = false }
            try #require(!controller.tabAtEndForTest)
            let pinCandidate = controller.listedForTest.first {
                !$0.isPinned && $0.media?.state == .ready && controller.cellForTest($0.id) == nil
            } ?? controller.listedForTest.first { !$0.isPinned }
            let pinTarget = try #require(pinCandidate)
            let tapCandidate = controller.listedForTest.first {
                $0.id != pinTarget.id && $0.media?.kind == .photo && $0.media?.state == .ready && $0.media?.file != nil
            }
            let tapTarget = try #require(tapCandidate)

            // Start a pin move and hold its off-main plan before it applies (keeping `pinMoving` true).
            controller.holdsPinMovePlanForTest = true
            controller.pinForTest(pinTarget.id, true)
            try await until(controller, "pin move plan is held while pinMoving is true") {
                controller.pinMovePlanHeldForTest == 1 && !controller.refreshingForTest
            }

            // Supersede the held pin plan with a page 2 plan and tap a ready photo while held.
            let countBefore = controller.listedForTest.count
            let list = controller.collectionView!
            controller.view.layoutIfNeeded()
            list.layoutIfNeeded()
            list.contentOffset.y = max(0, list.contentSize.height - list.bounds.height)
            list.layoutIfNeeded()
            controller.tapForTest(tapTarget.id)
            try await until(controller, "page 2 applied while superseded pin move still holds pinMoving", each: {
                controller.view.layoutIfNeeded()
                list.layoutIfNeeded()
                if controller.listedForTest.count == countBefore && controller.pageReadsForTest == 0 {
                    list.contentOffset.y = max(0, list.contentSize.height - list.bounds.height)
                    list.layoutIfNeeded()
                }
            }) {
                controller.listedForTest.count > countBefore
                    && !controller.refreshingForTest
                    && controller.pageReadsForTest == 0
                    && !controller.listedForTest.contains { $0.media?.state == .loading }
                    && controller.heldForTest == 0
                    && controller.openWhenHereForTest == tapTarget.id
                    && controller.viewerForTest == nil
            }

            // Release the superseded pin move: it discards without an apply, clears `pinMoving`, and
            // retries the deferred open so the viewer opens.
            controller.holdsPinMovePlanForTest = false
            try await until(controller, "deferred tap opens the viewer when discarded pin move releases pinMoving") {
                controller.viewerForTest != nil && !controller.leaseForTest.presenting && !controller.readingForTest
            }
            #expect(controller.openWhenHereForTest == nil)
            #expect(controller.pinMovesDiscardedForTest == 1, "superseded pin move counted as discarded")
            #expect(controller.pinMovesAppliedForTest == 0, "discarded pin move not counted as applied")
            #expect(controller.pinMoveCPUForTest.isEmpty, "discarded pin move recorded no CPU sample")
            let viewer = try #require(controller.viewerForTest)
            try await bounded("viewer closes") { done in
                viewer.dismiss(animated: false) { done() }
            }
        }
    }

    /// A held action's wall and CPU measurements (and signpost interval) stop after `action.act`
    /// and `action.refused` finish executing, never before (review round 2, 3.8).
    @MainActor @Test func heldActionCPUTimingIncludesActionExecution() async throws {
        let model = MessagesFixtureModel(.hidden)
        let chat = MessagesFixtureModel.MediaConversation.ivy
        let host = StubHost()
        host.hidesMedia = false
        try await withOpenInfo(model, chat, host: host) { controller, _ in
            defer { model.holdsGalleryReads = false }
            controller.view.layoutIfNeeded()
            controller.collectionView.layoutIfNeeded()
            let visibleReady = controller.listedForTest.first {
                $0.media?.state == .ready && $0.media?.file != nil && controller.cellForTest($0.id) != nil
            }
            let item = try #require(visibleReady)
            let otherCandidate = controller.listedForTest.first { $0.id != item.id && !$0.isPinned }
            let other = try #require(otherCandidate)

            let spin = Duration.milliseconds(4)
            let holdsBefore = controller.holdsForTest.count
            let holdsCPUBefore = controller.holdsCPUForTest.count
            var holdsDuringAct: Int?
            var holdsCPUDuringAct: Int?
            controller.shareSheetForTest = { shared in
                holdsDuringAct = controller.holdsForTest.count
                holdsCPUDuringAct = controller.holdsCPUForTest.count
                let startCPU = ChatInfoViewController.threadCPU()
                while ChatInfoViewController.threadCPU() - startCPU < spin {}
                return ShareStandIn(item: shared)
            }
            model.holdsGalleryReads = true
            model.setGalleryPinned(true, item: other, in: chat)
            #expect(controller.readingForTest)
            controller.shareForTest(item.id)
            #expect(controller.heldForTest == 1)
            model.holdsGalleryReads = false
            try await until(controller, "held Share finishes and records CPU after action.act") {
                controller.heldForTest == 0
                    && controller.holdsCPUForTest.count > holdsCPUBefore
                    && controller.presentedViewController is ShareStandIn
                    && !controller.leaseForTest.presenting
            }
            #expect(holdsDuringAct == holdsBefore, "hold wall timing stopped after action.act, not before")
            #expect(holdsCPUDuringAct == holdsCPUBefore, "hold CPU timing stopped after action.act, not before")
            #expect(controller.holdsForTest.count == holdsBefore + 1)
            #expect(controller.holdsCPUForTest.count == holdsCPUBefore + 1)
            let actCPU = try #require(controller.holdsCPUForTest.last)
            #expect(actCPU >= spin, "recorded hold CPU \(actCPU) includes action.act's \(spin) work")
            if let presented = controller.presentedViewController {
                await settleTransitions(from: controller)
                try await bounded("share sheet closes") { done in
                    presented.dismiss(animated: false) { done() }
                }
            }
            try await until(controller, "pin refresh settles") { !controller.readingForTest }

            // Refused branch: `action.refused` work is also included in the hold's CPU timing.
            let refusedBefore = controller.holdsCPUForTest.count
            var holdsCPUDuringRefused: Int?
            var saveResult: Bool?
            model.holdsGalleryReads = true
            model.setGalleryPinned(false, item: other, in: chat)
            host.covered = [item.message]
            controller.saveForTest(item.id) { ok in
                saveResult = ok
                holdsCPUDuringRefused = controller.holdsCPUForTest.count
                let startCPU = ChatInfoViewController.threadCPU()
                while ChatInfoViewController.threadCPU() - startCPU < spin {}
            }
            #expect(controller.heldForTest == 1)
            model.holdsGalleryReads = false
            try await until(controller, "refused Save finishes and records CPU after action.refused") {
                saveResult == false && controller.heldForTest == 0 && controller.holdsCPUForTest.count > refusedBefore
            }
            #expect(holdsCPUDuringRefused == refusedBefore, "hold CPU timing stopped after action.refused, not before")
            let refusedCPU = try #require(controller.holdsCPUForTest.last)
            #expect(refusedCPU >= spin, "recorded refused hold CPU \(refusedCPU) includes action.refused's \(spin) work")
        }
    }

    /// Under Hide Media, `ChatGalleryRules.shown` keeps `coverRow == true` even after Show All
    /// reveals everything loaded. Calling Show All (including when nothing loaded is covered) must
    /// not leave a sticky fade flag that forces subsequent landings through synchronous whole-list
    /// applies.
    @MainActor @Test func showAllUnderHideMediaDoesNotLeaveSubsequentLandingsWholeList() async throws {
        let model = MessagesFixtureModel(.gallery)
        let chat = MessagesFixtureModel.GalleryConversation.crew
        await model.picturesWritten()
        model.setHidesMedia(true, for: chat)

        let messages = MessagesViewController(model: model, style: .pane)
        try await withWindow(root: messages) { messagesWindow in
            let conversation = ConversationViewController(conversation: chat, model: model, host: messages)
            conversation.loadViewIfNeeded()
            conversation.view.frame = messagesWindow.bounds
            conversation.view.layoutIfNeeded()
            conversation.hiddenVisit.confirm()
            conversation.showAllHidden()
            let bridge = ChatGalleryBridge(messages: messages, conversation: conversation)

            let controller = ChatInfoViewController(state: ChatInfoState(model: model, conversation: chat), host: bridge, onFold: nil)
            controller.shareSheetForTest = { ShareStandIn(item: $0) }
            controller.quickLookForTest = { QuickLookStandIn(url: $0) }
            try await presentOver(messages, controller)

            try await until(controller, "Hide Media initial page lands and notes", each: {
                controller.view.layoutIfNeeded()
                controller.collectionView.layoutIfNeeded()
            }) {
                controller.coverListed && !controller.readingForTest && controller.pageReadsForTest == 0
                    && !conversation.hiddenVisit.mediaElsewhere.isEmpty
            }
            let initialListed = controller.listedForTest.count
            controller.showAllForTest()
            try await until(controller, "Show All lists initial Hide Media items", each: {
                controller.view.layoutIfNeeded()
                controller.collectionView.layoutIfNeeded()
            }) {
                controller.listedForTest.count > initialListed && !controller.readingForTest
                    && controller.pageReadsForTest == 0
                    && !controller.listedForTest.contains { $0.media?.state == .loading }
            }

            // A second Show All when every loaded item is already shown must not leave a sticky
            // crossfade flag even though `coverRow` stays true under Hide Media.
            controller.showAllForTest()
            try await until(controller, "second Show All settles", each: {
                controller.view.layoutIfNeeded()
                controller.collectionView.layoutIfNeeded()
            }) {
                !controller.readingForTest && controller.pageReadsForTest == 0
                    && !controller.listedForTest.contains { $0.media?.state == .loading }
            }

            let targetCandidate = controller.listedForTest.first { !$0.isPinned && $0.media?.state == .ready }
            let target = try #require(targetCandidate)
            let passesBefore = controller.wholeListPassesForTest
            let appliesBefore = controller.listAppliesForTest.count
            let movesBefore = controller.pinMovesAppliedForTest

            controller.pinForTest(target.id, true)
            try await until(controller, "pin move after Show All applies", each: {
                controller.view.layoutIfNeeded()
                controller.collectionView.layoutIfNeeded()
            }) {
                !controller.readingForTest && controller.pinMovesAppliedForTest > movesBefore
            }
            let movesAfterPin = controller.pinMovesAppliedForTest
            controller.pinForTest(target.id, false)
            try await until(controller, "unpin move after Show All applies", each: {
                controller.view.layoutIfNeeded()
                controller.collectionView.layoutIfNeeded()
            }) {
                !controller.readingForTest && controller.pinMovesAppliedForTest > movesAfterPin
            }

            #expect(controller.wholeListPassesForTest == passesBefore, "landings after Show All under Hide Media stay off main")
            let landed = Array(controller.listAppliesForTest.dropFirst(appliesBefore))
            let allBySection = !landed.isEmpty && landed.allSatisfy(\.bySection)
            #expect(allBySection, "landings after Show All under Hide Media apply section by section")
        }
    }

    /// A model mutation arriving while `refresh(_:)` is already in flight (`changedMeanwhile`)
    /// starts a fresh read directly without leaving `waitsForRead` flipped or falling back to a
    /// synchronous whole-list apply on main.
    @MainActor @Test func aChangeArrivingDuringARefreshStaysSectionBySectionWithoutWholeApply() async throws {
        let model = MessagesFixtureModel(.gallery)
        let chat = MessagesFixtureModel.GalleryConversation.crew
        let host = StubHost()
        host.hidesMedia = false
        try await withOpenInfo(model, chat, host: host) { controller, _ in
            defer { model.holdsGalleryReads = false }
            try await until(controller, "initial gallery settles", each: {
                controller.view.layoutIfNeeded()
                controller.collectionView.layoutIfNeeded()
            }) {
                !controller.readingForTest && controller.pageReadsForTest == 0
                    && !controller.listedForTest.contains { $0.media?.state == .loading }
            }
            let unpinned = controller.listedForTest.filter { !$0.isPinned && $0.media?.state == .ready }
            let firstPin = try #require(unpinned.first)
            let secondPinCandidate = unpinned.dropFirst().first { $0.message != firstPin.message }
            let secondPin = try #require(secondPinCandidate)

            let passesBefore = controller.wholeListPassesForTest
            let appliesBefore = controller.listAppliesForTest.count
            let movesBefore = controller.pinMovesAppliedForTest

            model.holdsGalleryReads = true
            controller.pinForTest(firstPin.id, true)
            try await until(controller, "first pin refresh starts") { controller.refreshingForTest }

            // Mutate again while the first refresh is paused so `changedMeanwhile` is true on landing.
            model.setGalleryPinned(true, item: secondPin, in: chat)
            try await until(controller, "controller observes second change while first refresh is in flight") {
                !controller.changeUnreadForTest
            }

            model.holdsGalleryReads = false
            try await until(controller, "fresh read lands with both pins", each: {
                controller.view.layoutIfNeeded()
                controller.collectionView.layoutIfNeeded()
            }) {
                !controller.readingForTest
                    && controller.pinMovesAppliedForTest > movesBefore
                    && controller.listedForTest.contains { $0.id == firstPin.id && $0.isPinned }
                    && controller.listedForTest.contains { $0.id == secondPin.id && $0.isPinned }
            }

            #expect(controller.wholeListPassesForTest == passesBefore, "changedMeanwhile refresh ran zero whole-list passes")
            let landed = Array(controller.listAppliesForTest.dropFirst(appliesBefore))
            let allBySection = !landed.isEmpty && landed.allSatisfy(\.bySection)
            #expect(allBySection, "changedMeanwhile refresh landed via section steps")
            #expect(controller.pinMovesDiscardedForTest == 0, "changedMeanwhile refresh kept pinMotion for the fresh read")
        }
    }

    /// A held media tap waiting on a pin move's landing presents `MediaViewerController` after
    /// `dataSource.apply` has committed the move and outside `movePinned`'s `Motion` animation block.
    @MainActor @Test func aHeldMediaTapDuringAPinMovePresentsViewerAfterSnapshotApplyOutsideAnimation() async throws {
        let model = MessagesFixtureModel(.gallery)
        let chat = MessagesFixtureModel.GalleryConversation.crew
        let host = StubHost()
        host.hidesMedia = false
        try await withOpenInfo(model, chat, host: host) { controller, _ in
            defer { controller.holdsPinMovePlanForTest = false }
            try await until(controller, "initial gallery settles", each: {
                controller.view.layoutIfNeeded()
                controller.collectionView.layoutIfNeeded()
            }) {
                !controller.readingForTest && controller.pageReadsForTest == 0
                    && !controller.listedForTest.contains { $0.media?.state == .loading }
            }
            let pinCandidate = controller.listedForTest.first {
                !$0.isPinned && $0.media?.state == .ready && controller.cellForTest($0.id) != nil
            }
            let pinItem = try #require(pinCandidate)
            let tapCandidate = controller.listedForTest.first {
                $0.id != pinItem.id && $0.media?.kind == .photo && $0.media?.state == .ready && $0.media?.file != nil
            }
            let tapTarget = try #require(tapCandidate)

            var sawPresent = false
            var presentInsideAnimation = true
            var snapshotHadPinAtPresent = false
            controller.onViewerPresentForTest = { [weak controller] insideAnimation in
                sawPresent = true
                presentInsideAnimation = insideAnimation
                snapshotHadPinAtPresent = controller?.itemIdentifiersForTest(in: .pinned(.media)).contains(.gallery(pinItem.id)) == true
            }

            let movesBefore = controller.pinMovesAppliedForTest
            let passesBefore = controller.wholeListPassesForTest
            controller.holdsPinMovePlanForTest = true
            controller.pinForTest(pinItem.id, true)
            #expect(controller.readingForTest)
            controller.tapForTest(tapTarget.id)
            try await until(controller, "pin move plan is held with deferred tap queued", each: {
                controller.view.layoutIfNeeded()
                controller.collectionView.layoutIfNeeded()
            }) {
                controller.pinMovePlanHeldForTest == 1
                    && controller.heldForTest == 0
                    && controller.openWhenHereForTest == tapTarget.id
            }

            controller.holdsPinMovePlanForTest = false
            try await until(controller, "held tap opens viewer after pin move applies", each: {
                controller.view.layoutIfNeeded()
                controller.collectionView.layoutIfNeeded()
            }) {
                controller.viewerForTest != nil
                    && !controller.leaseForTest.presenting
                    && !controller.readingForTest
                    && controller.pinMovesAppliedForTest > movesBefore
            }

            #expect(sawPresent, "viewer opened through openViewer")
            #expect(!presentInsideAnimation, "viewer presentation never runs inside an active UIView animation block")
            #expect(snapshotHadPinAtPresent, "dataSource snapshot already applied the pin move before presenting the viewer")
            #expect(controller.wholeListPassesForTest == passesBefore)
        }
    }

    /// A visit: Hide Media covers what carries media and marked messages, until Show All.
    @MainActor final class StubHost: ChatGalleryHost {
        struct NoteCall {
            var changed: [ChatGalleryCoverQuery]
            var removed: Set<UUID>
            var full: Bool
        }
        var hidesMedia = true
        var shown: Set<UUID> = []
        /// What Show All was given (the gallery's covered items at the tap).
        var shownByShowAll: Set<UUID> = []
        /// Messages covered whatever they carry (a Hide from another phone).
        var covered: Set<UUID> = []
        /// Optional real `HiddenVisit` backing this stub (mirrors `ChatGalleryBridge` +
        /// `ConversationViewController.noteGalleryItems` when set).
        var visit: HiddenVisit?
        private var galleryHidden: [UUID: (marked: Bool, byChat: Bool)] = [:]
        var changed: (@MainActor () -> Void)?
        /// The chat's own rule: `covered` as the visit's marks (a Hide), never shown.
        func galleryCoverRule() -> HiddenCoverRule {
            if let visit { return visit.coverRule(hidesMedia: hidesMedia) }
            return HiddenCoverRule(
                marks: Dictionary(uniqueKeysWithValues: covered.map { ($0, true) }), shown: shown.union(shownByShowAll).subtracting(covered),
                hidesMedia: hidesMedia
            )
        }
        func galleryShowAll(_ loaded: Set<UUID>) {
            shownByShowAll.formUnion(loaded)
            if var current = visit {
                current.confirm()
                let others = galleryHidden.filter { loaded.contains($0.key) && !current.shown.contains($0.key) }
                if !others.isEmpty { current.showElsewhere(others) }
                visit = current
            }
            changed?()
        }
        func galleryObserveVisit(_ changed: @escaping @MainActor () -> Void) { self.changed = changed }
        private var notedByID: [UUID: ChatGalleryCoverQuery] = [:]
        var noted: [ChatGalleryCoverQuery] { Array(notedByID.values) }
        /// Every `galleryNote` / `galleryNoteChanges` call received, in delivery order.
        var noteLog: [NoteCall] = []
        func galleryNote(_ items: [ChatGalleryCoverQuery]) {
            let previousIDs = Set(notedByID.keys)
            notedByID = Dictionary(uniqueKeysWithValues: items.map { ($0.message, $0) })
            noteLog.append(NoteCall(changed: items, removed: previousIDs.subtracting(notedByID.keys), full: true))
            if var current = visit {
                galleryHidden = [:]
                for item in items where item.isMarked || (hidesMedia && item.carriesMedia) {
                    galleryHidden[item.message] = (marked: item.isMarked, byChat: hidesMedia && item.carriesMedia)
                }
                _ = current.noteElsewhere(items.map { ($0.message, $0.isMarked, hidesMedia && $0.carriesMedia) })
                visit = current
            }
        }
        func galleryNoteChanges(_ changed: [ChatGalleryCoverQuery], removed: Set<UUID>) {
            for id in removed {
                notedByID.removeValue(forKey: id)
                galleryHidden.removeValue(forKey: id)
            }
            for item in changed {
                notedByID[item.message] = item
                let byChat = hidesMedia && item.carriesMedia
                if item.isMarked || byChat {
                    galleryHidden[item.message] = (marked: item.isMarked, byChat: byChat)
                } else {
                    galleryHidden.removeValue(forKey: item.message)
                }
            }
            noteLog.append(NoteCall(changed: changed, removed: removed, full: false))
            if var current = visit {
                _ = current.noteElsewhereChanges(
                    changed: changed.map { ($0.message, $0.isMarked, hidesMedia && $0.carriesMedia) },
                    removed: removed
                )
                visit = current
            }
        }
        /// The visit's filter, as the chat's bridge gives it; nil tells every item.
        var noteFilter: ChatGalleryNoteFilter?
        func galleryNoteFilter() -> ChatGalleryNoteFilter? {
            if let noteFilter { return noteFilter }
            if let visit {
                return ChatGalleryNoteFilter(
                    hidesMedia: hidesMedia, known: [],
                    marks: visit.marks, granted: visit.grantedElsewhere, marked: visit.markedElsewhere, media: visit.mediaElsewhere
                )
            }
            return nil
        }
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
