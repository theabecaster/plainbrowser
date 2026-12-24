import BrowserCore
import Foundation

// A chat's gallery in its Info (docs/research/chat-gallery-design.md): the values the screen
// reads, and its rules, pure so the tests check them without a screen.

/// The gallery's three tabs.
nonisolated public enum ChatGalleryTab: String, CaseIterable, Hashable, Sendable {
    case media, links, files
}

/// A web address in the chat: a post card's, or one in a message's words.
nonisolated public struct ChatGalleryLink: Hashable, Sendable {
    public var url: URL
    /// The card's title; nil for an address in words.
    public var title: String?
    /// A post card: its tap opens Post View, as in the chat.
    public var isCard: Bool
    /// The card's blurred stand-in, and its picture on disk.
    public var thumb: Data?
    public var imageFile: URL?

    public init(url: URL, title: String? = nil, isCard: Bool = false, thumb: Data? = nil, imageFile: URL? = nil) {
        self.url = url
        self.title = title
        self.isCard = isCard
        self.thumb = thumb
        self.imageFile = imageFile
    }

    /// The address's site, without "www.".
    public var host: String {
        let host = url.host() ?? url.absoluteString
        return host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
    }
}

/// One item of a gallery: a photo or video, an address, or a file.
nonisolated public struct ChatGalleryItem: Identifiable, Hashable, Sendable {
    public enum Content: Hashable, Sendable {
        case media(ChatMedia)
        case link(ChatGalleryLink)
        case file(ChatFile)
    }

    /// The item's name in the account's pins; unique in the chat.
    public var id: String
    public var message: UUID
    /// The item's place in its message (a photo's or a file's), for a download.
    public var index: Int
    public var sender: ChatPerson
    public var isOwn: Bool
    public var date: Date
    public var content: Content
    /// The item's message carries a photo, a video, a file or a card (`HiddenMessages.carriesMedia`):
    /// Hide Media covers every item of it, a link in a caption too.
    public var messageCarriesMedia: Bool
    public var isPinned: Bool
    /// Marked hidden (Hide). A page holds one only when the visit shows hidden messages.
    public var isHidden: Bool
    /// The user's own, inside Undo Send's two minutes.
    public var canUnsend: Bool

    public init(
        id: String, message: UUID, index: Int = 0, sender: ChatPerson, isOwn: Bool, date: Date, content: Content,
        messageCarriesMedia: Bool? = nil, isPinned: Bool = false, isHidden: Bool = false, canUnsend: Bool = false
    ) {
        switch content {
        case .media, .file: self.messageCarriesMedia = true
        case .link(let link): self.messageCarriesMedia = messageCarriesMedia ?? link.isCard
        }
        self.id = id
        self.message = message
        self.index = index
        self.sender = sender
        self.isOwn = isOwn
        self.date = date
        self.content = content
        self.isPinned = isPinned
        self.isHidden = isHidden
        self.canUnsend = canUnsend
    }

    public var media: ChatMedia? { if case .media(let m) = content { m } else { nil } }
    public var link: ChatGalleryLink? { if case .link(let l) = content { l } else { nil } }
    public var file: ChatFile? { if case .file(let f) = content { f } else { nil } }

    /// The item's file is here (Save, Share, the viewer's picture).
    public var isHere: Bool {
        switch content {
        case .media(let m): m.state == .ready && m.file != nil
        case .file(let f): f.state == .ready && f.file != nil
        case .link: true
        }
    }
}

/// What the chat's visit is asked about one item of the gallery (design §6.2): whose message,
/// whether it is marked hidden, and whether Hide Media covers it.
nonisolated public struct ChatGalleryCoverQuery: Hashable, Sendable {
    public var message: UUID
    public var isMarked: Bool
    public var carriesMedia: Bool

    public init(message: UUID, isMarked: Bool, carriesMedia: Bool) {
        self.message = message
        self.isMarked = isMarked
        self.carriesMedia = carriesMedia
    }
}

