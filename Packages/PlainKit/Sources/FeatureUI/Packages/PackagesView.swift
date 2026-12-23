#if os(iOS)
import BrowserCore
import DesignSystem
import os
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

    public init(
        track: @escaping (SavedPackage) -> Void, mentions: @escaping (String) async -> [PackageMentionItem],
        chatTitle: @escaping (UUID) -> String?, openMention: @escaping (PackageMentionItem) -> Void
    ) {
        self.track = track
        self.mentions = mentions
        self.chatTitle = chatTitle
        self.openMention = openMention
    }
}

/// A code to add from a carrier's tracking page (the pill's package glyph, packages-from-page):
/// Add Package opens with it and its carrier filled in, the name focused, and saves the page as
/// its source.
public struct PackageAddSeed: Hashable, Sendable {
    public var code: PackageCode
    public var sourceURL: URL?
    public var sourceTitle: String?

    public init(code: PackageCode, sourceURL: URL?, sourceTitle: String?) {
        self.code = code
        self.sourceURL = sourceURL
        self.sourceTitle = sourceTitle
    }
}

/// Where the Packages sheet's stack goes: a package's detail, or Add Package (by hand, or with a
/// page's code).
enum PackagesRoute: Hashable {
    case package(String)
    case add
    case addFrom(PackageAddSeed)
}

/// The Packages sheet: saved packages on their way first, then received ones (kept 30 days),
/// searchable. A tap opens the detail; swipe right marks received or not, left deletes. Always
/// in More (packages-polish, owner 2026-12-19): empty, it says where packages come from and
/// offers Add Package; with packages, "+" in its header adds one by hand.
public struct PackagesView: View {
    @Bindable private var model: PackagesModel
    private let actions: PackagesActions
    private let onDone: (() -> Void)?
    @State private var path: [PackagesRoute]
    /// Add Package asked for, until its field is on screen.
    @State private var addShow: OSSignpostIntervalState?

    /// `opening`: a package's key to show its detail at once (a strip's saved glyph). `adding`: a
    /// page's code, for Add Package at once; saved, the sheet closes (`onDone`) and the page's
    /// glyph fills.
    public init(
        model: PackagesModel, opening: String? = nil, adding: PackageAddSeed? = nil, actions: PackagesActions, onDone: (() -> Void)? = nil
    ) {
        self.model = model
        self.actions = actions
        self.onDone = onDone
        _path = State(initialValue: adding.map { [.addFrom($0)] } ?? opening.map { [.package($0)] } ?? [])
    }

    /// Nothing saved at all (not a search that found nothing): the empty state, no search field.
    private var isEmpty: Bool { model.isLoaded && model.packages.isEmpty }

    public var body: some View {
        NavigationStack(path: $path) {
            List {
                if !model.unsavedNames.isEmpty {
                    UnsavedNameRow(model: model)
                }
                if !model.packages.isEmpty {
                    SheetSearchRow(prompt: PackagesWording.search, text: $model.query)
                }
                if !model.onTheWay.isEmpty {
                    Section { rows(model.onTheWay) }
                }
                if !model.received.isEmpty {
                    Section(PackagesWording.received) { rows(model.received) }
                }
            }
            .paperSheet()
            .animation(.snappy(duration: 0.25), value: model.packages)
            .overlay {
                if model.loadFailed {
                    ReadFailedView(message: String(localized: "Couldn't load."), systemImage: "shippingbox") { await model.reload() }
                } else if isEmpty {
                    PaperEmptyState(
                        message: PackagesWording.empty, systemImage: "shippingbox",
                        action: PaperEmptyAction(title: PackagesWording.addPackage, systemImage: "plus", identifier: "packages.add", perform: add)
                    )
                } else if model.isLoaded, model.onTheWay.isEmpty, model.received.isEmpty {
                    ContentUnavailableView.search(text: model.query)
                }
            }
            .sheetTitle(PackagesWording.packages, onDone: onDone) {
                // The list's way to add one by hand; the empty state has its own button.
                if !model.packages.isEmpty {
                    Button(PackagesWording.addPackage, systemImage: "plus", action: add)
                        .labelStyle(.iconOnly)
                        .buttonStyle(SheetHeaderButtonStyle(font: .body.weight(.semibold), alignment: .leading))
                        .accessibilityIdentifier("packages.add")
                }
            }
            .navigationDestination(for: PackagesRoute.self) { route in
                switch route {
                case .package(let key):
                    PackageDetailView(model: model, key: key, actions: actions)
                case .add:
                    PackageAddView(model: model) { key in
                        // Saved already: its detail in place of Add Package.
                        path = [.package(key)]
                    }
                    .onAppear {
                        if let addShow { Signposts.signposter.endInterval(Signposts.packageAddShow, addShow) }
                        addShow = nil
                    }
                case .addFrom(let seed):
                    PackageAddView(model: model, seed: seed, onSaved: onDone) { key in
                        path = [.package(key)]
                    }
                }
            }
        }
        .tint(Style.accent)
        // Closing the sheet gives up a name the store refused (owner, 2026-12-20).
        .onDisappear { Task { await model.dropUnsavedNames() } }
        .task {
            Signposts.signposter.emitEvent(Signposts.packagesShow)
            await model.reload()
        }
    }

    private func add() {
        addShow = Signposts.signposter.beginInterval(Signposts.packageAddShow)
        path.append(.add)
    }

