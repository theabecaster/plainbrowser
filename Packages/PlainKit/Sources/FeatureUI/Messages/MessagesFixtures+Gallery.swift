import BrowserCore
import CryptoKit
import Foundation
import MessagesCore

// The made-up world's galleries (chat-gallery lane): every chat's own photos, videos, addresses
// and files read from its history, newest first, a page at a time; and, in the `gallery`
// scenario, Trail Crew's 3,000 items, which live in the gallery only (its chat shows a few
// messages), so a capture or the scroll test opens a long gallery without a long chat.
extension MessagesFixtureModel {
    nonisolated public enum GalleryConversation {
        /// Trail Crew: six people, 3,000 items.
        public static let crew = MessagesFixtureModel.id(301)
        /// Many Months: 400 photos, one per calendar month across 400 months.
        public static let manyMonths = MessagesFixtureModel.id(302)
        /// Big Month: 2,400 photos all in one calendar month.
        public static let bigMonth = MessagesFixtureModel.id(303)
    }

    /// Items per made-up page.
    nonisolated static let galleryPageSize = 120

    public func galleryPage(_ tab: ChatGalleryTab, in conversation: UUID, after cursor: ChatGalleryCursor?, includeHidden: Bool) async -> ChatGalleryPage {
        if holdsGalleryReads { await withCheckedContinuation { heldGalleryReads.append($0) } }
        #if DEBUG
        if holdsGalleryRereadsForTest { await withCheckedContinuation { heldGalleryRereadsForTest.append($0) } }
        #endif
        galleryReads += 1
        return await Self.galleryPageOffMain(
            tab, history: history[conversation] ?? [], only: galleryOnly[conversation] ?? [], pins: galleryPins[conversation] ?? [],
            after: cursor, includeHidden: includeHidden
        )
    }

    public func galleryPinned(_ tab: ChatGalleryTab, in conversation: UUID, includeHidden: Bool) async -> [ChatGalleryItem] {
        if holdsGalleryReads { await withCheckedContinuation { heldGalleryReads.append($0) } }
        #if DEBUG
        if holdsGalleryRereadsForTest { await withCheckedContinuation { heldGalleryRereadsForTest.append($0) } }
        #endif
        galleryReads += 1
        let pins = galleryPins[conversation] ?? []
        return await Self.galleryPinnedOffMain(
            tab, history: history[conversation] ?? [], only: galleryOnly[conversation] ?? [], pins: pins, includeHidden: includeHidden
        )
    }

    public func galleryItem(_ id: String, in conversation: UUID) async -> ChatGalleryItem? {
        galleryItemReads += 1
        // Read as the store reads it, at one moment: the item, then (a test's hold) the answer
        // comes later, so a change made while it waits is not in it (review code-14).
        let item = itemNow(id, in: conversation)
        if holdsGalleryReads {
            await withCheckedContinuation {
                heldGalleryReads.append($0)
                itemReadHeld?()
            }
        }
        #if DEBUG
        if holdsGalleryItemReadsForTest {
            await withCheckedContinuation {
                heldGalleryItemReadsForTest.append($0)
                itemReadHeld?()
            }
        }
        #endif
        return item
    }

    /// One item by its key, found by place as the store finds a message by its key: the cost
    /// does not grow with the gallery or the chat (review code-13, code-14).
    private func itemNow(_ id: String, in conversation: UUID) -> ChatGalleryItem? {
        let pinned = (galleryPins[conversation] ?? []).contains(id)
        // Trail Crew's own (its 3,000).
        if let own = galleryOnly[conversation], let at = galleryOnlyPlaces[conversation]?[id], own.indices.contains(at) {
            var item = own[at]
            item.isPinned = pinned
            return item
        }
        // A history's item: its message, then that message's items alone.
        guard let messageID = UUID(uuidString: String(id.prefix { $0 != "/" })), let message = historyMessage(messageID, in: conversation) else {
            return nil
        }
        for tab in ChatGalleryTab.allCases {
            if let item = Self.galleryItems(tab, of: [message], pins: pinned ? [id] : Set()).first(where: { $0.id == id }) { return item }
        }
        return nil
    }

