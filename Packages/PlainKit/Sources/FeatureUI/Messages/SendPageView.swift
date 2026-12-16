#if os(iOS)
import BrowserCore
import DesignSystem
import Messages
import PerfSignposts
import SwiftUI
import UIKit

// MARK: - Send in Plain

/// One message Send in Plain handed to the outbox: where, which, and the conversation's name.
nonisolated public struct ChatSend: Hashable, Sendable {
    public var conversation: UUID
    public var message: UUID
    public var name: String
}

/// What Send in Plain's grid lists and finds, without its views.
nonisolated enum SendPicker {
    /// Where something can be sent, the most recently active first (a pinned chat is not moved
    /// up: here the order is who the user talks to now). Not a group this account left or can't
    /// verify.
    static func order(_ conversations: [ChatSummary]) -> [ChatSummary] {
        // Plain Team takes nothing but words typed in its chat (design §2.1).
        conversations.filter { !$0.isHelpChat }.enumerated()
            .filter { !$0.element.isReadOnly }
            .sorted { $0.element.date != $1.element.date ? $0.element.date > $1.element.date : $0.offset < $1.offset }
            .map(\.element)
    }

    /// The live search: a conversation's name, or the name or username of someone in it, without
    /// case or accents ("mama" finds "Mamá"); a leading "@" is a username's sign, not part of it.
    /// Never the last message's text: a word someone wrote is not who they are.
    static func search(_ conversations: [ChatSummary], _ query: String) -> [ChatSummary] {
        var typed = Substring(query.trimmingCharacters(in: .whitespaces))
        while typed.first == "@" { typed = typed.dropFirst() }
        let q = String(typed)
        guard !q.isEmpty else { return conversations }
        return conversations.filter { summary in
            summary.title.localizedStandardContains(q)
                || summary.people.contains { $0.name.localizedStandardContains(q) || $0.handle.localizedStandardContains(q) }
        }
    }
}

/// The sheet's own words.
nonisolated private enum SendWording {
    static func noMatch(_ query: String) -> String { String(localized: "No one matches “\(query)”.") }
}

/// Send in Plain: who gets the page, as a grid of faces with their names under them (owner,
/// 2026-12-07), the page's card above them, and, once someone is picked, a line to go with it and
/// Send (`messages-placement.md`, "Composer"; docs/state-rules.md, "Send in Plain and the share
/// sheet: the people grid"). The card never gates a send.
public struct SendPageView: View {
    let model: any MessagesUIModel
    let url: URL
    let title: String?
    var onCancel: () -> Void
    /// Handed to the outbox: what went where. Whoever shows the sheet says "Sent" once they left.
    var onSent: ([ChatSend]) -> Void

    @State private var card: PostCard
    @State private var picks = SharePicks<UUID>()
    @State private var text = ""
    /// The note grew past what fits beside the link and was cut (review M7): said under it.
    @State private var noteCut = false
    @State private var query = ""
    @State private var gridWidth: CGFloat = 0
    @FocusState private var searching: Bool
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// The card is ready and stays as it is (a Site Comment's): nothing is fetched for it.
    private let isCardFixed: Bool
    /// Grows the sheet to full height: a search with the keyboard up keeps the faces in view.
    var expand: () -> Void = {}

    public init(
        model: any MessagesUIModel, url: URL, title: String?, card: PostCard? = nil, onCancel: @escaping () -> Void,
        onSent: @escaping ([ChatSend]) -> Void
    ) {
        self.model = model
        self.url = url
        self.title = title
        self.onCancel = onCancel
        self.onSent = onSent
        isCardFixed = card != nil
        let link = SocialLink(url)
        _card = State(initialValue: card ?? PostCard(
            url: link?.canonicalURL ?? url, platform: link?.platform, handle: link?.handle,
            title: title?.isEmpty == false ? title : nil, isVideo: link?.isVideoByAddress ?? false
        ))
    }

