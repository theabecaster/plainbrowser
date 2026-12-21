#if os(iOS)
import BrowserCore
import DesignSystem
import Messages
import PerfSignposts
import SwiftUI
import UIKit

// Messages' low-frequency screens, in SwiftUI on Plain's paper sheets (AGENTS.md: SwiftUI for
// low-frequency screens): a conversation's info and the people picker. Send in Plain is in
// SendPageView.swift.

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

/// A conversation's Info (docs/research/chat-gallery-design.md §3): who it is with, a group's
/// name and members, Mute and Hide Media, then the chat's gallery, Media, Links and Files, in
/// one list (`ChatInfoViewController`). Report, Block and Leave Group or Delete Conversation are
/// the bar's ••• menu, opposite Done.
struct ChatInfoView: View {
    let model: any MessagesUIModel
    let conversation: UUID
    var onDone: () -> Void
    /// The conversation went away (left, deleted): the sheet closes and the list shows.
    var onGone: () -> Void
    /// Safety's items for this conversation (Report, and Block for a DM), read each time the
    /// menu opens so Block follows the person's state.
    var moreActions: () -> [UIMenuElement] = { [] }
    /// Safety's items for a group member's row (Report…, Block).
    var memberActions: (ChatMember) -> [UIMenuElement] = { _ in [] }
    /// Add People's Add Friends row: Add Friends over the picker.
    var onAddFriend: (() -> Void)?
    /// Where the first row of the gallery ends, in the window: the sheet opens to there
    /// (`InfoFold`).
    var onFold: ((CGFloat) -> Void)?
    /// The chat behind the sheet: its visit to hidden messages, Show in Chat, a link's tap.
    var host: (any ChatGalleryHost)?

    @State private var state: ChatInfoState

    init(
        model: any MessagesUIModel, conversation: UUID, onDone: @escaping () -> Void, onGone: @escaping () -> Void,
        moreActions: @escaping () -> [UIMenuElement] = { [] }, memberActions: @escaping (ChatMember) -> [UIMenuElement] = { _ in [] },
        onAddFriend: (() -> Void)? = nil, onFold: ((CGFloat) -> Void)? = nil, host: (any ChatGalleryHost)? = nil
    ) {
        self.model = model
        self.conversation = conversation
        self.onDone = onDone
        self.onGone = onGone
        self.moreActions = moreActions
        self.memberActions = memberActions
        self.onAddFriend = onAddFriend
        self.onFold = onFold
        self.host = host
        let state = ChatInfoState(model: model, conversation: conversation)
        state.memberActions = memberActions
        _state = State(initialValue: state)
    }

    var body: some View {
        let members = model.members(of: conversation)
        ChatInfoList(state: state, host: host, onFold: onFold)
            .ignoresSafeArea(.container, edges: .bottom)
            .paperSheet()
            // No word for the screen: the header below names the chat, and the bar takes the
            // name once it scrolls away (chat-details-design §4).
            .sheetTitle(state.summary?.title ?? "", shows: state.barShowsName, onDone: {
                state.rename()
                onDone()
            }) {
                moreMenu
            }
            .navigationDestination(isPresented: $state.showsMembers) { ChatMembersView(state: state) }
            .onAppear {
                Signposts.signposter.emitEvent(Signposts.messagesInfo, "open")
            }
            // A swipe down closes the sheet without Done: the new name still counts.
            .onDisappear { state.rename() }
            .sheet(isPresented: $state.isAdding) {
                PeoplePickerView(
                    model: model,
                    mode: .add(excluding: Set(members.map(\.id)), room: MessagesGroupLimit.members - max(members.count, state.summary?.memberCount ?? 0)),
                    onCancel: { state.isAdding = false },
                    onAddFriend: onAddFriend,
                    onPick: { people, _ in
                        state.isAdding = false
                        Signposts.signposter.emitEvent(Signposts.messagesInfo, "add")
                        model.add(people, to: conversation)
                    }
                )
            }
            .alert(MessagesWording.leaveGroup, isPresented: $state.confirmsLeave) {
                Button(MessagesWording.leaveGroup, role: .destructive) {
                    Signposts.signposter.emitEvent(Signposts.messagesInfo, "leave")
                    model.leave(conversation)
                    onGone()
                }
                Button(MessagesWording.cancel, role: .cancel) {}
            } message: {
                Text(MessagesWording.leaveConfirm(state.summary?.title ?? ""))
            }
            .alert(String(localized: "Delete Conversation"), isPresented: $state.confirmsDelete) {
                Button(MessagesWording.delete, role: .destructive) {
                    model.delete(conversation)
                    onGone()
                }
                Button(MessagesWording.cancel, role: .cancel) {}
            } message: {
                Text(MessagesWording.deleteConfirm(state.summary?.title ?? ""))
            }
    }