/// Which of the gallery's items the visit needs told (`ChatGalleryHost.galleryNoteFilter`): the
/// ones hidden now (marked, or carrying media in a chat that hides it) and the ones it knows of
/// (`HiddenVisit.knownElsewhere`). Worked out off the main thread with the notes.
nonisolated struct ChatGalleryNoteFilter: Equatable, Sendable {
    var hidesMedia: Bool
    var known: Set<UUID>
    /// Optional visit sets copied by value (O(1) COW retain on main instead of unioning
    /// `HiddenVisit.knownElsewhere` on every landing under Hide Media).
    var marks: [UUID: Bool] = [:]
    var granted: Set<UUID> = []
    var marked: Set<UUID> = []
    var media: Set<UUID> = []

    func keeps(_ item: ChatGalleryCoverQuery) -> Bool {
        item.isMarked || (hidesMedia && item.carriesMedia)
            || known.contains(item.message)
            || marks[item.message] != nil
            || granted.contains(item.message)
            || marked.contains(item.message)
            || media.contains(item.message)
    }
}

extension HiddenCoverRule {
    /// A gallery item's message, asked by the visit's one rule.
    nonisolated func isCovered(_ item: ChatGalleryCoverQuery) -> Bool {
        isCovered(id: item.message, isHidden: item.isMarked, carriesMedia: item.carriesMedia)
    }
}

/// Where the next page starts (the store's own, carried as it is).
nonisolated public struct ChatGalleryCursor: Hashable, Sendable {
    public var sortKey: Int64
    public var row: Int64
    public var position: Int64

    public init(sortKey: Int64, row: Int64, position: Int64) {
        self.sortKey = sortKey
        self.row = row
        self.position = position
    }
}

nonisolated public struct ChatGalleryPage: Hashable, Sendable {
    public var items: [ChatGalleryItem]
    /// Nil at the end.
    public var next: ChatGalleryCursor?

    public init(items: [ChatGalleryItem], next: ChatGalleryCursor?) {
        self.items = items
        self.next = next
    }
}

/// Messages and gallery items known to have been removed (unsent, discarded, edited out)
/// since an earlier removal cursor.
nonisolated public struct ChatGalleryRemoved: Equatable, Sendable {
    public var cursor: Int
    public var messages: Set<UUID>
    public var items: Set<String>
    /// True when removals since the caller's cursor went past the bounded removal log so older
    /// removed ids were evicted before the caller read them.
    public var overflowed: Bool

    public static let empty = ChatGalleryRemoved()

    public init(cursor: Int = 0, messages: Set<UUID> = [], items: Set<String> = [], overflowed: Bool = false) {
        self.cursor = cursor
        self.messages = messages
        self.items = items
        self.overflowed = overflowed
    }

    public var isEmpty: Bool { !overflowed && messages.isEmpty && items.isEmpty }
}

/// What the screen asks the model for, beside `MessagesUIModel`'s chat. Defaults: no gallery.
@MainActor
public protocol ChatGalleryModel: AnyObject {
    /// One page of a tab, newest first, after `cursor`. Marked messages only with `includeHidden`.
    func galleryPage(_ tab: ChatGalleryTab, in conversation: UUID, after cursor: ChatGalleryCursor?, includeHidden: Bool) async -> ChatGalleryPage
    /// The tab's pinned items, newest pin first.
    func galleryPinned(_ tab: ChatGalleryTab, in conversation: UUID, includeHidden: Bool) async -> [ChatGalleryItem]
    /// One item as the model has it now (its message read alone, off the main thread), nil when
    /// it is gone: what the gallery's gate checks an action against.
    func galleryItem(_ id: String, in conversation: UUID) async -> ChatGalleryItem?
    /// Pins or unpins an item for the user, on every device of the account.
    func setGalleryPinned(_ pinned: Bool, item: ChatGalleryItem, in conversation: UUID)
    /// Changes whenever the chat's messages or pins change: an open gallery reads again.
    func galleryRevision(of conversation: UUID) -> Int
    /// Messages and gallery items known to have been removed (unsent, discarded, edited out) in
    /// `conversation` since `cursor` (`nil` reads only the current cursor). O(delta) on main.
    func galleryRemoved(in conversation: UUID, since cursor: Int?) -> ChatGalleryRemoved
    /// Loads an item that is not here yet (or tries a failed one again).
    func loadGalleryItem(_ item: ChatGalleryItem, in conversation: UUID)
}

