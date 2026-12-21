#if canImport(UIKit)
import BrowserCore
import Foundation
import Observation
import PerfSignposts
import Storage
import UIKit
import WebKit

/// One download, for the shell's downloads list.
@Observable
public final class Download: Identifiable {
    public enum State: Equatable, Sendable {
        case inProgress
        /// The file, in the downloads folder.
        case finished(URL)
        case failed(String)
        case cancelled
        /// A Wallet pass, handed to the system's Add to Wallet sheet: no file was kept.
        case inWallet
        /// A calendar event, a contact card or a 3D model, handed to the system's sheet for it
        /// (`SystemFileKind`): no file was kept.
        case handedOff
    }

    public let id: UUID
    public let sourceURL: URL?
    /// The tab whose page started it.
    public let tabID: UUID?
    /// Started from a private tab: listed only while the private session lasts, never kept
    /// (docs/privacy.md).
    public let isPrivate: Bool
    public internal(set) var filename: String
    public internal(set) var state = State.inProgress
    /// A Wallet pass (`WalletPassRules`), known once WebKit has the response: it goes to the Add to
    /// Wallet sheet when it ends, and is no row in Downloads.
    public internal(set) var isWalletPass = false
    /// A Wallet pass that Wallet couldn't take (PassKit couldn't read it): saved as a download
    /// instead, and its toast says so.
    public internal(set) var isUnreadablePass = false
    /// A calendar file, contact card or 3D model (`SystemFileRules`), known once WebKit has the
    /// response: it goes to the system's sheet when it ends, and is no row in Downloads. Nil again
    /// when the sheet can't take it: it is then saved as a download like any file.
    public internal(set) var systemFile: SystemFileKind?
    /// When it finished, for the kept list's order.
    @ObservationIgnored var finishedAt: Date?
    /// The finished file's identity on disk (its file number), read when it was saved and kept
    /// with its row (`DownloadEntry.fileNumber`): Delete File deletes only that file, never a
    /// newer one that took its name, even one that did while Plain was closed. Nil when unknown
    /// (a row an earlier build kept): Delete File then removes only the row.
    @ObservationIgnored var fileNumber: UInt64?
    /// WebKit's progress, updated many times a second, so it is not observed: bind it with
    /// `UIProgressView.observedProgress`.
    @ObservationIgnored public let progress: Progress

    @ObservationIgnored weak var webKitDownload: WKDownload?
    /// Where WebKit writes while it runs: a folder of its own outside Files
    /// (`DownloadCoordinator.stagingDirectory`), so a partial file never shows in Files.
    @ObservationIgnored var staging: URL?
    @ObservationIgnored weak var coordinator: DownloadCoordinator?
    /// The window's pool that started it: its shell hears the end, and Retry runs there.
    @ObservationIgnored weak var pool: WebViewPool?
    /// The tab that started it, while it is open: Retry downloads again with its cookies.
    @ObservationIgnored weak var tab: Tab?
    /// The private session it started in (`DownloadCoordinator.privateSession`).
    @ObservationIgnored var privateSession = 0

    init(id: UUID = UUID(), sourceURL: URL?, tabID: UUID?, isPrivate: Bool = false, progress: Progress) {
        self.id = id
        self.sourceURL = sourceURL
        self.tabID = tabID
        self.isPrivate = isPrivate
        self.progress = progress
        filename = sourceURL?.lastPathComponent ?? "download"
    }

    /// A finished download kept from an earlier launch.
    init(entry: DownloadEntry, file: URL) {
        id = entry.id
        sourceURL = entry.sourceURL
        tabID = nil
        isPrivate = false
        progress = Progress(totalUnitCount: entry.bytes)
        progress.completedUnitCount = entry.bytes
        filename = entry.fileName
        state = .finished(file)
        finishedAt = entry.finishedAt
        fileNumber = entry.fileNumber
    }

    public func cancel() {
        guard state == .inProgress else { return }
        if let download = webKitDownload {
            coordinator?.cancel(download)
        } else {
            // WebKit is done with it: its blob is being read from the page (`readBlob`).
            coordinator?.cancelBlobRead(self)
        }
    }

    /// Failed or cancelled, from a web address, and its tab still open (its cookies and profile
    /// are what the download needs). A `blob:` address belonged to a page that may be gone.
    public var canRetry: Bool {
        switch state {
        case .failed, .cancelled: break
        case .inProgress, .finished, .inWallet, .handedOff: return false
        }
        guard let scheme = sourceURL?.scheme?.lowercased(), ["http", "https", "data"].contains(scheme) else { return false }
        // A closed tab keeps no pool (`WebViewPool.close`).
        guard let tab, let pool else { return false }
        return tab.pool === pool
    }