    /// The sheet, ready to present: paper, most of the screen's height, and full on a drag.
    public static func makeController(
        model: any MessagesUIModel, url: URL, title: String?, card: PostCard? = nil, onCancel: @escaping () -> Void,
        onSent: @escaping ([ChatSend]) -> Void
    ) -> UIViewController {
        let expander = SheetExpander()
        var view = SendPageView(model: model, url: url, title: title, card: card, onCancel: onCancel, onSent: onSent)
        view.expand = { expander.expand() }
        let host = UIHostingController(rootView: NavigationStack { view })
        expander.host = host
        host.view.backgroundColor = .clear
        host.modalPresentationStyle = .pageSheet
        if let presentation = host.sheetPresentationController {
            let share = FixedChoices.sendInPlainSheetShare
            presentation.detents = [.custom(identifier: .init("sendInPlain")) { $0.maximumDetentValue * share }, .large()]
            // At the accessibility text sizes the sheet opens full, so the faces are on screen
            // under the card from the start.
            if UITraitCollection.current.preferredContentSizeCategory.isAccessibilityCategory {
                presentation.selectedDetentIdentifier = .large
            }
            presentation.prefersGrabberVisible = true
        }
        return host
    }

    /// The picks still listed, in pick order.
    private var picked: [ChatSummary] { picks.picked(in: model.conversations).filter { !$0.isReadOnly } }

    /// A card carries only an https page (protocol §9 `card`): any other page goes as its link.
    private var sendsCard: Bool { card.url.scheme?.lowercased() == "https" }

