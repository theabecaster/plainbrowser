import BrowserCore
import Foundation
import Testing
@testable import FeatureUI
#if os(iOS)
import QuartzCore
import UIKit
#endif

/// A chat's gallery in Info (docs/research/chat-gallery-design.md): its columns, its groups, what
/// it may show, an item's menu, and nothing read or decoded behind the cover.
@Suite(.serialized) struct ChatGalleryTests: ChatGalleryTestSupport {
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
        // Delete for Me is last on every item, the user's own and someone else's (owner, 2026-12-11).
        #expect(ChatGalleryRules.actions(for: Self.item("p", Self.photo())) == [.pin, .showInChat, .save, .share, .deleteForMe])
        #expect(ChatGalleryRules.actions(for: Self.item("p", Self.photo(.remote), pinned: true)) == [.unpin, .showInChat, .deleteForMe])
        #expect(ChatGalleryRules.actions(for: Self.item("l", .link(ChatGalleryLink(url: url)))) == [.pin, .showInChat, .copyLink, .share, .deleteForMe])
        let file = ChatFile(name: "a.pdf", mimeType: "application/pdf", byteSize: 1, file: URL(fileURLWithPath: "/tmp/a.pdf"))
        // Both on an own item inside Undo Send's window: Undo Send first, then Delete for Me.
        #expect(ChatGalleryRules.actions(for: Self.item("f", .file(file), own: true, unsend: true)) == [.pin, .showInChat, .share, .undoSend, .deleteForMe])
        #expect(ChatGalleryRules.actions(for: Self.item("f", .file(file), own: false, unsend: true)) == [.pin, .showInChat, .share, .deleteForMe])
        // Undo Send as the window is when the menu opens, not when the page was read; Delete for Me stays.
        let sent = Date()
        let own = Self.item("o", .file(file), date: sent, own: true, unsend: true)
        #expect(ChatGalleryRules.actions(for: own, now: sent.addingTimeInterval(FixedChoices.messagesUnsendWindow + 1)) == [.pin, .showInChat, .share, .deleteForMe])
        // A gone item can be unpinned, never pinned; it can still be deleted.
        #expect(ChatGalleryRules.actions(for: Self.item("g", Self.photo(.unavailable))) == [.showInChat, .deleteForMe])
    }

    /// Delete for Me in the made-up world: the item's message leaves every tab of the gallery and
    /// the chat, at once.
    @MainActor @Test func deleteForMeTakesTheItemOutOfTheGallery() async throws {
        let model = MessagesFixtureModel(.gallery)
        let crew = MessagesFixtureModel.GalleryConversation.crew
        let first = try #require(await model.galleryPage(.media, in: crew, after: nil, includeHidden: false).items.first)
        let revision = model.galleryRevision(of: crew)
        #expect(await model.deleteForMe(first.message, in: crew, as: model.removalAccount))
        #expect(model.galleryRevision(of: crew) != revision)
        let after = await model.galleryPage(.media, in: crew, after: nil, includeHidden: false).items
        #expect(!after.contains { $0.message == first.message })
        // The gallery hears it as a removal, as it hears an Undo Send's.
        #expect(model.galleryRemoved(in: crew, since: 0).messages.contains(first.message))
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

    /// Every ready Trail Crew file item gets an existing document on disk when fixture files are written.
    @MainActor @Test func readyCrewFilesExistOnDiskAfterPicturesWritten() async throws {
        let model = MessagesFixtureModel(.gallery)
        let crew = MessagesFixtureModel.GalleryConversation.crew
        await model.picturesWritten()
        var readyCount = 0
        var cursor: ChatGalleryCursor?
        repeat {
            let page = await model.galleryPage(.files, in: crew, after: cursor, includeHidden: true)
            for item in page.items {
                guard let file = item.file, file.state == .ready else { continue }
                readyCount += 1
                let url = try #require(file.file, "ready crew file \(file.name) should have a file URL")
                #expect(FileManager.default.fileExists(atPath: url.path), "file should exist on disk: \(url.path)")
            }
            cursor = page.next
        } while cursor != nil
        #expect(readyCount > 0)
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
            // The chat's index (`HiddenIndex`) judges the same history the same way, from the visit
            // as it stands after catching up with it.
            var indexed = visit
            var index = HiddenIndex()
            let outcome = index.update(
                messages, visit: &indexed, hidesMedia: hidesMedia, asking: true, storeHidden: [], lastCovered: [], whole: true
            )
            let caughtUp = HiddenVisitState()
            caughtUp.record(indexed, hidesMedia: hidesMedia)
            #expect(outcome.newlyCovered == Set(messages.filter { caughtUp.isCovered($0) }.map(\.id)))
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

    /// A message sent in this visit stays uncovered when noted as marked elsewhere, for both
    /// `noteElsewhere` and `noteElsewhereChanges`.
    @MainActor @Test func noteElsewhereChangesHonoursSentHere() {
        let id = UUID()
        var full = HiddenVisit()
        full.sent([id])
        var incremental = full
        let coveredFull = full.noteElsewhere([(id: id, marked: true, byChat: false)])
        let coveredChanges = incremental.noteElsewhereChanges(changed: [(id: id, marked: true, byChat: false)])
        #expect(!coveredFull.contains(id))
        #expect(!coveredChanges.contains(id))
        #expect(full == incremental)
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

    /// A reused tile computes its VoiceOver label from the newly shown item (never a stale label
    /// from the item shown before `prepareForReuse`), matching the exact `MessagesWording` text.
    @MainActor @Test func aReusedTileReadsTheNewItemsLabel() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try #require(TimeZone(identifier: "UTC"))
        let dateA = try #require(calendar.date(from: DateComponents(year: 2025, month: 5, day: 10, hour: 12)))
        let dateB = try #require(calendar.date(from: DateComponents(year: 2026, month: 11, day: 22, hour: 12)))
        let ben = ChatPerson(id: UUID(), name: "Ben", handle: "ben")

        let mediaA = ChatMedia(
            id: UUID().uuidString, index: 0, kind: .photo, aspect: 1,
            file: URL(fileURLWithPath: "/tmp/a.jpg"), state: .ready
        )
        let itemA = ChatGalleryItem(
            id: "tile-a", message: UUID(), sender: Self.ana, isOwn: false,
            date: dateA, content: .media(mediaA)
        )
        let mediaB = ChatMedia(
            id: UUID().uuidString, index: 0, kind: .video, aspect: 1,
            file: URL(fileURLWithPath: "/tmp/b.mp4"), durationSeconds: 34, state: .ready
        )
        let itemB = ChatGalleryItem(
            id: "tile-b", message: UUID(), sender: ben, isOwn: false,
            date: dateB, content: .media(mediaB)
        )

        let cell = ChatGalleryTileCell(frame: CGRect(x: 0, y: 0, width: 100, height: 100))
        let pictures = ChatMediaPictures()

        cell.show(itemA, media: mediaA, pictures: pictures, hidden: false, transfer: nil)
        let formattedDateA = DateFormatter.localizedString(from: dateA, dateStyle: .medium, timeStyle: .none)
        let expectedA = MessagesWording.galleryPhoto(from: Self.ana.name, date: formattedDateA)
        #expect(cell.accessibilityLabel == expectedA)

        cell.prepareForReuse()
        #expect(cell.accessibilityLabel == nil)

        cell.show(itemB, media: mediaB, pictures: pictures, hidden: false, transfer: nil)
        let formattedDateB = DateFormatter.localizedString(from: dateB, dateStyle: .medium, timeStyle: .none)
        let expectedB = MessagesWording.galleryVideo(
            from: ben.name,
            date: formattedDateB,
            length: mediaB.durationSeconds.map(MessagesWording.duration) ?? ""
        )
        let labelB = try #require(cell.accessibilityLabel)
        #expect(labelB == expectedB)
        #expect(!labelB.contains(formattedDateA))
    }

    /// A fresh tile creates neither a pin plate nor a download ring until needed; pinning creates
    /// and shows the plate, and unpinning hides it.
    @MainActor @Test func aNewTileCreatesNoPinPlateOrRingUntilNeeded() throws {
        let cell = ChatGalleryTileCell(frame: CGRect(x: 0, y: 0, width: 100, height: 100))
        let pictures = ChatMediaPictures()
        let item = Self.item("fresh", Self.photo(.ready), pinned: false)
        let media = try #require(item.media)

        cell.show(item, media: media, pictures: pictures, hidden: false, transfer: nil)
        cell.layoutIfNeeded()

        #expect(!cell.pinPlateVisibleForTest)
        #expect(cell.contentView.subviews.count == 1 && cell.contentView.subviews.first === cell.tile)
        #expect(!cell.contentView.subviews.contains { $0 is ChatProgressRing })

        cell.showPinned(true)
        #expect(cell.pinPlateVisibleForTest)
        #expect(cell.contentView.subviews.count == 2)
        #expect(!cell.contentView.subviews.contains { $0 is ChatProgressRing })

        cell.showPinned(false)
        #expect(!cell.pinPlateVisibleForTest)
    }

    /// A viewer video page whose item is covered while it shows stops playing and drops Play;
    /// a Play tap after a cover the page has not seen yet asks the live visit and plays nothing.
    @MainActor @Test func aCoveredVideoPageNeitherPlaysNorOffersPlay() {
        final class Gate { var allowed = true }
        let gate = Gate()
        let pictures = ChatMediaPictures()
        pictures.mayStart = { _ in gate.allowed }
        let host = UIViewController()
        let video = MediaViewerItem(
            media: ChatMedia(id: "v", index: 0, kind: .video, aspect: 1, file: URL(fileURLWithPath: "/tmp/v.mov"), state: .ready),
            message: UUID(), sender: "Ana", date: Date()
        )

        let page = MediaViewerPage(frame: CGRect(x: 0, y: 0, width: 300, height: 500))
        page.show(video, pictures: pictures, host: host)
        #expect(page.playShownForTest)
        page.playForTest()
        #expect(page.isPlaying)
        gate.allowed = false
        page.clearCovered()
        #expect(!page.isPlaying)
        #expect(!page.playShownForTest)
        page.stop()
        #expect(!page.playShownForTest, "a stop after the cover keeps Play away")

        gate.allowed = true
        let late = MediaViewerPage(frame: CGRect(x: 0, y: 0, width: 300, height: 500))
        late.show(video, pictures: pictures, host: host)
        #expect(late.playShownForTest)
        gate.allowed = false
        late.playForTest()
        #expect(!late.isPlaying)
        #expect(!late.playShownForTest)

        // Shown again while allowed (another item, or the cover lifted): Play is back, and plays.
        gate.allowed = true
        late.show(video, pictures: pictures, host: host)
        #expect(late.playShownForTest)
        late.playForTest()
        #expect(late.isPlaying, "a page shown again uncovered plays")
        late.stop()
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
    // MARK: The help chat's tabs

    /// The help chat's Info shows Links alone (lead, 2026-12-15), plus Media or Files only when
    /// it holds one, so hiding never hides what exists; every other chat keeps all three tabs.
    @Test func theHelpChatShowsLinksAlone() {
        typealias S = ChatInfoViewController.Structure
        #expect(S.galleryTabs(isHelpChat: true) == [.links])
        #expect(S.galleryTabs(isHelpChat: true, holding: [.files]) == [.links, .files])
        #expect(S.galleryTabs(isHelpChat: true, holding: [.files, .media]) == [.media, .links, .files])
        #expect(S.galleryTabs(isHelpChat: false) == [.media, .links, .files])
        #expect(S.galleryTabs(isHelpChat: false, holding: []) == ChatGalleryTab.allCases)
    }

    /// Info on the chat with Plain Team opens on Links, its only segment, and reads that tab; an
    /// ordinary chat opens on Media with all three.
    @MainActor @Test func theHelpChatsInfoOpensOnLinksAlone() async throws {
        let model = MessagesFixtureModel(.team)
        let chat = MessagesFixtureModel.Conversation.plainTeam
        #expect(model.team(in: chat) != nil, "the fixture's chat is the help chat")
        let controller = ChatInfoViewController(state: ChatInfoState(model: model, conversation: chat), host: StubHost(), onFold: nil)
        try await withWindow(root: controller) { _ in
            try await until(controller, "the Links tab is read and Media and Files checked", each: {
                controller.view.layoutIfNeeded()
                controller.collectionView.layoutIfNeeded()
            }) {
                controller.tabLoadedForTest && !controller.readingForTest && !controller.checkingHelpChatTabsForTest
            }
            #expect(await model.galleryPinned(.media, in: chat, includeHidden: true).isEmpty, "the fixture's help chat holds no media")
            #expect(await model.galleryPage(.files, in: chat, after: nil, includeHidden: true).items.isEmpty, "nor files")
            #expect(controller.selectedTab == .links)
            #expect(controller.galleryTabsForTest == [.links])
            // One kind and nothing of it: no switcher, no heading, no "No links" (state-rules).
            #expect(controller.galleryTopForTest == .nothing)
            #expect(controller.galleryStatusForTest.isEmpty)
        }
        let ordinary = MessagesFixtureModel(.gallery)
        let crew = ChatInfoViewController(
            state: ChatInfoState(model: ordinary, conversation: MessagesFixtureModel.GalleryConversation.crew), host: StubHost(), onFold: nil
        )
        #expect(crew.selectedTab == .media)
        #expect(crew.galleryTabsForTest == ChatGalleryTab.allCases)
    }

    /// A gallery of one kind that holds some: its heading over them, never a one-segment
    /// switcher; the heading takes no touch.
    @MainActor @Test func aGalleryOfOneKindShowsItsHeadingOverItsItems() async throws {
        let model = MessagesFixtureModel(.team)
        let chat = MessagesFixtureModel.Conversation.plainTeam
        let team = try #require(model.history[chat]?.first?.sender)
        var messages = model.history[chat] ?? []
        model.addTeamLink(team, at: Date(), to: &messages)
        model.history[chat] = messages
        let controller = ChatInfoViewController(state: ChatInfoState(model: model, conversation: chat), host: StubHost(), onFold: nil)
        try await withWindow(root: controller) { _ in
            try await until(controller, "the link is listed", each: {
                controller.view.layoutIfNeeded()
                controller.collectionView.layoutIfNeeded()
            }) {
                controller.tabLoadedForTest && !controller.readingForTest && !controller.checkingHelpChatTabsForTest
                    && !controller.listedForTest.isEmpty
            }
            #expect(controller.galleryTabsForTest == [.links])
            #expect(controller.galleryTopForTest == .heading)
            #expect(controller.galleryStatusForTest.isEmpty)
            #expect(controller.listedForTest.contains { if case .link = $0.content { true } else { false } })
        }
    }

    /// An ordinary chat keeps its switcher, and an empty tab its empty line.
    @MainActor @Test func anOrdinaryChatKeepsItsSwitcherAndEmptyLine() async throws {
        let model = MessagesFixtureModel(.team)
        let chat = try #require(model.conversations.first { model.team(in: $0.id) == nil && !$0.isGroup }?.id)
        let controller = ChatInfoViewController(state: ChatInfoState(model: model, conversation: chat), host: StubHost(), onFold: nil)
        try await withWindow(root: controller) { _ in
            try await until(controller, "the first tab is read", each: {
                controller.view.layoutIfNeeded()
                controller.collectionView.layoutIfNeeded()
            }) {
                controller.tabLoadedForTest && !controller.readingForTest
            }
            #expect(controller.galleryTabsForTest == ChatGalleryTab.allCases)
            #expect(controller.galleryTopForTest == .switcher)
            if controller.listedForTest.isEmpty { #expect(controller.galleryStatusForTest == [.empty(controller.selectedTab)]) }
        }
    }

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

    /// A video that came as a file plays in the viewer from Files too, and a cover takes it away
    /// as any other (Codex review: Info's pictures knew listed media only, so it stayed blank).
    @MainActor @Test func aVideoSentAsAFilePlaysFromFilesUntilCovered() async throws {
        let model = MessagesFixtureModel(.gallery)
        let chat = MessagesFixtureModel.GalleryConversation.crew
        let host = StubHost()
        host.hidesMedia = false
        try await withOpenInfo(model, chat, host: host) { controller, _ in
            controller.pickForTest(.files)
            let layout = {
                controller.view.layoutIfNeeded()
                controller.collectionView.layoutIfNeeded()
            }
            try await until(controller, "the files are listed", each: layout) {
                controller.selectedTab == .files && !controller.readingForTest && controller.listedForTest.contains { $0.file?.file != nil }
            }
            let item = try #require(controller.listedForTest.first { $0.file?.file != nil })
            let video = try #require(await FixtureMedia.video())
            model.setGalleryFileForTest(item.id, ChatFile(name: "film.mp4", mimeType: "video/mp4", byteSize: 1, file: video, state: .ready), in: chat)
            try await until(controller, "it is a video now", each: layout) {
                controller.listedForTest.contains { $0.id == item.id && $0.file?.file == video }
            }
            controller.tapForTest(item.id)
            try await untilEachTurn("the viewer opens") { controller.presentedViewController != nil }
            let viewer = try #require(controller.presentedViewController as? MediaViewerController)
            // A presented screen is laid out by the display, which a package test does not wait on.
            let shown = { () -> MediaViewerPage? in
                viewer.view.layoutIfNeeded()
                return viewer.pagesView.cellForItem(at: IndexPath(item: 0, section: 0)) as? MediaViewerPage
            }
            try await untilEachTurn("its picture shows (\(viewer.view.window == nil ? "closed" : "open"), page \(shown() == nil ? "missing" : "there"))", seconds: 30) {
                shown()?.image != nil
            }
            let page = try #require(shown())
            page.playForTest()
            #expect(page.isPlaying)
            page.stop()
            host.covered = [item.message]
            page.playForTest()
            #expect(!page.isPlaying, "covered: Play plays nothing")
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

    /// Hide Media turned off and on again while the first note waits off main: each note diffs and
    /// delivers with the flag of its own moment, so the off reaches the visit (the gallery-only
    /// Show All grant ends) and the on covers the item again (Codex round 3, chat-gallery).
    @MainActor @Test func hideMediaOffThenOnInFlightNotesEndTheGalleryGrant() async throws {
        let model = MessagesFixtureModel(.gallery)
        let chat = MessagesFixtureModel.GalleryConversation.crew
        let host = StubHost()
        host.hidesMedia = false
        host.visit = HiddenVisit()
        try await withOpenInfo(model, chat, host: host) { controller, _ in
            defer { controller.holdsNotesForTest = false }
            // Listed with Hide Media off (covered items are never listed), then it goes on.
            let historyIDs = Set(model.messages(in: chat).map(\.id))
            let candidate = controller.listedForTest.first {
                !historyIDs.contains($0.message) && ChatGalleryRules.carriesMedia($0)
            }
            let target = try #require(candidate, "Trail Crew has gallery-only media")
            let targetMessage = target.message
            let query = ChatGalleryCoverQuery(message: targetMessage, isMarked: false, carriesMedia: true)
            model.setHidesMedia(true, for: chat)
            host.hidesMedia = true
            try await until(controller, "the gallery-only media is noted and covered by Hide Media") {
                host.visit?.mediaElsewhere.contains(targetMessage) == true && host.galleryIsCovered(query)
            }

            controller.showAllForTest()
            try await until(controller, "Show All grants the covered gallery-only media", each: {
                controller.view.layoutIfNeeded()
                controller.collectionView.layoutIfNeeded()
            }) {
                host.visit?.grantedElsewhere.contains(targetMessage) == true
                    && host.visit?.shown.contains(targetMessage) == true
                    && !controller.readingForTest
            }

            let enqueuedBefore = controller.notesEnqueuedForTest
            let deliveredBefore = controller.notesDeliveredForTest
            let heldBefore = controller.notesHeldForTest
            let flagsBefore = host.notedHidesMedia.count

            // Off, held off main; then on again before it is delivered. The chat's own flag
            // (the host's) follows the model at once, as the chat screen's does.
            controller.holdsNotesForTest = true
            model.setHidesMedia(false, for: chat)
            host.hidesMedia = false
            try await until(controller, "the off note is queued and held") {
                controller.notesEnqueuedForTest >= enqueuedBefore + 1 && controller.notesHeldForTest > heldBefore
            }
            model.setHidesMedia(true, for: chat)
            host.hidesMedia = true
            try await until(controller, "the on note is queued behind it") {
                controller.notesEnqueuedForTest >= enqueuedBefore + 2
            }

            controller.holdsNotesForTest = false
            try await until(controller, "both notes deliver") {
                controller.notesDeliveredForTest >= deliveredBefore + 2
            }
            #expect(Array(host.notedHidesMedia.dropFirst(flagsBefore)) == [false, true], "each note carries its own Hide Media, in order")
            #expect(host.visit?.grantedElsewhere.contains(targetMessage) == false, "the gallery-only grant ended with the off")
            #expect(host.visit?.shown.contains(targetMessage) == false)
            #expect(host.galleryIsCovered(query), "covered again by Hide Media")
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
            // The tapped pin's own move is planned off main and does not wait for the held reads.
            // Let it land first: on a loaded machine the plan could otherwise still be in flight
            // when the fresh read lands, and that landing cancels it (`pinMovesDiscarded`) instead
            // of the move applying, so the wait below never saw a move apply.
            try await until(controller, "the tapped pin's own move lands while its refresh is held", each: {
                controller.view.layoutIfNeeded()
                controller.collectionView.layoutIfNeeded()
            }) {
                controller.pinMovesAppliedForTest > movesBefore
            }

            // Mutate again while the first refresh is paused so `changedMeanwhile` is true on landing.
            model.setGalleryPinned(true, item: secondPin, in: chat)
            try await until(controller, "controller observes second change while first refresh is in flight") {
                !controller.changeUnreadForTest
            }

            model.holdsGalleryReads = false
            // Timed out once in 11 loaded runs (2026-12-15): the message says which part never came.
            try await until(controller, "fresh read lands with both pins: reading \(controller.readingForTest), refreshing \(controller.refreshingForTest), pin moves \(controller.pinMovesAppliedForTest) of more than \(movesBefore), first pinned \(controller.listedForTest.contains { $0.id == firstPin.id && $0.isPinned }), second pinned \(controller.listedForTest.contains { $0.id == secondPin.id && $0.isPinned }), held reads \(model.holdsGalleryReads)", each: {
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

    /// Renaming a group from a short name to a long wrapping name at AX5 while Info shows Media
    /// invalidates the height cache and header section version so only the header section is
    /// re-measured and the header cell is not clipped.
    @MainActor @Test func theHeaderCellIsNotClippedAfterAGroupRenameAtTheLargestTextSize() async throws {
        let model = MessagesFixtureModel(.gallery)
        let chat = MessagesFixtureModel.GalleryConversation.crew
        await model.picturesWritten()
        let shortName = "Run"
        let longName = "Saturday Morning Trail Runners and Coastal Ridge Explorers"
        model.rename(chat, to: shortName)

        let host = StubHost()
        host.hidesMedia = false

        try await withEmbeddedInfo(model, chat, host: host) { controller, _ in
            let list = controller.collectionView!
            let layout = try #require(list.collectionViewLayout as? ChatGalleryGridLayout, "Media tab uses ChatGalleryGridLayout")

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

            controller.traitOverrides.preferredContentSizeCategory = .accessibilityExtraExtraExtraLarge
            controller.updateTraitsIfNeeded()
            controller.view.setNeedsLayout()
            controller.view.layoutIfNeeded()
            list.layoutIfNeeded()
            CATransaction.flush()
            await nextMainTurn()
            controller.view.layoutIfNeeded()
            list.layoutIfNeeded()
            #expect(controller.traitCollection.preferredContentSizeCategory == .accessibilityExtraExtraExtraLarge)

            try await until(controller, "media gallery settles before rename", each: {
                controller.view.layoutIfNeeded()
                list.layoutIfNeeded()
            }) {
                !controller.readingForTest && controller.pageReadsForTest == 0
                    && !controller.listedForTest.contains { $0.media?.state == .loading }
            }

            let headerSectionIndex = try #require(controller.sectionIdentifiersForTest.firstIndex(of: .header), "header section present")
            let headerPath = IndexPath(item: 0, section: headerSectionIndex)
            let shortHeaderCell = try #require(list.cellForItem(at: headerPath), "header cell visible before rename")
            let shortNeeded = assertFits(shortHeaderCell, label: "header before rename (AX5)")
            let shortFrameHeight = shortHeaderCell.frame.height

            let measuredBefore = layout.sectionsMeasuredForTest
            let passesBefore = controller.wholeListPassesForTest

            model.rename(chat, to: longName)
            try await until(controller, "header section re-measures after rename", each: {
                controller.view.layoutIfNeeded()
                list.layoutIfNeeded()
            }) {
                layout.sectionsMeasuredForTest > measuredBefore
            }

            let longHeaderCell = try #require(list.cellForItem(at: headerPath), "header cell visible after rename")
            let longNeeded = assertFits(longHeaderCell, label: "header after rename (AX5)")
            #expect(longNeeded > shortNeeded, "long wrapping name (\(longNeeded)) needs more height than short name (\(shortNeeded))")
            #expect(longHeaderCell.frame.height > shortFrameHeight, "header cell grew after group rename")
            #expect(layout.sectionsMeasuredForTest - measuredBefore == 1, "rename re-measured only the header section")
            #expect(controller.wholeListPassesForTest == passesBefore, "rename ran zero whole-list passes")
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

    /// On a 400-month Media gallery (one photo per month), a one-section change (appending a photo
    /// to one existing month) and a pin move visit only the hinted changed sections in
    /// `ChatGalleryGridLayout` rather than calling `sectionKeyFor` across all ~404 sections.
    @MainActor @Test func theGridLayoutVisitsOnlyHintedSectionsAcross400Months() async throws {
        let model = MessagesFixtureModel(.gallery)
        let chat = model.addManyMonthsGallery(months: 400)
        let host = StubHost()
        host.hidesMedia = false

        try await withEmbeddedInfo(model, chat, host: host) { controller, _ in
            controller.measuresLayoutForTest = true
            let list = controller.collectionView!
            let layout = try #require(list.collectionViewLayout as? ChatGalleryGridLayout, "Media tab uses ChatGalleryGridLayout")

            var pages = 0
            while !controller.tabAtEndForTest {
                let before = controller.listedForTest.count
                controller.view.layoutIfNeeded()
                list.layoutIfNeeded()
                list.contentOffset.y = max(0, list.contentSize.height - list.bounds.height)
                list.layoutIfNeeded()
                try await until(controller, "many-months page joins", each: {
                    controller.view.layoutIfNeeded()
                    list.layoutIfNeeded()
                }) {
                    controller.listedForTest.count > before || controller.tabAtEndForTest
                }
                pages += 1
                try #require(pages <= 20, "no more pages than the 400-month tab has")
            }

            list.contentOffset.y = -list.adjustedContentInset.top
            controller.view.layoutIfNeeded()
            list.layoutIfNeeded()
            try await until(controller, "400-month gallery settles", each: {
                controller.view.layoutIfNeeded()
                list.layoutIfNeeded()
            }) {
                !controller.readingForTest && controller.pageReadsForTest == 0
                    && !controller.listedForTest.contains { $0.media?.state == .loading }
                    && controller.notesDeliveredForTest == controller.notesEnqueuedForTest
            }
            await nextMainTurn()
            controller.view.layoutIfNeeded()
            list.layoutIfNeeded()

            let totalSections = controller.sectionIdentifiersForTest.count
            try #require(totalSections >= 400, "400 month sections are loaded (got \(totalSections))")
            try #require(controller.listedForTest.count == 400, "all 400 photos are loaded")

            // (1) One-section change: append one photo to one existing month.
            let sampleCandidate = controller.listedForTest.max { $0.date < $1.date }
            let sample = try #require(sampleCandidate, "found newest month photo")
            let sampleMedia = try #require(sample.media)
            let addedMessageID = UUID()
            var addedMessage = ChatMessage(
                id: addedMessageID, sender: model.me, isOwn: true, text: "",
                date: sample.date.addingTimeInterval(60), canUnsend: true
            )
            addedMessage.media = [ChatMedia(
                id: "\(addedMessageID.uuidString)/0", index: 0, kind: .photo, aspect: 1,
                thumb: sampleMedia.thumb, file: sampleMedia.file, state: .ready
            )]
            let addedItemID = "\(addedMessageID.uuidString.lowercased())/a0"

            let visitedBeforeAppend = layout.sectionsVisitedForTest
            let appliesBeforeAppend = controller.listAppliesCountForTest
            let passesBeforeAppend = controller.wholeListPassesForTest

            var history = model.messages(in: chat)
            history.append(addedMessage)
            model.replaceHistory(history, in: chat)

            try await until(controller, "one-month photo append lands", each: {
                controller.view.layoutIfNeeded()
                list.layoutIfNeeded()
            }) {
                !controller.readingForTest
                    && controller.listAppliesCountForTest > appliesBeforeAppend
                    && controller.listedForTest.contains { $0.id == addedItemID }
                    && controller.notesDeliveredForTest == controller.notesEnqueuedForTest
            }
            controller.view.layoutIfNeeded()
            list.layoutIfNeeded()

            let visitedAppend = layout.sectionsVisitedForTest - visitedBeforeAppend
            let changedSectionsAppend = controller.lastPlanStepSectionsForTest
            #expect(changedSectionsAppend == 1, "one-month append touched one section")
            #expect(visitedAppend > 0, "layout visited the changed section")
            #expect(
                visitedAppend <= changedSectionsAppend + 2,
                "layout visited \(visitedAppend) sections on a 1-section append across \(totalSections) sections (expected <= \(changedSectionsAppend + 2))"
            )
            #expect(controller.wholeListPassesForTest == passesBeforeAppend, "one-month append ran zero whole-list passes")

            // (2) Pin one photo from a middle month (2 changed sections: source month + .pinned).
            let sortedPhotos = controller.listedForTest.sorted { $0.date > $1.date }
            let pinTarget = sortedPhotos[sortedPhotos.count / 2]
            let lastSection = controller.sectionIdentifiersForTest.count - 1
            let lastTileBeforePin = try #require(
                list.layoutAttributesForItem(at: IndexPath(item: 0, section: lastSection)),
                "last month tile has attributes before pin"
            )

            let visitedBeforePin = layout.sectionsVisitedForTest
            let appliesBeforePin = controller.listAppliesCountForTest
            let passesBeforePin = controller.wholeListPassesForTest

            model.setGalleryPinned(true, item: pinTarget, in: chat)
            try await until(controller, "pin move across 400 months lands", each: {
                controller.view.layoutIfNeeded()
                list.layoutIfNeeded()
            }) {
                !controller.readingForTest
                    && controller.listAppliesCountForTest > appliesBeforePin
                    && controller.listedForTest.contains { $0.id == pinTarget.id && $0.isPinned }
                    && controller.notesDeliveredForTest == controller.notesEnqueuedForTest
            }
            controller.view.layoutIfNeeded()
            list.layoutIfNeeded()

            let visitedPin = layout.sectionsVisitedForTest - visitedBeforePin
            let changedSectionsPin = controller.lastPlanStepSectionsForTest
            #expect(changedSectionsPin == 2, "pin touched two sections")
            #expect(visitedPin > 0, "layout visited the changed sections on pin")
            #expect(
                visitedPin <= changedSectionsPin + 2,
                "layout visited \(visitedPin) sections on a 2-section pin across \(totalSections) sections (expected <= \(changedSectionsPin + 2))"
            )
            #expect(controller.wholeListPassesForTest == passesBeforePin, "pin across 400 months ran zero whole-list passes")
            let lastTileAfterPin = try #require(
                list.layoutAttributesForItem(at: IndexPath(item: 0, section: lastSection)),
                "last month tile keeps valid attributes after pin"
            )
            #expect(lastTileAfterPin.frame.height > 0 && lastTileBeforePin.frame.height > 0)
        }
    }

    /// Measurement-only report on a single 2,400-photo month: opens Media, loads up to the last
    /// page, settles, then measures (1) a page append and (2) one pin, printing each landing's
    /// `.apply`, `.steps`, and total main-thread CPU milliseconds from `landingPhasesForTest`.
    @MainActor @Test func aBigMonthLandingReportsItsMainThreadApplyCost() async throws {
        let model = MessagesFixtureModel(.gallery)
        let chat = model.addSingleMonthGallery(count: 2_400)
        let host = StubHost()
        host.hidesMedia = false

        @MainActor func milliseconds(_ duration: Duration) -> Double {
            let (seconds, attoseconds) = duration.components
            return Double(seconds) * 1_000.0 + Double(attoseconds) / 1e15
        }

        @MainActor func report(_ kind: String, phases: [String: Duration]) {
            let applyMs = milliseconds(phases["apply"] ?? .zero)
            let stepsMs = milliseconds(phases["steps"] ?? .zero)
            let totalMs = milliseconds(phases.values.reduce(.zero, +))
            print(
                "BIG-MONTH-APPLY kind=\(kind)"
                    + " applyMs=\(String(format: "%.1f", applyMs))"
                    + " stepsMs=\(String(format: "%.1f", stepsMs))"
                    + " totalMs=\(String(format: "%.1f", totalMs))"
            )
        }

        try await withEmbeddedInfo(model, chat, host: host) { controller, _ in
            controller.measuresLayoutForTest = true
            let list = controller.collectionView!

            var pages = 0
            while controller.listedForTest.count < 2_280 && !controller.tabAtEndForTest {
                let before = controller.listedForTest.count
                try await until(controller, "big-month setup page starts", each: {
                    controller.view.layoutIfNeeded()
                    list.layoutIfNeeded()
                    list.contentOffset.y = max(0, list.contentSize.height - list.bounds.height)
                    list.layoutIfNeeded()
                }) {
                    controller.pageReadsForTest > 0 || controller.listedForTest.count > before || controller.tabAtEndForTest
                }
                list.contentOffset.y = -list.adjustedContentInset.top
                try await until(controller, "big-month setup page joins", each: {
                    controller.view.layoutIfNeeded()
                    list.layoutIfNeeded()
                }) {
                    (controller.listedForTest.count > before || controller.tabAtEndForTest)
                        && !controller.readingForTest && controller.pageReadsForTest == 0
                }
                pages += 1
                try #require(pages <= 40, "no more pages than the big-month tab has")
            }

            list.contentOffset.y = -list.adjustedContentInset.top
            controller.view.layoutIfNeeded()
            list.layoutIfNeeded()
            try await until(controller, "big-month gallery settles before append", each: {
                controller.view.layoutIfNeeded()
                list.layoutIfNeeded()
            }) {
                !controller.readingForTest && controller.pageReadsForTest == 0
                    && !controller.listedForTest.contains { $0.media?.state == .loading }
                    && controller.notesDeliveredForTest == controller.notesEnqueuedForTest
            }
            await nextMainTurn()
            try #require(!controller.tabAtEndForTest, "final page remains for measured append")

            // (1) Page append onto the single big month (2,280 -> 2,400).
            let countBeforeAppend = controller.listedForTest.count
            let phasesBeforeAppend = controller.landingPhasesForTest.count
            list.contentOffset.y = max(0, list.contentSize.height - list.bounds.height)
            controller.view.layoutIfNeeded()
            list.layoutIfNeeded()
            try await until(controller, "big-month page append lands", each: {
                controller.view.layoutIfNeeded()
                list.layoutIfNeeded()
            }) {
                controller.listedForTest.count > countBeforeAppend
                    && controller.landingPhasesForTest.count > phasesBeforeAppend
                    && !controller.readingForTest && controller.pageReadsForTest == 0
                    && controller.notesDeliveredForTest == controller.notesEnqueuedForTest
            }
            #expect(controller.landingPhasesForTest.count > phasesBeforeAppend, "page append landing recorded")
            let appendPhases = try #require(controller.landingPhasesForTest.dropFirst(phasesBeforeAppend).first)
            report("append", phases: appendPhases)

            list.contentOffset.y = -list.adjustedContentInset.top
            controller.view.layoutIfNeeded()
            list.layoutIfNeeded()
            try await until(controller, "big-month gallery settles before pin", each: {
                controller.view.layoutIfNeeded()
                list.layoutIfNeeded()
            }) {
                !controller.readingForTest && controller.pageReadsForTest == 0
                    && !controller.listedForTest.contains { $0.media?.state == .loading }
                    && controller.notesDeliveredForTest == controller.notesEnqueuedForTest
            }
            #expect(controller.listedForTest.count == 2_400, "all 2,400 photos loaded in the big month")

            // (2) One pin on the 2,400-photo single month.
            let pinCandidate = controller.listedForTest
                .filter { !$0.isPinned && $0.media?.state == .ready && $0.media?.file != nil }
                .max { $0.date < $1.date }
            let pinTarget = try #require(pinCandidate, "found an unpinned photo to pin")
            let phasesBeforePin = controller.landingPhasesForTest.count
            let movesBeforePin = controller.pinMovesAppliedForTest

            controller.pinForTest(pinTarget.id, true)
            try await until(controller, "big-month pin lands", each: {
                controller.view.layoutIfNeeded()
                list.layoutIfNeeded()
            }) {
                !controller.readingForTest
                    && !controller.refreshingForTest
                    && controller.pinMovesAppliedForTest > movesBeforePin
                    && controller.landingPhasesForTest.count > phasesBeforePin
                    && controller.listedForTest.contains { $0.id == pinTarget.id && $0.isPinned }
                    && controller.notesDeliveredForTest == controller.notesEnqueuedForTest
            }
            #expect(controller.landingPhasesForTest.count > phasesBeforePin, "pin landing recorded")
            let pinPhases = try #require(controller.landingPhasesForTest.dropFirst(phasesBeforePin).last)
            report("pin", phases: pinPhases)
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

    private nonisolated final class ReleaseRecordForTest: @unchecked Sendable {
        private let lock = NSLock()
        private var releasedOnMain: Bool?

        func record(onMain: Bool) {
            lock.lock()
            releasedOnMain = onMain
            lock.unlock()
        }

        var deinitializedOnMain: Bool? {
            lock.lock()
            defer { lock.unlock() }
            return releasedOnMain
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
            let replacedRelease = ReleaseRecordForTest()
            try #require(
                controller.observeSelectedTabReleaseForTest { onMain in
                    replacedRelease.record(onMain: onMain)
                },
                "selected tab holds a ReleaseProbeForTest before read-again"
            )

            model.setGalleryPinned(true, item: target, in: chat)
            try await until(controller, "read-again lands at 2,400 items", each: {
                controller.view.layoutIfNeeded()
                controller.collectionView.layoutIfNeeded()
            }) {
                !controller.readingForTest
                    && controller.readAgainAppliesForTest.count > appliesBefore
                    && controller.listedForTest.contains { $0.id == target.id && $0.isPinned }
            }

            try await until(controller, "replaced TabData probe deinitializes", seconds: 5) {
                replacedRelease.deinitializedOnMain != nil
            }
            let releasedOnMain = try #require(replacedRelease.deinitializedOnMain, "replaced TabData probe deinitialized")

            #expect(controller.listedForTest.count >= 2_400, "all 2,400 items remain listed after read-again")
            #expect(controller.readAgainPagesJoinedOffMainForTest > joinsBefore, "read-again joined its pages off the main thread")
            #expect(controller.pagesJoinedOnMainForTest == 0, "no page join ran on the main thread")
            #expect(!releasedOnMain, "replaced TabData was released off the main thread")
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

    /// After an unsend while the gallery's refresh is held (`holdsGalleryReads`), outstanding
    /// decode tickets for unconfirmed items are revoked synchronously, scrolling a removed photo
    /// into view starts neither a decode nor an automatic download, and a held Share or Copy Link
    /// for a removed item does not run once reads resume.
    @MainActor @Test func anUnsendWithRefreshHeldStopsDecodesDownloadsAndActionsForRemovedItems() async throws {
        let model = MessagesFixtureModel(.media)
        let chat = MessagesFixtureModel.MediaConversation.photos
        await model.picturesWritten()

        var messages = model.messages(in: chat)
        let foundFile = messages.lazy.flatMap(\.media).compactMap(\.file).first
        let sampleFile = try #require(foundFile)
        let foundThumb = messages.lazy.flatMap(\.media).compactMap(\.thumb).first
        let sampleThumb = try #require(foundThumb)
        let oldestDate = try #require(messages.map(\.date).min())

        // Prepend 30 older single-photo messages so the bottom targets sit well below the initial
        // fold and outside the prefetch window of the upper in-flight photo, while keeping all
        // ~110 media items on page 1, plus one link message for held Copy Link.
        var older = [ChatMessage]()
        older.reserveCapacity(30)
        for index in 0..<30 {
            let id = UUID()
            let isRemote = index == 1
            var message = ChatMessage(
                id: id, sender: model.me, isOwn: true, text: "",
                date: oldestDate.addingTimeInterval(-Double(30 - index) * 60), canUnsend: true
            )
            message.media = [ChatMedia(
                id: "\(id.uuidString)/0", index: 0, kind: .photo, aspect: 1,
                thumb: sampleThumb, file: isRemote ? nil : sampleFile, state: isRemote ? .remote : .ready
            )]
            older.append(message)
        }
        let scrolledMessage = older[0].id
        let remoteMessage = older[1].id
        let keptMessage = older[2].id
        let linkMessage = UUID()
        let linkChatMessage = ChatMessage(
            id: linkMessage, sender: model.me, isOwn: true,
            text: "https://example.com/removed-link", date: model.now, canUnsend: true
        )
        messages = older + messages + [linkChatMessage]
        model.replaceHistory(messages, in: chat)

        let host = StubHost()
        host.hidesMedia = false
        try await withOpenInfo(model, chat, host: host) { controller, _ in
            defer {
                model.holdsGalleryReads = false
                controller.holdsDecodesForTest = false
                controller.heldDecodeMediaIDForTest = nil
                controller.copyLinkForTestHandler = nil
            }
            let scrolledCandidate = controller.listedForTest.first { $0.message == scrolledMessage && $0.media?.state == .ready }
            let scrolledPhoto = try #require(scrolledCandidate)
            let scrolledMedia = try #require(scrolledPhoto.media)
            let remoteCandidate = controller.listedForTest.first { $0.message == remoteMessage && $0.media?.state == .remote }
            let remotePhoto = try #require(remoteCandidate)
            let keptCandidate = controller.listedForTest.first { $0.message == keptMessage && $0.media?.state == .ready }
            let keptPhoto = try #require(keptCandidate)
            let keptMedia = try #require(keptPhoto.media)

            let mediaNewestFirst = controller.listedForTest
                .filter {
                    $0.media?.state == .ready && $0.media?.file != nil
                        && $0.message != scrolledMessage && $0.message != remoteMessage && $0.message != keptMessage
                }
                .sorted { $0.date > $1.date }
            let queuedCandidate = mediaNewestFirst.first { item in
                guard let media = item.media else { return false }
                return controller.cellForTest(item.id) == nil
                    && controller.decodesStartedForTest(media.id) == ChatInfoViewController.DecodeCountsForTest()
                    && !controller.hasCachedPictureForTest(media)
            }
            let queuedPhoto = try #require(queuedCandidate, "found an undecoded photo below the initial fold")
            let queuedMedia = try #require(queuedPhoto.media)

            // Start a decode for `queuedPhoto` and hold it before decoder entry while keeping it on screen.
            controller.heldDecodeMediaIDForTest = queuedMedia.id
            controller.holdsDecodesForTest = true
            #expect(controller.scrollToItemForTest(queuedPhoto.id))
            try await until(controller, "queued photo decode is held before decoder entry") {
                controller.decodesHeldForTest(queuedMedia.id).load > 0
            }
            #expect(controller.cellForTest(queuedPhoto.id) != nil, "in-flight photo remains on screen")
            #expect(controller.decoderEntriesForTest(queuedMedia.id).load == 0)
            #expect(controller.cellForTest(scrolledPhoto.id) == nil, "removed photo starts off screen")
            #expect(controller.cellForTest(remotePhoto.id) == nil, "removed remote photo starts off screen")
            #expect(controller.decodesStartedForTest(scrolledMedia.id) == ChatInfoViewController.DecodeCountsForTest())
            #expect(!controller.hasCachedPictureForTest(scrolledMedia))
            #expect(!model.galleryItemLoadsForTest.contains(remotePhoto.id))

            // Hold the refresh and unsend all three photo messages while `queuedPhoto` is still on screen.
            model.holdsGalleryReads = true
            model.unsend(queuedPhoto.message, in: chat)
            model.unsend(scrolledMessage, in: chat)
            model.unsend(remoteMessage, in: chat)
            try await until(controller, "gallery refresh starts and is held") {
                controller.refreshingForTest
            }

            // (1) Releasing the held decode while the refresh is held never enters the decoder or caches a picture.
            controller.holdsDecodesForTest = false
            try await until(controller, "held decode ends after ticket revocation") {
                controller.activeDecodesForTest(queuedMedia.id) == 0
            }
            #expect(controller.decoderEntriesForTest(queuedMedia.id).load == 0, "revoked ticket never enters load decoder")
            #expect(controller.decoderEntriesForTest(queuedMedia.id).thumb == 0, "revoked ticket never enters thumb decoder")
            #expect(controller.imagesDeliveredForTest(queuedMedia.id).load == 0, "revoked ticket delivers no image")
            #expect(!controller.hasCachedPictureForTest(queuedMedia), "revoked ticket caches no image")

            // (2) Scrolling the removed photos into view while the refresh is held starts no decode or auto-download.
            #expect(!controller.mayDecodeForTest(scrolledMedia.id), "stale list refuses decode authorization")
            let scrolledStartedBefore = controller.decodesStartedForTest(scrolledMedia.id)
            #expect(controller.scrollToItemForTest(scrolledPhoto.id))
            #expect(controller.scrollToItemForTest(remotePhoto.id))
            await nextMainTurn()
            #expect(controller.decodesStartedForTest(scrolledMedia.id) == scrolledStartedBefore, "removed photo starts no decode")
            #expect(controller.decoderEntriesForTest(scrolledMedia.id).load == 0, "removed photo never enters decoder")
            #expect(!controller.hasCachedPictureForTest(scrolledMedia), "removed photo is not cached")
            #expect(!model.galleryItemLoadsForTest.contains(remotePhoto.id), "removed remote photo does not auto-download")

            // (3) A held Share for the removed photo is refused and never presents.
            var sharePresented = false
            controller.shareSheetForTest = { _ in
                sharePresented = true
                return UIViewController()
            }
            let shareTraceBefore = controller.gateTraceForTest.count
            controller.shareForTest(scrolledPhoto.id)
            #expect(controller.heldForTest == 1, "Share on removed photo waits at the gate")

            model.holdsGalleryReads = false
            try await until(controller, "media refresh lands and held Share settles", each: {
                controller.view.layoutIfNeeded()
                controller.collectionView.layoutIfNeeded()
            }) {
                !controller.readingForTest && controller.heldForTest == 0
                    && !controller.listedForTest.contains { $0.id == scrolledPhoto.id }
            }
            let shareTraceAfter = Array(controller.gateTraceForTest.dropFirst(shareTraceBefore))
            #expect(shareTraceAfter.contains { $0.id == scrolledPhoto.id && !$0.ran }, "held Share is refused")
            #expect(!sharePresented, "share sheet never opens for removed photo")
            #expect(controller.shareOutcomeForTest.isEmpty)
            #expect(controller.mayDecodeForTest(keptMedia.id), "still-present photo can decode once refresh lands")

            // (4) A held Copy Link for a removed link is refused and never runs.
            controller.pickForTest(.links)
            try await until(controller, "links tab lists the target link", each: {
                controller.view.layoutIfNeeded()
                controller.collectionView.layoutIfNeeded()
            }) {
                controller.selectedTab == .links && !controller.readingForTest
                    && controller.listedForTest.contains { $0.message == linkMessage }
            }
            let linkCandidate = controller.listedForTest.first { $0.message == linkMessage }
            let removedLink = try #require(linkCandidate)

            model.holdsGalleryReads = true
            model.unsend(linkMessage, in: chat)
            try await until(controller, "links refresh starts and is held") {
                controller.refreshingForTest
            }
            var copiedURL: URL?
            controller.copyLinkForTestHandler = { copiedURL = $0 }
            let copyTraceBefore = controller.gateTraceForTest.count
            controller.copyLinkForTest(removedLink.id)
            #expect(controller.heldForTest == 1, "Copy Link on removed link waits at the gate")

            model.holdsGalleryReads = false
            try await until(controller, "links refresh lands and held Copy Link settles", each: {
                controller.view.layoutIfNeeded()
                controller.collectionView.layoutIfNeeded()
            }) {
                !controller.readingForTest && controller.heldForTest == 0
                    && !controller.listedForTest.contains { $0.id == removedLink.id }
            }
            let copyTraceAfter = Array(controller.gateTraceForTest.dropFirst(copyTraceBefore))
            #expect(copyTraceAfter.contains { $0.id == removedLink.id && !$0.ran }, "held Copy Link is refused")
            #expect(copiedURL == nil, "Copy Link never runs for removed link")
        }
    }

    /// A held read-again (triggered by a pin) does not block still-present tiles from decoding:
    /// scrolling an undecoded photo tile on screen while `holdsGalleryReads` holds the refresh
    /// starts and enters its decoder before the refresh is released.
    @MainActor @Test func aStillPresentTileScrolledInDuringAHeldRefreshDecodes() async throws {
        let model = MessagesFixtureModel(.media)
        let chat = MessagesFixtureModel.MediaConversation.photos
        let host = StubHost()
        host.hidesMedia = false
        try await withOpenInfo(model, chat, host: host) { controller, _ in
            defer { model.holdsGalleryReads = false }
            let readyPhotos = controller.listedForTest
                .filter { $0.media?.kind == .photo && $0.media?.state == .ready && $0.media?.file != nil }
                .sorted { $0.date > $1.date }
            let pinCandidate = readyPhotos.first { !$0.isPinned }
            let pinTarget = try #require(pinCandidate, "found an unpinned ready photo to pin")
            let undecoded = readyPhotos.filter { item in
                guard item.id != pinTarget.id, let media = item.media else { return false }
                return controller.cellForTest(item.id) == nil
                    && controller.decodesStartedForTest(media.id) == ChatInfoViewController.DecodeCountsForTest()
                    && !controller.hasCachedPictureForTest(media)
            }
            let target = try #require(undecoded.last, "found a still-present undecoded photo below the fold")
            let targetMedia = try #require(target.media)

            // Hold the read-again triggered by pinning another item.
            model.holdsGalleryReads = true
            model.setGalleryPinned(true, item: pinTarget, in: chat)
            try await until(controller, "gallery refresh starts and is held") {
                controller.refreshingForTest
            }

            // Scroll the still-present undecoded tile on screen while the refresh is still held:
            // its decode starts and enters the load decoder before reads are released.
            #expect(controller.mayDecodeForTest(targetMedia.id), "still-present tile is allowed to decode during a held refresh")
            let startedBefore = controller.decodesStartedForTest(targetMedia.id)
            #expect(controller.scrollToItemForTest(target.id), "still-present photo scrolled on screen")
            try await until(controller, "still-present tile starts and enters load decoder while refresh is held") {
                controller.decodesStartedForTest(targetMedia.id).load > startedBefore.load
                    && controller.decoderEntriesForTest(targetMedia.id).load > 0
            }
            #expect(controller.refreshingForTest, "decode ran before the held refresh was released")

            model.holdsGalleryReads = false
            try await until(controller, "held refresh lands", each: {
                controller.view.layoutIfNeeded()
                controller.collectionView.layoutIfNeeded()
            }) {
                !controller.readingForTest
                    && controller.listedForTest.contains { $0.id == pinTarget.id && $0.isPinned }
            }
        }
    }

    /// When more than 256 removals occur while the gallery refresh is held, `galleryRemoved`
    /// reports `overflowed == true` and Info falls back to refusing every decode, download,
    /// prefetch and held action for the tab (even for the oldest removed photo whose id was
    /// evicted from the bounded log) until the replacement list for the current revision lands,
    /// after which still-present tiles decode again.
    @MainActor @Test func removalLogOverflowRefusesOldestRemovedPhotoAndActionsUntilRefreshLands() async throws {
        let model = MessagesFixtureModel(.media)
        let chat = MessagesFixtureModel.MediaConversation.photos
        await model.picturesWritten()

        let existing = model.messages(in: chat)
        let foundFile = existing.lazy.flatMap(\.media).compactMap(\.file).first
        let sampleFile = try #require(foundFile)
        let foundThumb = existing.lazy.flatMap(\.media).compactMap(\.thumb).first
        let sampleThumb = try #require(foundThumb)

        // 330 single-photo messages so page 1 (120 items) holds both undecoded below-fold targets
        // and 30 photos remain after 300 removals.
        let baseDate = model.now.addingTimeInterval(-330 * 60)
        var messages = [ChatMessage]()
        messages.reserveCapacity(330)
        for index in 0..<330 {
            let id = UUID()
            var message = ChatMessage(
                id: id, sender: model.me, isOwn: true, text: "",
                date: baseDate.addingTimeInterval(Double(index) * 60), canUnsend: true
            )
            message.media = [ChatMedia(
                id: "\(id.uuidString)/0", index: 0, kind: .photo, aspect: 1,
                thumb: sampleThumb, file: sampleFile, state: .ready
            )]
            messages.append(message)
        }
        model.replaceHistory(messages, in: chat)

        let host = StubHost()
        host.hidesMedia = false
        try await withOpenInfo(model, chat, host: host) { controller, _ in
            defer { model.holdsGalleryReads = false }

            let readyPhotos = controller.listedForTest
                .filter { $0.media?.kind == .photo && $0.media?.state == .ready && $0.media?.file != nil }
                .sorted { $0.date > $1.date }
            let pinCandidate = readyPhotos.first { !$0.isPinned }
            let pinTarget = try #require(pinCandidate, "found a photo to trigger a held refresh")
            let undecoded = readyPhotos.filter { item in
                guard item.id != pinTarget.id, let media = item.media else { return false }
                return controller.cellForTest(item.id) == nil
                    && controller.decodesStartedForTest(media.id) == ChatInfoViewController.DecodeCountsForTest()
                    && !controller.hasCachedPictureForTest(media)
            }
            #expect(undecoded.count >= 2, "found at least two undecoded photos below the initial fold")
            let oldestRemoved = undecoded[undecoded.count - 1]
            let oldestMedia = try #require(oldestRemoved.media)
            let stillPresent = undecoded[undecoded.count - 2]
            let stillMedia = try #require(stillPresent.media)

            let keptIDs: Set<UUID> = [oldestRemoved.message, stillPresent.message, pinTarget.message]
            let extraRemovals = messages.map(\.id).filter { !keptIDs.contains($0) }.prefix(299)
            #expect(extraRemovals.count == 299)
            let removalOrder = [oldestRemoved.message] + extraRemovals

            // Capture the removal cursor before any removal, hold the gallery refresh with a pin,
            // and hold a Share action on `oldestRemoved` at the gate before the 300 removals arrive.
            let cursorBefore = model.galleryRemoved(in: chat, since: nil).cursor
            model.holdsGalleryReads = true
            model.setGalleryPinned(true, item: pinTarget, in: chat)
            try await until(controller, "pin refresh starts and is held") {
                controller.refreshingForTest
            }

            var sharePresented = false
            controller.shareSheetForTest = { _ in
                sharePresented = true
                return UIViewController()
            }
            let heldTraceBefore = controller.gateTraceForTest.count
            controller.shareForTest(oldestRemoved.id)
            #expect(controller.heldForTest == 1, "action for oldest photo is held at the gate before overflow")

            // Perform 300 removals synchronously with `oldestRemoved` FIRST so its entry is evicted
            // from the 256-entry removal log before Info reads the log.
            for id in removalOrder {
                model.unsend(id, in: chat)
            }
            let delta = model.galleryRemoved(in: chat, since: cursorBefore)
            #expect(delta.overflowed, "300 removals overflow the 256-entry fixture removal log")
            #expect(!delta.messages.contains(oldestRemoved.message), "oldest removed photo was evicted from the bounded log")

            // Info ingests the overflow, refuses the already-held action, and blocks every decode
            // and subsequent action on the tab while the refresh remains held.
            try await until(controller, "overflow refuses the held action") {
                controller.heldForTest == 0
            }
            let heldTraceAfter = Array(controller.gateTraceForTest.dropFirst(heldTraceBefore))
            #expect(heldTraceAfter.contains { $0.id == oldestRemoved.id && !$0.ran }, "held action for oldest removed photo does not run")
            #expect(!sharePresented, "share sheet never opens for evicted removed photo")

            let postOverflowTraceBefore = controller.gateTraceForTest.count
            controller.shareForTest(oldestRemoved.id)
            let postOverflowTraceAfter = Array(controller.gateTraceForTest.dropFirst(postOverflowTraceBefore))
            #expect(postOverflowTraceAfter.contains { $0.id == oldestRemoved.id && !$0.ran }, "action during overflow is refused immediately")
            #expect(controller.heldForTest == 0)
            #expect(!sharePresented)

            #expect(!controller.mayDecodeForTest(oldestMedia.id), "overflow refuses decode for evicted oldest removed photo")
            #expect(!controller.mayDecodeForTest(stillMedia.id), "overflow fails safe and refuses every decode on the tab")
            let oldestStartedBefore = controller.decodesStartedForTest(oldestMedia.id)
            #expect(controller.scrollToItemForTest(oldestRemoved.id))
            await nextMainTurn()
            #expect(controller.decodesStartedForTest(oldestMedia.id) == oldestStartedBefore, "evicted removed photo starts no decode")
            #expect(controller.decoderEntriesForTest(oldestMedia.id).load == 0, "evicted removed photo never enters load decoder")
            #expect(controller.decoderEntriesForTest(oldestMedia.id).thumb == 0, "evicted removed photo never enters thumb decoder")
            #expect(!controller.hasCachedPictureForTest(oldestMedia), "evicted removed photo caches no image")
            #expect(controller.decoderEntriesForTest(stillMedia.id).load == 0, "still-present tile has not decoded before refresh lands")

            // Once the replacement list for the current revision lands, still-present tiles decode again.
            model.holdsGalleryReads = false
            try await until(controller, "replacement list lands for current revision", each: {
                controller.view.layoutIfNeeded()
                controller.collectionView.layoutIfNeeded()
            }) {
                !controller.readingForTest
                    && !controller.listedForTest.contains { $0.id == oldestRemoved.id }
                    && controller.listedForTest.contains { $0.id == stillPresent.id }
            }
            #expect(!sharePresented, "held action never runs after refresh lands")
            #expect(controller.mayDecodeForTest(stillMedia.id), "still-present tile is authorized to decode again after refresh lands")
            #expect(controller.scrollToItemForTest(stillPresent.id), "still-present tile scrolled on screen")
            try await until(controller, "still-present tile decodes again after replacement list lands") {
                controller.decoderEntriesForTest(stillMedia.id).load > 0
            }
        }
    }

    /// On a 2,400-item gallery, a superseded off-main plan (both in `applyOffMain` and in
    /// `movePinned`) is handed to `releaseLater(_:)` off the main thread rather than dropped on
    /// main, and a plan whose `ListKey` no longer matches reschedules off main instead of falling
    /// back to a synchronous whole-list `apply`.
    @MainActor @Test func supersededAndKeyMismatchedPlansStayOffMainAndNeverRebuildWholeList() async throws {
        let model = MessagesFixtureModel(.gallery)
        let chat = MessagesFixtureModel.GalleryConversation.crew
        let host = StubHost()
        host.hidesMedia = false

        try await withOpenInfo(model, chat, host: host) { controller, _ in
            defer {
                model.holdsGalleryReads = false
                controller.holdsNotesForTest = false
                controller.holdsPinMovePlanForTest = false
            }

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
            try await until(controller, "2,400-item gallery settles", each: {
                controller.view.layoutIfNeeded()
                controller.collectionView.layoutIfNeeded()
            }) {
                !controller.readingForTest && controller.pageReadsForTest == 0
                    && !controller.listedForTest.contains { $0.media?.state == .loading }
                    && controller.notesDeliveredForTest == controller.notesEnqueuedForTest
            }
            await nextMainTurn()
            try #require(controller.listedForTest.count >= 2_400, "all 2,400 media items loaded")
            try #require(controller.listsReleasedOnMainForTest == 0, "no main-thread release during setup")

            var seenMessages = Set<UUID>()
            var unpinnedReady = [ChatGalleryItem]()
            for item in controller.listedForTest where !item.isPinned && item.media?.state == .ready && item.media?.file != nil {
                if seenMessages.insert(item.message).inserted {
                    unpinnedReady.append(item)
                    if unpinnedReady.count == 8 { break }
                }
            }
            try #require(unpinnedReady.count == 8, "found 8 distinct unpinned ready photos")
            let supersededPinA = unpinnedReady[0]
            let supersededPinB = unpinnedReady[1]
            let mismatchPin = unpinnedReady[2]
            let mismatchCover = unpinnedReady[3]
            let pinMoveSuperseded = unpinnedReady[4]
            let pinMoveSuperseder = unpinnedReady[5]
            let pinMoveMismatch = unpinnedReady[6]
            let pinMoveCover = unpinnedReady[7]

            let passesBefore = controller.wholeListPassesForTest
            let appliesBefore = controller.listAppliesForTest.count

            // 1. Superseded `applyOffMain` plan while waiting on serialized note delivery.
            let heldNotesBefore1 = controller.notesHeldForTest
            let enqueuedBefore1 = controller.notesEnqueuedForTest
            let readAgainsBefore1 = controller.readAgainAppliesForTest.count
            controller.holdsNotesForTest = true
            model.setGalleryPinned(true, item: supersededPinA, in: chat)
            try await until(controller, "first read-again plan waits for held note delivery") {
                !controller.refreshingForTest
                    && controller.notesEnqueuedForTest > enqueuedBefore1
                    && controller.notesHeldForTest > heldNotesBefore1
            }

            let supersededTabRelease = ReleaseRecordForTest()
            try #require(
                controller.observeSelectedTabReleaseForTest { onMain in
                    supersededTabRelease.record(onMain: onMain)
                },
                "selected tab holds a ReleaseProbeForTest before being superseded"
            )

            let enqueuedAfterFirst = controller.notesEnqueuedForTest
            model.setGalleryPinned(true, item: supersededPinB, in: chat)
            try await until(controller, "second read-again supersedes first plan while note delivery is held") {
                !controller.refreshingForTest
                    && controller.notesEnqueuedForTest > enqueuedAfterFirst
            }

            controller.holdsNotesForTest = false
            try await until(controller, "superseded plan is discarded and second read-again lands", each: {
                controller.view.layoutIfNeeded()
                controller.collectionView.layoutIfNeeded()
            }) {
                !controller.readingForTest
                    && controller.readAgainAppliesForTest.count > readAgainsBefore1
                    && controller.notesDeliveredForTest == controller.notesEnqueuedForTest
                    && controller.listedForTest.contains { $0.id == supersededPinA.id && $0.isPinned }
                    && controller.listedForTest.contains { $0.id == supersededPinB.id && $0.isPinned }
            }
            try await until(controller, "superseded TabData probe deinitializes", seconds: 5) {
                supersededTabRelease.deinitializedOnMain != nil
            }
            #expect(supersededTabRelease.deinitializedOnMain == false, "superseded TabData was released off main")
            #expect(controller.wholeListPassesForTest == passesBefore, "superseded read-again plan ran zero whole-list passes")
            #expect(controller.listsReleasedOnMainForTest == 0, "superseded read-again plan caused zero main-thread releases")

            // 2. Key-mismatched `applyOffMain` plan while waiting on serialized note delivery.
            let heldNotesBefore2 = controller.notesHeldForTest
            let enqueuedBefore2 = controller.notesEnqueuedForTest
            let readAgainsBefore2 = controller.readAgainAppliesForTest.count
            controller.holdsNotesForTest = true
            model.setGalleryPinned(true, item: mismatchPin, in: chat)
            try await until(controller, "read-again plan waits for held note before key mismatch") {
                !controller.refreshingForTest
                    && controller.notesEnqueuedForTest > enqueuedBefore2
                    && controller.notesHeldForTest > heldNotesBefore2
            }

            // Change the live cover rule without firing `host.changed?()` (mirroring a visit
            // change arriving before its async observation turn) so `planTurn == turn` holds while
            // `listKey().showsTheSame(as: effectiveKey)` is false.
            host.covered.insert(mismatchCover.message)
            controller.holdsNotesForTest = false
            try await until(controller, "key-mismatched read-again reschedules off main and lands", each: {
                controller.view.layoutIfNeeded()
                controller.collectionView.layoutIfNeeded()
            }) {
                !controller.readingForTest
                    && controller.readAgainAppliesForTest.count > readAgainsBefore2
                    && controller.notesDeliveredForTest == controller.notesEnqueuedForTest
                    && controller.listedForTest.contains { $0.id == mismatchPin.id && $0.isPinned }
                    && !controller.listedForTest.contains { $0.id == mismatchCover.id }
            }
            #expect(controller.coverListed, "cover row shows after key-mismatched item becomes covered")
            #expect(controller.wholeListPassesForTest == passesBefore, "key-mismatched read-again ran zero whole-list passes")
            #expect(controller.listsReleasedOnMainForTest == 0, "key-mismatched read-again caused zero main-thread releases")

            // 3. Superseded `movePinned` plan while paused at `holdsPinMovePlanForTest`.
            let heldPinBefore3 = controller.pinMovePlanHeldForTest
            let discardedBefore3 = controller.pinMovesDiscardedForTest
            controller.holdsPinMovePlanForTest = true
            controller.pinForTest(pinMoveSuperseded.id, true)
            try await until(controller, "pin-move off-main plan pauses at hold") {
                controller.pinMovePlanHeldForTest > heldPinBefore3
            }

            let supersededPinMoveTabRelease = ReleaseRecordForTest()
            try #require(
                controller.observeSelectedTabReleaseForTest { onMain in
                    supersededPinMoveTabRelease.record(onMain: onMain)
                },
                "selected tab holds a ReleaseProbeForTest before pin move is superseded"
            )

            let readAgainsBefore3 = controller.readAgainAppliesForTest.count
            model.setGalleryPinned(true, item: pinMoveSuperseder, in: chat)
            try await until(controller, "newer read-again supersedes held pin-move plan", each: {
                controller.view.layoutIfNeeded()
                controller.collectionView.layoutIfNeeded()
            }) {
                !controller.refreshingForTest
                    && controller.readAgainAppliesForTest.count > readAgainsBefore3
                    && controller.listedForTest.contains { $0.id == pinMoveSuperseder.id && $0.isPinned }
            }

            controller.holdsPinMovePlanForTest = false
            try await until(controller, "held superseded pin-move plan is discarded") {
                !controller.readingForTest && controller.pinMovesDiscardedForTest > discardedBefore3
            }
            try await until(controller, "superseded pin-move TabData probe deinitializes", seconds: 5) {
                supersededPinMoveTabRelease.deinitializedOnMain != nil
            }
            #expect(supersededPinMoveTabRelease.deinitializedOnMain == false, "superseded pin-move TabData was released off main")
            #expect(controller.wholeListPassesForTest == passesBefore, "superseded pin-move plan ran zero whole-list passes")
            #expect(controller.listsReleasedOnMainForTest == 0, "superseded pin-move plan caused zero main-thread releases")

            // 4. Key-mismatched `movePinned` plan while paused at `holdsPinMovePlanForTest`.
            let heldPinBefore4 = controller.pinMovePlanHeldForTest
            let readAgainsBefore4 = controller.readAgainAppliesForTest.count
            controller.holdsPinMovePlanForTest = true
            controller.pinForTest(pinMoveMismatch.id, true)
            try await until(controller, "pin-move off-main plan pauses at hold before key mismatch") {
                controller.pinMovePlanHeldForTest > heldPinBefore4
            }

            host.covered.insert(pinMoveCover.message)
            controller.holdsPinMovePlanForTest = false
            try await until(controller, "key-mismatched pin-move reschedules off main and lands", each: {
                controller.view.layoutIfNeeded()
                controller.collectionView.layoutIfNeeded()
            }) {
                !controller.readingForTest
                    && controller.readAgainAppliesForTest.count > readAgainsBefore4
                    && controller.notesDeliveredForTest == controller.notesEnqueuedForTest
                    && controller.listedForTest.contains { $0.id == pinMoveMismatch.id && $0.isPinned }
                    && !controller.listedForTest.contains { $0.id == pinMoveCover.id }
            }

            let landed = Array(controller.listAppliesForTest.dropFirst(appliesBefore))
            let allBySection = !landed.isEmpty && landed.allSatisfy(\.bySection)
            #expect(allBySection, "every superseded and key-mismatched landing applied section by section")
            #expect(controller.wholeListPassesForTest == passesBefore, "zero whole-list passes across superseded and key-mismatched plans")
            #expect(controller.listsReleasedOnMainForTest == 0, "zero main-thread releases across superseded and key-mismatched plans")
        }
    }

    /// A pin move whose off-main plan is held while the gallery's live key changes re-plans off
    /// main and lands through its crossfade motion (never falling back to a bare cut) with the
    /// moving tile staying visible across every sampled frame.
    @MainActor @Test func aPinMoveDuringAHeldReloadLandsWithItsCrossfadeAndTheTileNeverBlanks() async throws {
        try await verifyHeldPinMoveLanding(forceCrossfade: true, expectedMotion: "crossfade")
    }

    /// The spring form of `aPinMoveDuringAHeldReloadLandsWithItsCrossfadeAndTheTileNeverBlanks`
    /// (Reduce Motion off): keeps the moving tile at full ink while the plan is held and
    /// re-planned on key mismatch, then runs `stepFadeOut` into the `Motion.contentSpring` landing
    /// without leaving the tile blank across sampled frames.
    @MainActor @Test func aPinMoveDuringAHeldReloadLandsWithItsSpringAndTheTileNeverBlanks() async throws {
        try await verifyHeldPinMoveLanding(forceCrossfade: false, expectedMotion: "spring")
    }

    @MainActor private func verifyHeldPinMoveLanding(forceCrossfade: Bool, expectedMotion: String) async throws {
        if !forceCrossfade {
            try #require(!UIAccessibility.isReduceMotionEnabled, "spring form requires Reduce Motion off")
        }
        let model = MessagesFixtureModel(.gallery)
        let chat = MessagesFixtureModel.GalleryConversation.crew
        let host = StubHost()
        host.hidesMedia = false

        try await withOpenInfo(model, chat, host: host) { controller, _ in
            defer {
                controller.holdsPinMovePlanForTest = false
                controller.forcesPinMoveCrossfadeForTest = false
            }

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

            let list = controller.collectionView!
            list.contentOffset.y = 0
            controller.view.layoutIfNeeded()
            list.layoutIfNeeded()
            try await until(controller, "2,400-item gallery settles", each: {
                controller.view.layoutIfNeeded()
                list.layoutIfNeeded()
            }) {
                !controller.readingForTest && controller.pageReadsForTest == 0
                    && !controller.listedForTest.contains { $0.media?.state == .loading }
                    && controller.notesDeliveredForTest == controller.notesEnqueuedForTest
            }
            await nextMainTurn()
            try #require(controller.listedForTest.count >= 2_400, "all 2,400 media items loaded")
            try #require(controller.listsReleasedOnMainForTest == 0, "no main-thread release during setup")

            // Position the viewport so both `.pinned(.media)` (destination) and the newest month's
            // top rows (source) stay on screen before and after `.coverRow` activates.
            let pinnedSection = try #require(
                controller.sectionIdentifiersForTest.firstIndex(of: .pinned(.media)),
                "pinned section exists"
            )
            let pinnedAttrs = try #require(
                list.layoutAttributesForItem(at: IndexPath(item: 0, section: pinnedSection)),
                "pinned section has a laid-out tile"
            )
            let minY = -list.adjustedContentInset.top
            let maxY = max(minY, list.contentSize.height - list.bounds.height + list.adjustedContentInset.bottom)
            list.contentOffset.y = min(maxY, max(minY, pinnedAttrs.frame.minY - ChatGalleryTabsBar.height - 48))
            controller.view.layoutIfNeeded()
            list.layoutIfNeeded()
            try await until(controller, "viewport settles before pin", each: {
                controller.view.layoutIfNeeded()
                list.layoutIfNeeded()
            }) {
                !controller.readingForTest && controller.pageReadsForTest == 0
                    && !controller.listedForTest.contains { $0.media?.state == .loading }
                    && controller.notesDeliveredForTest == controller.notesEnqueuedForTest
            }

            let targetCandidate = controller.listedForTest
                .filter { !$0.isPinned && $0.media?.state == .ready && $0.media?.file != nil && controller.cellForTest($0.id) != nil }
                .max { $0.date < $1.date }
            let target = try #require(targetCandidate, "found an on-screen unpinned ready photo")
            let pinnedMessages = Set(controller.listedForTest.filter(\.isPinned).map(\.message))
            let coverCandidate = controller.listedForTest
                .filter {
                    !$0.isPinned
                        && $0.message != target.message
                        && !pinnedMessages.contains($0.message)
                        && controller.cellForTest($0.id) == nil
                }
                .min { $0.date < $1.date }
            let coverTarget = try #require(coverCandidate, "found an off-screen unpinned photo to cover")

            let passesBefore = controller.wholeListPassesForTest
            let appliesBefore = controller.listAppliesForTest.count
            let motionsBefore = controller.pinMoveLandingMotionsForTest.count
            let heldBefore = controller.pinMovePlanHeldForTest
            let targetID = target.id

            let sampler = PinMoveFrameSampler(
                controller: controller,
                targetID: targetID
            )

            controller.forcesPinMoveCrossfadeForTest = forceCrossfade
            controller.holdsPinMovePlanForTest = true
            sampler.start()
            defer { sampler.stop() }

            controller.pinForTest(targetID, true)
            try await until(controller, "pin-move off-main plan pauses at hold") {
                controller.pinMovePlanHeldForTest > heldBefore
            }
            try await bounded("CADisplayLink samples at least 10 frames while pin-move plan is held") { done in
                sampler.sampleHoldFrames(count: 10, completion: done)
            }
            sampler.samplingHold = false
            #expect(sampler.holdFramesSampled >= 10, "sampled at least 10 frames while pin-move plan was held (got \(sampler.holdFramesSampled))")
            let holdMinOpacity = sampler.holdMinimumOpacity ?? 0
            #expect(
                holdMinOpacity > 0.99,
                "moving tile stayed at full ink while plan was held (min presentation opacity \(holdMinOpacity))"
            )

            // Change the live cover rule without firing `host.changed?()` so `planTurn == turn`
            // holds while `listKey().showsTheSame(as: effectiveKey)` is false.
            host.covered.insert(coverTarget.message)
            controller.holdsPinMovePlanForTest = false
            try await until(controller, "key-mismatched pin-move re-plans off main and lands", each: {
                controller.view.layoutIfNeeded()
                list.layoutIfNeeded()
            }) {
                !controller.readingForTest
                    && controller.notesDeliveredForTest == controller.notesEnqueuedForTest
                    && controller.listedForTest.contains { $0.id == targetID && $0.isPinned }
                    && !controller.listedForTest.contains { $0.id == coverTarget.id }
            }

            // Keep sampling across the crossfade (0.2 s) / contentSpring (~0.3 s) settle window.
            try await sampler.waitForFrames(24, seconds: 5) {
                guard let cell = controller.cellForTest(targetID), !cell.isHidden else {
                    return false
                }
                let opacity = cell.layer.presentation()?.opacity ?? cell.layer.opacity
                return opacity >= 0.99
            }
            controller.view.layoutIfNeeded()
            list.layoutIfNeeded()
            sampler.stop()

            #expect(sampler.framesSampled > 0, "CADisplayLink sampled frames through pin move and landing")
            #expect(
                controller.pinMoveLandingMotionsForTest.count > motionsBefore
                    && controller.pinMoveLandingMotionsForTest.last == expectedMotion,
                "key-mismatched pin move landed through \(expectedMotion) motion (got \(controller.pinMoveLandingMotionsForTest))"
            )
            #expect(sampler.longestBlankRun <= 1, "moving tile blank run \(sampler.longestBlankRun) exceeds 1 frame")
            #expect(controller.listedForTest.contains { $0.id == targetID && $0.isPinned }, "item is shown pinned at the end")
            #expect(!controller.listedForTest.contains { $0.id == coverTarget.id }, "newly covered item is absent after re-plan")
            let settledCell = try #require(controller.cellForTest(targetID), "pinned tile is visible on screen at the end")
            #expect(!settledCell.isHidden && settledCell.alpha >= 0.99, "pinned tile is visible with full alpha at the end")

            let landed = Array(controller.listAppliesForTest.dropFirst(appliesBefore))
            let allBySection = !landed.isEmpty && landed.allSatisfy(\.bySection)
            #expect(allBySection, "key-mismatched pin move applied section by section")
            #expect(controller.wholeListPassesForTest == passesBefore, "key-mismatched pin move ran zero whole-list passes")
            #expect(controller.listsReleasedOnMainForTest == 0, "key-mismatched pin move caused zero main-thread releases")
        }
    }

    /// On the 2,400-item gallery with Reduce Motion off, a Pin/Unpin tap flips the on-screen
    /// tile's `pinPlate` immediately on the tap frame (before any `await`) and commits the move's
    /// first display-frame motion within 100 ms across 3 consecutive pin/unpin taps.
    @MainActor @Test func aPinTapAnswersAtOnceAndMovesWithin100msOnTheLargeGallery() async throws {
        try #require(!UIAccessibility.isReduceMotionEnabled, "requires Reduce Motion off")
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

            let list = controller.collectionView!
            list.contentOffset.y = 0
            controller.view.layoutIfNeeded()
            list.layoutIfNeeded()
            try await until(controller, "2,400-item gallery settles", each: {
                controller.view.layoutIfNeeded()
                list.layoutIfNeeded()
            }) {
                !controller.readingForTest && controller.pageReadsForTest == 0
                    && !controller.listedForTest.contains { $0.media?.state == .loading }
                    && controller.notesDeliveredForTest == controller.notesEnqueuedForTest
            }
            await nextMainTurn()
            try #require(controller.listedForTest.count >= 2_400, "all 2,400 media items loaded")

            // Position the viewport so both `.pinned(.media)` and the newest month's top rows stay
            // on screen across pin and unpin moves.
            let pinnedSection = try #require(
                controller.sectionIdentifiersForTest.firstIndex(of: .pinned(.media)),
                "pinned section exists"
            )
            let pinnedAttrs = try #require(
                list.layoutAttributesForItem(at: IndexPath(item: 0, section: pinnedSection)),
                "pinned section has a laid-out tile"
            )
            let minY = -list.adjustedContentInset.top
            let maxY = max(minY, list.contentSize.height - list.bounds.height + list.adjustedContentInset.bottom)
            list.contentOffset.y = min(maxY, max(minY, pinnedAttrs.frame.minY - ChatGalleryTabsBar.height - 48))
            controller.view.layoutIfNeeded()
            list.layoutIfNeeded()
            try await until(controller, "viewport settles before pin taps", each: {
                controller.view.layoutIfNeeded()
                list.layoutIfNeeded()
            }) {
                !controller.readingForTest && controller.pageReadsForTest == 0
                    && !controller.listedForTest.contains { $0.media?.state == .loading }
                    && controller.notesDeliveredForTest == controller.notesEnqueuedForTest
            }

            let targetCandidate = controller.listedForTest
                .filter { !$0.isPinned && $0.media?.state == .ready && $0.media?.file != nil && controller.cellForTest($0.id) != nil }
                .max { $0.date < $1.date }
            let target = try #require(targetCandidate, "found an on-screen unpinned ready photo")
            let targetID = target.id

            let taps: [(label: String, pin: Bool)] = [
                ("pin 1", true),
                ("unpin", false),
                ("pin 2", true),
            ]
            for (tapIndex, (label, pin)) in taps.enumerated() {
                let tapNumber = tapIndex + 1
                let tileBefore = try #require(
                    controller.cellForTest(targetID) as? ChatGalleryTileCell,
                    "\(label): target tile is visible before tap"
                )
                #expect(tileBefore.pinPlateVisibleForTest == !pin, "\(label): initial pinPlate matches model before tap")

                let passesBefore = controller.wholeListPassesForTest
                let movesBefore = controller.pinMovesAppliedForTest
                let motionsBefore = controller.pinTapToMotionForTest.count
                let glyphsBefore = controller.pinGlyphShownOnTapFrameForTest.count
                let landingMotionsBefore = controller.pinMoveLandingMotionsForTest.count

                controller.pinForTest(targetID, pin)

                // Immediately after the tap call returns (before any await): the on-screen tile's
                // pinPlate and accessibilityValue already reflect the new pinned state, with no
                // snapshot apply or whole-list pass.
                let tileOnTap = try #require(
                    controller.cellForTest(targetID) as? ChatGalleryTileCell,
                    "\(label): target tile remains visible on the tap frame"
                )
                #expect(tileOnTap.pinPlateVisibleForTest == pin, "\(label): pinPlate flipped before pinForTest returned")
                #expect(
                    (tileOnTap.accessibilityValue?.contains(MessagesWording.pinned) == true) == pin,
                    "\(label): accessibilityValue flipped before pinForTest returned"
                )
                #expect(controller.pinGlyphShownOnTapFrameForTest.count == glyphsBefore + 1, "\(label): recorded tap-frame flip")
                #expect(controller.pinGlyphShownOnTapFrameForTest.last == true, "\(label): tap-frame flip recorder is true")
                #expect(controller.wholeListPassesForTest == passesBefore, "\(label): no whole-list pass on the tap frame")

                try await until(controller, "\(label): pin move settles", each: {
                    controller.view.layoutIfNeeded()
                    list.layoutIfNeeded()
                }) {
                    !controller.readingForTest
                        && controller.pinMovesAppliedForTest > movesBefore
                        && controller.pinTapToMotionForTest.count > motionsBefore
                        && controller.notesDeliveredForTest == controller.notesEnqueuedForTest
                        && controller.listedForTest.contains { $0.id == targetID && $0.isPinned == pin }
                }

                #expect(controller.pinTapToMotionForTest.count == motionsBefore + 1, "\(label): recorded one tap-to-motion sample")
                let elapsed = try #require(controller.pinTapToMotionForTest.last, "\(label): tap-to-motion sample present")
                let (seconds, attoseconds) = elapsed.components
                let ms = Double(seconds) * 1_000.0 + Double(attoseconds) / 1e15
                print(String(format: "PIN-TAP-TO-MOTION ms=%.3f", ms))
                if let phases = controller.pinTapPhasesForTest.last {
                    let pairs = phases.map { "\($0.name)=\(String(format: "%.1f", $0.wallMs))" }.joined(separator: " ")
                    var line = "PIN-TAP-PHASES tap=\(tapNumber) \(pairs)"
                    if let cpu = controller.pinTapToMotionCPUForTest.last {
                        let (cpuSeconds, cpuAttoseconds) = cpu.components
                        let cpuMs = Double(cpuSeconds) * 1_000.0 + Double(cpuAttoseconds) / 1e15
                        line += String(format: " mainCPU=%.1f", cpuMs)
                    }
                    print(line)
                }
                #expect(elapsed <= .milliseconds(100), "\(label): tap-to-motion \(String(format: "%.3f", ms)) ms exceeded 100 ms")
                #expect(
                    controller.pinMoveLandingMotionsForTest.count > landingMotionsBefore
                        && controller.pinMoveLandingMotionsForTest.last == "spring",
                    "\(label): moved through spring motion"
                )
                #expect(controller.wholeListPassesForTest == passesBefore, "\(label): zero whole-list passes")

                // Let the spring and fade-in finish completely so the next tap starts from full ink.
                let settleSampler = PinMoveFrameSampler(controller: controller, targetID: targetID)
                settleSampler.start()
                defer { settleSampler.stop() }
                try await settleSampler.waitForFrames(24, seconds: 5) {
                    guard let cell = controller.cellForTest(targetID), !cell.isHidden else { return false }
                    let opacity = cell.layer.presentation()?.opacity ?? cell.layer.opacity
                    return opacity >= 0.99
                }
                settleSampler.stop()
                controller.view.layoutIfNeeded()
                list.layoutIfNeeded()
                let settledTile = try #require(
                    controller.cellForTest(targetID) as? ChatGalleryTileCell,
                    "\(label): tile remains visible after settle"
                )
                #expect(settledTile.pinPlateVisibleForTest == pin, "\(label): settled tile pinPlate matches model")
            }
        }
    }

    /// Hosted 2,400-item Trail Crew Media gallery settled with Reduce Motion off and both
    /// `.pinned(.media)` and the newest month's top rows positioned on screen, returning an
    /// on-screen unpinned ready photo for pin-move tests.
    @MainActor private func withLargeMediaGalleryForPinTest<Setup>(
        beforeOpen: @MainActor (MessagesFixtureModel, UUID) async throws -> Setup,
        _ body: @MainActor (MessagesFixtureModel, UUID, ChatInfoViewController, ChatGalleryItem, Setup) async throws -> Void
    ) async throws {
        try #require(!UIAccessibility.isReduceMotionEnabled, "requires Reduce Motion off")
        let model = MessagesFixtureModel(.gallery)
        let chat = MessagesFixtureModel.GalleryConversation.crew
        await model.picturesWritten()
        let setup = try await beforeOpen(model, chat)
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

            let list = controller.collectionView!
            list.contentOffset.y = 0
            controller.view.layoutIfNeeded()
            list.layoutIfNeeded()
            try await until(controller, "2,400-item gallery settles", each: {
                controller.view.layoutIfNeeded()
                list.layoutIfNeeded()
            }) {
                !controller.readingForTest && controller.pageReadsForTest == 0
                    && !controller.listedForTest.contains { $0.media?.state == .loading }
                    && controller.notesDeliveredForTest == controller.notesEnqueuedForTest
            }
            await nextMainTurn()
            try #require(controller.listedForTest.count >= 2_400, "all 2,400 media items loaded")
            try #require(controller.listsReleasedOnMainForTest == 0, "no main-thread release during setup")

            let pinnedSection = try #require(
                controller.sectionIdentifiersForTest.firstIndex(of: .pinned(.media)),
                "pinned section exists"
            )
            let pinnedAttrs = try #require(
                list.layoutAttributesForItem(at: IndexPath(item: 0, section: pinnedSection)),
                "pinned section has a laid-out tile"
            )
            let minY = -list.adjustedContentInset.top
            let maxY = max(minY, list.contentSize.height - list.bounds.height + list.adjustedContentInset.bottom)
            list.contentOffset.y = min(maxY, max(minY, pinnedAttrs.frame.minY - ChatGalleryTabsBar.height - 48))
            controller.view.layoutIfNeeded()
            list.layoutIfNeeded()
            try await until(controller, "viewport settles before pin", each: {
                controller.view.layoutIfNeeded()
                list.layoutIfNeeded()
            }) {
                !controller.readingForTest && controller.pageReadsForTest == 0
                    && !controller.listedForTest.contains { $0.media?.state == .loading }
                    && controller.notesDeliveredForTest == controller.notesEnqueuedForTest
            }

            let targetCandidate = controller.listedForTest
                .filter { !$0.isPinned && $0.media?.state == .ready && $0.media?.file != nil && controller.cellForTest($0.id) != nil }
                .max { $0.date < $1.date }
            let target = try #require(targetCandidate, "found an on-screen unpinned ready photo")
            try await body(model, chat, controller, target, setup)
        }
    }

    @MainActor private func withLargeMediaGalleryForPinTest(
        _ body: @MainActor (MessagesFixtureModel, UUID, ChatInfoViewController, ChatGalleryItem) async throws -> Void
    ) async throws {
        try await withLargeMediaGalleryForPinTest(beforeOpen: { _, _ in () }) { model, chat, controller, target, _ in
            try await body(model, chat, controller, target)
        }
    }

    /// Holding the model's re-read does not block a Pin move: the local off-main plan lands the
    /// tile in `.pinned` with spring motion while the model's read-again is still held, and when
    /// the matching read returns afterwards it applies no second landing motion or visible apply.
    @MainActor @Test func aPinMoveLandsBeforeTheModelReadReturns() async throws {
        try await withLargeMediaGalleryForPinTest { model, _, controller, target in
            defer { model.holdsGalleryRereadsForTest = false }
            let list = controller.collectionView!
            let targetID = target.id
            let passesBefore = controller.wholeListPassesForTest
            let motionsBefore = controller.pinMoveLandingMotionsForTest.count
            let movesBefore = controller.pinMovesAppliedForTest
            let tapMotionsBefore = controller.pinTapToMotionForTest.count

            let sampler = PinMoveFrameSampler(controller: controller, targetID: targetID)
            sampler.start()
            defer { sampler.stop() }

            model.holdsGalleryRereadsForTest = true
            controller.pinForTest(targetID, true)

            try await until(controller, "local pin move lands while model re-read is still held", each: {
                controller.view.layoutIfNeeded()
                list.layoutIfNeeded()
            }) {
                controller.pinMoveLandingMotionsForTest.count > motionsBefore
                    && controller.pinMovesAppliedForTest > movesBefore
                    && controller.listedForTest.contains { $0.id == targetID && $0.isPinned }
                    && controller.refreshingForTest
            }

            try await sampler.waitForFrames(24, seconds: 5) {
                guard let cell = controller.cellForTest(targetID), !cell.isHidden else { return false }
                let opacity = cell.layer.presentation()?.opacity ?? cell.layer.opacity
                return opacity >= 0.99
            }
            #expect(controller.refreshingForTest, "model re-read is still held after local move landed")
            #expect(
                controller.pinMoveLandingMotionsForTest.count == motionsBefore + 1
                    && controller.pinMoveLandingMotionsForTest.last == "spring",
                "local move landed once through spring motion while read was held"
            )
            #expect(controller.pinTapToMotionForTest.count == tapMotionsBefore + 1, "tap-to-motion recorded during local move")
            let phaseNames = (controller.pinTapPhasesForTest.last ?? []).map(\.name)
            #expect(phaseNames.contains("localPlanStart"), "phase recorder captured localPlanStart")
            #expect(phaseNames.contains("localPlanBack"), "phase recorder captured localPlanBack")
            let targetIntID = try #require(controller.galleryIDs.existingID(for: targetID))
            #expect(
                controller.itemIdentifiersForTest(in: .pinned(.media)).contains(.gallery(targetIntID)),
                "item is in .pinned section while read is still held"
            )

            let appliesAfterLocalMove = controller.listAppliesCountForTest
            let motionsAfterLocalMove = controller.pinMoveLandingMotionsForTest.count
            let movesAfterLocalMove = controller.pinMovesAppliedForTest

            model.holdsGalleryRereadsForTest = false
            try await until(controller, "held model re-read completes", each: {
                controller.view.layoutIfNeeded()
                list.layoutIfNeeded()
            }) {
                !controller.readingForTest
                    && !controller.refreshingForTest
                    && controller.notesDeliveredForTest == controller.notesEnqueuedForTest
            }
            try await sampler.waitForFrames(10, seconds: 5) {
                guard let cell = controller.cellForTest(targetID), !cell.isHidden else { return false }
                let opacity = cell.layer.presentation()?.opacity ?? cell.layer.opacity
                return opacity >= 0.99
            }
            sampler.stop()

            #expect(controller.pinMoveLandingMotionsForTest.count == motionsAfterLocalMove, "matching read applied no second landing motion")
            #expect(controller.pinMovesAppliedForTest == movesAfterLocalMove, "matching read applied no second pin move")
            #expect(controller.listAppliesCountForTest == appliesAfterLocalMove, "matching read applied nothing visible")
            #expect(controller.listedForTest.contains { $0.id == targetID && $0.isPinned }, "item remains pinned")
            let settledTile = try #require(controller.cellForTest(targetID) as? ChatGalleryTileCell)
            #expect(settledTile.pinPlateVisibleForTest, "pin plate stays visible")
            #expect(sampler.longestBlankRun <= 1, "moving tile blank run \(sampler.longestBlankRun) exceeds 1 frame")
            #expect(controller.wholeListPassesForTest == passesBefore, "zero whole-list passes")
            #expect(controller.listsReleasedOnMainForTest == 0, "zero main-thread list releases")
        }
    }

    /// When the model's re-read lands after a local pin move with a different list (one item added
    /// and another removed while the read was held), Info reconciles to the model's exact list in
    /// at most one further section-steps apply, with no second pin fade and no blank frame.
    @MainActor @Test func aReadLandingAfterTheMoveWithADifferentListEndsAtTheModelList() async throws {
        try await withLargeMediaGalleryForPinTest(beforeOpen: { model, chat in
            let firstPage = await model.galleryPage(.media, in: chat, after: nil, includeHidden: true)
            let sample = try #require(firstPage.items.first { $0.media?.state == .ready && $0.media?.file != nil })
            let media = try #require(sample.media)
            let olderMonthDate = model.now.addingTimeInterval(-60 * 86400)
            let removedMessageID = UUID()
            var removable = ChatMessage(
                id: removedMessageID, sender: model.me, isOwn: true, text: "", date: olderMonthDate, canUnsend: true
            )
            removable.media = [ChatMedia(
                id: "\(removedMessageID.uuidString)/0", index: 0, kind: .photo, aspect: 1,
                thumb: media.thumb, file: media.file, state: .ready
            )]
            let removedItemID = "\(removedMessageID.uuidString.lowercased())/a0"
            var history = model.messages(in: chat)
            history.append(removable)
            model.replaceHistory(history, in: chat)
            return (
                removedMessageID: removedMessageID,
                removedItemID: removedItemID,
                sampleFile: media.file,
                sampleThumb: media.thumb,
                olderMonthDate: olderMonthDate
            )
        }) { model, chat, controller, target, setup in
            defer { model.holdsGalleryRereadsForTest = false }
            let list = controller.collectionView!
            let targetID = target.id
            try #require(target.message != setup.removedMessageID, "target differs from removable item")
            try #require(controller.listedForTest.contains { $0.id == setup.removedItemID }, "removable item starts listed")

            let passesBefore = controller.wholeListPassesForTest
            let appliesBefore = controller.listAppliesForTest.count
            let motionsBefore = controller.pinMoveLandingMotionsForTest.count

            let sampler = PinMoveFrameSampler(controller: controller, targetID: targetID)
            sampler.start()
            defer { sampler.stop() }

            model.holdsGalleryRereadsForTest = true
            controller.pinForTest(targetID, true)

            try await until(controller, "local pin move lands while model re-read is held", each: {
                controller.view.layoutIfNeeded()
                list.layoutIfNeeded()
            }) {
                controller.pinMoveLandingMotionsForTest.count == motionsBefore + 1
                    && controller.listedForTest.contains { $0.id == targetID && $0.isPinned }
                    && controller.refreshingForTest
            }
            try await sampler.waitForFrames(24, seconds: 5) {
                guard let cell = controller.cellForTest(targetID), !cell.isHidden else { return false }
                let opacity = cell.layer.presentation()?.opacity ?? cell.layer.opacity
                return opacity >= 0.99
            }

            let appliesAfterLocalMove = controller.listAppliesCountForTest
            let motionsAfterLocalMove = controller.pinMoveLandingMotionsForTest.count

            // While the re-read is still held: remove one item and add another (preserving total
            // item count so reconciliation must verify list contents, not just counts).
            model.unsend(setup.removedMessageID, in: chat)
            let addedMessageID = UUID()
            var added = ChatMessage(
                id: addedMessageID, sender: model.me, isOwn: true, text: "",
                date: setup.olderMonthDate.addingTimeInterval(60), canUnsend: true
            )
            added.media = [ChatMedia(
                id: "\(addedMessageID.uuidString)/0", index: 0, kind: .photo, aspect: 1,
                thumb: setup.sampleThumb, file: setup.sampleFile, state: .ready
            )]
            let addedItemID = "\(addedMessageID.uuidString.lowercased())/a0"
            var history = model.messages(in: chat)
            history.append(added)
            model.replaceHistory(history, in: chat)
            try await until(controller, "controller observes add and remove while re-read is held") {
                !controller.changeUnreadForTest
            }

            model.holdsGalleryRereadsForTest = false
            try await until(controller, "re-read reconciles added and removed items", each: {
                controller.view.layoutIfNeeded()
                list.layoutIfNeeded()
            }) {
                !controller.readingForTest
                    && !controller.refreshingForTest
                    && controller.notesDeliveredForTest == controller.notesEnqueuedForTest
                    && controller.listedForTest.contains { $0.id == addedItemID }
                    && !controller.listedForTest.contains { $0.id == setup.removedItemID }
            }
            try await sampler.waitForFrames(12, seconds: 5) {
                guard let cell = controller.cellForTest(targetID), !cell.isHidden else { return false }
                let opacity = cell.layer.presentation()?.opacity ?? cell.layer.opacity
                return opacity >= 0.99
            }
            sampler.stop()

            var expected = [String: ChatGalleryItem]()
            for item in await model.galleryPinned(.media, in: chat, includeHidden: true) {
                expected[item.id] = item
            }
            var cursor: ChatGalleryCursor?
            repeat {
                let page = await model.galleryPage(.media, in: chat, after: cursor, includeHidden: true)
                for item in page.items where expected[item.id] == nil {
                    expected[item.id] = item
                }
                cursor = page.next
            } while cursor != nil

            let listedByID = Dictionary(uniqueKeysWithValues: controller.listedForTest.map { ($0.id, $0) })
            #expect(listedByID == expected, "listed items match the model's exact list")
            #expect(controller.listAppliesCountForTest - appliesAfterLocalMove <= 1, "reconciled in at most one further apply")
            #expect(controller.pinMoveLandingMotionsForTest.count == motionsAfterLocalMove, "no second pin fade or move")
            #expect(sampler.longestBlankRun <= 1, "moving tile blank run \(sampler.longestBlankRun) exceeds 1 frame")
            let landed = Array(controller.listAppliesForTest.dropFirst(appliesBefore))
            let allBySection = !landed.isEmpty && landed.allSatisfy(\.bySection)
            #expect(allBySection, "all applies landed via section steps")
            #expect(controller.wholeListPassesForTest == passesBefore, "zero whole-list passes")
            #expect(controller.listsReleasedOnMainForTest == 0, "zero main-thread list releases")
        }
    }

    /// When the model refuses a pin write after the local move has landed, Info moves the tile
    /// back to the model's list with the same spring motion, hides the pin plate again, and keeps
    /// the tile from blanking across sampled frames.
    @MainActor @Test func aRefusedPinWriteMovesTheTileBack() async throws {
        try await withLargeMediaGalleryForPinTest { model, _, controller, target in
            defer {
                model.refusesGalleryPinWritesForTest = false
                model.holdsGalleryRereadsForTest = false
            }
            let list = controller.collectionView!
            let targetID = target.id
            let passesBefore = controller.wholeListPassesForTest
            let appliesBefore = controller.listAppliesForTest.count
            let motionsBefore = controller.pinMoveLandingMotionsForTest.count

            let sampler = PinMoveFrameSampler(controller: controller, targetID: targetID)
            sampler.start()
            defer { sampler.stop() }

            model.refusesGalleryPinWritesForTest = true
            model.holdsGalleryRereadsForTest = true
            controller.pinForTest(targetID, true)

            try await until(controller, "local pin move lands before refused re-read returns", each: {
                controller.view.layoutIfNeeded()
                list.layoutIfNeeded()
            }) {
                controller.pinMoveLandingMotionsForTest.count == motionsBefore + 1
                    && controller.listedForTest.contains { $0.id == targetID && $0.isPinned }
                    && controller.refreshingForTest
            }
            try await sampler.waitForFrames(24, seconds: 5) {
                guard let cell = controller.cellForTest(targetID), !cell.isHidden else { return false }
                let opacity = cell.layer.presentation()?.opacity ?? cell.layer.opacity
                return opacity >= 0.99
            }
            #expect(controller.pinMoveLandingMotionsForTest.last == "spring", "local move landed with spring")
            let movedTile = try #require(controller.cellForTest(targetID) as? ChatGalleryTileCell)
            #expect(movedTile.pinPlateVisibleForTest, "pin plate visible after local move")

            model.holdsGalleryRereadsForTest = false
            try await until(controller, "refused pin write moves tile back to model state", each: {
                controller.view.layoutIfNeeded()
                list.layoutIfNeeded()
            }) {
                !controller.readingForTest
                    && !controller.refreshingForTest
                    && controller.pinMoveLandingMotionsForTest.count == motionsBefore + 2
                    && controller.notesDeliveredForTest == controller.notesEnqueuedForTest
                    && controller.listedForTest.contains { $0.id == targetID && !$0.isPinned }
            }
            try await sampler.waitForFrames(24, seconds: 5) {
                guard let cell = controller.cellForTest(targetID), !cell.isHidden else { return false }
                let opacity = cell.layer.presentation()?.opacity ?? cell.layer.opacity
                return opacity >= 0.99
            }
            sampler.stop()

            let recordedMotions = Array(controller.pinMoveLandingMotionsForTest.dropFirst(motionsBefore))
            #expect(recordedMotions == ["spring", "spring"], "local move and revert move both used spring motion")
            #expect(controller.listedForTest.contains { $0.id == targetID && !$0.isPinned }, "item ends unpinned as model has it")
            let targetIntID = try #require(controller.galleryIDs.existingID(for: targetID))
            #expect(!controller.itemIdentifiersForTest(in: .pinned(.media)).contains(.gallery(targetIntID)), "item left .pinned section")
            let settledTile = try #require(controller.cellForTest(targetID) as? ChatGalleryTileCell)
            #expect(!settledTile.pinPlateVisibleForTest, "pin plate is hidden again")
            #expect(!settledTile.isHidden && settledTile.alpha >= 0.99, "reverted tile is visible at full ink")
            #expect(sampler.longestBlankRun <= 1, "reverted tile blank run \(sampler.longestBlankRun) exceeds 1 frame")
            let landed = Array(controller.listAppliesForTest.dropFirst(appliesBefore))
            let allBySection = !landed.isEmpty && landed.allSatisfy(\.bySection)
            #expect(allBySection, "local move and revert move both applied via section steps")
            #expect(controller.wholeListPassesForTest == passesBefore, "zero whole-list passes")
            #expect(controller.listsReleasedOnMainForTest == 0, "zero main-thread list releases")
        }
    }

    /// A fast double tap (pin then unpin of the same photo before the first local plan returns)
    /// discards the first plan off main via `releaseLater`, lands exactly once at the final
    /// unpinned state with no stale move, and keeps the tile from blanking.
    @MainActor @Test func aFastDoubleTapLandsOnceAtTheFinalState() async throws {
        try await withLargeMediaGalleryForPinTest { model, _, controller, target in
            defer {
                controller.holdsPinMovePlanForTest = false
                model.holdsGalleryRereadsForTest = false
            }
            let list = controller.collectionView!
            let targetID = target.id
            let passesBefore = controller.wholeListPassesForTest
            let appliesBefore = controller.listAppliesForTest.count
            let motionsBefore = controller.pinMoveLandingMotionsForTest.count
            let movesBefore = controller.pinMovesAppliedForTest
            let discardedBefore = controller.pinMovesDiscardedForTest
            let heldBefore = controller.pinMovePlanHeldForTest

            let sampler = PinMoveFrameSampler(controller: controller, targetID: targetID)
            sampler.start()
            defer { sampler.stop() }

            controller.holdsPinMovePlanForTest = true
            model.holdsGalleryRereadsForTest = true

            controller.pinForTest(targetID, true)
            try await until(controller, "first local pin plan pauses at hold") {
                controller.pinMovePlanHeldForTest > heldBefore
            }

            let heldAfterFirst = controller.pinMovePlanHeldForTest
            controller.pinForTest(targetID, false)
            try await until(controller, "second local unpin plan pauses at hold") {
                controller.pinMovePlanHeldForTest > heldAfterFirst
            }
            try await until(controller, "controller observes second tap revision before release") {
                !controller.changeUnreadForTest
            }

            controller.holdsPinMovePlanForTest = false
            model.holdsGalleryRereadsForTest = false

            try await until(controller, "fast double tap settles at unpinned state", each: {
                controller.view.layoutIfNeeded()
                list.layoutIfNeeded()
            }) {
                !controller.readingForTest
                    && !controller.refreshingForTest
                    && controller.pinMovesAppliedForTest > movesBefore
                    && controller.pinMovesDiscardedForTest > discardedBefore
                    && controller.notesDeliveredForTest == controller.notesEnqueuedForTest
                    && controller.listedForTest.contains { $0.id == targetID && !$0.isPinned }
            }
            try await sampler.waitForFrames(24, seconds: 5) {
                guard let cell = controller.cellForTest(targetID), !cell.isHidden else { return false }
                let opacity = cell.layer.presentation()?.opacity ?? cell.layer.opacity
                return opacity >= 0.99
            }
            sampler.stop()

            #expect(controller.pinMoveLandingMotionsForTest.count == motionsBefore + 1, "exactly one pin-move landing")
            #expect(controller.pinMovesAppliedForTest == movesBefore + 1, "exactly one pin move applied")
            #expect(controller.pinMovesDiscardedForTest == discardedBefore + 1, "first local plan was discarded")
            #expect(controller.listedForTest.contains { $0.id == targetID && !$0.isPinned }, "final state is unpinned")
            let targetIntID = try #require(controller.galleryIDs.existingID(for: targetID))
            #expect(!controller.itemIdentifiersForTest(in: .pinned(.media)).contains(.gallery(targetIntID)), "no stale move into .pinned")
            let settledTile = try #require(controller.cellForTest(targetID) as? ChatGalleryTileCell)
            #expect(!settledTile.pinPlateVisibleForTest, "pin plate is hidden at final state")
            #expect(!settledTile.isHidden && settledTile.alpha >= 0.99, "tile is visible at full ink")
            #expect(sampler.longestBlankRun <= 1, "tile blank run \(sampler.longestBlankRun) exceeds 1 frame")
            let landed = Array(controller.listAppliesForTest.dropFirst(appliesBefore))
            let allBySection = !landed.isEmpty && landed.allSatisfy(\.bySection)
            #expect(allBySection, "applied via section steps")
            #expect(controller.wholeListPassesForTest == passesBefore, "zero whole-list passes")
            #expect(controller.listsReleasedOnMainForTest == 0, "first plan released off main via releaseLater")
        }
    }

    /// Two racing off-main landings where the older plan finishes after the newer one apply only
    /// the newer list once: the 2-section landing calls `dataSource.apply` once (not once per
    /// section step), and the older snapshot is dropped and released off main without overwriting
    /// the newer list.
    @MainActor @Test func twoRacingLandingsApplyOnlyTheNewerListOnce() async throws {
        let model = MessagesFixtureModel(.media)
        let chat = MessagesFixtureModel.MediaConversation.photos
        await model.picturesWritten()
        model.setHidesMedia(false, for: chat)
        let sampleFile = try #require(model.messages(in: chat).lazy.flatMap(\.media).compactMap(\.file).first)
        let november = ChatGalleryRules.Month(year: 2026, month: 11)
        let baseDate = try #require(Calendar.current.date(from: DateComponents(year: 2026, month: 11, day: 15, hour: 12)))

        var messages = [ChatMessage]()
        for index in 0..<6 {
            let id = UUID()
            var message = ChatMessage(
                id: id, sender: model.me, isOwn: true, text: "",
                date: baseDate.addingTimeInterval(Double(index) * 60), canUnsend: true
            )
            message.media = [ChatMedia(
                id: "\(id.uuidString)/0", index: 0, kind: .photo, aspect: 1, file: sampleFile, state: .ready
            )]
            messages.append(message)
        }
        model.replaceHistory(messages, in: chat)

        let host = StubHost()
        host.hidesMedia = false
        try await withOpenInfo(model, chat, host: host, now: { baseDate }) { controller, _ in
            defer { controller.releaseHeldOffMainPlansForTest() }
            try await until(controller, "initial gallery settles", each: {
                controller.view.layoutIfNeeded()
                controller.collectionView.layoutIfNeeded()
            }) {
                !controller.readingForTest
                    && !controller.refreshingForTest
                    && controller.pageReadsForTest == 0
                    && controller.notesDeliveredForTest == controller.notesEnqueuedForTest
                    && controller.listedForTest.count == 6
            }
            await nextMainTurn()

            let sorted = controller.listedForTest.sorted { $0.date > $1.date }
            try #require(sorted.count == 6)
            let olderPin = sorted[0]
            let newerPin = sorted[1]

            let snapshotAppliesBefore = controller.snapshotAppliesForTest
            let listAppliesBefore = controller.listAppliesCountForTest
            let passesBefore = controller.wholeListPassesForTest
            let heldBefore = controller.offMainPlanHeldForTest
            let droppedBefore = controller.offMainPlansDroppedForTest
            let appliesBefore = controller.listAppliesForTest.count

            // Hold only the first landing's handoff so the second landing races ahead and applies
            // first, then let the older plan finish after the newer one.
            controller.holdsNextOffMainPlanForTest = true
            model.setGalleryPinned(true, item: olderPin, in: chat)
            try await until(controller, "older landing plan pauses before handoff") {
                !controller.refreshingForTest && controller.offMainPlanHeldForTest == heldBefore + 1
            }
            #expect(controller.snapshotAppliesForTest == snapshotAppliesBefore, "older plan has not applied while held")
            #expect(controller.listAppliesCountForTest == listAppliesBefore, "older list has not applied while held")

            model.setGalleryPinned(true, item: newerPin, in: chat)
            try await until(controller, "newer landing applies before older plan finishes", each: {
                controller.view.layoutIfNeeded()
                controller.collectionView.layoutIfNeeded()
            }) {
                !controller.readingForTest
                    && !controller.refreshingForTest
                    && controller.notesDeliveredForTest == controller.notesEnqueuedForTest
                    && controller.listedForTest.contains { $0.id == olderPin.id && $0.isPinned }
                    && controller.listedForTest.contains { $0.id == newerPin.id && $0.isPinned }
            }
            #expect(controller.lastPlanStepSectionsForTest == 2, "newer landing touched two sections (month and pinned)")
            #expect(controller.snapshotAppliesForTest - snapshotAppliesBefore == 1, "2-section landing applied in one snapshot apply")

            controller.releaseHeldOffMainPlansForTest()
            try await until(controller, "older plan finishes after newer and is dropped") {
                controller.offMainPlansDroppedForTest == droppedBefore + 1
            }
            await nextMainTurn()
            controller.view.layoutIfNeeded()
            controller.collectionView.layoutIfNeeded()

            let olderIntID = try #require(controller.galleryIDs.existingID(for: olderPin.id))
            let newerIntID = try #require(controller.galleryIDs.existingID(for: newerPin.id))
            let expectedPinned = await model.galleryPinned(.media, in: chat, includeHidden: true)
            let expectedPage = await model.galleryPage(.media, in: chat, after: nil, includeHidden: true)
            var expectedByID = [String: ChatGalleryItem]()
            for item in expectedPinned { expectedByID[item.id] = item }
            for item in expectedPage.items where expectedByID[item.id] == nil { expectedByID[item.id] = item }
            let listedByID = Dictionary(uniqueKeysWithValues: controller.listedForTest.map { ($0.id, $0) })
            #expect(listedByID == expectedByID, "shown list equals the newer model list")

            let pinnedItems = controller.itemIdentifiersForTest(in: .pinned(.media))
            #expect(pinnedItems.contains(.gallery(olderIntID)) && pinnedItems.contains(.gallery(newerIntID)), "both pinned items stay in .pinned")
            let monthItems = controller.itemIdentifiersForTest(in: .month(.media, november))
            #expect(!monthItems.contains(.gallery(olderIntID)) && !monthItems.contains(.gallery(newerIntID)), "both pinned items left the month section")
            #expect(monthItems.count == 4, "remaining four photos stay in the month section")

            #expect(controller.snapshotAppliesForTest - snapshotAppliesBefore == 1, "racing landing pair ran exactly one dataSource.apply")
            #expect(controller.listAppliesCountForTest - listAppliesBefore == 1, "older snapshot was never applied")
            #expect(controller.offMainPlansDroppedForTest == droppedBefore + 1, "older plan was dropped")
            let landed = Array(controller.listAppliesForTest.dropFirst(appliesBefore))
            let allBySection = landed.count == 1 && landed.allSatisfy(\.bySection)
            #expect(allBySection, "newer landing applied through the single incremental off-main snapshot path")
            #expect(controller.wholeListPassesForTest == passesBefore, "zero whole-list passes on main")
            #expect(controller.listsReleasedOnMainForTest == 0, "dropped older plan and replaced snapshot released off main")
        }
    }

    /// Downloading a remote Trail Crew video assigns the fixture video URL, not a photo JPEG.
    @MainActor @Test func downloadingRemoteCrewVideoUsesVideoFile() async throws {
        let model = MessagesFixtureModel(.gallery)
        let crew = MessagesFixtureModel.GalleryConversation.crew
        let host = StubHost()
        host.hidesMedia = false
        try await withOpenInfo(model, crew, host: host) { controller, _ in
            let videoURL = try #require(model.galleryVideoFile, "fixture video URL should be populated")
            let remoteCandidate = controller.listedForTest.last {
                $0.media?.kind == .video && $0.media?.state == .remote
            }
            let remoteVideo = try #require(remoteCandidate, "first page should contain a remote video below the fold")
            model.loadGalleryItem(remoteVideo, in: crew)
            try await until(controller, "remote crew video finishes downloading") {
                controller.listedForTest.first(where: { $0.id == remoteVideo.id })?.media?.state == .ready
            }
            let downloaded = try #require(await model.galleryItem(remoteVideo.id, in: crew))
            let file = try #require(downloaded.media?.file, "downloaded video should have a file URL")
            #expect(file == videoURL)
            #expect(!model.galleryPhotoFiles.contains(file))
        }
    }

    /// When a read-again landing becomes ready while a gate-held action's item read is still in
    /// flight, the landing yields until the held action finishes (`finish` runs) before applying
    /// on main.
    @MainActor @Test func aHeldActionFinishesBeforeALandingThatIsReady() async throws {
        let model = MessagesFixtureModel(.gallery)
        let chat = MessagesFixtureModel.GalleryConversation.crew
        await model.picturesWritten()
        let host = StubHost()
        host.hidesMedia = false
        try await withOpenInfo(model, chat, host: host) { controller, _ in
            defer {
                controller.onLandingWaitForHoldForTest = nil
                model.itemReadHeld = nil
                model.holdsGalleryRereadsForTest = false
                model.releaseHeldGalleryItemReadsForTest()
                if controller.presentedViewController != nil {
                    controller.dismiss(animated: false)
                }
            }
            try await until(controller, "initial gallery settles", each: {
                controller.view.layoutIfNeeded()
                controller.collectionView.layoutIfNeeded()
            }) {
                !controller.readingForTest
                    && !controller.refreshingForTest
                    && controller.pageReadsForTest == 0
                    && !controller.listedForTest.contains { $0.media?.state == .loading }
                    && controller.notesDeliveredForTest == controller.notesEnqueuedForTest
            }
            await nextMainTurn()

            let readyPhotos = controller.listedForTest.filter {
                !$0.isPinned && $0.media?.state == .ready && $0.media?.file != nil
            }
            let pinTarget = try #require(readyPhotos.first)
            let tapCandidate = readyPhotos.dropFirst().first { $0.message != pinTarget.message }
            let tapTarget = try #require(tapCandidate)

            model.holdsGalleryRereadsForTest = true
            model.setGalleryPinned(true, item: pinTarget, in: chat)
            try await until(controller, "read again starts and holds") {
                controller.refreshingForTest && !controller.changeUnreadForTest
            }

            let waitsBefore = controller.landingsWaitedForHoldForTest
            let boundsBefore = controller.landingWaitBoundHitForTest
            let appliesBefore = controller.listAppliesCountForTest
            let traceBefore = controller.gateTraceForTest.count
            let eventsBefore = controller.holdLandingEventsForTest.count

            model.holdsGalleryItemReadsForTest = true
            try await bounded("held tap's item read pauses in galleryItem") { done in
                model.itemReadHeld = done
                controller.tapForTest(tapTarget.id)
            }
            model.itemReadHeld = nil
            #expect(controller.heldForTest == 1, "tap is held at the gate while reread is in flight")

            controller.onLandingWaitForHoldForTest = {
                model.releaseHeldGalleryItemReadsForTest()
            }
            model.holdsGalleryRereadsForTest = false
            try await until(controller, "landing waits or applies") {
                controller.heldForTest == 0 || controller.listAppliesCountForTest > appliesBefore
            }
            model.releaseHeldGalleryItemReadsForTest()

            try await until(controller, "held action and landing both settle", each: {
                controller.view.layoutIfNeeded()
                controller.collectionView.layoutIfNeeded()
            }) {
                controller.listAppliesCountForTest > appliesBefore
                    && controller.heldForTest == 0
                    && !controller.readingForTest
                    && !controller.refreshingForTest
                    && controller.listedForTest.contains { $0.id == pinTarget.id && $0.isPinned }
            }

            let events = Array(controller.holdLandingEventsForTest.dropFirst(eventsBefore))
            let heldIndex = try #require(events.firstIndex(of: "heldFinish"), "recorded heldFinish event in \(events)")
            let landingIndex = try #require(events.firstIndex(of: "landingApply"), "recorded landingApply event in \(events)")
            #expect(heldIndex < landingIndex, "held action finished before landing applied (events: \(events))")
            #expect(controller.landingsWaitedForHoldForTest == waitsBefore + 1, "landing waited for the held action")
            #expect(controller.landingWaitBoundHitForTest == boundsBefore, "one-frame bound did not fire")
            #expect(controller.gateTraceForTest.dropFirst(traceBefore).contains { $0.id == tapTarget.id && $0.ran }, "held tap ran")
        }
    }

    /// When a gate-held action's item read stays stuck, a ready landing waits at most one display
    /// frame before applying (`landingWaitBoundHitForTest` rises by 1), and the stuck held action
    /// still finishes once its item read is later released.
    @MainActor @Test func aStuckHeldReadLetsTheLandingLandAfterOneFrame() async throws {
        let model = MessagesFixtureModel(.gallery)
        let chat = MessagesFixtureModel.GalleryConversation.crew
        await model.picturesWritten()
        let host = StubHost()
        host.hidesMedia = false
        try await withOpenInfo(model, chat, host: host) { controller, _ in
            defer {
                controller.onLandingWaitForHoldForTest = nil
                model.itemReadHeld = nil
                model.holdsGalleryRereadsForTest = false
                model.releaseHeldGalleryItemReadsForTest()
                if controller.presentedViewController != nil {
                    controller.dismiss(animated: false)
                }
            }
            try await until(controller, "initial gallery settles", each: {
                controller.view.layoutIfNeeded()
                controller.collectionView.layoutIfNeeded()
            }) {
                !controller.readingForTest
                    && !controller.refreshingForTest
                    && controller.pageReadsForTest == 0
                    && !controller.listedForTest.contains { $0.media?.state == .loading }
                    && controller.notesDeliveredForTest == controller.notesEnqueuedForTest
            }
            await nextMainTurn()

            let readyPhotos = controller.listedForTest.filter {
                !$0.isPinned && $0.media?.state == .ready && $0.media?.file != nil
            }
            let pinTarget = try #require(readyPhotos.first)
            let tapCandidate = readyPhotos.dropFirst().first { $0.message != pinTarget.message }
            let tapTarget = try #require(tapCandidate)

            model.holdsGalleryRereadsForTest = true
            model.setGalleryPinned(true, item: pinTarget, in: chat)
            try await until(controller, "read again starts and holds") {
                controller.refreshingForTest && !controller.changeUnreadForTest
            }

            let waitsBefore = controller.landingsWaitedForHoldForTest
            let boundsBefore = controller.landingWaitBoundHitForTest
            let appliesBefore = controller.listAppliesCountForTest
            let traceBefore = controller.gateTraceForTest.count

            model.holdsGalleryItemReadsForTest = true
            try await bounded("held tap's item read pauses in galleryItem") { done in
                model.itemReadHeld = done
                controller.tapForTest(tapTarget.id)
            }
            model.itemReadHeld = nil
            #expect(controller.heldForTest == 1, "tap is held at the gate")

            let sampler = PinMoveFrameSampler(controller: controller, targetID: tapTarget.id)
            sampler.start()
            defer { sampler.stop() }
            var frameAtWaitStart: Int?
            controller.onLandingWaitForHoldForTest = {
                frameAtWaitStart = sampler.framesSampled
            }

            model.holdsGalleryRereadsForTest = false
            try await until(controller, "landing applies after one-frame bound while item read stays stuck", each: {
                controller.view.layoutIfNeeded()
                controller.collectionView.layoutIfNeeded()
            }) {
                controller.listAppliesCountForTest > appliesBefore
                    && !controller.refreshingForTest
                    && controller.listedForTest.contains { $0.id == pinTarget.id && $0.isPinned }
            }
            let frameAtApply = sampler.framesSampled
            sampler.stop()

            #expect(controller.landingsWaitedForHoldForTest == waitsBefore + 1, "landing waited for the held action")
            #expect(controller.landingWaitBoundHitForTest == boundsBefore + 1, "one-frame bound fired")
            let startFrame = try #require(frameAtWaitStart, "landing entered hold wait before applying")
            let framesElapsed = frameAtApply - startFrame
            #expect(framesElapsed <= 2, "landing applied in \(framesElapsed) display frames (expected <= 2)")
            #expect(controller.heldForTest == 1, "stuck item read is still held when landing applies")

            model.releaseHeldGalleryItemReadsForTest()
            try await until(controller, "stuck held action finishes after item read is released") {
                controller.heldForTest == 0
                    && controller.gateTraceForTest.count > traceBefore
            }
            #expect(controller.gateTraceForTest.dropFirst(traceBefore).contains { $0.id == tapTarget.id && $0.ran }, "held action finished")
        }
    }

    #endif
}