    /// Downloads it again from its tab; the new download takes this row's place.
    public func retry() {
        guard canRetry else { return }
        coordinator?.retry(self)
    }

    /// Finished, with its file's identity known: Delete File can prove the file is this row's.
    /// A row an earlier build kept has none (`DownloadEntry.fileNumber`) and offers no Delete File.
    public var canDeleteFile: Bool { fileURL != nil && fileNumber != nil }

    /// Deletes the finished file and its row.
    public func deleteFile() {
        coordinator?.deleteFile(of: self)
    }

    // MARK: For the downloads list and Quick Look

    /// The saved file once the download finished: open it in Quick Look, share it or show it in
    /// Files. Nil while in progress and after a failure or cancel.
    public var fileURL: URL? {
        if case .finished(let url) = state { url } else { nil }
    }

    public var isInProgress: Bool { state == .inProgress }

    public var isCancelled: Bool { state == .cancelled }
}

/// Runs every `WKDownload` (docs/plan.md, M4), for every window: one per app, so each window's
/// Downloads lists the same files. WebKit writes into a staging folder outside Files; a finished
/// file moves into the downloads folder under a free name (`name 2.ext`), so a partial or failed
/// file never shows in Files. Finished downloads from regular tabs are kept (`DownloadListStore`)
/// while their file exists; private ones are listed until the private session ends. Falls back to
/// reading `blob:` URLs from the page when WebKit can't download them itself (a page that revokes
/// the blob URL too early, for one).
@Observable
public final class DownloadCoordinator: NSObject, WKDownloadDelegate {
    @ObservationIgnored public let directory: URL
    /// Where running downloads are written, outside Files.
    @ObservationIgnored let stagingDirectory: URL
    /// Kept downloads first (oldest first), then this launch's. Observed, so a downloads list
    /// updates as they start and go.
    public private(set) var downloads: [Download] = []

    @ObservationIgnored private let store: (any DownloadListStore)?
    /// Reads Wallet passes off the main thread; tests stand in for PassKit.
    @ObservationIgnored public var walletPasses = WalletPassReader.passKit
    /// Reads calendar files, contact cards and models off the main thread; tests stand in.
    @ObservationIgnored public var systemFiles = SystemFileReader.system
    @ObservationIgnored private var active: [ObjectIdentifier: Download] = [:]
    @ObservationIgnored private var frames: [ObjectIdentifier: WKFrameInfo] = [:]
    /// Blob fallbacks in progress (they no longer have a `WKDownload`).
    /// Download id to tab id.
    @ObservationIgnored private var blobReads: [UUID: UUID?] = [:]
    /// Final names picked but not moved into yet, so two downloads of the same name finishing
    /// together get different files.
    @ObservationIgnored private var reserved: Set<URL> = []
    /// Keeps the app running while downloads are in progress after it leaves the screen.
    @ObservationIgnored private var backgroundTask: BackgroundWork?
    @ObservationIgnored private var loading: Task<Void, Never>?
    /// The kept list's launch read: a failed one goes again, never "no downloads".
    @ObservationIgnored private let listRead = LaunchRead("downloads.read")
    /// Downloads WebKit is done with whose file is still being moved, failed or cancelled:
    /// the background task lasts until they end.
    @ObservationIgnored private var finishing: Set<UUID> = []
    /// The kept list's writes, one after another, so a clear is never undone by a save that was
    /// still on its way.
    @ObservationIgnored private var persisting: Task<Void, Never>?
    /// Bumped by Clear List and Clear History and Data: a launch read still on its way is
    /// dropped (it read rows that are gone now).
    @ObservationIgnored private var clears = 0
    /// `clears` when the kept list's load began: every try compares with it (`readList`).
    @ObservationIgnored private var clearsAtFirstListRead: Int?
    /// Tests: runs once the staging folder is emptied, before the list is read (a clear there).
    @ObservationIgnored var afterStagingForTests: (@MainActor () async -> Void)?
    /// Bumped when the app's last private tab closes: private rows of an earlier session go.
    @ObservationIgnored private(set) var privateSession = 0