    /// A message of a chat's history by its place. The places are worked out again only when
    /// messages come or go (the history's length), as a store keeps its index on write; an edit,
    /// a pin or a download changes no place, and a read, found or not, costs the same whatever
    /// the chat holds (review code-15, code-16).
    func historyMessage(_ id: UUID, in conversation: UUID) -> ChatMessage? {
        guard let messages = history[conversation] else { return nil }
        if historyPlaces[conversation]?.count != messages.count {
            historyPlaces[conversation] = (messages.count, Dictionary(messages.enumerated().map { ($0.element.id, $0.offset) }, uniquingKeysWith: { _, last in last }))
        }
        guard let at = historyPlaces[conversation]?.places[id] else { return nil }
        if messages.indices.contains(at), messages[at].id == id { return messages[at] }
        // Moved by a write that kept the length (a sort): the places once more.
        historyPlaces[conversation] = nil
        return historyMessage(id, in: conversation)
    }

    public func setGalleryPinned(_ pinned: Bool, item: ChatGalleryItem, in conversation: UUID) {
        #if DEBUG
        if refusesGalleryPinWritesForTest {
            galleryRevisions[conversation, default: 0] += 1
            return
        }
        #endif
        var pins = galleryPins[conversation] ?? []
        pins.removeAll { $0 == item.id }
        if pinned { pins.append(item.id) }
        galleryPins[conversation] = pins
        galleryRevisions[conversation, default: 0] += 1
        keepPins()
    }

    /// `-PlainMessagesKeepPins`: the made-up pins outlive a relaunch, kept in the app's defaults
    /// (`TestIsolation.defaults`: with `-PlainTestStore` they survive one), so a UI test sees a
    /// pin after a relaunch, as the real store keeps it.
    nonisolated static var keepsPins: Bool { ProcessInfo.processInfo.arguments.contains("-PlainMessagesKeepPins") }
    nonisolated static let keptPinsKey = "PlainMessagesKeptPins"

    private func keepPins() {
        guard Self.keepsPins else { return }
        let stored = Dictionary(uniqueKeysWithValues: galleryPins.map { ($0.key.uuidString, $0.value) })
        TestIsolation.defaults.set(stored, forKey: Self.keptPinsKey)
    }

    /// The pins kept by an earlier launch under `keptPinsKey`, over the made-up world's.
    private func restoreKeptPins() {
        guard Self.keepsPins, let stored = TestIsolation.defaults.dictionary(forKey: Self.keptPinsKey) as? [String: [String]] else { return }
        for (conversation, pins) in stored {
            guard let id = UUID(uuidString: conversation) else { continue }
            galleryPins[id] = pins
        }
    }

    public func galleryRevision(of conversation: UUID) -> Int {
        // A message more or fewer (a send, an Undo Send) reads again too.
        (galleryRevisions[conversation] ?? 0) &+ (history[conversation]?.count ?? 0) &* 1_000_003
    }

    /// Maximum number of removal entries retained per conversation in `galleryRemovals`.
    nonisolated static let galleryRemovalLogLimit = 256

    func recordGalleryRemoval(messages: [UUID] = [], items: [String] = [], in conversation: UUID) {
        guard !messages.isEmpty || !items.isEmpty else { return }
        let seq = (galleryRemovalSeq[conversation] ?? 0) + 1
        galleryRemovalSeq[conversation] = seq
        var log = galleryRemovals[conversation] ?? []
        log.append((seq: seq, messages: messages, items: items))
        if log.count > Self.galleryRemovalLogLimit {
            log.removeFirst(log.count - Self.galleryRemovalLogLimit)
        }
        galleryRemovals[conversation] = log
    }

