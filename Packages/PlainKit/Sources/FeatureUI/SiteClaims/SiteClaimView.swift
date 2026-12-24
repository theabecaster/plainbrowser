#if os(iOS)
import BrowserCore
import DesignSystem
import Messages
import PerfSignposts
import SwiftUI

/// One site's claim (docs/research/site-claim-design.md §4.2): the record to add, each part with
/// its copy, Send to Someone, and one line that says where it stands. Laid out as a package's
/// detail (`PackageDetailView`), under Site Comments' header.
struct SiteClaimView: View {
    /// The view's own: the list it was pushed from is drawn anew with every look, and makes
    /// another model each time.
    @State private var model: SiteClaimModel
    /// Nil: pushed from the Passport's Sites, with Back.
    private let onDone: (() -> Void)?
    @State private var asksStop = false
    @State private var copied: String?
    @State private var anchor = PassportShareAnchor()
    /// This window is the active one.
    @State private var isFront = false
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(model: SiteClaimModel, onDone: (() -> Void)? = nil) {
        _model = State(initialValue: model)
        self.onDone = onDone
    }

    var body: some View {
        @Bindable var model = model
        content
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .paperSheet()
            .navigationTitle(SiteClaimWording.title)
            .toolbar(.hidden, for: .navigationBar)
            .keepsSwipeBack()
            .safeAreaInset(edge: .top, spacing: 0) {
                SiteCommentsHeader(title: SiteClaimWording.title, host: model.host, onDone: onDone) {
                    if onDone == nil { SheetBack() }
                }
            }
            .crossfadesUnderReduceMotion(structure)
            .task { await model.open() }
            // On screen and in front: the only time the app looks for the record.
            .task(id: watchKey) { if isFront { await model.watch() } }
            .readsSceneFront($isFront)
            .onDisappear { model.closed() }
            .onChange(of: line) { _, line in
                if let line { AccessibilityNotification.Announcement(line).post() }
            }
            .alert(SiteCommentsWording.couldNotChange, isPresented: $model.stopFailed) {
                Button(SiteCommentsWording.ok, role: .cancel) {}
            }
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("siteClaim")
    }

    /// A new claim, Plain back in front, or a push that says the record is missing starts the
    /// looks again.
    private var watchKey: String { "\(model.claim?.id.uuidString ?? "") \(isFront) \(model.status?.isLooking == true)" }

    private var line: String? {
        guard let status = model.status else { return nil }
        if model.isOffline, status.isLooking { return SiteClaimWording.line(.offline) }
        return SiteClaimWording.line(status, host: model.host)
    }

    /// A filled button's label, as Site Comments' Try Again: white by day, the paper's deep tone
    /// on the night's pale accent.
    private var onAccent: Color { colorScheme == .dark ? Color(uiColor: Palette.background) : .white }

    private var structure: String { "\(line ?? "") \(String(describing: model.refusal)) \(copied ?? "")" }

    @ViewBuilder private var content: some View {
        if let claim = model.claim, let status = model.status {
            detail(claim, status)
        } else if let refusal = model.refusal {
            switch refusal {
            case .offline, .server, .notSignedIn, .gone:
                ReadFailedView(message: SiteClaimWording.line(refusal), systemImage: "globe") { await model.start() }
            case .notClaimable, .daily, .open, .full:
                PaperEmptyState(message: SiteClaimWording.line(refusal), systemImage: "globe")
            }
        } else {
            DelayedSpinner()
        }
    }