// MARK: - Rules

nonisolated enum ChatGalleryRules {
    /// Columns for a width: the fewest that keep each tile at most
    /// `FixedChoices.messagesGalleryTileMaxWidth`, three at least. From the bounds, never the device.
    static func columns(forWidth width: Double) -> Int {
        guard width > 0 else { return FixedChoices.messagesGalleryMinColumns }
        let gap = FixedChoices.messagesGalleryTileGap
        var columns = FixedChoices.messagesGalleryMinColumns
        while (width - gap * Double(columns - 1)) / Double(columns) > FixedChoices.messagesGalleryTileMaxWidth { columns += 1 }
        return columns
    }

    /// A tile's side for a width and its columns, rounded down to whole points so a row never
    /// overflows; the last column takes the remainder.
    static func tileSide(forWidth width: Double, columns: Int) -> Double {
        let gap = FixedChoices.messagesGalleryTileGap
        return ((width - gap * Double(columns - 1)) / Double(columns)).rounded(.down)
    }

    /// The month an item falls in, for its group.
    struct Month: Hashable, Comparable, Sendable {
        var year: Int
        var month: Int
        static func < (a: Month, b: Month) -> Bool { (a.year, a.month) < (b.year, b.month) }
    }

    static func month(of date: Date, calendar: Calendar = .current) -> Month {
        let parts = calendar.dateComponents([.year, .month], from: date)
        return Month(year: parts.year ?? 0, month: parts.month ?? 0)
    }

    /// What a tab shows, in order: the pinned group, then each month's items, newest first. A
    /// pinned item is not repeated in its month.
    enum Group: Hashable, Sendable {
        case pinned
        case month(Month)
    }

    /// Items come in the chat's order and are grouped by the sender's date, which need not agree
    /// (a message sent from a phone with a wrong clock): a month that comes back joins its first
    /// group, so each group appears once (a section of the list is unique).
    static func groups(pinned: [ChatGalleryItem], items: [ChatGalleryItem], calendar: Calendar = .current) -> [(Group, [ChatGalleryItem])] {
        var out: [(Group, [ChatGalleryItem])] = []
        if !pinned.isEmpty { out.append((.pinned, pinned)) }
        var seen = Set(pinned.map(\.id))
        var place: [Group: Int] = [:]
        for item in items where seen.insert(item.id).inserted {
            let month = Group.month(month(of: item.date, calendar: calendar))
            if let at = place[month] {
                out[at].1.append(item)
            } else {
                place[month] = out.count
                out.append((month, [item]))
            }
        }
        return out
    }

    /// Its message carries a photo, a video, a file or a post card: what Hide Media hides
    /// (`HiddenMessages.carriesMedia`). An address in a text message's words does not; one in a
    /// photo's caption or beside a card does (review round 4).
    static func carriesMedia(_ item: ChatGalleryItem) -> Bool {
        item.messageCarriesMedia
    }

    /// What the visit is asked about an item.
    static func query(_ item: ChatGalleryItem) -> ChatGalleryCoverQuery {
        ChatGalleryCoverQuery(message: item.message, isMarked: item.isHidden, carriesMedia: carriesMedia(item))
    }

    /// What a tab shows (design §6; lead, 2026-12-10, from the hidden-rework lane): the items the
    /// visit does not cover, listed as any other; a covered one is absent, never a blurred tile.
    struct Shown: Equatable {
        var pinned: [ChatGalleryItem]
        var items: [ChatGalleryItem]
        /// Show All goes above what shows (or fills the tab when nothing does): something loaded is
        /// covered, or the chat hides its media (pages read later come covered; lead, 2026-12-10).
        var coverRow: Bool

        var count: Int { pinned.count + items.count }
        var isEmpty: Bool { pinned.isEmpty && items.isEmpty }
    }

    static func shown(
        pinned: [ChatGalleryItem], items: [ChatGalleryItem], hidesMedia: Bool, isCovered: (ChatGalleryItem) -> Bool
    ) -> Shown {
        let p = pinned.filter { !isCovered($0) }
        let i = items.filter { !isCovered($0) }
        let coveredAny = p.count != pinned.count || i.count != items.count
        return Shown(pinned: p, items: i, coverRow: coveredAny || hidesMedia)
    }

    /// An item's menu, in order (design §6; the lead's review, point 5): Pin or Unpin, Show in
    /// Chat, then what the chat offers for it.
    enum Action: Hashable, Sendable {
        case pin, unpin, showInChat, save, copyLink, share, undoSend
        /// The item's message, from this account's phones only (the chat's Delete for Me).
        case deleteForMe
    }

    static func actions(for item: ChatGalleryItem, now: Date = Date()) -> [Action] {
        // A gone item (no longer available) can be unpinned, never pinned (design §6).
        let gone = item.media?.state == .unavailable || item.file?.state == .unavailable
        var actions: [Action] = item.isPinned ? [.unpin] : gone ? [] : [.pin]
        actions.append(.showInChat)
        switch item.content {
        case .media:
            if item.isHere { actions += [.save, .share] }
        case .link:
            actions += [.copyLink, .share]
        case .file:
            if item.isHere { actions.append(.share) }
        }
        // The window as it is now: a menu opened long after the page was read offers no more.
        if item.isOwn, item.canUnsend, now.timeIntervalSince(item.date) < FixedChoices.messagesUnsendWindow { actions.append(.undoSend) }
        // Every listed item is a message that is stored here (the gallery lists no unsent,
        // deleted or covered one), so Delete for Me is always last, as in the chat's menu.
        actions.append(.deleteForMe)
        return actions
    }
}

