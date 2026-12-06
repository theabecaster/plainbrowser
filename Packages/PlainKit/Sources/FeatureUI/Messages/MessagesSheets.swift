#if os(iOS)
import BrowserCore
import DesignSystem
import PerfSignposts
import SwiftUI
import UIKit

// Messages' low-frequency screens, in SwiftUI on Plain's paper sheets (AGENTS.md: SwiftUI for
// low-frequency screens): a conversation's info, the people picker, and Send in Plain.

/// An avatar in a SwiftUI row.
struct ChatAvatar: UIViewRepresentable {
    var person: ChatPerson?
    var summary: ChatSummary?

    func makeUIView(context: Context) -> ChatAvatarView { ChatAvatarView() }

    func updateUIView(_ view: ChatAvatarView, context: Context) {
        if let summary { view.show(summary) } else if let person { view.show(person) }
    }
}

// MARK: - Info

/// A conversation's info sheet: who it is with, Mute, and for a group its name and members, Add
/// People, and Leave. The group's admin can also remove a member (`messages-placement.md`,
/// "Group info").
struct ChatInfoView: View {
    let model: any MessagesUIModel
    let conversation: UUID
    var onDone: () -> Void
    /// The conversation went away (left, deleted): the sheet closes and the list shows.
    var onGone: () -> Void
    /// Safety's items for this conversation (Report, and Block for a DM), read each time the
    /// sheet draws so Block follows the person's state.
    var moreActions: () -> [UIMenuElement] = { [] }

    @State private var name = ""
    @State private var isAdding = false
    @State private var confirmsLeave = false
    @State private var confirmsDelete = false
    @State private var removing: ChatMember?
    @State private var renamedTo: String?
    @FocusState private var nameFocused: Bool

    private var summary: ChatSummary? { model.summary(conversation) }