    private func detail(_ claim: SiteClaim, _ status: SiteClaimStatus) -> some View {
        List {
            Group {
                Section {
                    statusRow(status)
                        // One sentence and its button: nothing to divide.
                        .listRowSeparator(claim.state == .ended ? .hidden : .automatic)
                    if case .taken(let value?) = status { copyRow(SiteClaimWording.value, value, id: "other") }
                    if claim.state == .ended {
                        Button { Task { await model.start() } } label: {
                            Text(SiteClaimWording.startAgain).frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.borderedProminent)
                        .foregroundStyle(onAccent)
                        .controlSize(.large)
                        .disabled(model.isStarting)
                        .listRowSeparator(.hidden)
                        .accessibilityIdentifier("siteClaim.startAgain")
                    }
                    if claim.state == .ended, let refusal = model.refusal {
                        Text(SiteClaimWording.line(refusal)).font(.footnote).foregroundStyle(Style.inkSecondary)
                    }
                }
                if let record = claim.record, claim.state != .ended {
                    Section {
                        if claim.state != .active {
                            Text(SiteClaimWording.instruction(host: model.host))
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        copyRow(SiteClaimWording.type, record.type, id: "type")
                        copyRow(SiteClaimWording.name, record.name, id: "name")
                            .contextMenu {
                                Button(SiteClaimWording.copyFullName, systemImage: "doc.on.doc") { copy(record.fullName, id: "name") }
                            }
                        copyRow(SiteClaimWording.value, record.value, id: "value")
                        if claim.state != .active {
                            Button { send(claim, record) } label: {
                                Label(SiteClaimWording.send, systemImage: "square.and.arrow.up").frame(maxWidth: .infinity)
                            }
                            .buttonStyle(.borderedProminent)
                            .foregroundStyle(onAccent)
                            .controlSize(.large)
                            .listRowSeparator(.hidden)
                            .background { PassportShareAnchorView(anchor: anchor) }
                            .accessibilityIdentifier("siteClaim.send")
                        }
                    }
                    let holds = claim.state == .active || claim.state == .paused
                    Section {
                        Button(holds ? SiteClaimWording.stop : SiteClaimWording.remove, systemImage: "xmark.circle", role: .destructive) { asksStop = true }
                            .accessibilityIdentifier("siteClaim.stop")
                            .confirmationDialog(
                                holds ? SiteClaimWording.stopQuestion(host: model.host) : SiteClaimWording.removeQuestion(host: model.host),
                                isPresented: $asksStop, titleVisibility: .visible
                            ) {
                                Button(holds ? SiteClaimWording.stop : SiteClaimWording.remove, role: .destructive) {
                                    Task { if await model.stop() { if let onDone { onDone() } else { dismiss() } } }
                                }
                            }
                    }
                }
            }
            .paperRows()
        }
        .paperListSpacing()
        .animation(reduceMotion ? nil : Motion.content, value: status)
    }

    /// Where it stands: a quiet spinner while Plain looks, the accent's check once it is found.
    private func statusRow(_ status: SiteClaimStatus) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: Spacing.m) {
            ZStack {
                switch status {
                case _ where model.isOffline && status.isLooking: Image(systemName: "wifi.slash").foregroundStyle(Style.inkSecondary)
                case .waiting, .stillWaiting: ProgressView().controlSize(.small)
                    // Level with the first line: a spinner has no baseline of its own.
                    .alignmentGuide(.firstTextBaseline) { $0[VerticalAlignment.center] + 5 }
                case .yours: Image(systemName: "checkmark.circle.fill").foregroundStyle(Style.accent)
                default: Image(systemName: "exclamationmark.circle").foregroundStyle(Style.inkSecondary)
                }
            }
            .transition(.opacity)
            .accessibilityHidden(true)
            Text(line ?? "")
                .fixedSize(horizontal: false, vertical: true)
                .contentTransition(.opacity)
        }
        .animation(reduceMotion ? nil : Motion.quick, value: line)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.updatesFrequently)
        .accessibilityIdentifier("siteClaim.status")
    }

    /// One part of the record, as a package's code: what it is, itself, and Copy.
    private func copyRow(_ label: String, _ value: String, id: String) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(label).font(.footnote).foregroundStyle(.secondary)
                // Wrapped with no hyphen, which would read as part of the value. Not selectable: a
                // selection would take the invisible breaks along; Copy gives the value itself.
                HostText(value).font(.body.monospaced())
            }
            Spacer()
            Button(SiteClaimWording.copy, systemImage: copied == id ? "checkmark" : "doc.on.doc") { copy(value, id: id) }
                .labelStyle(.iconOnly)
                .contentTransition(.symbolEffect(.replace))
                .accessibilityLabel("\(SiteClaimWording.copy), \(label)")
                .accessibilityIdentifier("siteClaim.copy.\(id)")
        }
    }

    private func copy(_ value: String, id: String) {
        Signposts.signposter.emitEvent(Signposts.claimShare, "copy")
        UIPasteboard.plain.string = value
        Haptic.success.play()
        model.didHandOver = true
        copied = id
        Task {
            try? await Task.sleep(for: .seconds(1.5))
            if copied == id { copied = nil }
        }
    }

    private func send(_ claim: SiteClaim, _ record: SiteClaim.Record) {
        Signposts.signposter.emitEvent(Signposts.claimShare, "send")
        model.didHandOver = true
        anchor.present([SiteClaimWording.message(host: model.host, record: record, by: claim.expiresAt)])
    }
}

/// Passport > Sites: this account's claims, each with its line while something is left to do.
struct SitesView: View {
    let claims: SiteClaims
    let onDone: () -> Void

    var body: some View {
        Group {
            if claims.list.isEmpty {
                PaperEmptyState(message: SiteClaimWording.empty, systemImage: "globe")
            } else {
                List {
                    Section {
                        ForEach(claims.list) { claim in
                            NavigationLink { SiteClaimView(model: SiteClaimModel(host: claim.host, claims: claims, startsNew: false, row: claim.id)) } label: {
                                SiteRow(claim: claim)
                            }
                            .accessibilityIdentifier("sites.row")
                        }
                    }
                    .paperRows()
                }
                .paperListSpacing()
            }
        }
        .paperSheet()
        .crossfadesUnderReduceMotion("\(claims.list.map(\.id))")
        .sheetTitle(SiteClaimWording.sites, onDone: onDone)
        .task { await claims.refresh() }
        .accessibilityIdentifier("sites")
    }
}

private struct SiteRow: View {
    let claim: SiteClaim

    var body: some View {
        let status = SiteClaimStatus(claim, now: Date())
        VStack(alignment: .leading, spacing: Spacing.xxs) {
            HostText(claim.host).font(.headline).foregroundStyle(Style.ink)
            Text(SiteClaimWording.rowLine(status, host: claim.host))
                .font(.footnote)
                .foregroundStyle(Style.inkSecondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }
}
#endif