    public func galleryRemoved(in conversation: UUID, since cursor: Int?) -> ChatGalleryRemoved {
        let current = galleryRemovalSeq[conversation] ?? 0
        guard let cursor, cursor < current else {
            return ChatGalleryRemoved(cursor: current)
        }
        guard let log = galleryRemovals[conversation], let oldest = log.first?.seq else {
            return ChatGalleryRemoved(cursor: current, overflowed: true)
        }
        let overflowed = oldest > cursor + 1
        var messages = Set<UUID>()
        var items = Set<String>()
        for entry in log.reversed() {
            guard entry.seq > cursor else { break }
            messages.formUnion(entry.messages)
            items.formUnion(entry.items)
        }
        return ChatGalleryRemoved(cursor: current, messages: messages, items: items, overflowed: overflowed)
    }

    public func loadGalleryItem(_ item: ChatGalleryItem, in conversation: UUID) {
        #if DEBUG
        galleryItemLoadsForTest.append(item.id)
        #endif
        if history[conversation]?.contains(where: { $0.id == item.message }) == true {
            load(item.message, item: item.index, in: conversation)
            return
        }
        // Trail Crew's own: on its way (its ring, as a download shows), then here after a moment.
        guard let at = galleryOnlyPlaces[conversation]?[item.id], var own = galleryOnly[conversation], own.indices.contains(at) else { return }
        let id = item.id
        if case .media(var media) = own[at].content, media.state == .remote {
            media.state = .loading
            own[at].content = .media(media)
            galleryOnly[conversation] = own
            transfers[item.message] = 0.3
            galleryRevisions[conversation, default: 0] += 1
        }
        Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(800))
            guard let self, var items = self.galleryOnly[conversation], let at = self.galleryOnlyPlaces[conversation]?[id], items.indices.contains(at) else { return }
            self.transfers[items[at].message] = nil
            switch items[at].content {
            case .media(var media):
                media.state = .ready
                media.file = media.kind == .video
                    ? self.galleryVideoFile
                    : (self.galleryPhotoFiles.isEmpty ? nil : self.galleryPhotoFiles[at % self.galleryPhotoFiles.count])
                items[at].content = .media(media)
            case .file(var file):
                file.state = .ready
                let name = file.name
                file.file = await Task.detached { FixtureMedia.document(named: name) }.value
                items[at].content = .file(file)
            case .link:
                break
            }
            self.galleryOnly[conversation] = items
            self.galleryRevisions[conversation, default: 0] += 1
        }
    }

    /// Tests: a listed file is this one instead (a video that came as a file).
    func setGalleryFileForTest(_ id: String, _ file: ChatFile, in conversation: UUID) {
        guard let at = galleryOnlyPlaces[conversation]?[id] else { return }
        galleryOnly[conversation]?[at].content = .file(file)
        galleryRevisions[conversation, default: 0] += 1
    }

    /// One page of a chat's items for a tab, newest first, sliced off the main thread from the
    /// chat's values as they are now, as the store reads and maps each page off it: the main
    /// thread receives only this page (at most `galleryPageSize`) and its next cursor, so the
    /// full gallery (Trail Crew's 3,000) is built and freed off main and the gate and landing
    /// timings measure Info, not the made-up store.
    @concurrent
    nonisolated static func galleryPageOffMain(
        _ tab: ChatGalleryTab, history: [ChatMessage], only: [ChatGalleryItem], pins: [String],
        after cursor: ChatGalleryCursor?, includeHidden: Bool
    ) async -> ChatGalleryPage {
        let all = galleryItems(tab, history: history, only: only, pins: Set(pins)).filter { includeHidden || !$0.isHidden }
        let start = Int(cursor?.row ?? 0)
        guard start < all.count else { return ChatGalleryPage(items: [], next: nil) }
        let end = min(all.count, start + galleryPageSize)
        return ChatGalleryPage(
            items: Array(all[start..<end]),
            next: end < all.count ? ChatGalleryCursor(sortKey: 0, row: Int64(end), position: 0) : nil
        )
    }

    /// The pinned items of a tab, last pinned first, off the main thread too.
    @concurrent
    nonisolated static func galleryPinnedOffMain(
        _ tab: ChatGalleryTab, history: [ChatMessage], only: [ChatGalleryItem], pins: [String], includeHidden: Bool
    ) async -> [ChatGalleryItem] {
        let all = galleryItems(tab, history: history, only: only, pins: Set(pins))
        let byID = Dictionary(all.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return pins.reversed().compactMap { byID[$0] }.filter { includeHidden || !$0.isHidden }
    }

    /// An address's item name, as the store names it (MessagesEngine.galleryKey): its message and
    /// a digest of the address, so an edit that swaps one address for another makes a new item
    /// (its pin and anything open for the old one do not pass to it; review code-13).
    nonisolated static func linkKey(_ message: String, _ url: URL) -> String {
        message + "/l" + SHA256.hash(data: Data(url.absoluteString.utf8)).prefix(4).map { String(format: "%02x", $0) }.joined()
    }

    /// A chat's items of a tab, newest first: its history's, then (Trail Crew) its own.
    nonisolated static func galleryItems(_ tab: ChatGalleryTab, history: [ChatMessage], only: [ChatGalleryItem], pins: Set<String>) -> [ChatGalleryItem] {
        var items = galleryItems(tab, of: history.reversed(), pins: pins)
        for item in only {
            let fits = switch (tab, item.content) {
            case (.media, .media), (.links, .link), (.files, .file): true
            default: false
            }
            guard fits else { continue }
            var item = item
            item.isPinned = pins.contains(item.id)
            items.append(item)
        }
        return items
    }

    /// The items of a tab in these history messages, in their order.
    nonisolated static func galleryItems(_ tab: ChatGalleryTab, of messages: some Sequence<ChatMessage>, pins: Set<String>) -> [ChatGalleryItem] {
        var items = [ChatGalleryItem]()
        for message in messages where message.kind == .message {
            let base = { (id: String, index: Int, content: ChatGalleryItem.Content) in
                ChatGalleryItem(
                    id: id, message: message.id, index: index, sender: message.sender, isOwn: message.isOwn, date: message.date,
                    content: content,
                    messageCarriesMedia: HiddenMessages.carriesMedia(message),
                    isPinned: pins.contains(id), isHidden: message.isHidden, canUnsend: message.canUnsend
                )
            }
            let messageID = message.id.uuidString.lowercased()
            switch tab {
            case .media:
                items += message.media.map { base("\(messageID)/a\($0.index)", $0.index, .media($0)) }
            case .files:
                if let file = message.file { items.append(base("\(messageID)/a0", 0, .file(file))) }
            case .links:
                var seen = Set<String>()
                if let card = message.card, seen.insert(card.url.absoluteString).inserted {
                    items.append(base(linkKey(messageID, card.url), 0, .link(ChatGalleryLink(
                        url: card.url, title: card.caption ?? card.title, isCard: true, thumb: message.cardThumb, imageFile: message.cardImageFile
                    ))))
                }
                for link in MessageMentions.links(in: message.text) where seen.insert(link.url.absoluteString).inserted {
                    items.append(base(linkKey(messageID, link.url), 0, .link(ChatGalleryLink(url: link.url))))
                }
            }
        }
        return items
    }

    /// Trail Crew: a group of six, a few messages in its chat, and 3,000 items in its gallery over
    /// 18 months: 2,400 photos and videos (every fifth a video, every fiftieth not here yet, one
    /// gone), 400 addresses, 200 files; four pinned.
    func buildGallery() {
        let names: [(String, String)] = [("Ana Ruiz", "ana"), ("Sam Okafor", "sam"), ("Ivy Tran", "ivy"), ("Leo Park", "leo"), ("Noor Haddad", "noor")]
        let people = names.enumerated().map { ChatPerson(id: Self.id(310 + $0.offset), name: $0.element.0, handle: $0.element.1) }
        let crew = GalleryConversation.crew
        let messages = [
            ChatMessage(id: Self.id(3201), sender: people[0], isOwn: false, text: "Saturday: Mount Tam loop, 8am", date: now.addingTimeInterval(-7200)),
            ChatMessage(id: Self.id(3202), sender: me, isOwn: true, text: "I'm in", date: now.addingTimeInterval(-3600), delivery: .read),
            // A post card in the chat itself: its row in Links opens Post View, as its bubble does.
            ChatMessage(id: Self.id(3204), sender: people[3], isOwn: false, text: "", card: Self.cards[1], date: now.addingTimeInterval(-1800)),
            ChatMessage(id: Self.id(3203), sender: people[1], isOwn: false, text: "Bringing the map https://alltrails.com/trail/tam", date: now.addingTimeInterval(-600)),
        ]
        add(crew, title: "Trail Crew", people: people, group: true, admin: true, messages: messages, pinned: true)
        // First in the list: `-PlainMessagesOpen conversation:0` and `info:0` open it.
        if let index = conversations.firstIndex(where: { $0.id == crew }) { conversations.insert(conversations.remove(at: index), at: 0) }
        let sites = ["alltrails.com", "nytimes.com", "open.spotify.com", "robin.dev", "apple.com", "youtube.com", "maps.apple.com", "en.wikipedia.org"]
        let fileNames = ["Lease 2027.pdf", "Budget.numbers", "Tickets.pkpass", "Route.gpx", "Packing list.pdf", "Permit.pdf", "Photos.zip", "Notes.txt"]
        var only = [ChatGalleryItem]()
        let span: TimeInterval = 18 * 30 * 86400
        func when(_ i: Int, of count: Int) -> Date { now.addingTimeInterval(-span * Double(i + 1) / Double(count) - 86400) }
        var thumbs = [String: Data]()
        for i in 0..<2400 {
            let message = Self.id(400_000 + i / 2)
            let video = i % 5 == 4
            let state: ChatMedia.State = i == 37 ? .unavailable : i % 50 == 9 ? .remote : .ready
            let aspect = [1.0, 0.75, 1.5, 0.5625, 1.33][i % 5]
            let media = ChatMedia(
                id: "\(message.uuidString)/\(i % 2)", index: i % 2, kind: video ? .video : .photo, aspect: aspect,
                thumb: { () -> Data? in
                    let key = "\(i % 6)-\(i % 5)"
                    if let data = thumbs[key] { return data }
                    let data = FixturePictures.jpeg(index: i % 6, aspect: aspect, width: 24)
                    thumbs[key] = data
                    return data
                }(), durationSeconds: video ? Double(8 + i % 90) : nil, state: state
            )
            only.append(ChatGalleryItem(
                id: "\(message.uuidString.lowercased())/a\(i % 2)", message: message, index: i % 2, sender: i % 3 == 0 ? me : people[i % 5],
                isOwn: i % 3 == 0, date: when(i / 2, of: 1200), content: .media(media)
            ))
        }
        for i in 0..<400 {
            let site = sites[i % sites.count]
            let url = URL(string: "https://\(site)/\(i)") ?? URL(fileURLWithPath: "/")
            let message = Self.id(500_000 + i)
            // A post card has its small picture, as a card's row does in the app.
            let isCard = i % 3 != 0
            let thumb: Data? = isCard ? {
                let key = "link-\(i % 6)"
                if let data = thumbs[key] { return data }
                let data = FixturePictures.jpeg(index: i % 6, aspect: 1.0, width: 24)
                thumbs[key] = data
                return data
            }() : nil
            only.append(ChatGalleryItem(
                id: Self.linkKey(message.uuidString.lowercased(), url), message: message, sender: people[i % 5], isOwn: false, date: when(i, of: 400),
                content: .link(ChatGalleryLink(url: url, title: isCard ? "Trail notes, part \(i)" : nil, isCard: isCard, thumb: thumb))
            ))
        }
        for i in 0..<200 {
            let message = Self.id(600_000 + i)
            let name = fileNames[i % fileNames.count]
            only.append(ChatGalleryItem(
                id: "\(message.uuidString.lowercased())/a0", message: message, sender: people[i % 5], isOwn: false, date: when(i, of: 200),
                content: .file(ChatFile(name: name, mimeType: "application/pdf", byteSize: Int64(48_000 + i * 9_000), state: i % 25 == 3 ? .remote : .ready))
            ))
        }
        only.sort { $0.date > $1.date }
        galleryOnly[crew] = only
        // Their places, fixed from here (later changes replace items in place).
        galleryOnlyPlaces[crew] = Dictionary(uniqueKeysWithValues: only.enumerated().map { ($0.element.id, $0.offset) })
        let mediaIDs = only.filter { $0.media != nil }.map(\.id)
        let linkIDs = only.filter { $0.link != nil }.map(\.id)
        galleryPins[crew] = [mediaIDs[40], linkIDs[3], mediaIDs[12], mediaIDs[2]]
        restoreKeptPins()
        // The pictures and documents: 24 photos, one video and one file per name on disk, shared
        // by the tiles and rows (each tile still decodes its own copy: its key is its id).
        galleryFilesTask = Task { [weak self] in
            let (files, documents) = await Task.detached(priority: .userInitiated) { () -> ([URL], [String: URL]) in
                let photos = (0..<24).compactMap { FixtureMedia.photo(seed: $0 % 6, aspect: [1.0, 0.75, 1.5, 0.5625][$0 % 4], name: "crew-\($0)") }
                var docs = [String: URL]()
                for name in fileNames {
                    if let url = FixtureMedia.document(named: name) { docs[name] = url }
                }
                return (photos, docs)
            }.value
            let video = await Task.detached { await FixtureMedia.video() }.value
            guard let self, !files.isEmpty else { return }
            self.galleryPhotoFiles = files
            self.galleryVideoFile = video
            var items = self.galleryOnly[crew] ?? []
            for index in items.indices {
                switch items[index].content {
                case .media(var media) where media.state == .ready:
                    media.file = media.kind == .video ? video : files[index % files.count]
                    items[index].content = .media(media)
                case .file(var file) where file.state == .ready:
                    file.file = documents[file.name]
                    items[index].content = .file(file)
                default:
                    break
                }
            }
            self.galleryOnly[crew] = items
            self.galleryRevisions[crew, default: 0] += 1
        }
    }

    private func attachGalleryPhotoFiles(for conversation: UUID) {
        let previousTask = galleryFilesTask
        galleryFilesTask = Task { [weak self] in
            await previousTask?.value
            guard let self else { return }
            let files: [URL]
            if !self.galleryPhotoFiles.isEmpty {
                files = self.galleryPhotoFiles
            } else {
                files = await Task.detached(priority: .userInitiated) { () -> [URL] in
                    (0..<24).compactMap {
                        FixtureMedia.photo(seed: $0 % 6, aspect: [1.0, 0.75, 1.5, 0.5625][$0 % 4], name: "crew-\($0)")
                    }
                }.value
                self.galleryPhotoFiles = files
            }
            let video: URL?
            if let existing = self.galleryVideoFile {
                video = existing
            } else {
                video = await Task.detached { await FixtureMedia.video() }.value
                self.galleryVideoFile = video
            }
            guard !files.isEmpty, var items = self.galleryOnly[conversation] else { return }
            for index in items.indices {
                guard case .media(var media) = items[index].content, media.state == .ready else { continue }
                media.file = media.kind == .video ? video : files[index % files.count]
                items[index].content = .media(media)
            }
            self.galleryOnly[conversation] = items
            self.galleryRevisions[conversation, default: 0] += 1
        }
    }

    /// Adds a conversation whose gallery holds one ready photo per calendar month across `months`
    /// distinct months (newest first), for testing incremental layout across many sections.
    @discardableResult
    func addManyMonthsGallery(months: Int = 400) -> UUID {
        let conversation = GalleryConversation.manyMonths
        let ana = ChatPerson(id: Self.id(320), name: "Ana Ruiz", handle: "ana")
        if !conversations.contains(where: { $0.id == conversation }) {
            add(conversation, title: "Many Months", people: [ana], messages: [
                ChatMessage(id: Self.id(3301), sender: ana, isOwn: false, text: "Archive", date: now.addingTimeInterval(-3600)),
            ])
        }
        let calendar = Calendar.current
        var anchorParts = calendar.dateComponents([.year, .month], from: now)
        anchorParts.day = 15
        anchorParts.hour = 12
        anchorParts.minute = 0
        anchorParts.second = 0
        let anchor = calendar.date(from: anchorParts) ?? now
        var thumbs = [String: Data]()
        var only = [ChatGalleryItem]()
        only.reserveCapacity(months)
        for i in 0..<months {
            let date = calendar.date(byAdding: .month, value: -i, to: anchor) ?? anchor.addingTimeInterval(-Double(i) * 31 * 86400)
            let message = Self.id(700_000 + i)
            let aspect = [1.0, 0.75, 1.5, 0.5625, 1.33][i % 5]
            let thumbKey = "\(i % 6)-\(i % 5)"
            let thumb: Data? = {
                if let data = thumbs[thumbKey] { return data }
                let data = FixturePictures.jpeg(index: i % 6, aspect: aspect, width: 24)
                thumbs[thumbKey] = data
                return data
            }()
            let media = ChatMedia(
                id: "\(message.uuidString)/0", index: 0, kind: .photo, aspect: aspect,
                thumb: thumb, state: .ready
            )
            only.append(ChatGalleryItem(
                id: "\(message.uuidString.lowercased())/a0", message: message, index: 0,
                sender: i % 2 == 0 ? me : ana, isOwn: i % 2 == 0, date: date, content: .media(media)
            ))
        }
        only.sort { $0.date > $1.date }
        galleryOnly[conversation] = only
        galleryOnlyPlaces[conversation] = Dictionary(uniqueKeysWithValues: only.enumerated().map { ($0.element.id, $0.offset) })
        galleryPins[conversation] = []
        galleryRevisions[conversation, default: 0] += 1
        attachGalleryPhotoFiles(for: conversation)
        return conversation
    }

    /// Adds a conversation whose gallery holds `count` ready photos all in a single calendar month
    /// (newest first), for measuring main-thread apply cost on one large month section.
    @discardableResult
    func addSingleMonthGallery(count: Int = 2_400) -> UUID {
        let conversation = GalleryConversation.bigMonth
        let ana = ChatPerson(id: Self.id(321), name: "Ana Ruiz", handle: "ana")
        if !conversations.contains(where: { $0.id == conversation }) {
            add(conversation, title: "Big Month", people: [ana], messages: [
                ChatMessage(id: Self.id(3302), sender: ana, isOwn: false, text: "One big month", date: now.addingTimeInterval(-3600)),
            ])
        }
        let calendar = Calendar.current
        var anchorParts = calendar.dateComponents([.year, .month], from: now)
        anchorParts.day = 20
        anchorParts.hour = 12
        anchorParts.minute = 0
        anchorParts.second = 0
        let anchor = calendar.date(from: anchorParts) ?? now
        var thumbs = [String: Data]()
        var only = [ChatGalleryItem]()
        only.reserveCapacity(count)
        for i in 0..<count {
            let date = anchor.addingTimeInterval(-Double(i) * 60)
            let message = Self.id(800_000 + i)
            let aspect = [1.0, 0.75, 1.5, 0.5625, 1.33][i % 5]
            let thumbKey = "\(i % 6)-\(i % 5)"
            let thumb: Data? = {
                if let data = thumbs[thumbKey] { return data }
                let data = FixturePictures.jpeg(index: i % 6, aspect: aspect, width: 24)
                thumbs[thumbKey] = data
                return data
            }()
            let media = ChatMedia(
                id: "\(message.uuidString)/0", index: 0, kind: .photo, aspect: aspect,
                thumb: thumb, state: .ready
            )
            only.append(ChatGalleryItem(
                id: "\(message.uuidString.lowercased())/a0", message: message, index: 0,
                sender: i % 2 == 0 ? me : ana, isOwn: i % 2 == 0, date: date, content: .media(media)
            ))
        }
        only.sort { $0.date > $1.date }
        galleryOnly[conversation] = only
        galleryOnlyPlaces[conversation] = Dictionary(uniqueKeysWithValues: only.enumerated().map { ($0.element.id, $0.offset) })
        galleryPins[conversation] = []
        galleryRevisions[conversation, default: 0] += 1
        attachGalleryPhotoFiles(for: conversation)
        return conversation
    }
}