    public var body: some View {
        let all = SendPicker.order(model.conversations)
        let shown = SendPicker.search(all, query)
        let accessible = typeSize.isAccessibilitySize
        let columns = ShareGrid.columns(width: gridWidth, accessible: accessible)
        ScrollViewReader { scroller in
        ScrollView {
            VStack(spacing: Spacing.l) {
                SendCardPreview(card: card)
                    .padding(Spacing.m)
                    .background(Style.card, in: RoundedRectangle(cornerRadius: Self.cardRadius, style: .continuous))
                SheetSearchRow(prompt: MessagesWording.search, text: $query, focus: $searching, identifier: "sendPage.search")
                    .id(Self.searchID)
                if shown.isEmpty, !all.isEmpty {
                    Text(SendWording.noMatch(query.trimmingCharacters(in: .whitespaces)))
                        .font(.body)
                        .foregroundStyle(Style.inkSecondary)
                        .multilineTextAlignment(.center)
                        .padding(.top, Spacing.l)
                        .accessibilityIdentifier("sendPage.noMatch")
                }
                LazyVGrid(
                    columns: Array(repeating: GridItem(.flexible(), spacing: Spacing.s, alignment: .top), count: columns),
                    spacing: ShareGrid.rowSpacing
                ) {
                    ForEach(shown) { summary in
                        tile(summary, accessible: accessible)
                    }
                }
                .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { gridWidth = $0 }
            }
            .padding(.horizontal, Spacing.l)
            .padding(.top, Spacing.s)
            .padding(.bottom, Spacing.xl)
        }
        .scrollDismissesKeyboard(.interactively)
        // A search brings the keyboard: the sheet grows to full height and the card scrolls
        // away, so the field leads and the faces it finds stay in view.
        .onChange(of: searching) { _, now in
            guard now else { return }
            expand()
            withAnimation(Motion.orCrossfade(Motion.content)) { scroller.scrollTo(Self.searchID, anchor: .top) }
        }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if !picked.isEmpty {
                composer(accessible: accessible)
                    .transition(reduceMotion ? .opacity : .move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(Motion.orCrossfade(Motion.content), value: picked.isEmpty)
        .overlay {
            if all.isEmpty {
                PaperEmptyState(message: MessagesWording.emptyList, systemImage: "bubble.left.and.bubble.right")
            }
        }
        .paperSheet()
        .sheetTitle(MessagesWording.sendTo) {
            Button(MessagesWording.cancel, action: onCancel)
                .buttonStyle(SheetHeaderButtonStyle(alignment: .leading))
                .accessibilityIdentifier("sendPage.cancel")
        } trailing: {
            EmptyView()
        }
        .onChange(of: query) { Signposts.signposter.emitEvent(Signposts.messagesShareSearch) }
        .task {
            // The card's text, then its picture, as they are read. The basic card stands meanwhile.
            guard !isCardFixed, sendsCard else { return }
            if let built = await model.card(for: url, textReady: { card = $0 }) { card = built }
        }
    }

    private static let searchID = "sendPage.searchRow"

    /// The grouped cards' corner (the system's inset-grouped radius, docs/ui-reference.md).
    private static let cardRadius: CGFloat = 26

    private func tile(_ summary: ChatSummary, accessible: Bool) -> some View {
        let isPicked = picks.contains(summary.id)
        return Button {
            toggle(summary.id)
        } label: {
            VStack(spacing: Spacing.xs) {
                SendAvatar(summary: summary, picked: isPicked)
                Text(summary.title)
                    .font(.subheadline)
                    .foregroundStyle(Style.ink)
                    .lineLimit(ShareGrid.nameLines(accessible: accessible))
                    .truncationMode(.tail)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: .infinity)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(SendTileStyle())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(summary.title)
        .accessibilityAddTraits(isPicked ? [.isButton, .isSelected] : .isButton)
        .accessibilityIdentifier("sendPage.person")
    }

    /// The line to go with it and Send, once someone is picked. While the search field has the
    /// keyboard, only Send: the faces keep the room.
    private func composer(accessible: Bool) -> some View {
        let names = picked
        return VStack(spacing: Spacing.s) {
            if !searching {
                // The placeholder in the secondary ink: the system's fainter one read as disabled
                // on the tinted field (design review, 2026-12-07).
                TextField(text: $text, prompt: Text(MessagesWording.addMessage).foregroundStyle(Style.inkSecondary), axis: .vertical) {
                    Text(MessagesWording.addMessage)
                }
                    .lineLimit(accessible ? 1...2 : 1...4)
                    .padding(.horizontal, Spacing.m)
                    .padding(.vertical, 10)
                    .frame(minHeight: Metrics.tapTarget)
                    .background(Style.ink.opacity(0.07), in: RoundedRectangle(cornerRadius: 22, style: .continuous))
                    .onChange(of: text) { _, typed in fitNote(typed) }
                    .accessibilityIdentifier("sendPage.message")
                if noteCut {
                    Text(MessagesWording.noteCut)
                        .font(.footnote)
                        .foregroundStyle(Style.inkSecondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .accessibilityIdentifier("sendPage.noteCut")
                }
            }
            Button(action: send) {
                Text(ShareTargets.sendTitle(names: names.map { ($0.title, $0.isGroup) }))
                    .font(.headline)
                    .lineLimit(1)
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .tint(Color(uiColor: Palette.accentFill))
            .foregroundStyle(Color.white)
            .controlSize(.large)
            .buttonBorderShape(.capsule)
            .accessibilityLabel(ShareTargets.sendLabel(names.map(\.title)) ?? MessagesWording.send)
            .accessibilityIdentifier("sendPage.send")
        }
        .padding(.horizontal, Spacing.l)
        .padding(.top, Spacing.m)
        .padding(.bottom, Spacing.s)
        .background { PaperBackground().ignoresSafeArea(edges: .bottom) }
        .overlay(alignment: .top) {
            Rectangle().fill(Style.hairline).frame(height: 0.5)
        }
    }

    private func toggle(_ id: UUID) {
        // A selection mark: fades on `quick`, no bounce on a tap (docs/ui-motion.md).
        let now = withAnimation(Motion.orCrossfade(Motion.quick)) { picks.toggle(id) }
        Signposts.signposter.emitEvent(Signposts.messagesSharePick, "\(now ? "pick" : "unpick")")
    }

    /// What the note may hold: all of a message beside a card, else what is left beside the link,
    /// which goes in the same text and is never cut (review M7).
    private var noteRoom: Int { sendsCard ? MessagesTextLimit.scalars : MessagesNote.room(beside: card.url.absoluteString) }

    /// A note past its room is cut as it is typed or pasted, and the line under it says so.
    private func fitNote(_ typed: String) {
        guard typed.unicodeScalars.count > noteRoom else { return }
        text = MessagesNote.prefix(typed, scalars: noteRoom)
        if !noteCut {
            withAnimation(Motion.crossfadeAnimation) { noteCut = true }
            UIAccessibility.post(notification: .announcement, argument: MessagesWording.noteCut)
        }
    }

    private func send() {
        let targets = picked
        guard !targets.isEmpty else { return }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let link = card.url.absoluteString
        var sent: [ChatSend] = []
        // Each conversation gets its own message: nothing tells one of them about the others.
        for summary in targets {
            let id = summary.id
            let message = sendsCard
                ? model.send(text: MessagesNote.prefix(trimmed, scalars: MessagesTextLimit.scalars), card: card, replyingTo: nil, in: id)
                : model.send(text: MessagesNote.join(trimmed, link).text, card: nil, replyingTo: nil, in: id)
            sent.append(ChatSend(conversation: id, message: message, name: summary.title))
        }
        Signposts.signposter.emitEvent(Signposts.messagesSendPageSent)
        onSent(sent)
    }
}

/// Grows the presented sheet to its large detent (a phone; a wide screen's sheet has one size).
@MainActor
private final class SheetExpander {
    weak var host: UIViewController?

    func expand() {
        guard let sheet = host?.sheetPresentationController, sheet.selectedDetentIdentifier != .large else { return }
        sheet.animateChanges { sheet.selectedDetentIdentifier = .large }
    }
}

/// A face in the grid: the person's picture (Messages' shared avatar, so a friend's photo shows
/// once it is on this phone), a group's two people overlapping, and when picked the accent ring
/// and a check on its edge.
private struct SendAvatar: View {
    let summary: ChatSummary
    let picked: Bool

    var body: some View {
        let side = ShareGrid.avatarSide
        let outset = ShareGrid.ringGap + ShareGrid.ringWidth
        faces(side: side)
            .frame(width: side, height: side)
            .overlay {
                Circle()
                    .strokeBorder(Style.accent, lineWidth: ShareGrid.ringWidth)
                    .padding(-outset)
                    .opacity(picked ? 1 : 0)
            }
            .overlay(alignment: .bottomTrailing) {
                if picked {
                    Image(glyph: .checked)
                        .font(.system(size: ShareGrid.checkSide, weight: .semibold))
                        .symbolRenderingMode(.palette)
                        .foregroundStyle(Color.white, Style.accent)
                        .background(Circle().fill(Color(uiColor: Palette.background)).padding(-2))
                        .offset(x: outset - 2, y: outset - 2)
                        .transition(.opacity)
                }
            }
            .padding(outset)
            .accessibilityHidden(true)
    }

    @ViewBuilder private func faces(side: CGFloat) -> some View {
        // A group with a photo shows it; without one, its two people as before.
        if summary.isGroup, summary.people.count >= 2, ProfilePhotos.shared.file(forGroup: summary.id.uuidString) == nil {
            let face = side * ShareGrid.groupFaceScale
            ZStack(alignment: .topLeading) {
                ChatAvatar(person: summary.people[1]).frame(width: face, height: face)
                ChatAvatar(person: summary.people[0])
                    .frame(width: face, height: face)
                    .background(Circle().fill(Color(uiColor: Palette.background)).padding(-ShareGrid.groupFaceRing))
                    .offset(x: side - face, y: side - face)
            }
            .frame(width: side, height: side, alignment: .topLeading)
        } else {
            ChatAvatar(summary: summary)
        }
    }
}

/// A tile under the finger gives `Motion.pressScale` on `quick` (docs/ui-motion.md): feedback,
/// not a bounce; nothing moves under Reduce Motion.
private struct SendTileStyle: ButtonStyle {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed && !reduceMotion ? Motion.pressScale : 1)
            .animation(Motion.quick, value: configuration.isPressed)
    }
}

/// The page's card in the Send in Plain sheet: its mark, title and address, the picture when it
/// has landed.
private struct SendCardPreview: View {
    let card: PostCard
    @State private var picture: UIImage?
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        HStack(spacing: Spacing.m) {
            ZStack {
                RoundedRectangle(cornerRadius: Radius.large, style: .continuous).fill(Color(uiColor: Palette.iconLetterFill))
                if let picture {
                    Image(uiImage: picture).resizable().scaledToFill().transition(.opacity)
                } else {
                    Image(systemName: card.markSymbol).foregroundStyle(Style.inkSecondary)
                }
            }
            .frame(width: 52, height: 52)
            .clipShape(RoundedRectangle(cornerRadius: Radius.large, style: .continuous))
            VStack(alignment: .leading, spacing: 2) {
                // At the accessibility sizes the card is one line: the picker is what matters.
                Text(card.authorName ?? card.title ?? ChatCardLayout.cardKind(card))
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(typeSize.isAccessibilitySize ? 1 : 2)
                if !typeSize.isAccessibilitySize {
                    Text(ChatCardLayout.addressText(card.url))
                        .font(.footnote)
                        .foregroundStyle(Style.inkSecondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }
            Spacer(minLength: 0)
        }
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("sendPage.card")
        .task(id: card.imageData) {
            guard let data = card.imageData else { return }
            let image = await Task.detached { ChatPictures.decodeSmall(data, maxPixels: 200) }.value
            withAnimation(Motion.crossfadeAnimation) { picture = image }
        }
    }
}
#endif
