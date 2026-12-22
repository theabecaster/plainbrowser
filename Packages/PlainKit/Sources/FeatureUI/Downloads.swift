import Foundation

/// One row of the Downloads list. WebEngine's `Download` has exactly these members, so the shell
/// conforms it with an empty extension (`extension Download: DownloadListItem {}`); FeatureUI
/// can't import WebEngine.
public protocol DownloadListItem: AnyObject {
    var id: UUID { get }
    var filename: String { get }
    /// Bytes so far and in all (`totalUnitCount` is -1 or 0 while unknown).
    var progress: Progress { get }
    /// The saved file, once finished.
    var fileURL: URL? { get }
    var isInProgress: Bool { get }
    var isCancelled: Bool { get }
    /// Failed or cancelled, and it can download again (its tab is still open).
    var canRetry: Bool { get }
    func cancel()
    /// Downloads it again; the new download takes this row's place.
    func retry()
    /// A finished row whose file is known to be its own (its identity was kept), so Delete File
    /// can delete it. A row an earlier build kept has no identity: it offers no Delete File,
    /// since its file can't be proved to be the one it saved (Show in Files still can).
    var canDeleteFile: Bool { get }
    /// Deletes the finished file and its row.
    func deleteFile()
}

/// Where the list comes from. WebEngine's `DownloadCoordinator` has these members
/// (`extension DownloadCoordinator: DownloadListSource {}`). `downloads` must be observable, so the
/// list updates as downloads start.
public protocol DownloadListSource: AnyObject {
    associatedtype Item: DownloadListItem
    /// Oldest first; the list shows the newest on top.
    var downloads: [Item] { get }
    /// The downloads folder, for "Show in Files".
    var directory: URL { get }
    /// Clear List: the rows that ended go, the files stay.
    func clearList()
    /// Drops the rows whose file is gone (deleted in Files), off the main thread.
    func refreshFiles() async
}

/// What a row says under the file name.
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

    /// The Files app's address for a folder in the app's Documents.
    static func filesAppURL(for folder: URL) -> URL? {
        URL(string: "shareddocuments://" + folder.path(percentEncoded: true))
    }
}

#if os(iOS)
import PerfSignposts
import QuickLook
import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// The Downloads sheet: newest first, with progress and Cancel while running; tap a finished file
/// to open it in Quick Look, or long-press for Show in Files and Share. Low frequency, so SwiftUI.
public struct DownloadsView<Source: DownloadListSource>: View {
    private let source: Source
    private let onDone: (() -> Void)?
    @State private var preview: URL?
    /// The finished row whose file Delete File asked about.
    @State private var pendingDelete: Source.Item?
    @Environment(\.openURL) private var openURL

    public init(source: Source, onDone: (() -> Void)? = nil) {
        self.source = source
        self.onDone = onDone
    }