    var body: some View {
        let summary = summary
        let members = model.members(of: conversation)
        let canManage = model.capabilities.contains(.groups) && (members.first { $0.isMe }?.isAdmin ?? false)
        List {
            if let summary {
                Section {
                    VStack(spacing: Spacing.s) {
                        ChatAvatar(summary: summary)
                            .frame(width: 84, height: 84)
                            .accessibilityHidden(true)
                        Text(summary.title)
                            .font(.system(.title2, design: .serif).weight(.semibold))
                            .multilineTextAlignment(.center)
                        if summary.isGroup {
                            Text(MessagesWording.memberCount(summary.memberCount)).font(.subheadline).foregroundStyle(.secondary)
                        } else if let handle = summary.people.first?.handle {
                            Text("@\(handle)").font(.subheadline).foregroundStyle(.secondary)
                        }
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, Spacing.s)
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
                    .accessibilityElement(children: .combine)
                }
                if summary.isGroup, canManage {
                    Section {
                        TextField(MessagesWording.groupName, text: $name)
                            .focused($nameFocused)
                            .submitLabel(.done)
                            .onSubmit(rename)
                            .accessibilityIdentifier("chat.info.name")
                    } header: {
                        // Named, so the row reads as the place to rename the group, not a label.
                        Text(MessagesWording.groupName).foregroundStyle(.secondary)
                    }
                    .paperRows()
                }
                Section {
                    muteRow(summary)
                } footer: {
                    if summary.isGroup { Text(MessagesWording.mutedGroupNote).foregroundStyle(.secondary) }
                }
                .paperRows()
                if summary.isGroup, !members.isEmpty {
                    Section {
                        ForEach(members) { member in
                            memberRow(member, canRemove: canManage && !member.isMe)
                        }
                        if canManage, members.count < MessagesGroupLimit.members {
                            Button {
                                isAdding = true
                            } label: {
                                Label(MessagesWording.addPeople, systemImage: "plus.circle.fill")
                                    .foregroundStyle(Style.accent)
                            }
                            .accessibilityIdentifier("chat.info.add")
                        }
                    } header: {
                        Text(MessagesWording.members).foregroundStyle(.secondary)
                    }
                    .paperRows()
                }
                let more = Self.leaves(moreActions())
                if !more.isEmpty {
                    Section {
                        ForEach(more.indices, id: \.self) { index in
                            safetyRow(more[index])
                        }
                    }
                    .paperRows()
                }
                Section {
                    if summary.isGroup, model.capabilities.contains(.groups) {
                        // The paper sheet's ink would take the role's red: set it, as the
                        // Passport's Delete Account and Settings' Clear History and Data do.
                        Button(MessagesWording.leaveGroup, role: .destructive) { confirmsLeave = true }
                            .foregroundStyle(Style.destructive)
                            .accessibilityIdentifier("chat.info.leave")
                    } else if !summary.isGroup {
                        Button(String(localized: "Delete Conversation"), role: .destructive) { confirmsDelete = true }
                            .foregroundStyle(Style.destructive)
                            .accessibilityIdentifier("chat.info.delete")
                    }
                }
                .paperRows()
            }
        }
        .listStyle(.insetGrouped)
        .paperSheet()
        .sheetTitle(String(localized: "Info"), onDone: {
            rename()
            onDone()
        })
        .onAppear {
            name = summary?.title ?? ""
            Signposts.signposter.emitEvent(Signposts.messagesInfo, "open")
        }
        // A swipe down closes the sheet without Done: the new name still counts.
        .onDisappear(perform: rename)
        .sheet(isPresented: $isAdding) {
            PeoplePickerView(
                model: model, mode: .add(excluding: Set(members.map(\.id)), room: MessagesGroupLimit.members - max(members.count, summary?.memberCount ?? 0)),
                onCancel: { isAdding = false },
                onPick: { people, _ in
                    isAdding = false
                    Signposts.signposter.emitEvent(Signposts.messagesInfo, "add")
                    model.add(people, to: conversation)
                }
            )
        }
        .alert(MessagesWording.leaveGroup, isPresented: $confirmsLeave) {
            Button(MessagesWording.leaveGroup, role: .destructive) {
                Signposts.signposter.emitEvent(Signposts.messagesInfo, "leave")
                model.leave(conversation)
                onGone()
            }
            Button(MessagesWording.cancel, role: .cancel) {}
        } message: {
            Text(MessagesWording.leaveConfirm(summary?.title ?? ""))
        }
        .alert(String(localized: "Delete Conversation"), isPresented: $confirmsDelete) {
            Button(MessagesWording.delete, role: .destructive) {
                model.delete(conversation)
                onGone()
            }
            Button(MessagesWording.cancel, role: .cancel) {}
        } message: {
            Text(MessagesWording.deleteConfirm(summary?.title ?? ""))
        }
        .alert(
            removing.map { MessagesWording.removeConfirm($0.person.name) } ?? "",
            isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } })
        ) {
            Button(MessagesWording.remove, role: .destructive) {
                if let removing {
                    Signposts.signposter.emitEvent(Signposts.messagesInfo, "remove")
                    model.remove(removing.id, from: conversation)
                }
                removing = nil
            }
            Button(MessagesWording.cancel, role: .cancel) { removing = nil }
        }
    }

    /// One of safety's menu items as a row: it runs the item itself, so its sheet or its
    /// confirmation shows over this one.
    private func safetyRow(_ action: UIAction) -> some View {
        let destructive = action.attributes.contains(.destructive)
        return Button(role: destructive ? .destructive : nil) {
            action.performWithSender(nil, target: nil)
        } label: {
            Label {
                Text(action.title).foregroundStyle(destructive ? Style.destructive : Style.ink)
            } icon: {
                if let image = action.image {
                    Image(uiImage: image.withRenderingMode(.alwaysTemplate)).foregroundStyle(destructive ? Style.destructive : Style.ink)
                }
            }
        }
        .accessibilityIdentifier("chat.info." + (action.accessibilityIdentifier ?? action.title))
    }

    /// The actions in a list of menu elements, submenus flattened.
    static func leaves(_ elements: [UIMenuElement]) -> [UIAction] {
        elements.flatMap { element -> [UIAction] in
            if let action = element as? UIAction { return [action] }
            if let menu = element as? UIMenu { return leaves(menu.children) }
            return []
        }
    }

    private func rename() {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let summary, summary.isGroup, !trimmed.isEmpty, trimmed != summary.title, trimmed != renamedTo else { return }
        // Done, Return and the sheet's close may each ask: the name goes once.
        renamedTo = trimmed
        model.rename(conversation, to: trimmed)
    }

    @ViewBuilder private func muteRow(_ summary: ChatSummary) -> some View {
        if summary.isMuted() {
            Button {
                model.setMute(nil, for: conversation)
            } label: {
                Label(MessagesWording.unmute, systemImage: "bell").foregroundStyle(Style.ink)
            }
            .accessibilityIdentifier("chat.info.unmute")
        } else {
            Menu {
                ForEach(ChatMute.allCases, id: \.self) { mute in
                    Button(MessagesWording.mute(mute)) { model.setMute(mute, for: conversation) }
                }
            } label: {
                Label(MessagesWording.mute, systemImage: "bell.slash").foregroundStyle(Style.ink)
            }
            .accessibilityIdentifier("chat.info.mute")
        }
    }

    private func memberRow(_ member: ChatMember, canRemove: Bool) -> some View {
        HStack(spacing: Spacing.m) {
            ChatAvatar(person: member.person).frame(width: 36, height: 36).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 1) {
                Text(member.isMe ? MessagesWording.youName : member.person.name)
                Text("@\(member.person.handle)").font(.footnote).foregroundStyle(.secondary)
            }
            Spacer(minLength: Spacing.s)
            if member.isAdmin {
                Text(MessagesWording.admin).font(.footnote).foregroundStyle(.secondary)
            }
        }
        .accessibilityElement(children: .combine)
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            if canRemove {
                Button(MessagesWording.remove, role: .destructive) { removing = member }
            }
        }
        .contextMenu {
            if canRemove {
                Button(MessagesWording.remove, systemImage: "person.badge.minus", role: .destructive) { removing = member }
            }
        }
    }
}

