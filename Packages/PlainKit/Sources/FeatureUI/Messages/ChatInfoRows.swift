#if os(iOS)
import BrowserCore
import DesignSystem
import Messages
import PerfSignposts
import SwiftUI
import UIKit

// Info's rows (docs/research/chat-gallery-design.md §3): SwiftUI views hosted in the UIKit list
// (`ChatInfoViewController`), and the state they share with the sheet around them.

/// What Info's rows, its bar and its alerts share: the name being typed, Hide Media's answer on
/// its way, and the questions up.
@MainActor
@Observable
final class ChatInfoState {
    @ObservationIgnored let model: any MessagesUIModel
    let conversation: UUID
    var name = ""
    var renamedTo: String?
    /// Hide Media as the user just set it, until the model says so (or the ask said no).
    var hidesMediaSet: Bool?
    /// Bumped when the sheet goes or the app goes to the background: an ask to turn Hide Media
    /// off that answers after is dropped.
    var hidesMediaAsk = 0
    var isAdding = false
    var confirmsLeave = false
    var confirmsDelete = false
    var removing: ChatMember?
    var showsMembers = false
    /// Safety's items for a member who is not the user (Report…, Block), read each time the row's
    /// menu is drawn so Block follows the person's state. The shell's; none without it.
    @ObservationIgnored var memberActions: (ChatMember) -> [UIMenuElement] = { _ in [] }
    /// Info's list is short (a landscape form sheet, a small phone): the header sits in one row,
    /// picture beside the name, so the tabs and a row of tiles show at the first height. From
    /// the list's height, never the device (lead, captures-3).
    var compactHeader = false
    /// The header's name has scrolled under the sheet's bar: the bar shows it (`placeBarTitle`).
    var barShowsName = false

    init(model: any MessagesUIModel, conversation: UUID) {
        self.model = model
        self.conversation = conversation
        name = model.summary(conversation)?.title ?? ""
        nameAtOpen = name
    }

    /// The name the field opened with: closing with it untouched never renames the group back
    /// over a rename another member made meanwhile (bug audit W1).
    private(set) var nameAtOpen = ""

    var summary: ChatSummary? { model.summary(conversation) }

    func rename() {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let summary, summary.isGroup, !trimmed.isEmpty, trimmed != summary.title, trimmed != renamedTo,
              trimmed != nameAtOpen.trimmingCharacters(in: .whitespacesAndNewlines)
        else { return }
        // Done, Return and the sheet's close may each ask: the name goes once.
        renamedTo = trimmed
        model.rename(conversation, to: trimmed)
    }

    /// Hide Media (docs/state-rules.md, "Messages: hidden messages"): on at once; off only once the
    /// device's owner is confirmed, as it shows what was covered.
    func setHidesMedia(_ on: Bool) {
        if on {
            Signposts.signposter.emitEvent(Signposts.messagesHiddenMedia, "on")
            hidesMediaSet = true
            model.setHidesMedia(true, for: conversation)
            return
        }
        let ask = hidesMediaAsk
        Task { @MainActor in
            guard await HiddenMessages.confirmOwner(), ask == hidesMediaAsk else { return }
            Signposts.signposter.emitEvent(Signposts.messagesHiddenMedia, "off")
            hidesMediaSet = false
            model.setHidesMedia(false, for: conversation)
        }
    }

    /// The name and the photo are any member's to change (owner, 2026-12-09).
    var canEdit: Bool {
        guard let summary else { return false }
        return model.capabilities.contains(.groups) && summary.isGroup && !summary.isReadOnly && model.members(of: conversation).contains { $0.isMe }
    }

    var canManage: Bool {
        model.capabilities.contains(.groups) && (model.members(of: conversation).first { $0.isMe }?.isAdmin ?? false)
    }
}

/// The picture, the name in New York and the username or the member count: the screen's
/// identity, centred, as every chat app's details screen is (docs/research/chat-details-design.md
/// §2). A group's picture is its photo's control, with its camera badge.
struct ChatInfoHeaderRow: View {
    let state: ChatInfoState

