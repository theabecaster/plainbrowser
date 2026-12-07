#if os(iOS)
import BrowserCore
import DesignSystem
import Messages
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
    /// Add People's Add Friends row: Add Friends over the picker.
    var onAddFriend: (() -> Void)?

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
                            // Back in the field is a new try: a rename that did not go through
                            // can be sent again with the same name (review §4).
                            .onChange(of: nameFocused) { _, focused in if focused { renamedTo = nil } }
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
                onAddFriend: onAddFriend,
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

/// What a tap in the people picker does (owner, 2026-12-06): in New Message one person opens the
/// conversation with them at once, as in iMessage. A group is its own step: New Group turns the
/// rows into checkmarks, and Create makes it from two or more people. Add People picks as many
/// as the group has room for. Pure, so the routing is tested without a screen.
nonisolated struct PeoplePicking: Equatable, Sendable {
    enum Mode: Equatable, Sendable {
        case new
        /// `room`: how many more the group holds.
        case add(excluding: Set<UUID>, room: Int)
    }

    enum Outcome: Equatable, Sendable {
        /// New Message, one person: their conversation opens.
        case open(UUID)
        /// The person was picked or unpicked.
        case toggled
        /// Full: nothing changed.
        case refused
    }

    var mode: Mode
    /// Groups can be made here (`ChatCapabilities.groups`).
    var allowsGroups: Bool
    /// New Message's group step is on.
    private(set) var isGroup = false
    private(set) var picked: [UUID] = []

    init(mode: Mode, allowsGroups: Bool) {
        self.mode = mode
        self.allowsGroups = allowsGroups
    }

    /// The checkmarks show: New Group, and Add People.
    var picksSeveral: Bool { mode != .new || isGroup }

    /// New Message offers New Group: groups can be made, and the step is not on yet.
    var offersGroup: Bool { mode == .new && allowsGroups && !isGroup }

    /// How many may be picked: a new group holds the user and 31 more; a group being added to,
    /// what room it has left.
    var maxPicks: Int {
        switch mode {
        case .new: MessagesGroupLimit.members - 1
        case .add(_, let room): max(0, room)
        }
    }

    var isFull: Bool { picksSeveral && picked.count >= maxPicks }

    func cannotPick(_ id: UUID) -> Bool { isFull && !picked.contains(id) }

    /// Create needs two people besides the user (one is a conversation, not a group); Add needs one.
    var canConfirm: Bool {
        switch mode {
        case .new: isGroup && picked.count >= 2
        case .add: !picked.isEmpty
        }
    }

    /// Return on the group's name makes the group once Create can (owner, 2026-12-05: Return
    /// performs the form's action). Before two people are picked it only closes the keyboard.
    var returnCreates: Bool { mode == .new && canConfirm }

    mutating func tap(_ id: UUID) -> Outcome {
        guard picksSeveral else { return .open(id) }
        if let index = picked.firstIndex(of: id) {
            picked.remove(at: index)
            return .toggled
        }
        guard picked.count < maxPicks else { return .refused }
        picked.append(id)
        return .toggled
    }

    mutating func startGroup() {
        guard offersGroup else { return }
        isGroup = true
    }

    /// Back from New Group to New Message: the picks go with the step.
    mutating func leaveGroup() {
        isGroup = false
        picked = []
    }
}

/// Picks people: for a new conversation (a tap opens the conversation with that person; New
/// Group picks several and names them) or to add to a group.
struct PeoplePickerView: View {
    typealias Mode = PeoplePicking.Mode

    let model: any MessagesUIModel
    var mode: Mode = .new
    var onCancel: () -> Void
    /// The way to someone who is not a friend yet: Add Friends, over this sheet (closing it comes
    /// back here). Nil where the Passport's flow is not connected.
    var onAddFriend: (() -> Void)?
    /// New Message's "Add @ben" for a typed username that is no friend: Add Friends with it found.
    var onFind: ((String) -> Void)?
    /// Add People: the people picked.
    var onPick: ([UUID], String?) -> Void = { _, _ in }
    /// New Message: makes the conversation (one person) or the group (several, with its name),
    /// and is true once it exists and opens. False: the picks and the name stay for another try,
    /// and the failure line says why.
    var onStart: (([UUID], String?) async -> Bool)?