/// The group size the picker stops at (`messages.md` §5: up to 32 members).
nonisolated enum MessagesGroupLimit {
    static let members = 32
}

// MARK: - People picker

/// Picks people: for a new conversation (one person opens the conversation with them, several
/// make a group with an optional name) or to add to a group.
struct PeoplePickerView: View {
    enum Mode: Equatable {
        case new
        /// `room`: how many more the group holds.
        case add(excluding: Set<UUID>, room: Int)
    }

    let model: any MessagesUIModel
    var mode: Mode = .new
    var onCancel: () -> Void
    /// New Message's way to someone who is not a friend yet: the Passport's Add a Friend. Nil
    /// where the Passport's flow is not connected, and in Add People.
    var onAddFriend: (() -> Void)?
    /// The people picked and, for a new group, its name.
    var onPick: ([UUID], String?) -> Void

    @State private var query = ""
    @State private var picked: [UUID] = []
    @State private var groupName = ""
    @FocusState private var searchFocused: Bool

    private var candidates: [ChatPerson] {
        let excluded: Set<UUID> = if case .add(let excluding, _) = mode { excluding } else { [] }
        return model.friends.filter { person in
            !excluded.contains(person.id) && (query.isEmpty || person.name.localizedCaseInsensitiveContains(query)
                || person.handle.localizedCaseInsensitiveContains(query))
        }
    }

    private var allowsSeveral: Bool { model.capabilities.contains(.groups) }

    /// How many may be picked: a new group holds the user and 31 more; a group being added to,
    /// what room it has left.
    private var maxPicks: Int {
        switch mode {
        case .new: MessagesGroupLimit.members - 1
        case .add(_, let room): max(0, room)
        }
    }

    private var isFull: Bool { picked.count >= maxPicks }

    private func cannotPick(_ id: UUID) -> Bool { isFull && !picked.contains(id) && (allowsSeveral || mode != .new) }