    private func rows(_ packages: [SavedPackage]) -> some View {
        ForEach(packages) { package in
            NavigationLink(value: PackagesRoute.package(package.key)) {
                PackageRow(package: package)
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
            // As Reading List's rows: the row's own actions on a long press.
            .contextMenu {
                Button(PackagesWording.trackPackage, systemImage: "arrow.up.forward.app") {
                    Signposts.signposter.emitEvent(Signposts.packageTrack, "list")
                    actions.track(package)
                }
                Button(PackagesWording.copyCode, systemImage: "doc.on.doc") {
                    Signposts.signposter.emitEvent(Signposts.packageCopy, "list")
                    UIPasteboard.plain.string = package.key
                }
                Button(
                    package.isReceived ? PackagesWording.notReceived : PackagesWording.received,
                    systemImage: package.isReceived ? "shippingbox" : "checkmark"
                ) {
                    Task { await model.setReceived(package, !package.isReceived) }
                }
                Section {
                    Button(PackagesWording.delete, systemImage: "trash", role: .destructive) {
                        Task { await model.remove(package) }
                    }
                }
            }
        }
        .paperRows()
    }
}

/// A row in Reading List's shape: the name, then one footnote line with the carrier (its mark,
/// as words), the code short and the day it was saved.
///
/// No live status in v1 (owner, 2026-12-18). Should a carrier's status come later, its mark joins
/// the footnote line; nothing is held for it now.
struct PackageRow: View {
    let package: SavedPackage

    private var detail: String {
        // A code with no carrier shows its code and day only ("Package" there says nothing).
        let carrier = package.carrier == .other ? nil : package.carrier.name
        return [carrier, PackageCode.shortened(package.key), package.savedAt.formatted(.dateTime.month(.abbreviated).day())]
            .compactMap { $0 }
            .joined(separator: " · ")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(package.name)
                .foregroundStyle(.primary)
                .lineLimit(2)
            Text(detail)
                .font(.footnote)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
        .accessibilityValue(package.isReceived ? PackagesWording.received : "")
    }
}

/// One package: its name (edited in place), Track, the code with Copy, where it was mentioned,
/// Received and Delete.
/// A name the store refused: "Couldn't save." with Try Again, as "Couldn't load." (owner,
/// 2026-12-20). Try Again writes the waiting names again.
private struct UnsavedNameRow: View {
    let model: PackagesModel

    var body: some View {
        Section {
            ReadFailedView(message: String(localized: "Couldn't save."), systemImage: "shippingbox") { await model.reload() }
        }
        .paperRows()
    }
}

struct PackageDetailView: View {
    @Bindable var model: PackagesModel
    let key: String
    let actions: PackagesActions
    @State private var name = ""
    /// The person typed in the name: only then does leaving write it (a rename from another
    /// device meanwhile is never undone by closing the detail).
    @State private var edited = false
    @State private var mentions: [PackageMentionItem]?
    @State private var asksDelete = false
    @State private var copied = false
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dismiss) private var dismiss

    private var package: SavedPackage? { model.package(forKey: key) }
    /// A filled button's label, as Site Comments' Try Again: white by day, the paper's deep tone
    /// on the night's pale accent.
    private var onAccent: Color { colorScheme == .dark ? Color(uiColor: Palette.background) : .white }

    var body: some View {
        List {
            Group {
                if let package {
                    Section {
                        TextField(PackagesWording.name, text: Binding(get: { name }, set: { name = $0; edited = true }))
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
                        .foregroundStyle(onAccent)
                        .controlSize(.large)
                        .listRowSeparator(.hidden)
                        .accessibilityIdentifier("package.detail.track")
                    }
                    if model.unsavedNames.contains(package.id) {
                        UnsavedNameRow(model: model)
                    }
                    Section {
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                if package.carrier != .other {
                                    Text(package.carrier.name).font(.footnote).foregroundStyle(.secondary)
                                }
                                Text(package.code).font(.body.monospaced()).textSelection(.enabled)
                            }
                            Spacer()
                            Button(PackagesWording.copyCode, systemImage: copied ? "checkmark" : "doc.on.doc") { copy(package) }
                                .labelStyle(.iconOnly)
                                .contentTransition(.symbolEffect(.replace))
                                .accessibilityIdentifier("package.detail.copy")
                        }
                        Text(savedLine(package)).font(.footnote).foregroundStyle(.secondary)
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
            .paperRows()
        }
        .paperSheet()
        // The sheet's own pinned header with Back, as every pushed screen in a sheet: the system
        // bar put Back in the Duo's outer status rail, outside the sheet (design lead, 2026-12-19).
        .sheetTitle(package?.carrier.name ?? "")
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
        // A name changed elsewhere shows here unless the person is editing it.
        .onChange(of: package?.name) { _, stored in if !edited, let stored { name = stored } }
        .onDisappear { if let package { rename(package) } }
        .task(id: key) {
            Signposts.signposter.emitEvent(Signposts.packageDetail, "show")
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
        guard edited else { return }
        edited = false
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != package.name else { return }
        Task { await model.rename(package, to: trimmed) }
    }

    /// "Saved Dec 18", or "Saved Dec 18 from shop.example".
    private func savedLine(_ package: SavedPackage) -> String {
        let day = package.savedAt.formatted(.dateTime.month(.abbreviated).day())
        guard let host = package.sourceURL?.host() else { return PackagesWording.savedOn(day) }
        return PackagesWording.savedOn(day, from: host)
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