/// The last section of a message's hold menu, what takes it away (docs/state-rules.md, "Message
/// menu"; owner, 2026-12-11: "Delete for Me on delivered messages: yes, in the chat and the
/// gallery"). A pure rule, so the menu's contents per state are tested without a screen.
nonisolated enum ChatMessageMenuRules {
    enum Removal: Hashable, Sendable {
        /// The message never left (failed, or held for an accept): it goes from here, nothing to undo.
        case delete
        /// The user's own, within its 2 minutes: gone for everyone, a line stays in its place.
        case undoSend
        /// A message that left, the user's own or someone else's: gone from this account's
        /// phones only (`MessagesService.deleteLocally`, record kind 4).
        case deleteForMe
        /// Photos, videos or a file still going up with no Undo Send left: the upload stops and the
        /// message goes, as a tap on its ring does.
        case cancelUpload
    }

    static func removals(for message: ChatMessage, now: Date = Date()) -> [Removal] {
        // Held until the other person accepts the request: it has not left, so it can be taken
        // back for as long as it waits (Undo Send's two minutes are for a message that went).
        let held = message.isOwn && message.delivery == .waitingForAccept && message.notDeliveredTo.isEmpty
        if message.delivery == .failed || held { return [.delete] }
        var out: [Removal] = []
        if message.canUnsend, message.isOwn, now.timeIntervalSince(message.date) < FixedChoices.messagesUnsendWindow {
            out.append(.undoSend)
        } else if message.isOwn, message.delivery == .sending, !message.media.isEmpty || message.file != nil {
            out.append(.cancelUpload)
        }
        // A cover shows no message to act on; notices, waiting rows and key changes are the
        // conversation's own lines; one still sending has not left yet.
        guard message.kind == .message, !message.isCovered, !(message.isOwn && message.delivery == .sending) else { return out }
        out.append(.deleteForMe)
        return out
    }
}