    /// - Parameters:
    ///   - directory: the downloads folder (Documents/Downloads, visible in Files).
    ///   - stagingDirectory: where running downloads are written; nil for a folder in Caches next
    ///     to `directory`'s name.
    ///   - store: where finished downloads are kept across launches; nil keeps the list in memory.
    public init(directory: URL, stagingDirectory: URL? = nil, store: (any DownloadListStore)? = nil) {
        self.directory = directory
        self.stagingDirectory = stagingDirectory
            ?? directory.deletingLastPathComponent().appending(path: ".\(directory.lastPathComponent)-partial", directoryHint: .isDirectory)
        self.store = store
    }

    // MARK: The kept list

    /// Reads the kept list once (later calls wait for the same read), drops rows whose file is
    /// gone, and empties the staging folder of what an earlier launch left. Off the main thread.
    /// A read that fails leaves the list unread, never empty, and goes again (`LaunchRead`).
    public func load() async {
        if let loading { return await loading.value }
        // Counted before the first suspension: a clear from here on empties the list for good
        // (`readList`), even while the staging folder is still being emptied.
        clearsAtFirstListRead = clears
        // A download that starts while the folder is emptied makes its own folder after this
        // moment: only older folders go.
        let began = Date()
        let task = Task { [store, stagingDirectory] in
            let running = Set(downloads.map(\.id.uuidString))
            await Self.removeStaging(in: stagingDirectory, keeping: running, madeBefore: began)
            await afterStagingForTests?()
            guard let store else { return }
            await listRead.run { [weak self] in try await self?.readList(from: store) }
        }
        loading = task
        await task.value
    }

    /// Tests: a list read that failed has gone again.
    func listReadFinished() async { await listRead.finished() }

    private func readList(from store: any DownloadListStore) async throws {
        // Counted when the load began (`load`), not at this try: a clear while a failed read
        // waits for its retry empties the list too, even if the clear's own delete failed and
        // the rows are still there to read.
        let clearsAtStart = clearsAtFirstListRead ?? clears
        // Cleared since the load began: whatever the read brings is gone, so it ends here (and a
        // failed read is not tried again).
        guard clears == clearsAtStart else { return }
        // After every write queued before it (a clear among them), so it never reads rows a
        // clear already asked to remove.
        await persisting?.value
        let entries = try await store.entries()
        let existing = await Self.fileNumbers(entries.map { directory.appending(path: $0.fileName) })
        var kept: [Download] = []
        var gone: [UUID] = []
        for entry in entries {
            let file = directory.appending(path: entry.fileName)
            // Missing, or another file in its place (replaced or moved in Files while Plain was
            // closed): the row goes. A number that could not be read keeps the row, as at
            // `refreshFiles`; a row with no number (kept by an earlier build) keeps it too.
            guard let found = existing[file] else {
                gone.append(entry.id)
                continue
            }
            if let found, let recorded = entry.fileNumber, found != recorded {
                gone.append(entry.id)
                continue
            }
            kept.append(Download(entry: entry, file: file))
        }
        // A download that finished before this read may have taken the name of a kept row whose
        // file was gone: that file is the new row's, and the kept row goes.
        // (A row of this launch that is also in the store is the same row, not another.)
        let ids = Set(downloads.map(\.id))
        let held = Set(downloads.compactMap(\.fileURL))
        kept.removeAll { item in
            guard !ids.contains(item.id), let file = item.fileURL, held.contains(file) else { return false }
            gone.append(item.id)
            return true
        }
        persist { [gone] in await store.remove(gone) }
        // Cleared while reading: what was read is gone.
        guard clears == clearsAtStart else { return }
        let known = Set(downloads.map(\.id))
        kept.removeAll { known.contains($0.id) }
        for item in kept { item.coordinator = self }
        downloads.insert(contentsOf: kept, at: 0)
    }

    /// The list opened: rows whose file was deleted in Files go, and rows whose path now holds
    /// another file (replaced in Files). Off the main thread.
    public func refreshFiles() async {
        await refreshFiles(where: { _ in true })
    }

    /// `refreshFiles` for the rows `include` picks.
    private func refreshFiles(where include: (Download) -> Bool) async {
        let finished = downloads.compactMap { item in include(item) ? item.fileURL.map { (item, $0) } : nil }
        guard !finished.isEmpty else { return }
        let found = await Self.fileNumbers(finished.map(\.1))
        let gone = finished.filter { item, file in
            guard let number = found[file] else { return true }
            // A number that could not be read keeps the row; a different one is another file.
            guard let number, let recorded = item.fileNumber else { return false }
            return number != recorded
        }.map(\.0)
        guard !gone.isEmpty else { return }
        remove(gone)
    }

