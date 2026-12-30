#if os(iOS)
import BrowserCore
import DesignSystem
import PerfSignposts
import SwiftUI
import UIKit
import os

/// What Plain Team's cards on screen read from the window: they are redrawn only when it changed.
struct TeamCardsShown: Equatable {
    var context: HelpPlaceContext
    var values: [HelpPlace: String?]
}

// Plain Team's chat inside the conversation screen: what its cards do, the facts a report carries,
// and the report's edit sheet.
extension ConversationViewController {
    /// The build and the window, as a report and a question carry them. A device card adds the exact
    /// model itself (`TeamChat.deviceDetails`).
    func deviceFacts() -> TeamDeviceFacts {
        let info = Bundle.main.infoDictionary
        let version = info?["CFBundleShortVersionString"] as? String ?? "1.0"
        let build = Int(info?["CFBundleVersion"] as? String ?? "") ?? 0
        let ios = UIDevice.current.systemVersion
        let width = view.window?.bounds.width ?? view.bounds.width
        // A fact for the report, not a layout choice: the Duo's inner screen is regular both ways
        // and still a phone, so the idiom says which.
        let isPad = traitCollection.userInterfaceIdiom == .pad
        let lang = Locale.preferredLanguages.first.map { String($0.prefix(2)) } ?? "en"
        return TeamDeviceFacts(version: version, build: build, ios: ios, device: TeamDeviceFacts.deviceClass(width: width, isPad: isPad), lang: lang)
    }

    /// The shell's places, read when a card shows. Each screen keeps its own (its cells hold it
    /// weakly), so a second window's chat never takes it from this one.
    var teamCardPlaces: (any TeamCardPlaces)? {
        guard let opener = helpPlaces else { return nil }
        if let teamPlacesBridge, teamPlacesBridge.isFor(opener) { return teamPlacesBridge }
        let bridge = TeamPlacesBridge(opener: opener)
        teamPlacesBridge = bridge
        return bridge
    }