    /// The bar's •••: safety's items (Report, Block), then the chat's one destructive action,
    /// red and last. Shown while it holds anything.
    @ViewBuilder private var moreMenu: some View {
        if let summary = state.summary {
            let leaves = summary.isGroup ? model.capabilities.contains(.groups) : true
            Menu {
                ForEach(Array(Self.leaves(moreActions()).enumerated()), id: \.offset) { _, action in
                    let destructive = action.attributes.contains(.destructive)
                    Button(role: destructive ? .destructive : nil) {
                        action.performWithSender(nil, target: nil)
                    } label: {
                        if let image = action.image {
                            Label { Text(action.title) } icon: { Image(uiImage: image) }
                        } else {
                            Text(action.title)
                        }
                    }
                    .accessibilityIdentifier("chat.info." + (action.accessibilityIdentifier ?? action.title))
                }
                if leaves {
                    Section {
                        if summary.isGroup {
                            Button(MessagesWording.leaveGroup, systemImage: "rectangle.portrait.and.arrow.right", role: .destructive) {
                                state.confirmsLeave = true
                            }
                            .accessibilityIdentifier("chat.info.leave")
                        } else {
                            Button(String(localized: "Delete Conversation"), systemImage: "trash", role: .destructive) { state.confirmsDelete = true }
                                .accessibilityIdentifier("chat.info.delete")
                        }
                    }
                }
            } label: {
                Label(MessagesWording.more, systemImage: "ellipsis").labelStyle(.iconOnly)
            }
            .buttonStyle(SheetHeaderButtonStyle(font: .body.weight(.semibold), alignment: .leading))
            .accessibilityIdentifier("chat.info.more")
        }
    }

    /// The actions in a list of menu elements, submenus flattened.
    static func leaves(_ elements: [UIMenuElement]) -> [UIAction] {
        elements.flatMap { element -> [UIAction] in
            if let action = element as? UIAction { return [action] }
            if let menu = element as? UIMenu { return leaves(menu.children) }
            return []
        }
    }
}

/// The UIKit list inside Info's sheet.
struct ChatInfoList: UIViewControllerRepresentable {
    let state: ChatInfoState
    let host: (any ChatGalleryHost)?
    let onFold: ((CGFloat) -> Void)?

    func makeUIViewController(context: Context) -> ChatInfoViewController {
        ChatInfoViewController(state: state, host: host, onFold: onFold)
    }

    func updateUIViewController(_ controller: ChatInfoViewController, context: Context) {}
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
    @State private var startTask: Task<Void, Never>?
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

    /// Who the picker offers: for a group or Add Members, friends and the people asked who have
    /// not answered yet; for a new conversation with one person, friends and Plain Team while it
    /// can be reached, so its chat comes back after a delete (lead, 2026-12-16: never
    /// "Add @plain.team"). Plain Team is never offered for a group.
    nonisolated static func offered(
        friends: [ChatPerson], requested: [ChatPerson], plainTeam: ChatPerson?, plainTeamID: UUID?, picksSeveral: Bool
    ) -> [ChatPerson] {
        // Plain Team is a friend while its chat exists: taken out of every list, then offered
        // only as itself, for a chat with one person, while it can be reached (Codex, 2026-12-16).
        let teamID = plainTeamID ?? plainTeam?.id
        let people = friends.filter { $0.id != teamID }
        if picksSeveral { return people + requested.filter { asked in asked.id != teamID && !people.contains { $0.id == asked.id } } }
        return people + (plainTeam.map { [$0] } ?? [])
    }

    /// Friends, and for a group the people asked who have not answered yet: a group invite
    /// reaches them as a request (api §8; docs/research/add-friends-redesign.md §3.5).
    private var candidates: [ChatPerson] {
        let excluded: Set<UUID> = if case .add(let excluding, _) = mode { excluding } else { [] }
        let people = Self.offered(
            friends: model.friends, requested: model.requested, plainTeam: model.plainTeamPerson, plainTeamID: model.plainTeamID,
            picksSeveral: picking.picksSeveral
        )
        // A typed "@plain.team" finds it as "plain.team" does.
        let handleQuery = HandleRules.normalize(query)
        return people.filter { person in
            !excluded.contains(person.id) && (query.isEmpty || person.name.localizedCaseInsensitiveContains(query)
                || (!handleQuery.isEmpty && person.handle.localizedCaseInsensitiveContains(handleQuery))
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
                            withAnimation(Motion.orCrossfade(Motion.content)) {
                                picking.startGroup()
                            }
                        } label: { actionLabel(MessagesWording.newGroup, Glyph.group.rawValue) }
                        .accessibilityIdentifier("messages.people.newGroup")
                    }
                    if let onAddFriend {
                        Button {
                            Signposts.signposter.emitEvent(Signposts.messagesNew, "addFriend")
                            onAddFriend()
                        } label: { actionLabel(MessagesWording.addFriend, Glyph.addFriend.rawValue) }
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
                    } label: { actionLabel(AddFriendsWording.addHandle(handle), Glyph.addFriend.rawValue) }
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
                    withAnimation(Motion.orCrossfade(Motion.content)) {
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
        // Closed while a chat is being made: its wait ends, and nothing shows over another screen.
        .onDisappear { startTask?.cancel() }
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
        guard !model.friends.contains(where: { $0.handle == handle }), handle != model.me.handle,
              model.plainTeamPerson?.handle != handle else { return nil }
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
                    Text(model.friends.contains { $0.id == person.id } || person.id == model.plainTeamPerson?.id
                         ? "@\(person.handle)" : AddFriendsWording.stateLine(person.handle, AddFriendsWording.requested))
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
        startTask = Task {
            let started = await onStart(people, name)
            if !started { starting = nil }
        }
    }
}

#endif