    /// Clear List: every row that ended goes, kept ones included; the files stay, and running
    /// downloads keep going.
    public func clearList() {
        Signposts.signposter.emitEvent(Signposts.downloadsClear)
        forgetEnded()
    }

    /// Clear History and Data: the list goes as with Clear List, and every kept row with it.
    public func forgetEnded() {
        clears += 1
        downloads.removeAll { !$0.isInProgress }
        // Only finished rows are kept, so every kept row is one that ended.
        guard let store else { return }
        persist { await store.removeAll() }
    }

    /// The app's last private tab closed: its downloads leave the list (their files stay in
    /// Files, where the user saved them). One still running goes when it ends.
    public func endPrivateSession() {
        privateSession += 1
        downloads.removeAll { $0.isPrivate && !$0.isInProgress }
    }

    func deleteFile(of item: Download) {
        guard let file = item.fileURL else { return }
        Signposts.signposter.emitEvent(Signposts.downloadDelete)
        Task {
            // The row goes once the file is gone, so a file that could not be deleted keeps its
            // row (and Delete File) rather than staying in Files unlisted. A file of that name
            // that is not the row's (it was deleted in Files and the name taken again), or one
            // whose identity is unknown (a row an earlier build kept), stays: only the row goes.
            guard await Self.deleteFile(file, ifNumber: item.fileNumber) else { return }
            remove([item])
        }
    }

    private func remove(_ items: [Download]) {
        let ids = Set(items.map(\.id))
        downloads.removeAll { ids.contains($0.id) }
        let kept = items.filter { !$0.isPrivate }.map(\.id)
        guard let store, !kept.isEmpty else { return }
        persist { await store.remove(kept) }
    }

    /// Returns once every write queued so far has run (tests wait on it, not on a fixed time).
    func writesSettled() async {
        await persisting?.value
    }

    /// Runs `write` after every write queued before it.
    private func persist(_ write: @escaping @Sendable () async -> Void) {
        let previous = persisting
        persisting = Task {
            await previous?.value
            await write()
        }
    }

    // MARK: Starting

    /// - Parameters:
    ///   - isPrivate: read from the tab before WebKit's answer: the tab may have closed by then,
    ///     and a private download must never be taken for a regular one.
    ///   - privateSession: the private session it started in, read at the same time, so a
    ///     session that ended meanwhile still takes its row with it.
    func adopt(_ download: WKDownload, from tab: Tab?, isPrivate: Bool, privateSession: Int, in pool: WebViewPool?) {
        download.delegate = self
        let item = Download(
            sourceURL: download.originalRequest?.url, tabID: tab?.id, isPrivate: isPrivate,
            progress: download.progress
        )
        item.webKitDownload = download
        item.coordinator = self
        item.pool = pool
        item.tab = tab
        item.privateSession = privateSession
        active[ObjectIdentifier(download)] = item
        frames[ObjectIdentifier(download)] = download.originatingFrame
        downloads.append(item)
        if backgroundTask == nil { backgroundTask = BackgroundWork.begin("Plain.downloads") }
        Signposts.signposter.emitEvent(Signposts.download, "started")
        pool?.host?.downloadDidStart(item)
    }

    /// Retry: the row goes and the same address downloads again from its tab.
    func retry(_ item: Download) {
        guard item.canRetry, let url = item.sourceURL, let tab = item.tab, let pool = item.pool else { return }
        Signposts.signposter.emitEvent(Signposts.downloadRetry)
        downloads.removeAll { $0.id == item.id }
        pool.startDownload(url, from: tab)
    }

    // MARK: WKDownloadDelegate