    public var body: some View {
        let items = Array(source.downloads.reversed())
        NavigationStack {
            List {
                Section {
                    ForEach(items, id: \.id) { item in
                        DownloadRow(item: item, open: open, showInFiles: showInFiles) { pendingDelete = item }
                            .swipeActions {
                                if item.fileURL != nil, item.canDeleteFile {
                                    Button("Delete File", role: .destructive) { pendingDelete = item }
                                        .tint(Style.destructive)
                                }
                            }
                            // On the row it asks about: on a wide screen a popover pointing at
                            // it, never at the whole sheet's top.
                            .confirmationDialog(
                                "Delete \u{201C}\(item.filename)\u{201D}?",
                                isPresented: Binding(get: { pendingDelete?.id == item.id }, set: { if !$0, pendingDelete?.id == item.id { pendingDelete = nil } }),
                                titleVisibility: .visible
                            ) {
                                Button("Delete File", role: .destructive) { item.deleteFile() }
                            } message: {
                                Text("The file is removed from Files.")
                            }
                    }
                    .paperRows()
                }
                // The folder as a row that says what it does, in the accent like a list's action
                // (clarity audit 22: a bare folder in the header named nothing).
                if !items.isEmpty {
                    Section {
                        // On the file rows' symbol column and text inset (`DownloadRowLayout`), not
                        // Label's own spacing, which started both a little left of them.
                        Button { showInFiles(source.directory) } label: {
                            HStack(spacing: DownloadRowLayout.spacing) {
                                Image(systemName: "folder")
                                    .font(.title2)
                                    .frame(width: DownloadRowLayout.iconColumn)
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
            .paperSheet()
            .overlay {
                if items.isEmpty {
                    PaperEmptyState(message: String(localized: "Files you download show up here."), systemImage: "arrow.down.circle")
                }
            }
            .sheetTitle(String(localized: "Downloads"), onDone: onDone) {
                // Only rows that ended can go; a running one keeps its row until it ends.
                if items.contains(where: { !$0.isInProgress }) {
                    Button("Clear") { source.clearList() }
                        .buttonStyle(SheetHeaderButtonStyle(alignment: .leading))
                        .accessibilityLabel("Clear List")
                        .accessibilityHint("Removes the rows. The files stay in Files.")
                        .accessibilityIdentifier("downloads.clear")
                }
            }
            .quickLookPreview($preview, in: items.compactMap(\.fileURL))
        }
        .tint(Style.accent)
        .onAppear { Signposts.signposter.emitEvent(Signposts.downloadsShow) }
        // A file deleted in Files leaves the list.
        .task { await source.refreshFiles() }
    }

    private func open(_ url: URL) {
        Signposts.signposter.emitEvent(Signposts.downloadPreview)
        preview = url
    }

    private func showInFiles(_ url: URL) {
        Signposts.signposter.emitEvent(Signposts.downloadShowInFiles)
        let folder = url.hasDirectoryPath ? url : url.deletingLastPathComponent()
        if let files = DownloadStatusText.filesAppURL(for: folder) { openURL(files) }
    }
}

/// The Downloads list's columns, shared by the file rows and Show in Files so their symbols and
/// words line up: a 32 pt symbol column (the title2 symbols' widest), 12 pt to the text.
enum DownloadRowLayout {
    static let iconColumn: CGFloat = 32
    static let spacing: CGFloat = 12
}

struct DownloadRow<Item: DownloadListItem>: View {
    let item: Item
    let open: (URL) -> Void
    let showInFiles: (URL) -> Void
    /// Delete File, which the list confirms.
    let delete: () -> Void
    /// The row's place on screen, where the share sheet presents from (its popover's anchor on
    /// a wide screen).
    @State private var anchor = ShareAnchor()

    var body: some View {
        let file = item.fileURL
        HStack(spacing: 12) {
            // Only a finished row is a button (Quick Look): a running, failed or cancelled one has
            // no file to open (docs/state-rules.md §6, Downloads).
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
                Button("Share", systemImage: "square.and.arrow.up") { anchor.share(file) }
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

    /// The symbol, name and status, with progress while it runs.
    private var rowContent: some View {
        let file = item.fileURL
        return HStack(spacing: DownloadRowLayout.spacing) {
            Image(systemName: symbol)
                .font(.title2)
                .foregroundStyle(file == nil ? AnyShapeStyle(.secondary) : AnyShapeStyle(Style.accent))
                .frame(width: DownloadRowLayout.iconColumn)
            VStack(alignment: .leading, spacing: 4) {
                // An ended download with no file (failed, cancelled) reads as inactive,
                // but stays legible: secondary, not the disabled dimming.
                Text(item.filename)
                    .foregroundStyle(file == nil && !item.isInProgress ? .secondary : .primary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                if item.isInProgress {
                    // Progress changes many times a second; redraw twice a second, only
                    // while this row is running.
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

    /// Emits the share signpost and presents the share sheet for `file` over whatever is on top.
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

/// An empty view behind the row that hands `ShareAnchor` the row's place in UIKit.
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

/// Quick Look for finished downloads, for the shell to present from UIKit (for example from a
/// "Download finished" toast). Starts at `selected` and swipes through `files`.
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

    /// Whether Quick Look can show `file`.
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
