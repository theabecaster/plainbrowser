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
    /// AI Answers turned on here: Info closes and the chat shows the consent card to answer.
    @ObservationIgnored var onShowCard: ((UUID) -> Void)?
    var isAdding = false
    var confirmsLeave = false
    var confirmsDelete = false
    var removing: ChatMember?
    var showsMembers = false
    /// Info's list is short (a landscape form sheet, a small phone): the header sits in one row,
    /// picture beside the name, so the tabs and a row of tiles show at the first height. From
    /// the list's height, never the device (lead, captures-3).
    var compactHeader = false

    init(model: any MessagesUIModel, conversation: UUID) {
        self.model = model
        self.conversation = conversation
        name = model.summary(conversation)?.title ?? ""
    }

    var summary: ChatSummary? { model.summary(conversation) }

    func rename() {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let summary, summary.isGroup, !trimmed.isEmpty, trimmed != summary.title, trimmed != renamedTo else { return }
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

/// The picture, the name in New York and the username or the member count.
struct ChatInfoHeaderRow: View {
    let state: ChatInfoState

    var body: some View {
        if let summary = state.summary, state.compactHeader {
            HStack(spacing: Spacing.m) {
                GroupPhotoControl(model: state.model, summary: summary, canEdit: state.canEdit, compact: true)
                VStack(alignment: .leading, spacing: Spacing.xxs) {
                    Text(summary.title)
                        .font(.system(.title2, design: .serif).weight(.semibold))
                        .foregroundStyle(Style.ink)
                        .lineLimit(2)
                        .contentTransition(.opacity)
                        .animation(.linear(duration: Motion.crossfadeDuration), value: summary.title)
                    if summary.isGroup {
                        Text(MessagesWording.memberCount(summary.memberCount)).font(.subheadline).foregroundStyle(Style.inkSecondary)
                    } else if let line = summary.people.first?.handleLine {
                        Text(line).font(.subheadline).foregroundStyle(Style.inkSecondary)
                    }
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, Spacing.xs)
            .accessibilityElement(children: state.canEdit ? .contain : .combine)
        } else if let summary = state.summary {
            VStack(spacing: Spacing.s) {
                // A group's picture is its photo's control (`GroupPhotoControl`).
                GroupPhotoControl(model: state.model, summary: summary, canEdit: state.canEdit)
                // The person's name, large, with the username under it (the Passport's header); a
                // name that arrives (their accept) replaces the handle in place.
                Text(summary.title)
                    .font(.system(.title, design: .serif).weight(.semibold))
                    .foregroundStyle(Style.ink)
                    .multilineTextAlignment(.center)
                    .contentTransition(.opacity)
                    .animation(.linear(duration: Motion.crossfadeDuration), value: summary.title)
                if summary.isGroup {
                    Text(MessagesWording.memberCount(summary.memberCount)).font(.subheadline).foregroundStyle(Style.inkSecondary)
                } else if let line = summary.people.first?.handleLine {
                    Text(line).font(.subheadline).foregroundStyle(Style.inkSecondary)
                }
            }
            .frame(maxWidth: .infinity)
            .padding(.top, Spacing.xs)
            .accessibilityElement(children: state.canEdit ? .contain : .combine)
        }
    }
}

/// A group's name, as a field any member can change.
struct ChatInfoNameRow: View {
    @Bindable var state: ChatInfoState
    @FocusState private var focused: Bool

    var body: some View {
        TextField(MessagesWording.groupName, text: $state.name)
            .focused($focused)
            .submitLabel(.done)
            .onSubmit { state.rename() }
            // Back in the field is a new try: a rename that did not go through can be sent again
            // with the same name (review §4).
            .onChange(of: focused) { _, focused in if focused { state.renamedTo = nil } }
            .foregroundStyle(Style.ink)
            .accessibilityLabel(MessagesWording.groupName)
            .accessibilityIdentifier("chat.info.name")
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

struct ChatInfoMuteRow: View {
    let state: ChatInfoState

    var body: some View {
        if let summary = state.summary {
            if summary.isMuted() {
                Button {
                    state.model.setMute(nil, for: state.conversation)
                } label: {
                    Label(MessagesWording.unmute, systemImage: "bell").foregroundStyle(Style.ink)
                }
                .accessibilityIdentifier("chat.info.unmute")
            } else {
                Menu {
                    // A group's mute still lets mentions through: said where the choice is made,
                    // as the list's Mute menu says it (no footer under the row).
                    if summary.isGroup {
                        Section(MessagesWording.mutedGroupNote) { muteChoices }
                    } else {
                        muteChoices
                    }
                } label: {
                    Label(MessagesWording.mute, systemImage: "bell.slash").foregroundStyle(Style.ink)
                }
                .accessibilityIdentifier("chat.info.mute")
            }
        }
    }
}

extension ChatInfoMuteRow {
    private var muteChoices: some View {
        ForEach(ChatMute.allCases, id: \.self) { mute in
            Button(MessagesWording.mute(mute)) { state.model.setMute(mute, for: state.conversation) }
        }
    }
}

struct ChatInfoHideMediaRow: View {
    @Bindable var state: ChatInfoState
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        let shown = state.summary?.hidesMedia ?? false
        Toggle(isOn: Binding(get: { state.hidesMediaSet ?? shown }, set: { state.setHidesMedia($0) })) {
            Label(MessagesWording.hideMedia, systemImage: "eye.slash").foregroundStyle(Style.ink)
        }
        .tint(Style.accent)
        .onChange(of: shown) { _, _ in state.hidesMediaSet = nil }
        // Inactive is the ask itself (Face ID's sheet); only the background ends it.
        .onChange(of: scenePhase) { _, phase in if phase == .background { state.hidesMediaAsk += 1 } }
        .onDisappear { state.hidesMediaAsk += 1 }
        .accessibilityIdentifier("chat.info.hideMedia")
    }
}

/// AI Answers in Plain Team's chat (design §10.5): On asks again at the next question; Off stops
/// at once and has Plain Team delete this person's AI thread.
struct ChatInfoAIAnswersRow: View {
    let state: ChatInfoState

    var body: some View {
        if let team = state.model.team(in: state.conversation) {
            Toggle(isOn: Binding(get: { team.aiAnswersOn }, set: { on in
                if let card = team.setAIAnswers(on) { state.onShowCard?(card) }
            })) {
                Label(TeamWording.aiAnswers, systemImage: "sparkles").foregroundStyle(Style.ink)
            }
            .tint(Style.accent)
            .accessibilityIdentifier("chat.info.aiAnswers")
        }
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
            if canRemove {
                Button(MessagesWording.remove, systemImage: "person.badge.minus", role: .destructive) { state.removing = member }
            }
        }
    }
}
#endif