    public func download(
        _ download: WKDownload, decideDestinationUsing response: URLResponse, suggestedFilename: String
    ) async -> URL? {
        guard let item = active[ObjectIdentifier(download)] else { return nil }
        var name = NavigationRules.sanitizedFilename(suggestedFilename)
        let isPass = WalletPassRules.isPass(mimeType: response.mimeType, filename: suggestedFilename, url: response.url ?? item.sourceURL)
        // A pass saved as a file keeps a name Wallet and Files know (`/ticket` gives "ticket").
        if isPass { name = WalletPassRules.passFilename(name, mimeType: response.mimeType) }
        item.filename = name
        // A Wallet pass goes to the Add to Wallet sheet, not to Downloads, where this device can
        // add passes and a window is there to show the sheet.
        // The answer loads PassKit the first time (off the main thread): the download may have been
        // cancelled meanwhile, and its row then stays as it is.
        if isPass, item.pool?.host != nil, await walletPasses.canAddPasses(), active[ObjectIdentifier(download)] === item {
            item.isWalletPass = true
            downloads.removeAll { $0 === item }
        }
        // A calendar file, contact card or model goes to its system sheet the same way.
        if !isPass, let kind = SystemFileRules.kind(mimeType: response.mimeType, filename: suggestedFilename, url: response.url ?? item.sourceURL) {
            name = SystemFileRules.filename(name, kind: kind, mimeType: response.mimeType)
            item.filename = name
            if item.pool?.host != nil, active[ObjectIdentifier(download)] === item {
                item.systemFile = kind
                downloads.removeAll { $0 === item }
            }
        }
        let staging = stagingDirectory.appending(path: item.id.uuidString, directoryHint: .isDirectory).appending(path: name)
        guard (try? await Self.makeFolder(staging.deletingLastPathComponent())) != nil else { return nil }
        // Cancelled while the folder was being made.
        guard active[ObjectIdentifier(download)] === item else {
            await Self.delete(staging.deletingLastPathComponent())
            return nil
        }
        item.staging = staging
        return staging
    }

    public func downloadDidFinish(_ download: WKDownload) {
        guard let item = take(download) else { return }
        guard let staging = item.staging else {
            end(item, .failed("No destination"))
            return
        }
        Task {
            if item.isWalletPass {
                if await offerToWallet(await WalletPassReader.contents(of: staging), from: item) {
                    // Deleted before the end, which ends the background task: a pass (a private
                    // one too) never stays on disk.
                    await Self.delete(staging.deletingLastPathComponent())
                    end(item, .inWallet)
                    return
                }
            }
            if let kind = item.systemFile {
                if await offerToSystem(kind, file: staging, from: item) {
                    end(item, .handedOff)
                    return
                }
            }
            await finish(item, staging: staging)
            closeBlankPopup(of: item)
        }
    }

    /// Moves the finished file into Downloads and ends the row.
    private func finish(_ item: Download, staging: URL) async {
        do {
            let (file, bytes, number) = try await moveIntoDownloads(staging, named: item.filename)
            if item.progress.completedUnitCount <= 0 { item.progress.completedUnitCount = bytes }
            item.filename = file.lastPathComponent
            item.fileNumber = number
            end(item, .finished(file))
        } catch {
            await Self.delete(staging.deletingLastPathComponent())
            end(item, .failed(error.localizedDescription))
        }
    }

    // MARK: Wallet passes

    /// Reads `data` as passes (off the main thread) and shows the Add to Wallet sheet. True when
    /// the sheet is up (the caller ends the download as `.inWallet`); false when the passes can't be read (or there are
    /// no bytes: too big to be a pass) or shown: the row is back in Downloads, marked so its toast
    /// says Wallet couldn't take it, and the caller saves the file.
    private func offerToWallet(_ data: Data?, from item: Download) async -> Bool {
        if let data, let passes = await walletPasses.read(data), let host = item.pool?.host {
            // The tab a link opened only for the pass closes once the sheet does.
            let shown = host.download(item, addToWallet: passes) { [weak self, weak tab = item.tab, weak pool = item.pool] in
                guard let tab, let pool else { return }
                self?.closeBlankPopup(tab, in: pool)
            }
            if shown {
                downloads.removeAll { $0 === item }
                return true
            }
        }
        item.isWalletPass = false
        item.isUnreadablePass = true
        if !downloads.contains(where: { $0 === item }) { downloads.append(item) }
        return false
    }

    // MARK: Calendar files, contact cards and models