    var body: some View {
        if let summary = state.summary, state.compactHeader {
            // A short window: one row, the picture's edge on the cards' edge.
            HStack(spacing: Spacing.m) {
                GroupPhotoControl(model: state.model, summary: summary, canEdit: state.canEdit, compact: true)
                VStack(alignment: .leading, spacing: Spacing.xxs) {
                    name(summary, font: .system(.title2, design: .serif).weight(.semibold))
                        .lineLimit(2)
                    subtitle(summary)
                }
                Spacer(minLength: 0)
            }
            .padding(.vertical, Spacing.s)
            .accessibilityElement(children: state.canEdit ? .contain : .combine)
        } else if let summary = state.summary {
            VStack(spacing: Spacing.m) {
                GroupPhotoControl(model: state.model, summary: summary, canEdit: state.canEdit)
                // The person's name, large, with the username under it (the Passport's header); a
                // name that arrives (their accept) replaces the handle in place.
                VStack(spacing: Spacing.xxs) {
                    name(summary, font: .system(.title, design: .serif).weight(.semibold))
                        .multilineTextAlignment(.center)
                    subtitle(summary)
                }
            }
            .frame(maxWidth: .infinity)
            .padding(.top, Spacing.s)
            .accessibilityElement(children: state.canEdit ? .contain : .combine)
        }
    }

    private func name(_ summary: ChatSummary, font: Font) -> some View {
        Text(summary.title)
            .font(font)
            .foregroundStyle(Style.ink)
            .contentTransition(.opacity)
            .animation(.linear(duration: Motion.crossfadeDuration), value: summary.title)
    }

    @ViewBuilder
    private func subtitle(_ summary: ChatSummary) -> some View {
        if summary.isGroup {
            Text(MessagesWording.memberCount(summary.memberCount)).font(.subheadline).foregroundStyle(Style.inkSecondary)
        } else if let line = summary.people.first?.handleLine {
            Text(line).font(.subheadline).foregroundStyle(Style.inkSecondary)
        }
    }
}

/// A group's name, as a field any member can change.
struct ChatInfoNameRow: View {
    @Bindable var state: ChatInfoState
    @FocusState private var focused: Bool

    var body: some View {
        // The pencil lines the name up with Members' words under it, and says it can be changed.
        Label {
            TextField(MessagesWording.groupName, text: $state.name)
                .focused($focused)
                .submitLabel(.done)
                .onSubmit { state.rename() }
                // Back in the field is a new try: a rename that did not go through can be sent
                // again with the same name (review §4).
                .onChange(of: focused) { _, focused in if focused { state.renamedTo = nil } }
                .foregroundStyle(Style.ink)
                .accessibilityLabel(MessagesWording.groupName)
                .accessibilityIdentifier("chat.info.name")
        } icon: {
            Image(systemName: "pencil").foregroundStyle(Style.ink).accessibilityHidden(true)
        }
    }
}

/// A group's members as one row: the first faces and a chevron. The list is its own screen
/// (lead's review, 2026-12-10: the gallery stays near the first height).
struct ChatInfoMembersRow: View {
    let state: ChatInfoState
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        let members = state.model.members(of: state.conversation)
        Button {
            state.showsMembers = true
        } label: {
            // At the accessibility sizes the word needs the row: no faces (they are decoration;
            // the count is read as the value). Two faces still broke it as "Mem-bers" at AX3 on
            // the Duo's outer screen (captures-7), and a ViewThatFits kept the two (captures-8).
            row(members.filter { !$0.isMe }.prefix(typeSize.isAccessibilitySize ? 0 : 4))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityValue(MessagesWording.memberCount(members.count))
        .accessibilityIdentifier("chat.info.members")
    }

    private func row(_ faces: ArraySlice<ChatMember>) -> some View {
        HStack(spacing: Spacing.m) {
            Label(MessagesWording.members, systemImage: "person.2").foregroundStyle(Style.ink)
            Spacer(minLength: Spacing.s)
            HStack(spacing: -8) {
                ForEach(Array(faces)) { member in
                    ChatAvatar(person: member.person)
                        .frame(width: 26, height: 26)
                        .overlay(Circle().stroke(Style.card, lineWidth: 2))
                }
            }
            .accessibilityHidden(true)
            Image(systemName: "chevron.forward")
                .font(.footnote.weight(.semibold))
                .foregroundStyle(Style.inkSecondary)
                .accessibilityHidden(true)
        }
    }
}

