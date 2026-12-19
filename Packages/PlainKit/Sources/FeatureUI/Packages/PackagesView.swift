#if os(iOS)
import BrowserCore
import PerfSignposts
import Storage
import SwiftUI

/// What the Packages place and a package's detail ask of the window (tracking-codes §7.5, §7.6).
@MainActor
public struct PackagesActions {
    /// Opens the carrier's own page for the package in a new tab (the presenter dismisses).
    public var track: (SavedPackage) -> Void
    /// The messages that mention a code (its key), newest first; none without Messages.
    public var mentions: (String) async -> [PackageMentionItem]
    /// A chat's name, for a mention.
    public var chatTitle: (UUID) -> String?
    /// Opens the chat at the message (the presenter dismisses).
    public var openMention: (PackageMentionItem) -> Void
    /// Opens Messages to sign in, for live status (the presenter dismisses).
    public var signIn: () -> Void

    public init(
        track: @escaping (SavedPackage) -> Void, mentions: @escaping (String) async -> [PackageMentionItem],
        chatTitle: @escaping (UUID) -> String?, openMention: @escaping (PackageMentionItem) -> Void,
        signIn: @escaping () -> Void
    ) {
        self.track = track
        self.mentions = mentions
        self.chatTitle = chatTitle
        self.openMention = openMention
        self.signIn = signIn
    }
}

/// The Packages sheet: saved packages on their way first, then received ones (kept 30 days),
/// searchable. A tap opens the detail; swipe right marks received or not, left deletes.
public struct PackagesView: View {
    @Bindable private var model: PackagesModel
    private let actions: PackagesActions
    private let onDone: (() -> Void)?
    @State private var path: [String]

    /// `opening`: a package's key to show its detail at once (a strip's saved glyph).
    public init(model: PackagesModel, opening: String? = nil, actions: PackagesActions, onDone: (() -> Void)? = nil) {
        self.model = model
        self.actions = actions
        self.onDone = onDone
        _path = State(initialValue: opening.map { [$0] } ?? [])
    }

    public var body: some View {
        NavigationStack(path: $path) {
            List {
                SheetSearchRow(prompt: PackagesWording.search, text: $model.query)
                if !model.onTheWay.isEmpty {
                    Section { rows(model.onTheWay) }
                }
                if !model.received.isEmpty {
                    Section(PackagesWording.received) { rows(model.received) }
                }
                // Signed out of Messages: live status waits; one quiet row, never a nag.
                if model.needsSignIn, !model.onTheWay.isEmpty, model.query.isEmpty {
                    Section {
                        Button(PackagesWording.signInForStatus, systemImage: "person.crop.circle") { actions.signIn() }
                            .font(.subheadline)
                            .tint(.secondary)
                            .accessibilityIdentifier("packages.signIn")
                    }
                }
            }
            .paperSheet()
            .animation(.snappy(duration: 0.25), value: model.packages)
            .overlay {
                if model.isLoaded, model.onTheWay.isEmpty, model.received.isEmpty {
                    if model.query.isEmpty {
                        PaperEmptyState(message: PackagesWording.empty, systemImage: "shippingbox")
                    } else {
                        ContentUnavailableView.search(text: model.query)
                    }
                }
            }
            .sheetTitle(PackagesWording.packages, onDone: onDone)
            .navigationDestination(for: String.self) { key in
                PackageDetailView(model: model, key: key, actions: actions)
            }
        }
        .tint(Style.accent)
        .task {
            Signposts.signposter.emitEvent(Signposts.packagesShow)
            await model.reload()
        }
    }

    private func rows(_ packages: [SavedPackage]) -> some View {
        ForEach(packages) { package in
            NavigationLink(value: package.key) {
                PackageRow(package: package, status: model.status(forKey: package.key))
            }
            .accessibilityIdentifier("packages.row")
            .swipeActions(edge: .leading) {
                Button(
                    package.isReceived ? PackagesWording.notReceived : PackagesWording.received,
                    systemImage: package.isReceived ? "shippingbox" : "checkmark"
                ) {
                    Task { await model.setReceived(package, !package.isReceived) }
                }
                .tint(Style.accent)
            }
            .swipeActions(edge: .trailing) {
                Button(PackagesWording.delete, role: .destructive) {
                    Task { await model.remove(package) }
                }
                .tint(Style.destructive)
            }
        }
        .paperRows()
    }
}

/// A row: the name, then the carrier and the code, short.
struct PackageRow: View {
    let package: SavedPackage
    /// Its live status: the dots and the date at the trailing edge while it's on its way.
    var status: PackageStatus?

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: package.isReceived ? "shippingbox" : "shippingbox.fill")
                .foregroundStyle(package.isReceived ? Color.secondary : Style.accent)
                .imageScale(.large)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(package.name)
                    .foregroundStyle(.primary)
                    .lineLimit(2)
                Text("\(package.carrier.name) · \(PackageCode.shortened(package.key))")
                    .font(.footnote.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 8)
            if !package.isReceived, let status {
                PackageRowStatus(display: PackageStatusDisplay(status))
                    .transition(.opacity)
            }
        }
        .animation(.snappy(duration: 0.3), value: status?.state)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
        .accessibilityValue(package.isReceived ? PackagesWording.received : "")
    }
}

