import Foundation

/// One row of the Downloads list. FeatureUI can't import WebEngine, so the shell conforms
/// WebEngine's `Download` with an empty extension: keep the members the same.
public protocol DownloadListItem: AnyObject {
    var id: UUID { get }
    var filename: String { get }
    /// A private tab's.
    var isPrivate: Bool { get }
    /// Bytes so far and in all (`totalUnitCount` is -1 or 0 while unknown).
    var progress: Progress { get }
    var fileURL: URL? { get }
    var isInProgress: Bool { get }
    var isCancelled: Bool { get }
    var canRetry: Bool { get }
    func cancel()
    /// Downloads it again; the new download takes this row's place.
    func retry()
    /// A finished row whose file is known to be its own (its identity was kept). A row without an
    /// identity offers no Delete File: its file can't be proved to be the one it saved.
    var canDeleteFile: Bool { get }
    func deleteFile()
}

/// Where the list comes from; the shell conforms WebEngine's `DownloadCoordinator`. `downloads`
/// must be observable, so the list updates as downloads start.
public protocol DownloadListSource: AnyObject {
    associatedtype Item: DownloadListItem
    /// Oldest first; the list shows the newest on top.
    var downloads: [Item] { get }
    var directory: URL { get }
    /// Clear List: the rows that ended go, the files stay.
    func clearList()
    /// Drops the rows whose file is gone (deleted in Files), off the main thread.
    func refreshFiles() async
}

nonisolated enum DownloadStatusText {
    static func subtitle(
        isInProgress: Bool, isCancelled: Bool, isFinished: Bool, completed: Int64, total: Int64
    ) -> String {
        if isInProgress {
            guard completed > 0 else { return String(localized: "Starting…", comment: "A download that has not received data yet") }
            return total > 0
                ? String(localized: "\(bytes(completed)) of \(bytes(total))", comment: "A download's progress: bytes so far of its size")
                : bytes(completed)
        }
        if isFinished { return completed > 0 ? bytes(completed) : String(localized: "Downloaded") }
        return isCancelled ? String(localized: "Cancelled", comment: "A download's state") : String(localized: "Failed", comment: "A download's state")
    }

    static func bytes(_ count: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: count, countStyle: .file)
    }

    static func filesAppURL(for folder: URL) -> URL? {
        URL(string: "shareddocuments://" + folder.path(percentEncoded: true))
    }
}

#if os(iOS)
import DesignSystem
import PerfSignposts
import QuickLook
import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// What a row has put over the Downloads sheet.
@Observable
final class DownloadsOverlay {
    var preview: URL?
    /// The row whose Delete File asks.
    var deleting: UUID?
    /// A private row opened the latest preview, question or share sheet.
    @ObservationIgnored var isPrivate = false
}

/// The Downloads sheet as the shell finds it among what is presented.
public protocol DownloadsSheet: UIViewController {
    /// The private rows went or came back: the sheet shows it in this turn.
    /// - Parameter hidesFiles: one of those hidden has a file.
    func privateRowsChanged(areHidden: Bool, hidesFiles: Bool)
}

public final class DownloadsController<Source: DownloadListSource>: UIHostingController<DownloadsView<Source>>, DownloadsSheet {
    private let overlay: DownloadsOverlay

    public init(source: Source, onDone: (() -> Void)? = nil) {
        let overlay = DownloadsOverlay()
        self.overlay = overlay
        super.init(rootView: DownloadsView(source: source, overlay: overlay, onDone: onDone))
    }

    @available(*, unavailable)
    required dynamic init?(coder: NSCoder) { fatalError() }

    public func privateRowsChanged(areHidden: Bool, hidesFiles: Bool) {
        // Quick Look swipes through every file of the list, so a preview that can reach a hidden one closes too.
        if areHidden, overlay.isPrivate || (hidesFiles && overlay.preview != nil) { closeOverlay() }
        UIView.performWithoutAnimation {
            if areHidden { Self.dismissMenus(in: view) }
            view.setNeedsLayout()
            view.layoutIfNeeded()
        }
    }