/// The chat's options as one row of tiles that fills the width under the header (docs/research/
/// chat-details-design.md §4): Mute and Hide Media, each a lifted card, the symbol over its word,
/// as the page sheet's tiles. An option that is on wears the accent's wash and its filled symbol.
/// Plain Team's help chat has nothing to hide: Mute alone.
struct ChatInfoActionsRow: View {
    @Bindable var state: ChatInfoState
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        if let summary = state.summary {
            HStack(spacing: Spacing.s) {
                mute(summary)
                if state.model.team(in: state.conversation) == nil {
                    hideMedia(summary)
                }
            }
        }
    }

    @ViewBuilder
    private func mute(_ summary: ChatSummary) -> some View {
        if summary.isMuted() {
            Button {
                state.model.setMute(nil, for: state.conversation)
            } label: {
                ChatInfoTile(title: MessagesWording.muted, symbol: "bell.slash.fill", on: true)
            }
            .buttonStyle(ChatInfoTileStyle())
            .accessibilityLabel(MessagesWording.unmute)
            .accessibilityIdentifier("chat.info.unmute")
        } else {
            Menu {
                // A group's mute still lets mentions through: said where the choice is made,
                // as the list's Mute menu says it (no footer under the tile).
                if summary.isGroup {
                    Section(MessagesWording.mutedGroupNote) { muteChoices }
                } else {
                    muteChoices
                }
            } label: {
                ChatInfoTile(title: MessagesWording.mute, symbol: "bell.slash", on: false)
            }
            .buttonStyle(ChatInfoTileStyle())
            .accessibilityIdentifier("chat.info.mute")
        }
    }

    private var muteChoices: some View {
        ForEach(ChatMute.allCases, id: \.self) { mute in
            Button(MessagesWording.mute(mute)) { state.model.setMute(mute, for: state.conversation) }
        }
    }

    /// Hide Media (docs/state-rules.md, "Messages: hidden messages"): on at once; off only once the
    /// device's owner is confirmed (`ChatInfoState.setHidesMedia`).
    private func hideMedia(_ summary: ChatSummary) -> some View {
        // A Toggle, so VoiceOver hears a switch and its state, as the row's was.
        Toggle(isOn: Binding(get: { state.hidesMediaSet ?? summary.hidesMedia }, set: { state.setHidesMedia($0) })) {
            Text(MessagesWording.hideMedia)
        }
        .toggleStyle(ChatInfoTileToggleStyle(symbol: "eye.slash", title: MessagesWording.hideMedia))
        .accessibilityIdentifier("chat.info.hideMedia")
        .onChange(of: summary.hidesMedia) { _, _ in state.hidesMediaSet = nil }
        // Inactive is the ask itself (Face ID's sheet); only the background ends it.
        .onChange(of: scenePhase) { _, phase in if phase == .background { state.hidesMediaAsk += 1 } }
        .onDisappear { state.hidesMediaAsk += 1 }
    }
}

/// A switch drawn as one of Info's tiles: on, the accent's wash and the filled symbol.
struct ChatInfoTileToggleStyle: ToggleStyle {
    let symbol: String
    let title: String

    func makeBody(configuration: Configuration) -> some View {
        Button {
            configuration.isOn.toggle()
        } label: {
            ChatInfoTile(title: title, symbol: configuration.isOn ? symbol + ".fill" : symbol, on: configuration.isOn)
        }
        .buttonStyle(ChatInfoTileStyle())
    }
}

/// One of Info's tiles: a lifted card, the symbol over its word (the page sheet's tile, docs/ui-
/// reference.md); on, the accent's wash behind a filled symbol.
struct ChatInfoTile: View {
    let title: String
    let symbol: String
    let on: Bool