    /// Redraws the visible cards when a place's opening or its value changed since they were drawn. One
    /// check per run loop, and only on Plain Team's chat while it shows.
    func helpPlacesMayHaveChanged(force: Bool = false) {
        if force { teamShown = nil }
        guard team != nil, !teamContextCheckPending, isViewLoaded, view.window != nil else { return }
        teamContextCheckPending = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.teamContextCheckPending = false
            guard self.view.window != nil, let opener = self.helpPlaces else { return }
            let places = Set(self.collectionView.visibleCells.compactMap { ($0 as? ChatMessageCell)?.message?.team?.places }.joined())
            guard !places.isEmpty else { return }
            let shown = TeamCardsShown(
                context: opener.helpPlaceContext(),
                values: Dictionary(uniqueKeysWithValues: places.map { ($0, opener.helpPlaceValue($0)) })
            )
            guard shown != self.teamShown else { return }
            self.teamShown = shown
            // Covers mid-animation (Hide, Show) are left to finish on their own.
            self.reconfigureVisible(settlingCovers: false)
        }
    }

    /// The AI card asks before anything is answered, so it must be read whole: when it opens taller
    /// than what the keyboard leaves of the chat, the keyboard goes down. Elsewhere the keyboard stays
    /// for the next question.
    func teamAICardMayNeedTheRoom(_ id: UUID) {
        guard team != nil, composer.textView.isFirstResponder, let index = indexByMessage[id], index < rows.count,
              case .bubble(_, let bubble) = rows[index].row, let card = bubble.message.team?.aiCard, card.answer == nil
        else { return }
        let room = collectionView.bounds.inset(by: collectionView.adjustedContentInset).height
        guard rows[index].height > room else { return }
        view.endEditing(true)
    }

    func teamAction(_ action: TeamCardAction, on message: ChatMessage) {
        #if DEBUG
        DebugTouchLog.note("team action \(String(describing: action).prefix(40)) chat=\(team != nil) report=\(message.team?.report != nil)")
        #endif
        guard let team else { return }
        // Any later card action, or leaving the chat, outdates an Open still checking its key.
        teamActions += 1
        switch action {
        case .open(let place):
            // A card on a message from Plain Team opens only while its key is still the shipped one.
            if message.team?.isLocal == false {
                let asked = teamActions
                Task { [weak self] in
                    let trusted = await team.recheckTrust()
                    guard let self, trusted, self.teamActions == asked, self.view.window != nil, self.isSurfaceShown else { return }
                    self.open(place)
                }
                return
            }
            open(place)
        case .send:
            guard let draft = message.team?.report else { return }
            team.update(facts: deviceFacts())
            sendTeamReport(team, entry: message.id, subject: draft.subject, words: draft.words)
        case .edit:
            guard let draft = message.team?.report else { return }
            presentReportEditor(draft, entry: message.id, line: message.team?.reportLine ?? "")
        case .device(let share):
            // The card folds where it is, and what is below closes up with it (`teamFolds`).
            team.update(facts: deviceFacts())
            animateNextLayout = true
            teamFolds = true
            team.answerDevice(share, entry: message.id)
        case .ai(let allow):
            animateNextLayout = true
            teamFolds = true
            team.update(facts: deviceFacts())
            Signposts.signposter.emitEvent(Signposts.teamAIChoice, "\(allow ? "allow" : "notNow", privacy: .public)")
            teamCardAnswered(message.id)
            team.answerAICard(allow, entry: message.id)
        case .privacy:
            // The policy names who processes the questions and what is kept. It opens in a tab, like a link
            // in any chat.
            Signposts.signposter.emitEvent(Signposts.teamPrivacyOpen)
            host?.conversation(self, openLink: PassportEnvironment.current().privacyPolicyURL)
        case .aiReopen:
            // The folded line opens the card again where it is, its question in sight below the header.
            animateNextLayout = true
            teamFolds = true
            showTeamCard(message.id)
            team.reopenAICard(entry: message.id)
        }
    }

    /// Send to the Team: refused here (its key, the day's five) is felt at once and the chat says why;
    /// one on its way is felt when it ends.
    private func sendTeamReport(_ team: TeamChat, entry: UUID, subject: String, words: String) {
        // The card folds to its capsule where it is, and what is below closes up with it (`teamFolds`).
        animateNextLayout = true
        teamFolds = true
        // This screen's own report: its end is felt here, only while this chat shows.
        let sent = team.sendReport(entry: entry, subject: subject, words: words) { [weak self] taken in
            guard let self, self.view.window != nil, self.isSurfaceShown else { return }
            (taken ? Haptic.success : Haptic.failed).play(in: self.view)
        }
        if !sent {
            animateNextLayout = false
            teamFolds = false
            Haptic.nothingThere.play(in: view)
        }
    }

    /// An empty Plain Team chat (opened before its welcome came, or started again after a delete) shows
    /// the app icon in the middle of the messages' room, so the chat is never a blank page. It fades in
    /// and goes first when the first message comes.
    func showTeamEmpty(_ person: ChatPerson?) {
        guard let person else {
            guard let shown = teamEmptyView, shown.alpha > 0 else { return }
            if view.window == nil { shown.alpha = 0 } else { UIView.animate(withDuration: Motion.stepFadeOut) { shown.alpha = 0 } }
            return
        }
        let picture: ChatAvatarView
        if let teamEmptyView {
            picture = teamEmptyView
        } else {
            picture = ChatAvatarView(frame: CGRect(x: 0, y: 0, width: MessagesDesign.pinnedAvatar, height: MessagesDesign.pinnedAvatar))
            picture.isUserInteractionEnabled = false
            picture.alpha = 0
            picture.accessibilityIdentifier = "team.empty"
            view.insertSubview(picture, aboveSubview: collectionView)
            teamEmptyView = picture
            placeTeamEmpty()
        }
        picture.show(person)
        guard picture.alpha < 1 else { return }
        guard view.window != nil else {
            picture.alpha = 1
            return
        }
        UIView.animate(withDuration: Motion.crossfadeDuration) { picture.alpha = 1 }
    }

    /// Centers the empty chat's picture in the messages' visible room, above the composer.
    func placeTeamEmpty() {
        guard let picture = teamEmptyView else { return }
        let room = collectionView.frame.inset(by: collectionView.adjustedContentInset)
        picture.center = CGPoint(x: room.midX, y: room.midY)
    }

    /// Opens a place a card names, if it can open now (checked again at the tap).
    func open(_ place: HelpPlace) {
        guard let opener = helpPlaces else { return }
        let availability = place.availability(in: opener.helpPlaceContext())
        guard availability == .available else {
            Haptic.nothingThere.play(in: view)
            if let line = availability.line { host?.conversation(self, say: line) }
            return
        }
        view.endEditing(true)
        opener.openHelpPlace(place)
    }

    /// The card's subject and words: every part the person can see and change.
    private func presentReportEditor(_ draft: TeamReportDraft, entry: UUID, line: String) {
        let editor = TeamReportEditor(subject: draft.subject, words: draft.words, line: line) { [weak self] subject, words in
            guard let self else { return }
            self.dismiss(animated: true)
            guard let subject, let words, let team = self.team else { return }
            team.update(facts: self.deviceFacts())
            self.sendTeamReport(team, entry: entry, subject: subject, words: words)
        }
        let host = UIHostingController(rootView: editor)
        host.sheetPresentationController?.detents = [.medium(), .large()]
        host.sheetPresentationController?.prefersGrabberVisible = true
        present(host, animated: true)
    }
}