    /// Reads `file` (off the main thread) and shows its system sheet. True when the sheet is up:
    /// the file goes now (an event or a card was read into memory), or when the sheet closes (a
    /// model, which Quick Look reads from disk). False when it can't be read or shown: the row is
    /// back in Downloads and the caller saves the file, as any download.
    private func offerToSystem(_ kind: SystemFileKind, file: URL, from item: Download) async -> Bool {
        if let content = await systemFiles.read(kind, file), let host = item.pool?.host {
            let folder = file.deletingLastPathComponent()
            let keepsFile: Bool = if case .arModel = content { true } else { false }
            let shown = host.download(item, show: content) { [weak self, weak tab = item.tab, weak pool = item.pool] in
                if keepsFile { Task { await Self.delete(folder) } }
                guard let tab, let pool else { return }
                self?.closeBlankPopup(tab, in: pool)
            }
            if shown {
                downloads.removeAll { $0 === item }
                // Deleted before the end, which ends the background task: an event or a card (a
                // private one too) never stays on disk.
                if !keepsFile { await Self.delete(folder) }
                return true
            }
        }
        item.systemFile = nil
        if !downloads.contains(where: { $0 === item }) { downloads.append(item) }
        return false
    }

    /// After an unreadable pass was saved. Not after a failure: the tab is what Retry needs.
    private func closeBlankPopup(of item: Download) {
        guard item.isUnreadablePass, item.fileURL != nil, let tab = item.tab, let pool = item.pool else { return }
        closeBlankPopup(tab, in: pool)
    }

    private func closeBlankPopup(_ tab: Tab, in pool: WebViewPool) {
        guard tab.pool === pool else { return }
        pool.closeIfBlankPopup(tab)
    }

    public func download(_ download: WKDownload, didFailWithError error: any Error, resumeData: Data?) {
        let frame = frames[ObjectIdentifier(download)]
        guard let item = take(download) else { return }
        // Retry starts again from the address, so the partial file has no use.
        let staging = item.staging?.deletingLastPathComponent()
        if let url = item.sourceURL, url.scheme == "blob", let frame, let webView = frame.webView {
            if let staging { Task { await Self.delete(staging) } }
            readBlob(url, from: webView, frame: frame, into: item)
        } else {
            Task {
                if let staging { await Self.delete(staging) }
                end(item, .failed(error.localizedDescription))
            }
        }
    }

    /// Cancel while its blob is read from the page: it ends now, and the read, when it comes
    /// back, writes nothing (`readBlob`).
    func cancelBlobRead(_ item: Download) {
        guard item.state == .inProgress, blobReads[item.id] != nil else { return }
        end(item, .cancelled)
    }

    /// WebKit sends no failure callback after a cancel, so the cancel's completion ends it.
    func cancel(_ download: WKDownload) {
        download.cancel { [weak self] _ in
            guard let self, let item = self.take(download) else { return }
            Task {
                // The partial file goes off the main thread.
                if let staging = item.staging { await Self.delete(staging.deletingLastPathComponent()) }
                self.end(item, .cancelled)
            }
        }
    }

    // MARK: Blob fallback

    /// Returns the read's task (tests wait for it).
    @discardableResult
    func readBlob(_ url: URL, from webView: WKWebView, frame: WKFrameInfo, into item: Download) -> Task<Void, Never> {
        blobReads[item.id] = item.tabID
        return Task {
            // Cancelled meanwhile (`cancelBlobRead`): the row has ended, nothing more is done.
            var cancelled: Bool { item.state != .inProgress }
            do {
                let value = try await webView.callAsyncJavaScript(
                    UserScripts.readBlobSource, arguments: ["url": url.absoluteString], in: frame,
                    contentWorld: UserScripts.world
                )
                if cancelled { return }
                guard let result = value as? [String: Any], let base64 = result["data"] as? String,
                      let data = await Self.decode(base64: base64)
                else {
                    throw URLError(.cannotDecodeContentData)
                }
                if cancelled { return }
                var isPass = item.isWalletPass
                if !isPass, WalletPassRules.isPass(mimeType: result["type"] as? String, filename: item.filename, url: nil),
                   item.pool?.host != nil {
                    isPass = await walletPasses.canAddPasses()
                }
                if isPass, await offerToWallet(data, from: item) {
                    end(item, .inWallet)
                    return
                }
                // A page's own blob of a calendar file or card is rare: it is saved as a download,
                // with the row its detection took away.
                if item.systemFile != nil, !downloads.contains(where: { $0 === item }) { downloads.append(item) }
                item.systemFile = nil
                guard let destination = await reserveDestination(for: item.filename) else {
                    throw URLError(.cannotCreateFile)
                }
                defer { reserved.remove(destination) }
                if cancelled { return }
                let (bytes, number) = try await Self.write(data, to: destination)
                // Cancelled while it was written: the file the user said no to goes.
                if cancelled {
                    await Self.delete(destination)
                    return
                }
                // The list shows the size from the progress, as for WebKit's downloads.
                item.progress.totalUnitCount = Int64(bytes)
                item.progress.completedUnitCount = Int64(bytes)
                item.filename = destination.lastPathComponent
                item.fileNumber = number
                end(item, .finished(destination))
            } catch {
                if cancelled { return }
                end(item, .failed(error.localizedDescription))
            }
            closeBlankPopup(of: item)
        }
    }