#if os(iOS)
@MainActor
private final class PinMoveFrameSampler: NSObject {
    private var displayLink: CADisplayLink?
    private weak var controller: ChatInfoViewController?
    private let targetID: String
    private(set) var framesSampled = 0
    private(set) var currentBlankRun = 0
    private(set) var longestBlankRun = 0
    var samplingHold = false
    private(set) var holdFramesSampled = 0
    private(set) var holdMinimumOpacity: Float?
    private struct FrameWait {
        let token: UInt64
        let targetFrames: Int
        let condition: @MainActor () -> Bool
        let continuation: CheckedContinuation<Void, any Error>
    }
    private var holdTargetFrames = 0
    private var holdCompletion: (@Sendable () -> Void)?
    private var nextWaitToken: UInt64 = 0
    private var frameWait: FrameWait?

    init(controller: ChatInfoViewController, targetID: String) {
        self.controller = controller
        self.targetID = targetID
        super.init()
    }

    func start() {
        guard displayLink == nil else { return }
        let link = CADisplayLink(target: self, selector: #selector(tick))
        link.add(to: .main, forMode: .common)
        displayLink = link
    }

    func stop() {
        displayLink?.invalidate()
        displayLink = nil
        samplingHold = false
        holdCompletion = nil
        if let wait = frameWait {
            frameWait = nil
            wait.continuation.resume(throwing: CancellationError())
        }
    }

    func sampleHoldFrames(count: Int, completion: @escaping @Sendable () -> Void) {
        samplingHold = true
        holdTargetFrames = count
        holdCompletion = completion
        if holdFramesSampled >= count {
            holdCompletion = nil
            completion()
        }
    }

    func waitForFrames(
        _ count: Int,
        seconds: Double,
        until condition: @escaping @MainActor () -> Bool
    ) async throws {
        let targetFrames = framesSampled + count
        if framesSampled >= targetFrames && condition() { return }
        nextWaitToken &+= 1
        let token = nextWaitToken
        let what = "waiting for \(count) frames"
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            frameWait = FrameWait(
                token: token,
                targetFrames: targetFrames,
                condition: condition,
                continuation: continuation
            )
            DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { [weak self] in
                MainActor.assumeIsolated {
                    self?.timeoutFrameWait(token: token, what: what)
                }
            }
        }
    }