/// `HelpPlaceOpening` as the cards read it.
@MainActor
final class TeamPlacesBridge: TeamCardPlaces {
    private weak var opener: (any HelpPlaceOpening)?

    init(opener: any HelpPlaceOpening) {
        self.opener = opener
    }

    func isFor(_ other: any HelpPlaceOpening) -> Bool { opener === other }

    func availability(of place: HelpPlace) -> HelpPlaceAvailability {
        guard let opener else { return .available }
        return place.availability(in: opener.helpPlaceContext())
    }

    func value(of place: HelpPlace) -> String? { opener?.helpPlaceValue(place) }
}

/// Send to the Team's edit sheet: the subject and the words, then Send.
struct TeamReportEditor: View {
    @State var subject: String
    @State var words: String
    let line: String
    let done: (String?, String?) -> Void

    init(subject: String, words: String, line: String, done: @escaping (String?, String?) -> Void) {
        _subject = State(initialValue: subject)
        _words = State(initialValue: words)
        self.line = line
        self.done = done
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    // The limits hold while typing: what shows is exactly what goes.
                    TextField("Subject", text: $subject)
                        .onChange(of: subject) { _, new in
                            let kept = TeamReportDraft.clamp(new, FixedChoices.teamReportSubjectMaxScalars)
                            if kept != new { subject = kept }
                        }
                        .accessibilityIdentifier("team.report.subject")
                    TextField("What happened?", text: $words, axis: .vertical)
                        .lineLimit(3...12)
                        .onChange(of: words) { _, new in
                            let kept = TeamReportDraft.clamp(new, FixedChoices.teamReportWordsMaxScalars)
                            if kept != new { words = kept }
                        }
                        .accessibilityIdentifier("team.report.words")
                } footer: {
                    Text(line).foregroundStyle(.secondary)
                }
                .paperRows()
            }
            .listStyle(.insetGrouped)
            .paperList()
            .navigationTitle(TeamWording.reportTitle)
            .sheetTitle(TeamWording.reportTitle) {
                Button("Cancel") { done(nil, nil) }
            } trailing: {
                Button("Send") { done(subject, words) }
                    .fontWeight(.semibold)
                    .disabled(words.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    .accessibilityIdentifier("team.report.editSend")
            }
        }
    }
}
#endif