    // MARK: Helpers

    /// WebKit is done with `download`: its row still runs until `end` (a move, a delete).
    private func take(_ download: WKDownload) -> Download? {
        frames[ObjectIdentifier(download)] = nil
        let item = active.removeValue(forKey: ObjectIdentifier(download))
        if let item { finishing.insert(item.id) }
        return item
    }

    func hasActiveDownload(fromTab id: UUID) -> Bool {
        active.values.contains { $0.tabID == id } || blobReads.values.contains(id)
    }

    /// Whether any download is running (the background task, a test's wait).
    var isRunning: Bool { !active.isEmpty || !blobReads.isEmpty || !finishing.isEmpty }

    private func end(_ item: Download, _ state: Download.State) {
        blobReads[item.id] = nil
        finishing.remove(item.id)
        if !isRunning {
            backgroundTask?.end()
            backgroundTask = nil
        }
        // A pass that failed on its way gets its row back, so the toast's Show finds it (and Retry).
        if item.isWalletPass || item.systemFile != nil, state != .inWallet, state != .handedOff,
           !downloads.contains(where: { $0 === item }) { downloads.append(item) }
        item.state = state
        if case .finished(let file) = state {
            item.finishedAt = Date()
            keep(item, file: file)
        }
        Signposts.signposter.emitEvent(Signposts.download, "\(Self.label(state), privacy: .public)")
        item.pool?.host?.downloadDidEnd(item)
        // A private download of a session that has ended leaves the list as it ends.
        if item.isPrivate, item.privateSession != privateSession {
            downloads.removeAll { $0.id == item.id }
        }
    }

    /// Writes a finished regular download to the kept list.
    private func keep(_ item: Download, file: URL) {
        guard !item.isPrivate, let store, downloads.contains(where: { $0 === item }) else { return }
        let entry = DownloadEntry(
            id: item.id, fileName: file.lastPathComponent, sourceURL: item.sourceURL,
            bytes: item.progress.completedUnitCount, finishedAt: item.finishedAt ?? Date(),
            fileNumber: item.fileNumber
        )
        persist { await store.save(entry) }
    }

    /// Moves a finished staging file into the downloads folder under a free name.
    private func moveIntoDownloads(_ staging: URL, named name: String) async throws -> (URL, Int64, UInt64?) {
        guard let destination = await reserveDestination(for: name) else { throw URLError(.cannotCreateFile) }
        defer { reserved.remove(destination) }
        let (bytes, number) = try await Self.move(staging, to: destination)
        return (destination, bytes, number)
    }

    /// A free file name, reserved until the caller writes it. The disk check runs off the main
    /// thread; the reservation is checked again after it, so concurrent picks never collide.
    /// A name a row still holds is not free either, even when its file was deleted in Files: the
    /// row would open, and Delete File would delete, the new file. Rows whose file is gone are
    /// dropped first (`refreshFiles`), so their name is free again.
    private func reserveDestination(for name: String) async -> URL? {
        // Only rows that may hold this name or a numbered one (`name 2.ext`): no disk check of
        // every row on every download.
        let base = (name as NSString).deletingPathExtension
        await refreshFiles(where: { $0.filename.hasPrefix(base) })
        while true {
            let taken = reserved.union(downloads.compactMap(\.fileURL))
            guard let candidate = try? await Self.uniqueDestination(in: directory, filename: name, excluding: taken) else {
                return nil
            }
            if !reserved.contains(candidate), !downloads.contains(where: { $0.fileURL == candidate }) {
                reserved.insert(candidate)
                return candidate
            }
        }
    }

    private static func label(_ state: Download.State) -> String {
        switch state {
        case .inProgress: "inProgress"
        case .finished: "finished"
        case .failed: "failed"
        case .cancelled: "cancelled"
        case .inWallet: "inWallet"
        case .handedOff: "handedOff"
        }
    }

