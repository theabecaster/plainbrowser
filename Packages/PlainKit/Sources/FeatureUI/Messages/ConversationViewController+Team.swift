#if os(iOS)
import BrowserCore
import DesignSystem
import SwiftUI
import UIKit

// Plain Team's chat inside the conversation screen (docs/research/team-friend-design.md §2, §6,
// §9.2, §10.5): what its cards do, the facts a report carries, and the report's edit sheet.
extension ConversationViewController {
    /// The build and the window, as a report and a question carry them: never the model (§9.2).
    func deviceFacts() -> TeamDeviceFacts {
        let info = Bundle.main.infoDictionary
        let version = info?["CFBundleShortVersionString"] as? String ?? "1.0"
        let build = Int(info?["CFBundleVersion"] as? String ?? "") ?? 0
        let ios = UIDevice.current.systemVersion
        let width = view.window?.bounds.width ?? view.bounds.width
        let isPad = traitCollection.horizontalSizeClass == .regular && traitCollection.verticalSizeClass == .regular
        let lang = Locale.preferredLanguages.first.map { String($0.prefix(2)) } ?? "en"
        return TeamDeviceFacts(version: version, build: build, ios: ios, device: TeamDeviceFacts.deviceClass(width: width, isPad: isPad), lang: lang)
    }

    /// The shell's places, read when a card shows.
    var teamCardPlaces: (any TeamCardPlaces)? {
        guard let opener = helpPlaces else { return nil }
        return TeamPlacesBridge.shared(opener)
    }

    /// Redraws the visible cards when what the window knows changed since they were drawn. One
    /// check per run loop, and only on Plain Team's chat while it shows.
    func helpPlacesMayHaveChanged() {
        guard team != nil, !teamContextCheckPending, isViewLoaded, view.window != nil else { return }
        teamContextCheckPending = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.teamContextCheckPending = false
            guard self.view.window != nil, let opener = self.helpPlaces else { return }
            let context = opener.helpPlaceContext()
            guard context != self.teamContext else { return }
            self.teamContext = context
            // Covers mid-animation (Hide, Show) are left to finish on their own.
            self.reconfigureVisible(settlingCovers: false)
        }
    }

    func teamAction(_ action: TeamCardAction, on message: ChatMessage) {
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
            // Success only for a report on its way; a refused one (its key, the day's five) says
            // why in the chat.
            let queued = team.sendReport(entry: message.id, subject: draft.subject, words: draft.words)
            (queued ? Haptic.success : Haptic.nothingThere).play(in: view)
        case .edit:
            guard let draft = message.team?.report else { return }
            presentReportEditor(draft, entry: message.id, line: message.team?.reportLine ?? "")
        case .consent(let yes):
            team.answerConsent(yes, entry: message.id)
        }
    }

    /// Opens a place a card names, if it can open now (checked again at the tap, §6.2).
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

    /// The card's subject and words, editable (§9.2: every part the person can see and change).
    /// A sheet: low-frequency, so SwiftUI (AGENTS.md).
    private func presentReportEditor(_ draft: TeamReportDraft, entry: UUID, line: String) {
        let editor = TeamReportEditor(subject: draft.subject, words: draft.words, line: line) { [weak self] subject, words in
            guard let self else { return }
            self.dismiss(animated: true)
            guard let subject, let words, let team = self.team else { return }
            team.update(facts: self.deviceFacts())
            let queued = team.sendReport(entry: entry, subject: subject, words: words)
            (queued ? Haptic.success : Haptic.nothingThere).play(in: self.view)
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
    private static var current: TeamPlacesBridge?

    static func shared(_ opener: any HelpPlaceOpening) -> TeamPlacesBridge {
        if let current, current.opener === opener { return current }
        let bridge = TeamPlacesBridge()
        bridge.opener = opener
        current = bridge
        return bridge
    }

    func availability(of place: HelpPlace) -> HelpPlaceAvailability {
        guard let opener else { return .available }
        return place.availability(in: opener.helpPlaceContext())
    }

    func value(of place: HelpPlace) -> String? { opener?.helpPlaceValue(place) }
}

/// Send to Abe's edit sheet: the subject and the words, then Send to Abe.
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
                    Text("\(line)\n\(TeamWording.reportFooter)").foregroundStyle(.secondary)
                }
                .paperRows()
            }
            .listStyle(.insetGrouped)
            .paperSheet()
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