    var body: some View {
        VStack(spacing: Spacing.xs) {
            Image(systemName: symbol)
                .font(.title3.weight(.medium))
                .foregroundStyle(Style.accent)
                .frame(minHeight: 26)
                .contentTransition(.symbolEffect(.replace))
                .accessibilityHidden(true)
            Text(title)
                .font(.subheadline.weight(.medium))
                .foregroundStyle(Style.ink)
                .multilineTextAlignment(.center)
                .lineLimit(2)
                .contentTransition(.opacity)
        }
        .frame(maxWidth: .infinity, minHeight: 64)
        .padding(.vertical, Spacing.s)
        .padding(.horizontal, Spacing.xs)
        .background(on ? Style.accent.opacity(0.14) : Style.card, in: .rect(cornerRadius: Self.radius, style: .continuous))
        .contentShape(.rect(cornerRadius: Self.radius, style: .continuous))
        .animation(.linear(duration: Motion.crossfadeDuration), value: on)
    }

    /// The page sheet's tile corner.
    static let radius: CGFloat = 16
}

/// A tile under the finger gives `Motion.pressScale` on `quick` (docs/ui-motion.md): feedback, not
/// a bounce; nothing moves under Reduce Motion.
struct ChatInfoTileStyle: ButtonStyle {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed && !reduceMotion ? Motion.pressScale : 1)
            .animation(Motion.quick, value: configuration.isPressed)
    }
}

// MARK: - Members

/// A group's members, pushed from Info's Members row: each member, Add People (admins), and
/// Remove by a swipe or a hold (admins), as Info listed them before.
struct ChatMembersView: View {
    @Bindable var state: ChatInfoState

    var body: some View {
        let members = state.model.members(of: state.conversation)
        let canManage = state.canManage
        List {
            Section {
                ForEach(members) { member in
                    memberRow(member, canRemove: canManage && !member.isMe)
                }
                if canManage, members.count < MessagesGroupLimit.members {
                    Button {
                        state.isAdding = true
                    } label: {
                        Label(MessagesWording.addPeople, systemImage: "plus.circle.fill").foregroundStyle(Style.accent)
                    }
                    .accessibilityIdentifier("chat.info.add")
                }
            }
            .paperRows()
        }
        .listStyle(.insetGrouped)
        .paperSheet()
        .sheetTitle(MessagesWording.members)
        .alert(
            state.removing.map { MessagesWording.removeConfirm($0.person.name) } ?? "",
            isPresented: Binding(get: { state.removing != nil }, set: { if !$0 { state.removing = nil } })
        ) {
            Button(MessagesWording.remove, role: .destructive) {
                if let removing = state.removing {
                    Signposts.signposter.emitEvent(Signposts.messagesInfo, "remove")
                    state.model.remove(removing.id, from: state.conversation)
                }
                state.removing = nil
            }
            Button(MessagesWording.cancel, role: .cancel) { state.removing = nil }
        }
        .accessibilityIdentifier("chat.info.memberList")
    }

    private func memberRow(_ member: ChatMember, canRemove: Bool) -> some View {
        HStack(spacing: Spacing.m) {
            ChatAvatar(person: member.person).frame(width: 36, height: 36).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 1) {
                Text(member.isMe ? MessagesWording.youName : member.person.name)
                if let line = member.person.handleLine {
                    Text(line).font(.footnote).foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: Spacing.s)
            if member.isAdmin {
                Text(MessagesWording.admin).font(.footnote).foregroundStyle(.secondary)
            }
        }
        .accessibilityElement(children: .combine)
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            if canRemove {
                Button(MessagesWording.remove, role: .destructive) { state.removing = member }
            }
        }
        .contextMenu {
            // Report… and Block, as a DM's ••• has them (App Review 1.2): someone in a group can
            // rename it, change its picture or react, and is reported and blocked from here.
            if !member.isMe {
                ForEach(Array(ChatInfoView.leaves(state.memberActions(member)).enumerated()), id: \.offset) { _, action in
                    Button(role: action.attributes.contains(.destructive) ? .destructive : nil) {
                        action.performWithSender(nil, target: nil)
                    } label: {
                        if let image = action.image {
                            Label { Text(action.title) } icon: { Image(uiImage: image) }
                        } else {
                            Text(action.title)
                        }
                    }
                    .accessibilityIdentifier("chat.member." + (action.accessibilityIdentifier ?? action.title))
                }
            }
            if canRemove {
                Button(MessagesWording.remove, systemImage: "person.badge.minus", role: .destructive) { state.removing = member }
            }
        }
    }
}
#endif