    var body: some View {
        let friends = candidates
        List {
            SheetSearchRow(prompt: MessagesWording.to, text: $query, focus: $searchFocused, identifier: "messages.people.search")
            if mode == .new, picked.count > 1 {
                Section {
                    TextField(MessagesWording.groupNameOptional, text: $groupName)
                        // The last thing to type before the people are picked: Return closes the
                        // keyboard; the sheet's button starts the group.
                        .submitLabel(.done)
                        .accessibilityIdentifier("messages.people.groupName")
                }
                .paperRows()
            }
            // The person to write to may not be a friend yet: the way to add one is right here,
            // not only on the empty list.
            if mode == .new, query.isEmpty, let onAddFriend {
                Section {
                    Button {
                        Signposts.signposter.emitEvent(Signposts.messagesNew, "addFriend")
                        onAddFriend()
                    } label: {
                        Label {
                            Text(MessagesWording.addFriend).foregroundStyle(Style.accent)
                        } icon: {
                            Image(systemName: "person.badge.plus").foregroundStyle(Style.accent)
                        }
                    }
                    .accessibilityIdentifier("messages.people.addFriend")
                }
                .paperRows()
            }
            Section {
                ForEach(friends) { person in
                    Button {
                        toggle(person.id)
                    } label: {
                        HStack(spacing: Spacing.m) {
                            ChatAvatar(person: person).frame(width: 40, height: 40).accessibilityHidden(true)
                            VStack(alignment: .leading, spacing: 1) {
                                Text(person.name).foregroundStyle(Style.ink)
                                Text("@\(person.handle)").font(.footnote).foregroundStyle(Style.inkSecondary)
                            }
                            Spacer(minLength: Spacing.s)
                            if allowsSeveral || mode != .new {
                                Image(systemName: picked.contains(person.id) ? "checkmark.circle.fill" : "circle")
                                    .font(.title3)
                                    .foregroundStyle(picked.contains(person.id) ? Style.accent : Style.inkSecondary.opacity(0.5))
                                    .contentTransition(.symbolEffect(.replace))
                            }
                        }
                    }
                    .accessibilityAddTraits(picked.contains(person.id) ? .isSelected : [])
                    .accessibilityIdentifier("messages.people.row")
                    // Full: the people not picked can't be, and look it.
                    .disabled(cannotPick(person.id))
                    .opacity(cannotPick(person.id) ? 0.45 : 1)
                }
            } footer: {
                if isFull, allowsSeveral || mode != .new, !friends.isEmpty {
                    Text(MessagesWording.groupFull).foregroundStyle(.secondary)
                        .accessibilityIdentifier("messages.people.full")
                }
            }
            .paperRows()
        }
        .listStyle(.insetGrouped)
        .overlay {
            if friends.isEmpty, !(mode == .new && query.isEmpty && onAddFriend != nil) {
                PaperEmptyState(
                    message: query.isEmpty ? MessagesWording.noFriends : MessagesWording.noMatches, systemImage: "person.2"
                )
            }
        }
        .paperSheet()
        .sheetTitle(mode == .new ? MessagesWording.newMessage : MessagesWording.addPeople) {
            Button(MessagesWording.cancel, action: onCancel)
                .buttonStyle(SheetHeaderButtonStyle(alignment: .leading))
                .accessibilityIdentifier("messages.people.cancel")
        } trailing: {
            Button(confirmTitle) { onPick(picked, groupName.isEmpty ? nil : groupName) }
                .buttonStyle(SheetHeaderButtonStyle(font: .headline, alignment: .trailing))
                .disabled(picked.isEmpty)
                .accessibilityIdentifier("messages.people.confirm")
        }
        .onAppear { Signposts.signposter.emitEvent(Signposts.messagesNew, "open") }
    }

    private var confirmTitle: String {
        switch mode {
        case .add: MessagesWording.add
        case .new: picked.count > 1 ? MessagesWording.create : MessagesWording.start
        }
    }

    private func toggle(_ id: UUID) {
        // Where groups cannot be made, a tap on a person is the choice.
        if mode == .new, !allowsSeveral { return onPick([id], nil) }
        if let index = picked.firstIndex(of: id) {
            picked.remove(at: index)
        } else if picked.count < maxPicks {
            picked.append(id)
        }
    }
}

