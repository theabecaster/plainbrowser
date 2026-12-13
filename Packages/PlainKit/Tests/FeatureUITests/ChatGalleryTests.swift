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

    /// `ChatGalleryIDs` assigns contiguous, distinct ids from 1 upward across concurrent callers,
    /// preserves the same id when multiple threads race on a string, and round-trips every entry.
    @Test func chatGalleryIDsInternsConcurrentlyWithDistinctStableRoundTrips() async {
        let ids = ChatGalleryIDs()
        #expect(ids.existingID(for: "unseen") == nil)
        #expect(ids.string(for: 0) == nil)
        #expect(ids.string(for: -1) == nil)
        #expect(ids.string(for: 1) == nil)

        let total = 10_000
        let strings = (0..<total).map { "item-\($0)" }
        let slices = 8

        let results = await withTaskGroup(of: [(String, Int)].self, returning: [[(String, Int)]].self) { group in
            for worker in 0..<(slices * 2) {
                let slice = worker % slices
                let reverse = worker >= slices
                group.addTask {
                    var indices = Array(stride(from: slice, to: total, by: slices))
                    if reverse { indices.reverse() }
                    var pairs = [(String, Int)]()
                    pairs.reserveCapacity(indices.count)
                    for index in indices {
                        let string = strings[index]
                        pairs.append((string, ids.id(for: string)))
                    }
                    return pairs
                }
            }
            var collected = [[(String, Int)]]()
            for await batch in group {
                collected.append(batch)
            }
            return collected
        }

        var byString = [String: Int]()
        byString.reserveCapacity(total)
        var byInt = [Int: String]()
        byInt.reserveCapacity(total)
        var outOfRange = 0
        var stringMismatches = 0
        var intMismatches = 0
        for batch in results {
            for (string, intID) in batch {
                if intID < 1 || intID > total { outOfRange += 1 }
                if let existing = byString[string] {
                    if existing != intID { stringMismatches += 1 }
                } else {
                    byString[string] = intID
                }
                if let existing = byInt[intID] {
                    if existing != string { intMismatches += 1 }
                } else {
                    byInt[intID] = string
                }
            }
        }
        #expect(outOfRange == 0)
        #expect(stringMismatches == 0)
        #expect(intMismatches == 0)
        #expect(byString.count == total)
        #expect(byInt.count == total)
        var roundTripMismatches = 0
        for (string, intID) in byString {
            if ids.existingID(for: string) != intID || ids.id(for: string) != intID || ids.string(for: intID) != string {
                roundTripMismatches += 1
            }
        }
        #expect(roundTripMismatches == 0)
        #expect(ids.existingID(for: "never-interned") == nil)
        #expect(ids.string(for: 0) == nil)
        #expect(ids.string(for: total + 1) == nil)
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

    @MainActor private func nextMainTurn() async {
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
    }

    @MainActor private func tearDownWindow(_ window: UIWindow) async {
        window.isHidden = true
        window.rootViewController = nil
        CATransaction.flush()
        await nextMainTurn()
    }

    /// Mounts `root` in a window without presenting any view controller, flushes its initial
    /// layout turn before running `body`, and always tears down the window before returning.
    @MainActor private func withWindow(
        frame: CGRect = CGRect(x: 0, y: 0, width: 402, height: 874),
        root: UIViewController,
        _ body: @MainActor (UIWindow) async throws -> Void
    ) async throws {
        let window = UIWindow(frame: frame)
        window.rootViewController = root
        window.isHidden = false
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

    /// Embeds `child` inside `parent` (`addChild` + view in hierarchy + `didMove`) without
    /// presenting.
    @MainActor private func embedChild(_ child: UIViewController, in parent: UIViewController) {
        parent.addChild(child)
        child.view.frame = parent.view.bounds
        child.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        parent.view.addSubview(child.view)
        child.didMove(toParent: parent)
        CATransaction.flush()
        child.view.layoutIfNeeded()
    }

    @MainActor private func removeChild(_ child: UIViewController) {
        child.willMove(toParent: nil)
        child.view.removeFromSuperview()
        child.removeFromParent()
    }

    /// Info over a window, its first page read and listed, with nothing covered. The made-up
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
        try await withWindow(root: controller) { window in
            try await until(controller, "the first page is listed", each: {
                controller.view.layoutIfNeeded()
                controller.collectionView.layoutIfNeeded()
            }) {
                !controller.listedForTest.isEmpty && !controller.readingForTest
            }
            controller.view.layoutIfNeeded()
            controller.collectionView.layoutIfNeeded()
            try await body(controller, window)
        }
    }

    /// Info embedded as a child of a plain container root view controller (never presented), its
    /// first page read and listed.
    @MainActor private func withEmbeddedInfo(
        _ model: MessagesFixtureModel,
        _ chat: UUID,
        host: StubHost,
        now: (@MainActor () -> Date)? = nil,
        _ body: @MainActor (ChatInfoViewController, UIWindow) async throws -> Void
    ) async throws {
        await model.picturesWritten()
        let container = UIViewController()
        let controller = ChatInfoViewController(state: ChatInfoState(model: model, conversation: chat), host: host, onFold: nil)
        controller.nowForTest = now
        try await withWindow(root: container) { window in
            embedChild(controller, in: container)
            defer { removeChild(controller) }
            try await until(controller, "the first page is listed", each: {
                controller.view.layoutIfNeeded()
                controller.collectionView.layoutIfNeeded()
            }) {
                !controller.listedForTest.isEmpty && !controller.readingForTest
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

    @MainActor private func printLandingPhases(_ controller: ChatInfoViewController, from start: Int) {
        func ms(_ duration: Duration?) -> String {
            let (seconds, attoseconds) = (duration ?? .zero).components
            return String(format: "%.3f", Double(seconds) * 1_000.0 + Double(attoseconds) / 1e15)
        }
        func line(_ prefix: String, kind: String, total: Duration, phases: [String: Duration]) -> String {
            "\(prefix) kind=\(kind) total=\(ms(total)) steps=\(ms(phases["steps"])) apply=\(ms(phases["apply"])) layout=\(ms(phases["layout"])) redraw=\(ms(phases["redraw"])) notes=\(ms(phases["notes"])) cover=\(ms(phases["cover"])) lease=\(ms(phases["lease"])) deferred=\(ms(phases["deferred"]))"
        }
        let phasesList = Array(controller.landingPhasesForTest.dropFirst(start))
        let details = Array(controller.landingDetailsForTest.dropFirst(start))
        let entries = Array(zip(details, phasesList))
        for (detail, phases) in entries {
            print(line("LANDING-PHASES", kind: detail.kind, total: detail.total, phases: phases))
        }
        if let worst = entries.max(by: { $0.0.total < $1.0.total }) {
            print(line("LANDING-PHASES-WORST", kind: worst.0.kind, total: worst.0.total, phases: worst.1))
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

        try await withEmbeddedInfo(model, chat, host: host, now: { clockNow }) { controller, _ in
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

            // Structural round 4: held media tap that issues the viewer open during a landing.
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
                let opensBefore = controller.viewerOpensIssuedForTest
                var sawPresent = false
                controller.onViewerPresentForTest = { _ in sawPresent = true }
                defer { controller.onViewerPresentForTest = nil }
                controller.pinForTest(pinItem.id, true)
                #expect(controller.readingForTest, "held viewer tap: read is due")
                controller.tapForTest(tapTarget.id)
                #expect(controller.heldForTest == 1, "held viewer tap: tap is held")
                try await until(controller, "held media tap opens viewer during landing", each: {
                    controller.view.layoutIfNeeded()
                    controller.collectionView.layoutIfNeeded()
                }) {
                    controller.viewerOpensIssuedForTest > opensBefore
                        && !controller.readingForTest && controller.heldForTest == 0
                        && controller.pinMovesAppliedForTest > movesBefore
                }
                #expect(sawPresent, "held media tap issued viewer open")
                #expect(controller.lastViewerItemCountForTest >= 2_000, "viewer opened with the full gallery order")
                #expect(controller.wholeListPassesForTest == passes, "held media tap landing: no whole-list pass on main")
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
            var worstHoldCPU = holdsCPU.max() ?? .zero
            if let deferredOpenCPU = controller.deferredOpenCPUForTest {
                worstHoldCPU = max(worstHoldCPU, deferredOpenCPU)
            }
            let worstApplyCPU = appliesCPU.max() ?? .zero
            print("gallery 3000 list (seed \(seed)): \(bySection.count) section-by-section applies, worst \(bySection.max() ?? .zero); whole-list applies \(listApplies.filter { !$0.bySection }.map(\.cost))")
            print("gallery 3000 gate (seed \(seed)): \(holds.count) held actions, worst hold CPU \(worstHoldCPU) (wall \(worstHold)); \(applies.count) landings (\(controller.pinMovesAppliedForTest) pin moves) over \(listed.count) items, worst landing CPU \(worstApplyCPU) (wall \(worstApply))")
            printLandingPhases(controller, from: listAppliesStart)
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
            embedChild(controller, in: messages)
            defer { removeChild(controller) }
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
            var worstHoldCPU = holdsCPU.max() ?? .zero
            if let deferredOpenCPU = controller.deferredOpenCPUForTest {
                worstHoldCPU = max(worstHoldCPU, deferredOpenCPU)
            }
            let worstApplyCPU = appliesCPU.max() ?? .zero
            print("gallery 3000 hide-media bridge: \(holdsCPU.count) holds (worst CPU \(worstHoldCPU)); \(appliesCPU.count) landings (worst CPU \(worstApplyCPU)) over \(conversation.hiddenVisit.mediaElsewhere.count) tracked media")
            printLandingPhases(controller, from: listAppliesStart)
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
        let galleryIDs = ChatGalleryIDs()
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
        func gallery(_ ids: [String]) -> [I] { ids.map { I.gallery(galleryIDs.id(for: $0)) } }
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
            cover: openCover, hidesMedia: false, marks: [], before: [:], shownItems: [:], applied: nil, basis: 0, now: aprilDate, galleryIDs: galleryIDs
        ))
        #expect(initialPlan.snapshot.sectionIdentifiers.suffix(3).elementsEqual([.coverRow, .pinned(.media), .month(.media, april)]))
        #expect(!initialPlan.snapshot.sectionIdentifiers.contains(.month(.media, may)), "May does not exist yet under April clock")
        #expect(initialPlan.snapshot.itemIdentifiers(inSection: .coverRow).isEmpty)
        #expect(initialPlan.snapshot.itemIdentifiers(inSection: .pinned(.media)).isEmpty)

        let nextMonthPlan = ChatInfoViewController.plan(ChatInfoViewController.ListInputs(
            structure: structure, tab: .media, data: ChatInfoViewController.TabData(items: [mayItem, aprilItem], loaded: true),
            cover: openCover, hidesMedia: false, marks: [], before: initialPlan.byID, shownItems: initialPlan.byID,
            applied: initialPlan.snapshot, basis: 1, now: mayDate, galleryIDs: galleryIDs
        ))
        let rolloverSteps = try #require(nextMonthPlan.steps, "April→May rollover lands via steps without a whole apply")
        #expect(rolloverSteps.contains(.insertSection(.month(.media, may), before: .month(.media, april))))
        try applySteps(from: initialPlan.snapshot, to: nextMonthPlan.snapshot)
        #expect(nextMonthPlan.snapshot.itemIdentifiers(inSection: .month(.media, may)) == [.gallery(galleryIDs.id(for: mayItem.id))])

        let wholeMayPlan = ChatInfoViewController.plan(ChatInfoViewController.ListInputs(
            structure: structure, tab: .media, data: ChatInfoViewController.TabData(items: [mayItem, aprilItem], loaded: true),
            cover: openCover, hidesMedia: false, marks: [], before: [:], shownItems: [:], applied: nil, basis: 0, now: mayDate, galleryIDs: galleryIDs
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
            cover: openCover, hidesMedia: false, marks: [], before: [:], shownItems: [:], applied: nil, basis: 0, now: aprilDate, galleryIDs: galleryIDs
        ))
        let mayOverEmptyApril = ChatInfoViewController.plan(ChatInfoViewController.ListInputs(
            structure: structure, tab: .media, data: ChatInfoViewController.TabData(items: [mayItem, marchShown], loaded: true),
            cover: openCover, hidesMedia: false, marks: [], before: emptyAprilPlan.byID, shownItems: emptyAprilPlan.byID,
            applied: emptyAprilPlan.snapshot, basis: 1, now: mayDate, galleryIDs: galleryIDs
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
            applied: nextMonthPlan.snapshot, basis: 2, now: mayDate, galleryIDs: galleryIDs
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
                applied: nil, basis: 0, now: mayDate, galleryIDs: controller.galleryIDs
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

    /// A link covered in the visit before Info hears starts no picture decode, and once uncovered
    /// visible link rows ask for their pictures.
    @MainActor @Test func aLinkCoveredBeforeInfoHearsStartsNoDecode() async throws {
        let model = MessagesFixtureModel(.gallery)
        let chat = MessagesFixtureModel.GalleryConversation.crew
        // Keep pictured links below the initial viewport and prefetch range so none starts
        // decoding while uncovered before `host.covered` is set.
        var history = model.messages(in: chat)
        for index in 0..<30 {
            history.append(ChatMessage(
                id: UUID(), sender: model.me, isOwn: true,
                text: "https://example.com/plain/\(index)",
                date: model.now.addingTimeInterval(-300 + Double(index))
            ))
        }
        model.replaceHistory(history, in: chat)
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
            if let firstPictured = links.filter({ $0.link?.thumb != nil || $0.link?.imageFile != nil }).max(by: { $0.date < $1.date }) {
                for _ in 0..<4 {
                    if controller.scrollToItemForTest(firstPictured.id) { break }
                }
                controller.scrollToItemForTest(firstPictured.id)
            }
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
            embedChild(controller, in: messages)
            defer { removeChild(controller) }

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

    /// Media section headers and status/cover rows use cached measured `.absolute` heights rather
    /// than fixed constants, so neither wrapped month headers nor the cover row or empty state clip
    /// at AX5 (`.accessibilityExtraExtraExtraLarge`) or `.large`.
    @MainActor @Test func theGalleryHeaderAndStatusRowsAreNotClippedAtTheLargestTextSize() async throws {
        let model = MessagesFixtureModel(.media)
        let chat = MessagesFixtureModel.MediaConversation.photos
        await model.picturesWritten()
        model.setHidesMedia(false, for: chat)
        let sampleFile = try #require(model.messages(in: chat).lazy.flatMap(\.media).compactMap(\.file).first)

        let septemberDate = try #require(Calendar.current.date(from: DateComponents(year: 2026, month: 9, day: 15, hour: 12)))
        let octoberDate = try #require(Calendar.current.date(from: DateComponents(year: 2026, month: 10, day: 15, hour: 12)))
        let novemberDate = try #require(Calendar.current.date(from: DateComponents(year: 2026, month: 11, day: 15, hour: 12)))

        func makePhotoMessage(date: Date, hidden: Bool = false) -> ChatMessage {
            let id = UUID()
            var message = ChatMessage(id: id, sender: model.me, isOwn: true, text: "", date: date, canUnsend: true)
            message.isHidden = hidden
            message.media = [ChatMedia(id: "\(id.uuidString)/0", index: 0, kind: .photo, aspect: 1, file: sampleFile, state: .ready)]
            return message
        }

        let septemberPhoto = makePhotoMessage(date: septemberDate)
        let coveredPhoto = makePhotoMessage(date: octoberDate, hidden: true)
        let novemberPhoto = makePhotoMessage(date: novemberDate)
        model.replaceHistory([septemberPhoto, coveredPhoto, novemberPhoto], in: chat)
        model.update(chat) { $0.hiddenMessageIDs = [coveredPhoto.id] }

        let host = StubHost()
        host.hidesMedia = false
        host.covered = [coveredPhoto.id]

        try await withEmbeddedInfo(model, chat, host: host, now: { novemberDate }) { controller, _ in
            @MainActor func assertFits(_ view: UIView, label: String) -> CGFloat {
                let width = view.frame.width
                #expect(width > 0, "\(label): non-zero width")
                let needed = view.systemLayoutSizeFitting(
                    CGSize(width: width, height: UIView.layoutFittingCompressedSize.height),
                    withHorizontalFittingPriority: .required,
                    verticalFittingPriority: .fittingSizeLevel
                )
                #expect(needed.height > 0, "\(label): measured height > 0")
                #expect(
                    view.frame.height + 0.5 >= needed.height,
                    "\(label): frame height \(view.frame.height) < needed \(needed.height) at width \(width)"
                )
                return needed.height
            }

            @MainActor func scrollToReveal(_ rect: CGRect, in list: UICollectionView) {
                let minY = -list.adjustedContentInset.top
                let maxY = max(minY, list.contentSize.height - list.bounds.height + list.adjustedContentInset.bottom)
                list.contentOffset.y = min(maxY, max(minY, rect.minY - 60))
                controller.view.layoutIfNeeded()
                list.layoutIfNeeded()
            }

            @MainActor func checkCategory(_ category: UIContentSizeCategory) async throws -> (maxHeaderNeeded: CGFloat, emptyNeeded: CGFloat) {
                controller.traitOverrides.preferredContentSizeCategory = category
                controller.updateTraitsIfNeeded()
                controller.view.setNeedsLayout()
                controller.view.layoutIfNeeded()
                controller.collectionView.layoutIfNeeded()
                CATransaction.flush()
                await nextMainTurn()
                controller.view.layoutIfNeeded()
                controller.collectionView.layoutIfNeeded()
                #expect(controller.traitCollection.preferredContentSizeCategory == category)

                if controller.selectedTab != .media {
                    controller.pickForTest(.media)
                    try await until(controller, "media tab active at \(category.rawValue)", each: {
                        controller.view.layoutIfNeeded()
                        controller.collectionView.layoutIfNeeded()
                    }) {
                        controller.selectedTab == .media
                            && !controller.readingForTest
                            && controller.listedForTest.count == 2
                            && controller.sectionIdentifiersForTest.contains(.coverRow)
                            && controller.itemIdentifiersForTest(in: .coverRow) == [.cover(fills: false)]
                    }
                    controller.view.layoutIfNeeded()
                    controller.collectionView.layoutIfNeeded()
                }

                let list = controller.collectionView!
                let mediaSections = controller.sectionIdentifiersForTest
                let coverSectionIndex = try #require(mediaSections.firstIndex(of: .coverRow), "coverRow section present")
                try #require(controller.itemIdentifiersForTest(in: .coverRow) == [.cover(fills: false)], "coverRow item present")
                let monthIndices = mediaSections.enumerated().compactMap { index, section -> Int? in
                    guard case .month(.media, _) = section, !controller.itemIdentifiersForTest(in: section).isEmpty else { return nil }
                    return index
                }
                try #require(monthIndices.count >= 2, "at least two non-empty month sections on media tab")

                var checkedHeaderSections = Set<Int>()
                var maxHeaderNeeded: CGFloat = 0

                let coverPath = IndexPath(item: 0, section: coverSectionIndex)
                let coverAttrs = try #require(list.layoutAttributesForItem(at: coverPath), "coverRow layout attributes")
                scrollToReveal(coverAttrs.frame, in: list)
                let coverCell = try #require(list.cellForItem(at: coverPath), "coverRow cell visible at \(category.rawValue)")
                _ = assertFits(coverCell, label: "coverRow (\(category.rawValue))")

                for sectionIndex in monthIndices {
                    let headerPath = IndexPath(item: 0, section: sectionIndex)
                    let headerAttrs = try #require(
                        list.layoutAttributesForSupplementaryElement(ofKind: UICollectionView.elementKindSectionHeader, at: headerPath),
                        "month header layout attributes"
                    )
                    scrollToReveal(headerAttrs.frame, in: list)
                    let headerView = try #require(
                        list.supplementaryView(forElementKind: UICollectionView.elementKindSectionHeader, at: headerPath),
                        "month header visible at section \(sectionIndex) (\(category.rawValue))"
                    )
                    let needed = assertFits(headerView, label: "header section \(sectionIndex) (\(category.rawValue))")
                    maxHeaderNeeded = max(maxHeaderNeeded, needed)
                    checkedHeaderSections.insert(sectionIndex)

                    for visiblePath in list.indexPathsForVisibleSupplementaryElements(ofKind: UICollectionView.elementKindSectionHeader) {
                        guard let visibleHeader = list.supplementaryView(
                            forElementKind: UICollectionView.elementKindSectionHeader, at: visiblePath
                        ) else { continue }
                        let visibleNeeded = assertFits(visibleHeader, label: "visible header section \(visiblePath.section) (\(category.rawValue))")
                        maxHeaderNeeded = max(maxHeaderNeeded, visibleNeeded)
                        checkedHeaderSections.insert(visiblePath.section)
                    }
                    for visiblePath in list.indexPathsForVisibleItems {
                        guard mediaSections.indices.contains(visiblePath.section) else { continue }
                        let section = mediaSections[visiblePath.section]
                        guard section == .coverRow || section == .status,
                              let cell = list.cellForItem(at: visiblePath) else { continue }
                        _ = assertFits(cell, label: "visible \(section) (\(category.rawValue))")
                    }
                }
                #expect(checkedHeaderSections.count >= 2, "checked at least two month headers at \(category.rawValue)")

                controller.pickForTest(.files)
                try await until(controller, "files tab empty state at \(category.rawValue)", each: {
                    controller.view.layoutIfNeeded()
                    controller.collectionView.layoutIfNeeded()
                }) {
                    controller.selectedTab == .files
                        && !controller.readingForTest
                        && controller.sectionIdentifiersForTest.contains(.status)
                        && controller.itemIdentifiersForTest(in: .status) == [.empty(.files)]
                }
                controller.view.layoutIfNeeded()
                list.layoutIfNeeded()
                let fileSections = controller.sectionIdentifiersForTest
                let statusSectionIndex = try #require(fileSections.firstIndex(of: .status), "status section present on empty tab")
                let statusPath = IndexPath(item: 0, section: statusSectionIndex)
                let statusAttrs = try #require(list.layoutAttributesForItem(at: statusPath), "empty status layout attributes")
                scrollToReveal(statusAttrs.frame, in: list)
                let emptyCell = try #require(list.cellForItem(at: statusPath), "empty status cell visible at \(category.rawValue)")
                let emptyNeeded = assertFits(emptyCell, label: "empty files status (\(category.rawValue))")
                for visiblePath in list.indexPathsForVisibleItems {
                    guard fileSections.indices.contains(visiblePath.section) else { continue }
                    let section = fileSections[visiblePath.section]
                    guard section == .coverRow || section == .status,
                          let cell = list.cellForItem(at: visiblePath) else { continue }
                    _ = assertFits(cell, label: "visible \(section) on files (\(category.rawValue))")
                }

                return (maxHeaderNeeded, emptyNeeded)
            }

            let ax5 = try await checkCategory(.accessibilityExtraExtraExtraLarge)
            let large = try await checkCategory(.large)
            #expect(ax5.maxHeaderNeeded > 36, "AX5 header (\(ax5.maxHeaderNeeded)) exceeds old 36 pt estimate")
            #expect(ax5.maxHeaderNeeded > large.maxHeaderNeeded, "AX5 header (\(ax5.maxHeaderNeeded)) taller than .large (\(large.maxHeaderNeeded))")
            #expect(ax5.emptyNeeded > large.emptyNeeded, "AX5 empty state (\(ax5.emptyNeeded)) taller than .large (\(large.emptyNeeded))")
        }
    }

    @MainActor @Test func theHeightCacheStaysBounded() {
        let cache = ChatGalleryHeightCache()
        let traits = UITraitCollection(preferredContentSizeCategory: .large)
        for index in 0..<(FixedChoices.messagesGalleryHeightCacheLimit + 50) {
            let month = ChatGalleryRules.Month(year: 2000 + index / 12, month: (index % 12) + 1)
            _ = cache.headerHeight(for: .month(.media, month), width: 390, traits: traits)
        }
        #expect(cache.countForTest > 0)
        #expect(cache.countForTest <= FixedChoices.messagesGalleryHeightCacheLimit)
    }

    /// On a 2,400-item Media gallery, a page landing that appends an older month only recomputes
    /// the changed/appended sections in `ChatGalleryGridLayout.prepare()` rather than
    /// re-measuring every section in the collection view.
    @MainActor @Test func theGridLayoutPreparesOnlyChangedSections() async throws {
        let model = MessagesFixtureModel(.gallery)
        let chat = MessagesFixtureModel.GalleryConversation.crew
        let host = StubHost()
        host.hidesMedia = false

        try await withEmbeddedInfo(model, chat, host: host) { controller, _ in
            controller.measuresLayoutForTest = true
            let list = controller.collectionView!
            let layout = try #require(list.collectionViewLayout as? ChatGalleryGridLayout, "Media tab uses ChatGalleryGridLayout")

            // Load pages up to ~2,040 items, leaving the tail pages (bringing older months up to
            // 2,400 items) to measure one landing at a time.
            var pages = 0
            while controller.listedForTest.count < 2_040 && !controller.tabAtEndForTest {
                let before = controller.listedForTest.count
                controller.view.layoutIfNeeded()
                list.layoutIfNeeded()
                list.contentOffset.y = max(0, list.contentSize.height - list.bounds.height)
                list.layoutIfNeeded()
                try await until(controller, "setup page joins", each: {
                    controller.view.layoutIfNeeded()
                    list.layoutIfNeeded()
                }) {
                    controller.listedForTest.count > before || controller.tabAtEndForTest
                }
                pages += 1
                try #require(pages <= 40, "no more pages than the tab has")
            }
            try #require(!controller.tabAtEndForTest, "tail pages remain")

            var appendedMonthLandings = 0
            while !controller.tabAtEndForTest {
                try await until(controller, "settled before next tail page", each: {
                    controller.view.layoutIfNeeded()
                    list.layoutIfNeeded()
                }) {
                    !controller.readingForTest && controller.pageReadsForTest == 0
                        && !controller.listedForTest.contains { $0.media?.state == .loading }
                }
                let sectionsBefore = controller.sectionIdentifiersForTest
                let monthsBefore = Set(controller.listedForTest.map { ChatGalleryRules.month(of: $0.date) })
                let countBefore = controller.listedForTest.count
                let measuredBefore = layout.sectionsMeasuredForTest

                list.contentOffset.y = max(0, list.contentSize.height - list.bounds.height)
                list.layoutIfNeeded()
                try await until(controller, "tail page lands", each: {
                    controller.view.layoutIfNeeded()
                    list.layoutIfNeeded()
                }) {
                    (controller.listedForTest.count > countBefore || controller.tabAtEndForTest)
                        && !controller.readingForTest && controller.pageReadsForTest == 0
                }
                controller.view.layoutIfNeeded()
                list.layoutIfNeeded()

                let monthsAfter = Set(controller.listedForTest.map { ChatGalleryRules.month(of: $0.date) })
                let measured = layout.sectionsMeasuredForTest - measuredBefore
                if monthsAfter.count > monthsBefore.count {
                    appendedMonthLandings += 1
                    let totalSections = controller.sectionIdentifiersForTest.count
                    let stepSections = controller.lastPlanStepSectionsForTest
                    #expect(sectionsBefore.count >= 15, "gallery already has many sections (\(sectionsBefore.count))")
                    #expect(stepSections > 0, "landing applied incremental steps naming changed sections")
                    #expect(measured > 0, "appending a month recomputed at least one section")
                    #expect(
                        measured <= stepSections + 2,
                        "prepare() recomputed \(measured) sections on a month-appending landing (expected <= \(stepSections + 2) for \(stepSections) step sections of \(totalSections))"
                    )
                    #expect(
                        measured < totalSections / 4,
                        "prepare() recomputed \(measured) sections on a month-appending landing (expected < \(totalSections / 4) of \(totalSections))"
                    )
                    let lastSection = totalSections - 1
                    let headerAttrs = list.layoutAttributesForSupplementaryElement(
                        ofKind: UICollectionView.elementKindSectionHeader,
                        at: IndexPath(item: 0, section: lastSection)
                    )
                    let itemAttrs = list.layoutAttributesForItem(at: IndexPath(item: 0, section: lastSection))
                    #expect((headerAttrs?.frame.height ?? 0) > 0, "appended month header has non-zero height")
                    #expect((itemAttrs?.frame.height ?? 0) > 0, "appended month first tile has non-zero height")
                }
                pages += 1
                try #require(pages <= 40, "no more pages than the tab has")
            }

            #expect(controller.listedForTest.count >= 2_400, "all 2,400 media items loaded")
            #expect(appendedMonthLandings >= 1, "measured at least one page landing that appended a month")
        }
    }

    /// On a large Media gallery, visible cells (and accessible pinned/month headers) sorted in
    /// VoiceOver's section-then-item order read row by row in layout direction, and every month
    /// header sits above the first tile of its section — both at the top and after scrolling to
    /// the middle of the content.
    @MainActor @Test func theGridKeepsReadingOrderForVoiceOver() async throws {
        let model = MessagesFixtureModel(.gallery)
        let chat = MessagesFixtureModel.GalleryConversation.crew
        let host = StubHost()
        host.hidesMedia = false

        try await withEmbeddedInfo(model, chat, host: host) { controller, _ in
            let list = controller.collectionView!
            _ = try #require(list.collectionViewLayout as? ChatGalleryGridLayout, "Media tab uses ChatGalleryGridLayout")

            @MainActor func nonEmptyMonthSections() -> [Int] {
                controller.sectionIdentifiersForTest.enumerated().compactMap { index, section in
                    guard case .month(.media, _) = section, !controller.itemIdentifiersForTest(in: section).isEmpty else { return nil }
                    return index
                }
            }

            var pages = 0
            while (controller.listedForTest.count < 720 || nonEmptyMonthSections().count < 4) && !controller.tabAtEndForTest {
                let before = controller.listedForTest.count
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

            let minOffsetY = -list.adjustedContentInset.top
            list.contentOffset.y = minOffsetY
            controller.view.layoutIfNeeded()
            list.layoutIfNeeded()
            try await until(controller, "media gallery settles", each: {
                controller.view.layoutIfNeeded()
                list.layoutIfNeeded()
            }) {
                !controller.readingForTest && controller.pageReadsForTest == 0
                    && !controller.listedForTest.contains { $0.media?.state == .loading }
            }
            controller.view.layoutIfNeeded()
            list.layoutIfNeeded()

            let monthSections = nonEmptyMonthSections()
            try #require(monthSections.count >= 2, "multiple non-empty month sections loaded")

            @MainActor func checkReadingOrder(_ label: String) throws -> Set<Int> {
                let sections = controller.sectionIdentifiersForTest
                let isRTL = list.traitCollection.layoutDirection == .rightToLeft
                var elements: [(section: Int, isHeader: Bool, item: Int, frame: CGRect)] = []
                var visibleTileCount = 0

                for indexPath in list.indexPathsForVisibleItems {
                    guard let cell = list.cellForItem(at: indexPath), !cell.isHidden else { continue }
                    let frame = cell.superview === list ? cell.frame : list.convert(cell.bounds, from: cell)
                    elements.append((section: indexPath.section, isHeader: false, item: indexPath.item, frame: frame))
                    if sections.indices.contains(indexPath.section) {
                        switch sections[indexPath.section] {
                        case .pinned(.media), .month(.media, _):
                            visibleTileCount += 1
                        default:
                            break
                        }
                    }
                }

                var visibleMonthHeaders = Set<Int>()
                for indexPath in list.indexPathsForVisibleSupplementaryElements(ofKind: UICollectionView.elementKindSectionHeader) {
                    guard sections.indices.contains(indexPath.section) else { continue }
                    guard let header = list.supplementaryView(
                        forElementKind: UICollectionView.elementKindSectionHeader, at: indexPath
                    ), !header.isHidden else { continue }
                    let headerFrame = header.superview === list ? header.frame : list.convert(header.bounds, from: header)
                    switch sections[indexPath.section] {
                    case .pinned(.media):
                        if header.isAccessibilityElement || header.accessibilityTraits.contains(.header) {
                            elements.append((section: indexPath.section, isHeader: true, item: indexPath.item, frame: headerFrame))
                        }
                    case .month(.media, _):
                        visibleMonthHeaders.insert(indexPath.section)
                        if header.isAccessibilityElement || header.accessibilityTraits.contains(.header) {
                            elements.append((section: indexPath.section, isHeader: true, item: indexPath.item, frame: headerFrame))
                        }
                        let firstTilePath = IndexPath(item: 0, section: indexPath.section)
                        let firstTileFrame: CGRect?
                        if let firstCell = list.cellForItem(at: firstTilePath) {
                            firstTileFrame = firstCell.superview === list ? firstCell.frame : list.convert(firstCell.bounds, from: firstCell)
                        } else {
                            firstTileFrame = list.layoutAttributesForItem(at: firstTilePath)?.frame
                        }
                        let tileFrame = try #require(firstTileFrame, "\(label): first tile frame for month section \(indexPath.section)")
                        #expect(
                            headerFrame.maxY <= tileFrame.minY + 0.5,
                            "\(label): month header \(indexPath.section) maxY (\(headerFrame.maxY)) sits above first tile minY (\(tileFrame.minY))"
                        )
                        #expect(
                            headerFrame.minY < tileFrame.minY,
                            "\(label): month header \(indexPath.section) starts above its first tile"
                        )
                    default:
                        continue
                    }
                }

                #expect(visibleTileCount >= 4, "\(label): media tiles are visible")
                elements.sort { lhs, rhs in
                    if lhs.section != rhs.section { return lhs.section < rhs.section }
                    if lhs.isHeader != rhs.isHeader { return lhs.isHeader }
                    return lhs.item < rhs.item
                }

                for index in 1..<elements.count {
                    let prev = elements[index - 1]
                    let next = elements[index]
                    let sameRow = abs(next.frame.minY - prev.frame.minY) <= 0.5
                    if sameRow {
                        if isRTL {
                            #expect(
                                next.frame.minX < prev.frame.minX,
                                "\(label): RTL same-row (\(next.section), \(next.item)) minX \(next.frame.minX) < (\(prev.section), \(prev.item)) minX \(prev.frame.minX)"
                            )
                        } else {
                            #expect(
                                next.frame.minX > prev.frame.minX,
                                "\(label): LTR same-row (\(next.section), \(next.item)) minX \(next.frame.minX) > (\(prev.section), \(prev.item)) minX \(prev.frame.minX)"
                            )
                        }
                    } else {
                        #expect(
                            next.frame.minY > prev.frame.minY,
                            "\(label): later (\(next.section), \(next.item)) minY \(next.frame.minY) > (\(prev.section), \(prev.item)) minY \(prev.frame.minY)"
                        )
                    }
                }
                return visibleMonthHeaders
            }

            // Every loaded non-empty month header's layout frame sits above its section's first tile.
            for sectionIndex in monthSections {
                let headerAttrs = try #require(
                    list.layoutAttributesForSupplementaryElement(
                        ofKind: UICollectionView.elementKindSectionHeader,
                        at: IndexPath(item: 0, section: sectionIndex)
                    ),
                    "month header attributes for section \(sectionIndex)"
                )
                let firstTileAttrs = try #require(
                    list.layoutAttributesForItem(at: IndexPath(item: 0, section: sectionIndex)),
                    "first tile attributes for section \(sectionIndex)"
                )
                #expect(
                    headerAttrs.frame.maxY <= firstTileAttrs.frame.minY + 0.5,
                    "month header \(sectionIndex) sits above its first tile"
                )
                #expect(
                    headerAttrs.frame.minY < firstTileAttrs.frame.minY,
                    "month header \(sectionIndex) starts above its first tile"
                )
            }

            var seenMonthHeaders = try checkReadingOrder("top")

            let maxOffsetY = max(minOffsetY, list.contentSize.height - list.bounds.height + list.adjustedContentInset.bottom)
            list.contentOffset.y = minOffsetY + (maxOffsetY - minOffsetY) / 2
            controller.view.layoutIfNeeded()
            list.layoutIfNeeded()
            seenMonthHeaders.formUnion(try checkReadingOrder("middle"))

            // Also place a middle month's header and first tiles on screen to check live header order there.
            let middleMonth = monthSections[monthSections.count / 2]
            let middleHeaderAttrs = try #require(
                list.layoutAttributesForSupplementaryElement(
                    ofKind: UICollectionView.elementKindSectionHeader,
                    at: IndexPath(item: 0, section: middleMonth)
                ),
                "middle month header attributes"
            )
            list.contentOffset.y = min(maxOffsetY, max(minOffsetY, middleHeaderAttrs.frame.minY - 200))
            controller.view.layoutIfNeeded()
            list.layoutIfNeeded()
            let boundaryHeaders = try checkReadingOrder("middle month boundary")
            seenMonthHeaders.formUnion(boundaryHeaders)
            #expect(boundaryHeaders.contains(middleMonth), "middle month header view is visible and checked")
            #expect(!seenMonthHeaders.isEmpty, "checked live month header views")
        }
    }

    /// `ChatGalleryGridLayout` answers `scrollToItem` and `layoutAttributesForItem(at:)` accurately
    /// for a pinned item, a first-month item, and an item deep in a later loaded page, placing each
    /// cell fully inside the visible inset bounds and clear of the tabs bar and section headers.
    @MainActor @Test func theGridScrollsToAnItemAndJumpsToIt() async throws {
        let model = MessagesFixtureModel(.gallery)
        let chat = MessagesFixtureModel.GalleryConversation.crew
        let host = StubHost()
        host.hidesMedia = false

        try await withEmbeddedInfo(model, chat, host: host) { controller, _ in
            let list = controller.collectionView!
            _ = try #require(list.collectionViewLayout as? ChatGalleryGridLayout, "Media tab uses ChatGalleryGridLayout")

            @MainActor func nonEmptyMonthSections() -> [Int] {
                controller.sectionIdentifiersForTest.enumerated().compactMap { index, section in
                    guard case .month(.media, _) = section, !controller.itemIdentifiersForTest(in: section).isEmpty else { return nil }
                    return index
                }
            }

            var pages = 0
            while (controller.listedForTest.count < 720 || nonEmptyMonthSections().count < 4) && !controller.tabAtEndForTest {
                let before = controller.listedForTest.count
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

            list.contentOffset.y = -list.adjustedContentInset.top
            controller.view.layoutIfNeeded()
            list.layoutIfNeeded()
            try await until(controller, "media gallery settles", each: {
                controller.view.layoutIfNeeded()
                list.layoutIfNeeded()
            }) {
                !controller.readingForTest && controller.pageReadsForTest == 0
                    && !controller.listedForTest.contains { $0.media?.state == .loading }
            }
            controller.view.layoutIfNeeded()
            list.layoutIfNeeded()

            let sections = controller.sectionIdentifiersForTest
            @MainActor func galleryTarget(label: String, sectionIndex: Int, itemIndex: Int) throws -> (label: String, id: String, indexPath: IndexPath) {
                let items = controller.itemIdentifiersForTest(in: sections[sectionIndex])
                try #require(items.indices.contains(itemIndex), "\(label): item \(itemIndex) exists")
                var intID: Int?
                if case .gallery(let value) = items[itemIndex] { intID = value }
                let resolvedIntID = try #require(intID, "\(label): expected .gallery item")
                let id = try #require(controller.galleryIDs.string(for: resolvedIntID), "\(label): interned id resolves")
                return (label: label, id: id, indexPath: IndexPath(item: itemIndex, section: sectionIndex))
            }

            let pinnedSectionIndex = try #require(sections.firstIndex(of: .pinned(.media)), "pinned media section exists")
            let pinnedTarget = try galleryTarget(label: "pinned", sectionIndex: pinnedSectionIndex, itemIndex: 0)

            let monthSectionIndices = nonEmptyMonthSections()
            let firstMonthSectionIndex = try #require(monthSectionIndices.first, "first non-empty month section exists")
            let firstMonthTarget = try galleryTarget(label: "first month", sectionIndex: firstMonthSectionIndex, itemIndex: 0)

            var monthItems: [(id: String, indexPath: IndexPath)] = []
            for sectionIndex in monthSectionIndices {
                let items = controller.itemIdentifiersForTest(in: sections[sectionIndex])
                for itemIndex in items.indices {
                    if case .gallery(let intID) = items[itemIndex], let id = controller.galleryIDs.string(for: intID) {
                        monthItems.append((id: id, indexPath: IndexPath(item: itemIndex, section: sectionIndex)))
                    }
                }
            }
            try #require(monthItems.count > MessagesFixtureModel.galleryPageSize * 2, "later pages are loaded")
            let deepPick = monthItems.dropFirst(MessagesFixtureModel.galleryPageSize * 2)
                .first { $0.indexPath.section > firstMonthSectionIndex }
                ?? monthItems[monthItems.count / 2]
            let deepTarget = (label: "deep later page", id: deepPick.id, indexPath: deepPick.indexPath)

            let targets = [deepTarget, pinnedTarget, firstMonthTarget]
            var onScreenFrames: [(label: String, indexPath: IndexPath, frame: CGRect)] = []

            for target in targets {
                #expect(controller.scrollToItemForTest(target.id), "\(target.label): scrollToItemForTest returns true")
                let cell = try #require(controller.cellForTest(target.id), "\(target.label): cell is on screen")
                let cellFrame = cell.superview === list ? cell.frame : list.convert(cell.bounds, from: cell)
                let visibleRect = list.bounds.inset(by: list.adjustedContentInset)
                #expect(
                    visibleRect.insetBy(dx: -0.5, dy: -0.5).contains(cellFrame),
                    "\(target.label): cell frame \(cellFrame) lies inside visible bounds \(visibleRect)"
                )
                if let tabsBar = list.subviews.first(where: { $0 is ChatGalleryTabsBar }), !tabsBar.isHidden {
                    let tabsOverlap = cellFrame.intersection(tabsBar.frame)
                    #expect(
                        tabsOverlap.isNull || tabsOverlap.isEmpty || tabsOverlap.height <= 0.5,
                        "\(target.label): cell frame \(cellFrame) is not under tabs bar \(tabsBar.frame)"
                    )
                }
                for headerPath in list.indexPathsForVisibleSupplementaryElements(ofKind: UICollectionView.elementKindSectionHeader) {
                    guard let header = list.supplementaryView(
                        forElementKind: UICollectionView.elementKindSectionHeader, at: headerPath
                    ), !header.isHidden else { continue }
                    let headerFrame = header.superview === list ? header.frame : list.convert(header.bounds, from: header)
                    let headerOverlap = cellFrame.intersection(headerFrame)
                    #expect(
                        headerOverlap.isNull || headerOverlap.isEmpty || headerOverlap.height <= 0.5,
                        "\(target.label): cell frame \(cellFrame) is not under header \(headerFrame) at section \(headerPath.section)"
                    )
                }
                let liveAttrs = try #require(list.layoutAttributesForItem(at: target.indexPath), "\(target.label): layout attributes exist")
                #expect(liveAttrs.frame == cellFrame, "\(target.label): layoutAttributesForItem matches cell frame on screen")
                onScreenFrames.append((label: target.label, indexPath: target.indexPath, frame: cellFrame))
            }

            for entry in onScreenFrames {
                let attrs = try #require(list.layoutAttributesForItem(at: entry.indexPath), "\(entry.label): layout attributes exist after jumps")
                #expect(attrs.frame == entry.frame, "\(entry.label): layoutAttributesForItem matches recorded on-screen cell frame")
            }
        }
    }

    /// A read-again at 2,400 items joins its pages off the main thread and releases the replaced
    /// `TabData` off the main thread via `releaseLater(_:)`.
    @MainActor @Test func aReadAgainJoinsPagesAndFreesTheOldListOffMain() async throws {
        let model = MessagesFixtureModel(.gallery)
        let chat = MessagesFixtureModel.GalleryConversation.crew
        let host = StubHost()
        host.hidesMedia = false

        try await withOpenInfo(model, chat, host: host) { controller, _ in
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
            controller.collectionView.contentOffset.y = 0
            controller.view.layoutIfNeeded()
            controller.collectionView.layoutIfNeeded()
            try await until(controller, "2,400-item gallery settles before read-again", each: {
                controller.view.layoutIfNeeded()
                controller.collectionView.layoutIfNeeded()
            }) {
                !controller.readingForTest && controller.pageReadsForTest == 0
                    && !controller.listedForTest.contains { $0.media?.state == .loading }
                    && controller.notesDeliveredForTest == controller.notesEnqueuedForTest
            }
            await nextMainTurn()
            try #require(controller.listedForTest.count >= 2_400, "all 2,400 media items loaded")

            let targetCandidate = controller.listedForTest.first { !$0.isPinned && $0.media?.state == .ready }
            let target = try #require(targetCandidate)
            let appliesBefore = controller.readAgainAppliesForTest.count
            let joinsBefore = controller.readAgainPagesJoinedOffMainForTest

            model.setGalleryPinned(true, item: target, in: chat)
            try await until(controller, "read-again lands at 2,400 items", each: {
                controller.view.layoutIfNeeded()
                controller.collectionView.layoutIfNeeded()
            }) {
                !controller.readingForTest
                    && controller.readAgainAppliesForTest.count > appliesBefore
                    && controller.listedForTest.contains { $0.id == target.id && $0.isPinned }
            }

            #expect(controller.listedForTest.count >= 2_400, "all 2,400 items remain listed after read-again")
            #expect(controller.readAgainPagesJoinedOffMainForTest > joinsBefore, "read-again joined its pages off the main thread")
            #expect(controller.pagesJoinedOnMainForTest == 0, "no page join ran on the main thread")
            #expect(controller.listsReleasedOnMainForTest == 0, "no TabData was released on the main thread")
        }
    }

    /// Two cells showing the same downloading file (such as old and new cells during an animated
    /// pin move) must each own their own `ChatProgressRing` so UIKit's accessory manager never
    /// loops moving one shared view between them; reconfiguring one cell keeps its ring.
    @MainActor @Test func twoCellsShowingOneDownloadingFileNeverShareItsRing() async throws {
        let model = MessagesFixtureModel(.gallery)
        let chat = MessagesFixtureModel.GalleryConversation.crew
        await model.picturesWritten()
        let fileMessageID = UUID()
        var fileMessage = ChatMessage(id: fileMessageID, sender: model.me, isOwn: true, text: "", date: model.now)
        fileMessage.file = ChatFile(name: "Report.pdf", mimeType: "application/pdf", byteSize: 48_000, state: .loading)
        var history = model.messages(in: chat)
        history.append(fileMessage)
        model.replaceHistory(history, in: chat)

        let host = StubHost()
        host.hidesMedia = false
        try await withOpenInfo(model, chat, host: host) { controller, window in
            controller.pickForTest(.files)
            try await until(controller, "the loading file is listed on Files", each: {
                controller.view.layoutIfNeeded()
                controller.collectionView.layoutIfNeeded()
            }) {
                controller.selectedTab == .files
                    && !controller.readingForTest
                    && controller.listedForTest.contains { $0.message == fileMessageID && $0.file?.state == .loading }
            }
            let loadingCandidate = controller.listedForTest.first { $0.message == fileMessageID && $0.file?.state == .loading }
            let loadingItem = try #require(loadingCandidate)

            func findRing(in view: UIView) -> ChatProgressRing? {
                if let ring = view as? ChatProgressRing { return ring }
                for subview in view.subviews {
                    if let found = findRing(in: subview) { return found }
                }
                return nil
            }

            let container = UIView(frame: CGRect(x: 0, y: 0, width: 370, height: 160))
            window.addSubview(container)
            let cellA = UICollectionViewListCell(frame: CGRect(x: 0, y: 0, width: 370, height: 64))
            let cellB = UICollectionViewListCell(frame: CGRect(x: 0, y: 72, width: 370, height: 64))
            container.addSubview(cellA)
            container.addSubview(cellB)
            defer {
                cellA.accessories = []
                cellB.accessories = []
                container.removeFromSuperview()
            }

            controller.configureLineForTest(cellA, loadingItem)
            controller.configureLineForTest(cellB, loadingItem)

            cellA.setNeedsLayout()
            cellA.layoutIfNeeded()
            let ringA = try #require(findRing(in: cellA), "cell A has a progress ring accessory")

            cellB.setNeedsLayout()
            cellB.layoutIfNeeded()
            let ringB = try #require(findRing(in: cellB), "cell B has a progress ring accessory")

            #expect(ringA !== ringB, "two cells for one downloading file must not share a ChatProgressRing")
            let superviewA = try #require(ringA.superview, "cell A's ring is installed in a superview")
            let superviewB = try #require(ringB.superview, "cell B's ring is installed in a superview")
            #expect(superviewA.isDescendant(of: cellA), "cell A's ring stays inside cell A")
            #expect(superviewB.isDescendant(of: cellB), "cell B's ring stays inside cell B")

            // Reconfiguring cell A for the same item keeps its existing ring instance.
            controller.configureLineForTest(cellA, loadingItem)
            cellA.setNeedsLayout()
            cellA.layoutIfNeeded()
            let ringAAfter = try #require(findRing(in: cellA), "cell A still has a progress ring after reconfigure")
            #expect(ringAAfter === ringA, "reconfiguring cell A reuses its existing ChatProgressRing")
            #expect(ringAAfter.superview?.isDescendant(of: cellA) == true, "cell A's reused ring stays inside cell A")
            #expect(ringB.superview?.isDescendant(of: cellB) == true, "reconfiguring cell A leaves cell B's ring inside cell B")
        }
    }

    /// Interned `.gallery(Int)` identifiers in the live data source are unique within every
    /// snapshot, stay mapped to the exact same `Int` for each item string across paging, read-again
    /// reloads, and tab switches (Media → Links → Media), and round-trip cleanly through
    /// `galleryIDs.string(for:)`.
    @MainActor @Test func galleryIDsAreDistinctPerItemAndStableAcrossPagesReloadsAndTabs() async throws {
        let model = MessagesFixtureModel(.gallery)
        let chat = MessagesFixtureModel.GalleryConversation.crew
        let host = StubHost()
        host.hidesMedia = false

        try await withOpenInfo(model, chat, host: host) { controller, _ in
            var stringToInt = [String: Int]()
            var intToString = [Int: String]()

            @MainActor func collectAndVerify(_ phase: String) -> [Int] {
                var snapshotIDs = [Int]()
                for section in controller.sectionIdentifiersForTest {
                    for case .gallery(let intID) in controller.itemIdentifiersForTest(in: section) {
                        snapshotIDs.append(intID)
                    }
                }
                // (a) No duplicates within a snapshot.
                #expect(snapshotIDs.count == Set(snapshotIDs).count, "\(phase): no duplicate .gallery ids in snapshot")
                var snapshotStrings = Set<String>()
                snapshotStrings.reserveCapacity(snapshotIDs.count)
                var invalidIDs = 0
                var missingStrings = 0
                var existingMismatches = 0
                var stabilityMismatches = 0
                var sharedIntCollisions = 0
                for intID in snapshotIDs {
                    if intID <= 0 { invalidIDs += 1 }
                    guard let string = controller.galleryIDs.string(for: intID) else {
                        missingStrings += 1
                        continue
                    }
                    if controller.galleryIDs.existingID(for: string) != intID {
                        existingMismatches += 1
                    }
                    snapshotStrings.insert(string)
                    if let previousInt = stringToInt[string] {
                        if previousInt != intID { stabilityMismatches += 1 }
                    } else {
                        stringToInt[string] = intID
                    }
                    if let previousString = intToString[intID] {
                        if previousString != string { sharedIntCollisions += 1 }
                    } else {
                        intToString[intID] = string
                    }
                }
                #expect(invalidIDs == 0, "\(phase): all interned ids are positive")
                #expect(missingStrings == 0, "\(phase): every snapshot id resolves via string(for:)")
                #expect(existingMismatches == 0, "\(phase): every resolved string round-trips via existingID(for:)")
                #expect(stabilityMismatches == 0, "\(phase): same item string maps to the same Int every time")
                #expect(sharedIntCollisions == 0, "\(phase): distinct item strings never share an Int")
                let listedStrings = Set(controller.listedForTest.map(\.id))
                #expect(snapshotStrings == listedStrings, "\(phase): snapshot .gallery ids match listed items")
                return snapshotIDs
            }

            let initialIDs = collectAndVerify("initial media page")
            #expect(!initialIDs.isEmpty)

            // Load all pages of Media (~2,400 items).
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
            controller.collectionView.contentOffset.y = 0
            controller.view.layoutIfNeeded()
            controller.collectionView.layoutIfNeeded()
            try await until(controller, "2,400-item media gallery settles", each: {
                controller.view.layoutIfNeeded()
                controller.collectionView.layoutIfNeeded()
            }) {
                controller.tabAtEndForTest && !controller.readingForTest && controller.pageReadsForTest == 0
                    && !controller.listedForTest.contains { $0.media?.state == .loading }
            }
            let allMediaIDs = collectAndVerify("all media pages")
            #expect(allMediaIDs.count >= 2_400, "all 2,400 media items in data source")
            #expect(Set(initialIDs).isSubset(of: Set(allMediaIDs)), "initial page ids remain present after loading all pages")

            // Trigger a read-again on the full 2,400-item gallery.
            let targetCandidate = controller.listedForTest.first { !$0.isPinned && $0.media?.state == .ready }
            let target = try #require(targetCandidate)
            let appliesBefore = controller.readAgainAppliesForTest.count
            model.setGalleryPinned(true, item: target, in: chat)
            try await until(controller, "read-again lands at 2,400 items", each: {
                controller.view.layoutIfNeeded()
                controller.collectionView.layoutIfNeeded()
            }) {
                !controller.readingForTest
                    && controller.readAgainAppliesForTest.count > appliesBefore
                    && controller.listedForTest.contains { $0.id == target.id && $0.isPinned }
            }
            let afterReloadIDs = collectAndVerify("after read-again")
            #expect(Set(afterReloadIDs) == Set(allMediaIDs), "read-again preserves every media item's Int id")

            // Switch to Links.
            controller.pickForTest(.links)
            try await until(controller, "links tab is listed", each: {
                controller.view.layoutIfNeeded()
                controller.collectionView.layoutIfNeeded()
            }) {
                controller.selectedTab == .links && !controller.readingForTest
                    && !controller.listedForTest.isEmpty
                    && controller.listedForTest.allSatisfy { $0.link != nil }
            }
            let linksIDs = collectAndVerify("links tab")
            #expect(!linksIDs.isEmpty, "links tab lists gallery items")
            #expect(Set(linksIDs).isDisjoint(with: Set(allMediaIDs)), "links items never share Int ids with media items")

            // Switch back to Media.
            controller.pickForTest(.media)
            try await until(controller, "media tab returns", each: {
                controller.view.layoutIfNeeded()
                controller.collectionView.layoutIfNeeded()
            }) {
                controller.selectedTab == .media && !controller.readingForTest
                    && controller.listedForTest.count >= 2_400
            }
            let backToMediaIDs = collectAndVerify("back to media tab")
            #expect(backToMediaIDs == afterReloadIDs, "returning to Media preserves every .gallery Int id")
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