/// One package: its name (edited in place), Track, the code with Copy, where it was mentioned,
/// Received and Delete.
struct PackageDetailView: View {
    @Bindable var model: PackagesModel
    let key: String
    let actions: PackagesActions
    @State private var name = ""
    @State private var mentions: [PackageMentionItem]?
    @State private var asksDelete = false
    @State private var copied = false
    @Environment(\.dismiss) private var dismiss

    private var package: SavedPackage? { model.package(forKey: key) }

    var body: some View {
        List {
            if let package {
                Section {
                    TextField(PackagesWording.name, text: $name)
                        .font(.title3.weight(.semibold))
                        .submitLabel(.done)
                        .onSubmit { rename(package) }
                        .accessibilityIdentifier("package.detail.name")
                    Button {
                        Signposts.signposter.emitEvent(Signposts.packageTrack, "detail")
                        actions.track(package)
                    } label: {
                        Label(PackagesWording.trackPackage, systemImage: "shippingbox")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                    .listRowSeparator(.hidden)
                    .accessibilityIdentifier("package.detail.track")
                }
                if let status = model.status(forKey: key) {
                    Section(PackagesWording.liveStatus) {
                        PackageStatusSection(display: PackageStatusDisplay(status))
                    }
                } else if model.needsSignIn, !package.isReceived {
                    Section(PackagesWording.liveStatus) {
                        Button(PackagesWording.signInForStatus, systemImage: "person.crop.circle") { actions.signIn() }
                            .font(.subheadline)
                            .tint(.secondary)
                            .accessibilityIdentifier("package.detail.signIn")
                    }
                }
                Section {
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(package.carrier.name).font(.footnote).foregroundStyle(.secondary)
                            Text(package.code).font(.body.monospaced()).textSelection(.enabled)
                        }
                        Spacer()
                        Button(PackagesWording.copyCode, systemImage: copied ? "checkmark" : "doc.on.doc") { copy(package) }
                            .labelStyle(.iconOnly)
                            .contentTransition(.symbolEffect(.replace))
                            .accessibilityIdentifier("package.detail.copy")
                    }
                    if let host = package.sourceURL?.host() {
                        Text(PackagesWording.savedFrom(host)).font(.footnote).foregroundStyle(.secondary)
                    }
                }
                if let mentions, !mentions.isEmpty {
                    Section(PackagesWording.mentionedIn) {
                        ForEach(mentions) { mention in
                            Button { actions.openMention(mention) } label: { mentionRow(mention) }
                                .tint(.primary)
                                .accessibilityIdentifier("package.detail.mention")
                        }
                    }
                }
                Section {
                    Button(package.isReceived ? PackagesWording.notReceived : PackagesWording.received,
                           systemImage: package.isReceived ? "shippingbox" : "checkmark") {
                        Task { await model.setReceived(package, !package.isReceived) }
                    }
                    .accessibilityIdentifier("package.detail.received")
                    Button(PackagesWording.deletePackage, systemImage: "trash", role: .destructive) { asksDelete = true }
                        .accessibilityIdentifier("package.detail.delete")
                }
            }
        }
        .paperSheet()
        .navigationTitle(package?.carrier.name ?? "")
        .navigationBarTitleDisplayMode(.inline)
        .confirmationDialog(PackagesWording.deleteQuestion(package?.name ?? ""), isPresented: $asksDelete, titleVisibility: .visible) {
            Button(PackagesWording.delete, role: .destructive) {
                guard let package else { return }
                Task {
                    await model.remove(package)
                    dismiss()
                }
            }
        }
        .onAppear { name = package?.name ?? "" }
        .onDisappear { if let package { rename(package) } }
        .task(id: key) {
            Signposts.signposter.emitEvent(Signposts.packageDetail, "show")
            Task { await model.refreshStatuses(reason: .detail) }
            mentions = await actions.mentions(key)
        }
    }

    private func mentionRow(_ mention: PackageMentionItem) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(actions.chatTitle(mention.conversationID) ?? mention.senderName ?? "")
                .lineLimit(1)
            Text(mention.sentAt, format: .dateTime.month(.abbreviated).day().hour().minute())
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(.rect)
    }

    private func rename(_ package: SavedPackage) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != package.name else { return }
        Task { await model.rename(package, to: trimmed) }
    }

    private func copy(_ package: SavedPackage) {
        Signposts.signposter.emitEvent(Signposts.packageCopy, "detail")
        UIPasteboard.plain.string = package.key
        copied = true
        Task {
            try? await Task.sleep(for: .seconds(1.5))
            copied = false
        }
    }
}
#endif