    private func timeoutFrameWait(token: UInt64, what: String) {
        guard let wait = frameWait, wait.token == token else { return }
        frameWait = nil
        Issue.record("timed out: \(what)")
        wait.continuation.resume(throwing: ChatGalleryTestSupportTypes.TimedOut(what: what))
    }

    @objc private func tick() {
        framesSampled += 1
        let opacity: Float?
        if let controller, let cell = controller.cellForTest(targetID), !cell.isHidden {
            opacity = cell.layer.presentation()?.opacity ?? cell.layer.opacity
        } else {
            opacity = nil
        }
        let blank = opacity.map { $0 < 0.01 } ?? true
        if blank {
            currentBlankRun += 1
            if currentBlankRun > longestBlankRun {
                longestBlankRun = currentBlankRun
            }
        } else {
            currentBlankRun = 0
        }
        if samplingHold {
            holdFramesSampled += 1
            let sampledOpacity = opacity ?? 0
            holdMinimumOpacity = holdMinimumOpacity.map { min($0, sampledOpacity) } ?? sampledOpacity
            if holdFramesSampled >= holdTargetFrames, let done = holdCompletion {
                holdCompletion = nil
                done()
            }
        }
        if let wait = frameWait, framesSampled >= wait.targetFrames, wait.condition() {
            frameWait = nil
            wait.continuation.resume()
        }
    }
}
#endif