    @State private var query = ""
    @State private var picking: PeoplePicking
    @State private var groupName = ""
    /// The conversation being made: the row tapped (one person), or the group.
    @State private var starting: Starting?
    @FocusState private var searchFocused: Bool

    private enum Starting: Equatable { case person(UUID), group }

    init(
        model: any MessagesUIModel, mode: Mode = .new, onCancel: @escaping () -> Void, onAddFriend: (() -> Void)? = nil,
        onFind: ((String) -> Void)? = nil,
        onPick: @escaping ([UUID], String?) -> Void = { _, _ in }, onStart: (([UUID], String?) async -> Bool)? = nil
    ) {
        self.model = model
        self.mode = mode
        self.onCancel = onCancel
        self.onAddFriend = onAddFriend
        self.onFind = onFind
        self.onPick = onPick
        self.onStart = onStart
        _picking = State(initialValue: PeoplePicking(mode: mode, allowsGroups: model.capabilities.contains(.groups)))
    }

    /// Friends, and for a group the people asked who have not answered yet: a group invite
    /// reaches them as a request (api §8; docs/research/add-friends-redesign.md §3.5).
    private var candidates: [ChatPerson] {
        let excluded: Set<UUID> = if case .add(let excluding, _) = mode { excluding } else { [] }
        let people = picking.picksSeveral ? model.friends + model.requested.filter { asked in !model.friends.contains { $0.id == asked.id } } : model.friends
        return people.filter { person in
            !excluded.contains(person.id) && (query.isEmpty || person.name.localizedCaseInsensitiveContains(query)
                || person.handle.localizedCaseInsensitiveContains(query))
        }
    }