    /// `name.ext`, or `name 2.ext`, `name 3.ext`... when taken. Disk work, so off the main thread.
    @concurrent
    nonisolated static func uniqueDestination(
        in directory: URL, filename: String, excluding taken: Set<URL> = []
    ) async throws -> URL {
        let files = FileManager.default
        try files.createDirectory(at: directory, withIntermediateDirectories: true)
        let base = (filename as NSString).deletingPathExtension
        let ext = (filename as NSString).pathExtension
        var candidate = directory.appending(path: filename)
        var number = 2
        while files.fileExists(atPath: candidate.path) || taken.contains(candidate) {
            let name = ext.isEmpty ? "\(base) \(number)" : "\(base) \(number).\(ext)"
            candidate = directory.appending(path: name)
            number += 1
        }
        return candidate
    }

    @concurrent
    nonisolated static func makeFolder(_ url: URL) async throws {
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }

    /// Moves `staging` to `destination` and removes its staging folder; returns the file's size
    /// and file number.
    @concurrent
    nonisolated static func move(_ staging: URL, to destination: URL) async throws -> (Int64, UInt64?) {
        let files = FileManager.default
        try files.moveItem(at: staging, to: destination)
        try? files.removeItem(at: staging.deletingLastPathComponent())
        let attributes = try? files.attributesOfItem(atPath: destination.path)
        let size = (attributes?[.size] as? NSNumber)?.int64Value
        return (size ?? 0, (attributes?[.systemFileNumber] as? NSNumber)?.uint64Value)
    }

    /// The staging folders but those of running downloads (`keeping`, by id) and those made at or
    /// after `cutoff` (a download that started while this ran).
    @concurrent
    nonisolated static func removeStaging(in folder: URL, keeping running: Set<String>, madeBefore cutoff: Date = .distantFuture) async {
        let files = FileManager.default
        guard let names = try? files.contentsOfDirectory(atPath: folder.path) else { return }
        for name in names where !running.contains(name) {
            let item = folder.appending(path: name)
            let made = (try? files.attributesOfItem(atPath: item.path))?[.creationDate] as? Date
            if let made, made >= cutoff { continue }
            try? files.removeItem(at: item)
        }
    }

    /// Which of `files` exist.
    @concurrent
    nonisolated static func existing(_ files: [URL]) async -> Set<URL> {
        Set(files.filter { FileManager.default.fileExists(atPath: $0.path) })
    }

    /// The file number of each of `files` that exists: nil for one that exists but whose number
    /// could not be read. A file that is missing has no entry.
    @concurrent
    nonisolated static func fileNumbers(_ files: [URL]) async -> [URL: UInt64?] {
        var numbers: [URL: UInt64?] = [:]
        for file in files {
            if let attributes = try? FileManager.default.attributesOfItem(atPath: file.path) {
                numbers[file] = .some((attributes[.systemFileNumber] as? NSNumber)?.uint64Value)
            } else if FileManager.default.fileExists(atPath: file.path) {
                numbers[file] = .some(nil)
            }
        }
        return numbers
    }

    @concurrent
    nonisolated static func delete(_ url: URL) async {
        try? FileManager.default.removeItem(at: url)
    }

    /// Deletes `file` if it is the file of `number`; true when the row may go: the file is gone
    /// (already missing counts), or it is not proved to be the row's. A file of another number,
    /// or any file when `number` is nil (a row an earlier build kept), stays. A file whose own
    /// number cannot be read now stays too, and keeps its row (false), so Delete File can try
    /// again.
    @concurrent
    nonisolated static func deleteFile(_ file: URL, ifNumber number: UInt64?) async -> Bool {
        let files = FileManager.default
        guard files.fileExists(atPath: file.path) else { return true }
        guard let number else { return true }
        guard let attributes = try? files.attributesOfItem(atPath: file.path),
              let found = (attributes[.systemFileNumber] as? NSNumber)?.uint64Value
        else { return false }
        guard found == number else { return true }
        do {
            try files.removeItem(at: file)
            return true
        } catch {
            return !files.fileExists(atPath: file.path)
        }
    }

    @concurrent
    nonisolated static func decode(base64: String) async -> Data? {
        Data(base64Encoded: base64)
    }

    /// Writes `data` as a new file; returns its size and file number.
    @concurrent
    nonisolated static func write(_ data: Data, to destination: URL) async throws -> (Int, UInt64?) {
        try data.write(to: destination, options: .withoutOverwriting)
        let attributes = try? FileManager.default.attributesOfItem(atPath: destination.path)
        return (data.count, (attributes?[.systemFileNumber] as? NSNumber)?.uint64Value)
    }
}
#endif
