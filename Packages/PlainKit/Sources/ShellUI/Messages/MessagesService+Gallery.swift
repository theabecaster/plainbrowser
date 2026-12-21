#if canImport(UIKit)
import FeatureUI
import Foundation
import Messages

// A chat's gallery (docs/research/chat-gallery-design.md) as the interface reads it: the engine's
// pages and pins, in the interface's types. Hide and Hide Media set on this device count before
// the store has them, as the conversation's own reads do.
extension MessagesServiceModel {
    func galleryPage(_ tab: ChatGalleryTab, in conversation: UUID, after cursor: ChatGalleryCursor?, includeHidden: Bool) async -> ChatGalleryPage {
        let chat = Self.string(conversation)
        let page = await service.galleryPage(
            Self.tab(tab), conversationID: chat, after: cursor.map { GalleryCursor(sortKey: $0.sortKey, messageRow: $0.row, position: $0.position) },
            includeHidden: includeHidden
        )
        // Mapped off the main thread (AGENTS.md; lead): a read again maps every loaded page.
        let items = await Self.mapped(page.items, ahead: aheadMarks(), includeHidden: includeHidden)
        return ChatGalleryPage(items: items, next: page.next.map { ChatGalleryCursor(sortKey: $0.sortKey, row: $0.messageRow, position: $0.position) })
    }

    func galleryPinned(_ tab: ChatGalleryTab, in conversation: UUID, includeHidden: Bool) async -> [ChatGalleryItem] {
        let items = await service.galleryPinned(Self.tab(tab), conversationID: Self.string(conversation), includeHidden: includeHidden)
        return await Self.mapped(items, ahead: aheadMarks(), includeHidden: includeHidden)
    }

    func galleryItem(_ id: String, in conversation: UUID) async -> ChatGalleryItem? {
        guard let found = await service.galleryItem(key: id, conversationID: Self.string(conversation)), let item = Self.item(found) else { return nil }
        return Self.shownAhead([item], ahead: aheadMarks(), includeHidden: true).first
    }

    func setGalleryPinned(_ pinned: Bool, item: ChatGalleryItem, in conversation: UUID) {
        let chat = Self.string(conversation)
        Task { _ = await service.setGalleryPinned(pinned, key: item.id, conversationID: chat) }
    }

    func galleryRevision(of conversation: UUID) -> Int {
        service.galleryRevisions[Self.string(conversation)] ?? 0
    }

    func galleryRemoved(in conversation: UUID, since cursor: Int?) -> ChatGalleryRemoved {
        let removed = service.galleryRemoved(in: Self.string(conversation), since: cursor)
        return ChatGalleryRemoved(cursor: removed.cursor, messages: removed.messages, overflowed: removed.overflowed)
    }

    func loadGalleryItem(_ item: ChatGalleryItem, in conversation: UUID) {
        service.loadAttachment(messageID: Self.string(item.message), index: item.index, conversationID: Self.string(conversation))
    }

    /// Hides and Unhides made here that the store has not published yet, by message.
    private func aheadMarks() -> [String: Bool] {
        service.hiddenAhead.mapValues(\.hidden)
    }

    /// The engine's items in the interface's types, off the main thread.
    @concurrent
    nonisolated static func mapped(_ items: [GalleryItem], ahead: [String: Bool], includeHidden: Bool) async -> [ChatGalleryItem] {
        shownAhead(items.compactMap(Self.item), ahead: ahead, includeHidden: includeHidden)
    }

    /// A Hide made here that the store has not published yet leaves its items out at once.
    nonisolated static func shownAhead(_ items: [ChatGalleryItem], ahead: [String: Bool], includeHidden: Bool) -> [ChatGalleryItem] {
        guard !ahead.isEmpty else { return items }
        return items.compactMap { item in
            var item = item
            if let hidden = ahead[string(item.message)] { item.isHidden = hidden }
            return item.isHidden && !includeHidden ? nil : item
        }
    }

    nonisolated static func tab(_ tab: ChatGalleryTab) -> GalleryTab {
        switch tab {
        case .media: .media
        case .links: .links
        case .files: .files
        }
    }

    nonisolated static func item(_ item: GalleryItem) -> ChatGalleryItem? {
        guard let message = UUID(uuidString: item.messageID) else { return nil }
        let content: ChatGalleryItem.Content
        var index = 0
        switch item.content {
        case .media(let a):
            content = .media(media(item.messageID, a))
            index = a.index
        case .file(let a):
            content = .file(ChatFile(name: a.name ?? String(localized: "File"), mimeType: a.mimeType, byteSize: a.byteSize, file: a.file, state: state(a.state)))
            index = a.index
        case .link(let l):
            content = .link(ChatGalleryLink(url: l.url, title: l.title, isCard: l.isCard, thumb: l.thumb, imageFile: l.imageFile))
        }
        return ChatGalleryItem(
            id: item.key, message: message, index: index, sender: person(item.sender), isOwn: item.sender.isMe, date: item.sentAt,
            content: content,
            messageCarriesMedia: item.messageCarriesMedia,
            isPinned: item.isPinned, isHidden: item.isMarkedHidden, canUnsend: item.canUnsend
        )
    }
}
#endif