    /// A row's menu holds the row up, and its file. SwiftUI says neither which one is open nor closes it.
    private static func dismissMenus(in view: UIView) {
        for case let menu as UIContextMenuInteraction in view.interactions { menu.dismissMenu() }
        for view in view.subviews { dismissMenus(in: view) }
    }

    /// Hidden first: a dismissal may take a while.
    private func closeOverlay() {
        let isOwn = overlay.preview != nil || overlay.deleting != nil
        overlay.isPrivate = false
        var next = presentedViewController
        while let shown = next {
            shown.presentationController?.containerView?.isHidden = true
            next = shown.presentedViewController
        }
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            overlay.preview = nil
            overlay.deleting = nil
        }
        guard let shown = presentedViewController else { return }
        // SwiftUI takes down what it put up; the share sheet is UIKit's.
        if isOwn { finishLater(shown) } else { finishClosing(shown) }
    }

    /// UIKit does not close what is still opening: asked again until it is gone.
    private func finishClosing(_ shown: UIViewController) {
        guard presentedViewController === shown else { return }
        if !shown.isBeingPresented, !shown.isBeingDismissed { dismiss(animated: false) }
        finishLater(shown)
    }

    private func finishLater(_ shown: UIViewController) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self, weak shown] in
            guard let self, let shown else { return }
            finishClosing(shown)
        }
    }
}

/// The Downloads sheet, newest first.
public struct DownloadsView<Source: DownloadListSource>: View {
    private let source: Source
    private let onDone: (() -> Void)?
    @Bindable private var overlay: DownloadsOverlay
    @Environment(\.openURL) private var openURL

    init(source: Source, overlay: DownloadsOverlay = DownloadsOverlay(), onDone: (() -> Void)? = nil) {
        self.source = source
        _overlay = Bindable(overlay)
        self.onDone = onDone
    }

    public var body: some View {
        let items = Array(source.downloads.reversed())
        NavigationStack {
            List {
                Section {
                    ForEach(items, id: \.id) { item in
                        DownloadRow(
                            item: item, open: { open($0, from: item) }, showInFiles: showInFiles,
                            willShare: { overlay.isPrivate = item.isPrivate }, delete: { askToDelete(item) }
                        )
                            .swipeActions {
                                if item.fileURL != nil, item.canDeleteFile {
                                    Button("Delete File", role: .destructive) { askToDelete(item) }
                                        .tint(Style.destructive)
                                }
                            }
                            // On the row it asks about, so a wide screen's popover points at it.
                            .confirmationDialog(
                                "Delete \u{201C}\(item.filename)\u{201D}?",
                                isPresented: Binding(get: { overlay.deleting == item.id }, set: { if !$0, overlay.deleting == item.id { overlay.deleting = nil } }),
                                titleVisibility: .visible
                            ) {
                                Button("Delete File", role: .destructive) { item.deleteFile() }
                            } message: {
                                Text("The file is removed from Files.")
                            }
                    }
                    .paperRows()
                }
                if !items.isEmpty {
                    Section {
                        // `DownloadGlyph` instead of `Label`, whose own spacing starts both left of the file
                        // rows' symbols and text.
                        Button { showInFiles(source.directory) } label: {
                            HStack(spacing: Spacing.m) {
                                DownloadGlyph(symbol: "folder")
                                    .accessibilityHidden(true)
                                Text("Show in Files")
                            }
                            .foregroundStyle(Style.accent)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .contentShape(.rect)
                        }
                        .accessibilityIdentifier("downloads.showInFiles")
                        .accessibilityHint("Opens the Downloads folder in the Files app")
                    }
                    .paperRows()
                }
            }
            .paperList()
            .overlay {
                if items.isEmpty {
                    PaperEmptyState(message: String(localized: "Files you download show up here."), systemImage: "arrow.down.circle")
                }
            }
            .sheetTitle(String(localized: "Downloads"), onDone: onDone) {
                if items.contains(where: { !$0.isInProgress }) {
                    Button("Clear") { source.clearList() }
                        .buttonStyle(SheetHeaderButtonStyle(alignment: .leading))
                        .accessibilityLabel("Clear List")
                        .accessibilityHint("Removes the rows. The files stay in Files.")
                        .accessibilityIdentifier("downloads.clear")
                }
            }
            .quickLookPreview($overlay.preview, in: items.compactMap(\.fileURL))
        }
        .tint(Style.accent)
        .onAppear { Signposts.signposter.emitEvent(Signposts.downloadsShow) }
        .task { await source.refreshFiles() }
    }