// MARK: - Send in Plain

/// Send in Plain: the page as its card, who gets it, a line to go with it, and an explicit Send
/// (`messages-placement.md`, "Composer"). Recent conversations lead as avatars; every
/// conversation is in the list under them. Send is live as soon as someone is picked: the card
/// never gates a send.
/// One message Send in Plain handed to the outbox: where, which, and the conversation's name.
nonisolated public struct ChatSend: Hashable, Sendable {
    public var conversation: UUID
    public var message: UUID
    public var name: String
}

public struct SendPageView: View {
    let model: any MessagesUIModel
    let url: URL
    let title: String?
    var onCancel: () -> Void
    /// Handed to the outbox: what went where. Whoever shows the sheet says "Sent" once they left.
    var onSent: ([ChatSend]) -> Void

    @State private var card: PostCard
    @State private var picked: [UUID] = []
    @State private var text = ""
    @State private var query = ""
    @Environment(\.dynamicTypeSize) private var typeSize

    /// The card is ready and stays as it is (a Site Comment's): nothing is fetched for it.
    private let isCardFixed: Bool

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

    /// The sheet, ready to present: paper, a medium and a large detent.
    public static func makeController(
        model: any MessagesUIModel, url: URL, title: String?, card: PostCard? = nil, onCancel: @escaping () -> Void,
        onSent: @escaping ([ChatSend]) -> Void
    ) -> UIViewController {
        let host = UIHostingController(rootView: NavigationStack {
            SendPageView(model: model, url: url, title: title, card: card, onCancel: onCancel, onSent: onSent)
        })
        host.view.backgroundColor = .clear
        host.modalPresentationStyle = .pageSheet
        if let presentation = host.sheetPresentationController {
            presentation.detents = [.medium(), .large()]
            // At the accessibility text sizes half the screen holds the card and little else:
            // the sheet opens tall, so who to send to is on screen from the start.
            if UITraitCollection.current.preferredContentSizeCategory.isAccessibilityCategory {
                presentation.selectedDetentIdentifier = .large
            }
            presentation.prefersGrabberVisible = true
        }
        return host
    }

    /// Where something can be sent: not a group this account left or can't verify.
    private var sendable: [ChatSummary] { model.conversations.filter { !$0.isReadOnly } }

    private var conversations: [ChatSummary] {
        sendable.filter { query.isEmpty || ConversationListViewController.matches($0, query) }
    }

    /// A card carries only an https page (protocol §9 `card`): any other page goes as its link.
    private var sendsCard: Bool { card.url.scheme?.lowercased() == "https" }