    var body: some View {
        let friends = candidates
        List {
            SheetSearchRow(prompt: MessagesWording.to, text: $query, focus: $searchFocused, identifier: "messages.people.search")
            if picking.isGroup {
                Section {
                    TextField(MessagesWording.groupNameOptional, text: $groupName)
                        // Return is Create once two people are picked; before that it closes the
                        // keyboard, and the line under the field says what Create waits for.
                        .submitLabel(.done)
                        .onSubmit { if picking.returnCreates, starting == nil { confirm() } }
                        .accessibilityIdentifier("messages.people.groupName")
                } footer: {
                    // What Create waits for, then how many are picked: one line that stays.
                    Text(picking.picked.count < 2 ? MessagesWording.pickTwo : MessagesWording.picked(picking.picked.count))
                        .foregroundStyle(Style.inkSecondary)
                        .contentTransition(.numericText())
                        .accessibilityIdentifier("messages.people.pickTwo")
                }
                .paperRows()
            }
            // Someone who is not a friend yet, and a group: the two ways on from a plain pick,
            // right here (not only on the empty list).
            if query.isEmpty, picking.offersGroup || (!picking.isGroup && onAddFriend != nil) {
                Section {
                    if picking.offersGroup, model.friends.count >= 2 {
                        Button {
                            Signposts.signposter.emitEvent(Signposts.messagesNew, "group")
                            withAnimation(Motion.prefersCrossfade ? .easeInOut(duration: Motion.crossfadeDuration) : .snappy(duration: 0.25)) {
                                picking.startGroup()
                            }
                        } label: { actionLabel(MessagesWording.newGroup, "person.3") }
                        .accessibilityIdentifier("messages.people.newGroup")
                    }
                    if let onAddFriend {
                        Button {
                            Signposts.signposter.emitEvent(Signposts.messagesNew, "addFriend")
                            onAddFriend()
                        } label: { actionLabel(MessagesWording.addFriend, "person.badge.plus") }
                        .accessibilityIdentifier("messages.people.addFriend")
                    }
                }
                .paperRows()
            }
            if let handle = findableHandle(among: friends), let onFind {
                Section {
                    Button {
                        Signposts.signposter.emitEvent(Signposts.messagesNew, "find")
                        onFind(handle)
                    } label: { actionLabel(AddFriendsWording.addHandle(handle), "person.badge.plus") }
                    .accessibilityIdentifier("messages.people.find")
                }
                .paperRows()
            }
            Section {
                ForEach(friends) { person in
                    personRow(person)
                }
            } footer: {
                if picking.isFull, !friends.isEmpty {
                    Text(MessagesWording.groupFull).foregroundStyle(.secondary)
                        .accessibilityIdentifier("messages.people.full")
                }
            }
            .paperRows()
        }
        .listStyle(.insetGrouped)
        .disabled(starting != nil)
        .overlay {
            if friends.isEmpty, !(query.isEmpty && onAddFriend != nil), findableHandle(among: friends) == nil {
                PaperEmptyState(
                    message: query.isEmpty ? MessagesWording.noFriends : MessagesWording.noMatches, systemImage: "person.2"
                )
            }
        }
        .paperSheet()
        .sheetTitle(title) {
            if picking.isGroup {
                // Back to New Message: one tap on a person opens their conversation again.
                Button {
                    withAnimation(Motion.prefersCrossfade ? .easeInOut(duration: Motion.crossfadeDuration) : .snappy(duration: 0.25)) {
                        picking.leaveGroup()
                        groupName = ""
                    }
                } label: { Label(MessagesWording.back, systemImage: "chevron.backward").labelStyle(.iconOnly) }
                .buttonStyle(SheetHeaderButtonStyle(font: .body.weight(.semibold), alignment: .leading))
                .disabled(starting != nil)
                .accessibilityIdentifier("messages.people.back")
            } else {
                Button(MessagesWording.cancel, action: onCancel)
                    .buttonStyle(SheetHeaderButtonStyle(alignment: .leading))
                    .accessibilityIdentifier("messages.people.cancel")
            }
        } trailing: {
            if picking.picksSeveral {
                Button(action: confirm) {
                    if starting == .group { ProgressView() } else { Text(confirmTitle) }
                }
                .buttonStyle(SheetHeaderButtonStyle(font: .headline, alignment: .trailing))
                .disabled(!picking.canConfirm || starting != nil)
                .accessibilityIdentifier("messages.people.confirm")
            }
        }
        .onAppear { Signposts.signposter.emitEvent(Signposts.messagesNew, "open") }
    }

    private var title: String {
        switch mode {
        case .add: MessagesWording.addPeople
        case .new: picking.isGroup ? MessagesWording.newGroup : MessagesWording.newMessage
        }
    }

    private var confirmTitle: String {
        switch mode {
        case .add: MessagesWording.add
        case .new: MessagesWording.create
        }
    }

    /// A typed username that could be someone new: valid, and no one listed has it exactly.
    private func findableHandle(among shown: [ChatPerson]) -> String? {
        guard case .new = mode, !picking.isGroup else { return nil }
        let handle = HandleRules.normalize(query)
        guard !handle.isEmpty, HandleRules.problem(handle) == nil || HandleRules.problem(handle) == .digitsOnly else { return nil }
        guard !model.friends.contains(where: { $0.handle == handle }), handle != model.me.handle else { return nil }
        return handle
    }

    private func actionLabel(_ title: String, _ symbol: String) -> some View {
        Label {
            Text(title).foregroundStyle(Style.accent)
        } icon: {
            Image(systemName: symbol).foregroundStyle(Style.accent)
        }
    }

