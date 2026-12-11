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
    public var isPinned: Bool
    /// Marked hidden (Hide). A page holds one only when the visit shows hidden messages.
    public var isHidden: Bool
    /// The user's own, inside Undo Send's two minutes.
    public var canUnsend: Bool

    public init(
        id: String, message: UUID, index: Int = 0, sender: ChatPerson, isOwn: Bool, date: Date, content: Content, isPinned: Bool = false,
        isHidden: Bool = false, canUnsend: Bool = false
    ) {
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

/// What the screen asks the model for, beside `MessagesUIModel`'s chat. Defaults: no gallery.
@MainActor
public protocol ChatGalleryModel: AnyObject {
    /// One page of a tab, newest first, after `cursor`. Marked messages only with `includeHidden`.
    func galleryPage(_ tab: ChatGalleryTab, in conversation: UUID, after cursor: ChatGalleryCursor?, includeHidden: Bool) async -> ChatGalleryPage
    /// The tab's pinned items, newest pin first.
    func galleryPinned(_ tab: ChatGalleryTab, in conversation: UUID, includeHidden: Bool) async -> [ChatGalleryItem]
    /// Pins or unpins an item for the user, on every device of the account.
    func setGalleryPinned(_ pinned: Bool, item: ChatGalleryItem, in conversation: UUID)
    /// Changes whenever the chat's messages or pins change: an open gallery reads again.
    func galleryRevision(of conversation: UUID) -> Int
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

    /// What a tab may show now (design §6, "Hidden messages"; docs/state-rules.md).
    enum Cover: Equatable, Sendable {
        /// Hide Media on and the visit not showing: one cover for the whole tab, and nothing
        /// read, decoded or prefetched behind it.
        case covered
        /// Items, marked ones included only while the visit shows hidden messages.
        case open(includeHidden: Bool)
    }

    /// The gallery is part of the chat's visit: what the chat may show, it may show.
    static func cover(hidesMedia: Bool, visitShows: Bool) -> Cover {
        if hidesMedia, !visitShows { return .covered }
        return .open(includeHidden: visitShows)
    }

    /// An item's menu, in order (design §6; the lead's review, point 5): Pin or Unpin, Show in
    /// Chat, then what the chat offers for it.
    enum Action: Hashable, Sendable {
        case pin, unpin, showInChat, save, copyLink, share, undoSend
    }

    static func actions(for item: ChatGalleryItem) -> [Action] {
        var actions: [Action] = [item.isPinned ? .unpin : .pin, .showInChat]
        switch item.content {
        case .media:
            if item.isHere { actions += [.save, .share] }
        case .link:
            actions += [.copyLink, .share]
        case .file:
            if item.isHere { actions.append(.share) }
        }
        if item.isOwn, item.canUnsend { actions.append(.undoSend) }
        return actions
    }
}