    private func open(_ url: URL, from item: Source.Item) {
        Signposts.signposter.emitEvent(Signposts.downloadPreview)
        overlay.isPrivate = item.isPrivate
        overlay.preview = url
    }

    private func askToDelete(_ item: Source.Item) {
        overlay.isPrivate = item.isPrivate
        overlay.deleting = item.id
    }

    private func showInFiles(_ url: URL) {
        Signposts.signposter.emitEvent(Signposts.downloadShowInFiles)
        let folder = url.hasDirectoryPath ? url : url.deletingLastPathComponent()
        if let files = DownloadStatusText.filesAppURL(for: folder) { openURL(files) }
    }
}

/// The symbol column shared by the file rows and Show in Files: 32 pt, the widest title2 symbol.
struct DownloadGlyph: View {
    let symbol: String
    @ScaledMetric(relativeTo: .title2) private var column: CGFloat = 32

    var body: some View {
        Image(systemName: symbol).font(.title2).frame(width: column)
    }
}

struct DownloadRow<Item: DownloadListItem>: View {
    let item: Item
    let open: (URL) -> Void
    let showInFiles: (URL) -> Void
    let willShare: () -> Void
    let delete: () -> Void
    @State private var anchor = ShareAnchor()

    var body: some View {
        let file = item.fileURL
        HStack(spacing: 12) {
            // Only a finished row is a button: the others have no file to open (docs/state-rules.md).
            if let file {
                Button {
                    open(file)
                } label: {
                    rowContent
                }
                .tint(.primary)
            } else {
                rowContent
            }
            if item.isInProgress {
                Button("Cancel Download", systemImage: "xmark.circle.fill") { item.cancel() }
                    .labelStyle(.iconOnly)
                    .font(.title2)
                    .foregroundStyle(.secondary)
                    .buttonStyle(.borderless)
                    .frame(minWidth: 44, minHeight: 44)
                    .accessibilityIdentifier("downloads.cancel")
            } else if item.canRetry {
                Button("Retry Download", systemImage: "arrow.clockwise.circle.fill") { item.retry() }
                    .labelStyle(.iconOnly)
                    .font(.title2)
                    .foregroundStyle(Style.accent)
                    .buttonStyle(.borderless)
                    .frame(minWidth: 44, minHeight: 44)
                    .accessibilityIdentifier("downloads.retry")
            }
        }
        .background(ShareAnchorView(anchor: anchor))
        .contextMenu {
            if let file {
                Button("Open", systemImage: "eye") { open(file) }
                Button("Show in Files", systemImage: "folder") { showInFiles(file) }
                // A button, not `ShareLink`: ShareLink gives no hook for the share signpost.
                Button("Share", systemImage: "square.and.arrow.up") {
                    willShare()
                    anchor.share(file)
                }
                if item.canDeleteFile {
                    Section {
                        Button("Delete File", systemImage: "trash", role: .destructive) { delete() }
                    }
                }
            }
            if item.isInProgress {
                Button("Cancel Download", systemImage: "xmark", role: .destructive) { item.cancel() }
            }
            if item.canRetry {
                Button("Retry", systemImage: "arrow.clockwise") { item.retry() }
            }
        }
    }