    private func personRow(_ person: ChatPerson) -> some View {
        let isPicked = picking.picked.contains(person.id)
        return Button {
            tap(person.id)
        } label: {
            HStack(spacing: Spacing.m) {
                ChatAvatar(person: person).frame(width: 40, height: 40).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 1) {
                    Text(person.name).foregroundStyle(Style.ink)
                    Text(model.friends.contains { $0.id == person.id } ? "@\(person.handle)" : AddFriendsWording.stateLine(person.handle, AddFriendsWording.requested))
                        .font(.footnote).foregroundStyle(Style.inkSecondary)
                }
                Spacer(minLength: Spacing.s)
                if starting == .person(person.id) {
                    ProgressView()
                } else if picking.picksSeveral {
                    Image(systemName: isPicked ? "checkmark.circle.fill" : "circle")
                        .font(.title3)
                        .foregroundStyle(isPicked ? Style.accent : Style.inkSecondary.opacity(0.5))
                        .contentTransition(.symbolEffect(.replace))
                        .transition(.opacity.combined(with: .scale(scale: 0.6)))
                }
            }
        }
        .accessibilityAddTraits(isPicked ? .isSelected : [])
        // A plain pick opens the conversation: VoiceOver says where the tap goes.
        .accessibilityHint(picking.picksSeveral ? "" : MessagesWording.opensConversation)
        .accessibilityIdentifier("messages.people.row")
        // Full: the people not picked can't be, and look it.
        .disabled(picking.cannotPick(person.id))
        .opacity(picking.cannotPick(person.id) ? 0.45 : 1)
    }

    private func tap(_ id: UUID) {
        guard starting == nil else { return }
        switch picking.tap(id) {
        case .open(let person):
            start([person], name: nil, as: .person(person))
        case .toggled, .refused:
            break
        }
    }

    private func confirm() {
        switch mode {
        case .add: onPick(picking.picked, nil)
        case .new:
            guard picking.canConfirm else { return }
            let name = groupName.trimmingCharacters(in: .whitespacesAndNewlines)
            start(picking.picked, name: name.isEmpty ? nil : name, as: .group)
        }
    }

    /// The conversation is made with the sheet still up: a failure keeps the people and the name
    /// (review §4, "a failed group creation throws them away"), and its line shows over the sheet.
    private func start(_ people: [UUID], name: String?, as kind: Starting) {
        guard let onStart else { return onPick(people, name) }
        starting = kind
        Task {
            let started = await onStart(people, name)
            if !started { starting = nil }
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
    /// The note grew past what fits beside the link and was cut (review M7): said under it.
    @State private var noteCut = false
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
                    .onChange(of: text) { _, typed in fitNote(typed) }
                    .accessibilityIdentifier("sendPage.message")
            } footer: {
                if noteCut {
                    Text(MessagesWording.noteCut).foregroundStyle(Style.inkSecondary)
                        .accessibilityIdentifier("sendPage.noteCut")
                }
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

    /// What the note may hold: all of a message beside a card, else what is left beside the link,
    /// which goes in the same text and is never cut (review M7).
    private var noteRoom: Int { sendsCard ? MessagesTextLimit.scalars : MessagesNote.room(beside: card.url.absoluteString) }

    /// A note past its room is cut as it is typed or pasted, and the line under it says so.
    private func fitNote(_ typed: String) {
        guard typed.unicodeScalars.count > noteRoom else { return }
        text = MessagesNote.prefix(typed, scalars: noteRoom)
        if !noteCut {
            withAnimation(.easeInOut(duration: Motion.crossfadeDuration)) { noteCut = true }
            UIAccessibility.post(notification: .announcement, argument: MessagesWording.noteCut)
        }
    }

    private func send() {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let link = card.url.absoluteString
        var sent: [ChatSend] = []
        // Each conversation gets its own message: nothing tells one of them about the others.
        for id in picked {
            let message = sendsCard
                ? model.send(text: MessagesNote.prefix(trimmed, scalars: MessagesTextLimit.scalars), card: card, replyingTo: nil, in: id)
                : model.send(text: MessagesNote.join(trimmed, link).text, card: nil, replyingTo: nil, in: id)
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