    public var body: some View {
        let all = conversations
        let recent = Array(sendable.prefix(8))
        List {
            Section {
                SendCardPreview(card: card)
                    .listRowInsets(EdgeInsets(top: Spacing.s, leading: Spacing.m, bottom: Spacing.s, trailing: Spacing.m))
                TextField(MessagesWording.addMessage, text: $text, axis: .vertical)
                    .lineLimit(typeSize.isAccessibilitySize ? 1...3 : 1...5)
                    .accessibilityIdentifier("sendPage.message")
            }
            .paperRows()
            if query.isEmpty, recent.count > 1 {
                Section {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(alignment: .top, spacing: Spacing.m) {
                            ForEach(recent) { summary in
                                recentTile(summary)
                            }
                        }
                        .padding(.horizontal, Spacing.xs)
                        .padding(.vertical, Spacing.xs)
                    }
                    .listRowInsets(EdgeInsets())
                    .listRowBackground(Color.clear)
                }
            }
            Section {
                SheetSearchRow(prompt: MessagesWording.search, text: $query, identifier: "sendPage.search")
                ForEach(all) { summary in
                    Button {
                        toggle(summary.id)
                    } label: {
                        HStack(spacing: Spacing.m) {
                            ChatAvatar(summary: summary).frame(width: 36, height: 36).accessibilityHidden(true)
                            Text(summary.title).foregroundStyle(Style.ink)
                            Spacer(minLength: Spacing.s)
                            Image(systemName: picked.contains(summary.id) ? "checkmark.circle.fill" : "circle")
                                .font(.title3)
                                .foregroundStyle(picked.contains(summary.id) ? Style.accent : Style.inkSecondary.opacity(0.5))
                                .contentTransition(.symbolEffect(.replace))
                        }
                    }
                    .accessibilityAddTraits(picked.contains(summary.id) ? .isSelected : [])
                    .accessibilityLabel(MessagesWording.sendToName(summary.title))
                    .accessibilityIdentifier("sendPage.row")
                }
                .paperRows()
            }
        }
        .listStyle(.insetGrouped)
        // One tight gap between the card, the recents and the list: the list starts higher.
        .listSectionSpacing(Spacing.l)
        .overlay {
            if sendable.isEmpty {
                PaperEmptyState(message: MessagesWording.emptyList, systemImage: "bubble.left.and.bubble.right")
            }
        }
        .paperSheet()
        .sheetTitle(MessagesWording.sendTo) {
            Button(MessagesWording.cancel, action: onCancel)
                .buttonStyle(SheetHeaderButtonStyle(alignment: .leading))
                .accessibilityIdentifier("sendPage.cancel")
        } trailing: {
            Button(MessagesWording.send, action: send)
                .buttonStyle(SheetHeaderButtonStyle(font: .headline, alignment: .trailing))
                .disabled(picked.isEmpty)
                .accessibilityIdentifier("sendPage.send")
        }
        .task {
            // The card's text, then its picture, as they are read. The basic card stands meanwhile.
            guard !isCardFixed, sendsCard else { return }
            if let built = await model.card(for: url, textReady: { card = $0 }) { card = built }
        }
    }

    private func recentTile(_ summary: ChatSummary) -> some View {
        let isPicked = picked.contains(summary.id)
        return Button {
            toggle(summary.id)
        } label: {
            VStack(spacing: Spacing.xs) {
                ChatAvatar(summary: summary)
                    .frame(width: 56, height: 56)
                    .overlay {
                        Circle().strokeBorder(Style.accent, lineWidth: isPicked ? 2.5 : 0).padding(-4)
                    }
                    .overlay(alignment: .bottomTrailing) {
                        if isPicked {
                            Image(systemName: "checkmark.circle.fill")
                                .font(.body)
                                .foregroundStyle(.white, Style.accent)
                                .offset(x: 4, y: 4)
                                .transition(.scale.combined(with: .opacity))
                        }
                    }
                    .padding(4)
                Text(summary.isGroup ? summary.title : (summary.title.split(separator: " ").first.map(String.init) ?? summary.title))
                    .font(.caption)
                    .foregroundStyle(Style.ink)
                    .lineLimit(1)
            }
            .frame(width: 72)
        }
        .buttonStyle(.plain)
        .animation(.snappy(duration: 0.2), value: isPicked)
        .accessibilityLabel(MessagesWording.sendToName(summary.title))
        .accessibilityAddTraits(isPicked ? .isSelected : [])
        .accessibilityIdentifier("sendPage.recent")
    }

    private func toggle(_ id: UUID) {
        if let index = picked.firstIndex(of: id) { picked.remove(at: index) } else { picked.append(id) }
    }

    private func send() {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let link = card.url.absoluteString
        var sent: [ChatSend] = []
        // Each conversation gets its own message: nothing tells one of them about the others.
        for id in picked {
            let message = sendsCard
                ? model.send(text: trimmed, card: card, replyingTo: nil, in: id)
                : model.send(text: trimmed.isEmpty ? link : trimmed + "\n" + link, card: nil, replyingTo: nil, in: id)
            sent.append(ChatSend(conversation: id, message: message, name: model.summary(id)?.title ?? ""))
        }
        Signposts.signposter.emitEvent(Signposts.messagesSendPageSent)
        onSent(sent)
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
                    Image(systemName: MessageCardView.symbol(for: card.platform)).foregroundStyle(Style.inkSecondary)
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
            withAnimation(.easeInOut(duration: Motion.crossfadeDuration)) { picture = image }
        }
    }
}
#endif