    private var rowContent: some View {
        let file = item.fileURL
        return HStack(spacing: Spacing.m) {
            DownloadGlyph(symbol: symbol)
                .foregroundStyle(file == nil ? AnyShapeStyle(.secondary) : AnyShapeStyle(Style.accent))
            VStack(alignment: .leading, spacing: 4) {
                // An ended download with no file (failed, cancelled) reads as inactive,
                // but stays legible: secondary, not the disabled dimming.
                Text(item.filename)
                    .foregroundStyle(file == nil && !item.isInProgress ? .secondary : .primary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                if item.isInProgress {
                    // Progress changes many times a second: redraw twice a second, only while running.
                    TimelineView(.periodic(from: .now, by: 0.5)) { _ in
                        VStack(alignment: .leading, spacing: 4) {
                            ProgressView(value: fraction)
                                .tint(Style.accent)
                            status
                        }
                    }
                } else {
                    status
                }
            }
            Spacer(minLength: 0)
        }
        .contentShape(.rect)
    }

    private var status: some View {
        Text(DownloadStatusText.subtitle(
            isInProgress: item.isInProgress, isCancelled: item.isCancelled, isFinished: item.fileURL != nil,
            completed: item.progress.completedUnitCount, total: item.progress.totalUnitCount
        ))
        .font(.footnote)
        .foregroundStyle(.secondary)
        .monospacedDigit()
    }

    private var fraction: Double {
        let total = item.progress.totalUnitCount
        guard total > 0 else { return 0 }
        return min(1, Double(item.progress.completedUnitCount) / Double(total))
    }

    private var symbol: String {
        if item.isInProgress { return "arrow.down.circle" }
        if item.fileURL == nil { return item.isCancelled ? "xmark.circle" : "exclamationmark.circle" }
        guard let type = UTType(filenameExtension: (item.filename as NSString).pathExtension) else { return "doc" }
        if type.conforms(to: .pdf) { return "doc.richtext" }
        if type.conforms(to: .image) { return "photo" }
        if type.conforms(to: .movie) { return "film" }
        if type.conforms(to: .audio) { return "music.note" }
        if type.conforms(to: .archive) { return "doc.zipper" }
        return "doc"
    }
}

/// Where a row's share sheet presents from: the row's own UIKit view, so the sheet comes from the
/// window the row is in (the Duo's inner screen can have two) and, on a wide screen, points at it.
@MainActor
final class ShareAnchor {
    weak var view: UIView?

    func share(_ file: URL) {
        guard let view, var top = view.window?.rootViewController else { return }
        while let presented = top.presentedViewController, !presented.isBeingDismissed { top = presented }
        Signposts.signposter.emitEvent(Signposts.share, "download")
        let sheet = UIActivityViewController(activityItems: [file], applicationActivities: nil)
        sheet.popoverPresentationController?.sourceView = view
        sheet.popoverPresentationController?.sourceRect = view.bounds
        top.present(sheet, animated: true)
    }
}

private struct ShareAnchorView: UIViewRepresentable {
    let anchor: ShareAnchor

    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.isUserInteractionEnabled = false
        view.isAccessibilityElement = false
        anchor.view = view
        return view
    }

    func updateUIView(_ view: UIView, context: Context) {
        anchor.view = view
    }
}

/// Quick Look for finished downloads, presented by the shell from UIKit. Starts at `selected` and
/// swipes through `files`.
public final class FilePreviewController: QLPreviewController, QLPreviewControllerDataSource {
    private let files: [URL]

    public init(files: [URL], selected: URL? = nil) {
        self.files = files
        super.init(nibName: nil, bundle: nil)
        dataSource = self
        if let selected, let index = files.firstIndex(of: selected) { currentPreviewItemIndex = index }
        Signposts.signposter.emitEvent(Signposts.downloadPreview)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    public static func canPreview(_ file: URL) -> Bool {
        QLPreviewController.canPreview(file as NSURL)
    }

    public nonisolated func numberOfPreviewItems(in controller: QLPreviewController) -> Int {
        MainActor.assumeIsolated { files.count }
    }

    public nonisolated func previewController(_ controller: QLPreviewController, previewItemAt index: Int) -> any QLPreviewItem {
        MainActor.assumeIsolated { files[index] as NSURL }
    }
}

#if DEBUG
#Preview("Downloads") {
    DownloadsView(source: PreviewData.downloads())
}
#endif
#endif
