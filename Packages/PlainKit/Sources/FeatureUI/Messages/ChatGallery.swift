import BrowserCore
import Foundation


nonisolated public enum ChatGalleryTab: String, CaseIterable, Hashable, Sendable {
    case media, links, files
}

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

    public var host: String {
        let host = url.host() ?? url.absoluteString
        return host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
    }
}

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
    /// Its message carries a photo, a video, a file or a card: Hide Media covers every item of it, a
    /// link in a caption too.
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

    public var isHere: Bool {
        switch content {
        case .media(let m): m.state == .ready && m.file != nil
        case .file(let f): f.state == .ready && f.file != nil
        case .link: true
        }
    }
}

/// What the chat's visit is asked about one item of the gallery.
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

/// Which items the visit needs told: the ones hidden now and the ones it knows of
/// (`HiddenVisit.knownElsewhere`). Worked out off the main thread.
nonisolated struct ChatGalleryNoteFilter: Equatable, Sendable {
    var hidesMedia: Bool
    var known: Set<UUID>
    /// Copied by value: a union of `HiddenVisit.knownElsewhere` on every landing would grow with it.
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
    public var next: ChatGalleryCursor?

    public init(items: [ChatGalleryItem], next: ChatGalleryCursor?) {
        self.items = items
        self.next = next
    }
}

/// Removed (unsent, discarded, edited out) since an earlier removal cursor.
nonisolated public struct ChatGalleryRemoved: Equatable, Sendable {
    public var cursor: Int
    public var messages: Set<UUID>
    public var items: Set<String>
    /// The caller's cursor went past the bounded log, so some removed ids were not read.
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

@MainActor
public protocol ChatGalleryModel: AnyObject {
    /// Newest first. Marked messages only with `includeHidden`.
    func galleryPage(_ tab: ChatGalleryTab, in conversation: UUID, after cursor: ChatGalleryCursor?, includeHidden: Bool) async -> ChatGalleryPage
    func galleryPinned(_ tab: ChatGalleryTab, in conversation: UUID, includeHidden: Bool) async -> [ChatGalleryItem]
    /// The item as the model has it now, nil when it is gone: what an action is checked against.
    func galleryItem(_ id: String, in conversation: UUID) async -> ChatGalleryItem?
    /// Pins or unpins an item for the user, on every device of the account.
    func setGalleryPinned(_ pinned: Bool, item: ChatGalleryItem, in conversation: UUID)
    /// Changes whenever the chat's messages or pins change: an open gallery reads again.
    func galleryRevision(of conversation: UUID) -> Int
    /// `cursor` nil reads only the current cursor. O(delta) on main.
    func galleryRemoved(in conversation: UUID, since cursor: Int?) -> ChatGalleryRemoved
    func loadGalleryItem(_ item: ChatGalleryItem, in conversation: UUID)
}

// MARK: - Rules

nonisolated enum ChatGalleryRules {
    /// The fewest that keep each tile at most `FixedChoices.messagesGalleryTileMaxWidth`, three at
    /// least.
    static func columns(forWidth width: Double) -> Int {
        guard width > 0 else { return FixedChoices.messagesGalleryMinColumns }
        let gap = FixedChoices.messagesGalleryTileGap
        var columns = FixedChoices.messagesGalleryMinColumns
        while (width - gap * Double(columns - 1)) / Double(columns) > FixedChoices.messagesGalleryTileMaxWidth { columns += 1 }
        return columns
    }

    /// Rounded down to whole points so a row never overflows; the last column takes the remainder.
    static func tileSide(forWidth width: Double, columns: Int) -> Double {
        let gap = FixedChoices.messagesGalleryTileGap
        return ((width - gap * Double(columns - 1)) / Double(columns)).rounded(.down)
    }

    struct Month: Hashable, Comparable, Sendable {
        var year: Int
        var month: Int
        static func < (a: Month, b: Month) -> Bool { (a.year, a.month) < (b.year, b.month) }
    }

    static func month(of date: Date, calendar: Calendar = .current) -> Month {
        let parts = calendar.dateComponents([.year, .month], from: date)
        return Month(year: parts.year ?? 0, month: parts.month ?? 0)
    }

    /// The pinned group, then each month's items, newest first. A pinned item is not repeated in its
    /// month.
    enum Group: Hashable, Sendable {
        case pinned
        case month(Month)
    }

    /// Items come in the chat's order but are grouped by the sender's date, which need not agree (a
    /// phone with a wrong clock): a month that comes back joins its first group, as a section of the
    /// list is unique.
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

    /// What Hide Media hides. An address in a text message's words is not media; one in a photo's
    /// caption or beside a card is.
    static func carriesMedia(_ item: ChatGalleryItem) -> Bool {
        item.messageCarriesMedia
    }

    static func query(_ item: ChatGalleryItem) -> ChatGalleryCoverQuery {
        ChatGalleryCoverQuery(message: item.message, isMarked: item.isHidden, carriesMedia: carriesMedia(item))
    }

    /// The items the visit does not cover; a covered one is absent, never a blurred tile.
    struct Shown: Equatable {
        var pinned: [ChatGalleryItem]
        var items: [ChatGalleryItem]
        /// Show All: something loaded is covered, or the chat hides its media, as pages read later come
        /// covered.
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

    enum Action: Hashable, Sendable {
        case pin, unpin, showInChat, save, copyLink, share, undoSend
        case deleteForMe
    }

    static func actions(for item: ChatGalleryItem, now: Date = Date()) -> [Action] {
        // A gone item can be unpinned, never pinned.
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
        // Every listed item is a message stored here, so Delete for Me is always last.
        actions.append(.deleteForMe)
        return actions
    }
}

/// The last section of a message's hold menu (docs/state-rules.md, "Message menu"). Pure, for the
/// tests.
nonisolated enum ChatMessageMenuRules {
    enum Removal: Hashable, Sendable {
        /// The message never left (failed, or held): nothing to undo.
        case delete
        /// Within its 2 minutes: gone for everyone, a line stays in its place.
        case undoSend
        /// Gone from this account's phones only (`MessagesService.deleteLocally`, record kind 4).
        case deleteForMe
        /// Still going up with no Undo Send left: the upload stops and the message goes.
        case cancelUpload
    }

    static func removals(for message: ChatMessage, now: Date = Date()) -> [Removal] {
        // Held until the other person accepts or is back: it has not left, so it can be taken back for as
        // long as it waits.
        let held = message.isOwn && (message.delivery == .waitingForAccept || message.delivery == .waitingToSend) && message.notDeliveredTo.isEmpty
        if message.delivery == .failed || held { return [.delete] }
        var out: [Removal] = []
        if message.canUnsend, message.isOwn, now.timeIntervalSince(message.date) < FixedChoices.messagesUnsendWindow {
            out.append(.undoSend)
        } else if message.isOwn, message.delivery == .sending, !message.media.isEmpty || message.file != nil {
            out.append(.cancelUpload)
        }
        // A cover shows no message to act on; one still sending has not left yet.
        guard message.kind == .message, !message.isCovered, !(message.isOwn && message.delivery == .sending) else { return out }
        out.append(.deleteForMe)
        return out
    }
}
