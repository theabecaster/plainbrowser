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
    /// When it finished, for the kept list's order.
    @ObservationIgnored var finishedAt: Date?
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
    }

    public func cancel() {
        guard state == .inProgress, let download = webKitDownload else { return }
        coordinator?.cancel(download)
    }

    /// Failed or cancelled, from a web address, and its tab still open (its cookies and profile
    /// are what the download needs). A `blob:` address belonged to a page that may be gone.
    public var canRetry: Bool {
        switch state {
        case .failed, .cancelled: break
        case .inProgress, .finished: return false
        }
        guard let scheme = sourceURL?.scheme?.lowercased(), ["http", "https", "data"].contains(scheme) else { return false }
        return tab != nil && pool != nil
    }

    /// Downloads it again from its tab; the new download takes this row's place.
    public func retry() {
        guard canRetry else { return }
        coordinator?.retry(self)
    }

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

    /// The downloads folder the app uses: Documents/Downloads, or a test run's own; with its
    /// staging folder in Caches.
    public static func appFolders() -> (directory: URL, staging: URL) {
        if let directory = TestIsolation.folder(EngineChoices.downloadsFolderName),
           let staging = TestIsolation.folder("PartialDownloads") {
            return (directory, staging)
        }
        let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        return (
            documents.appending(path: EngineChoices.downloadsFolderName, directoryHint: .isDirectory),
            caches.appending(path: "PartialDownloads", directoryHint: .isDirectory)
        )
    }

    // MARK: The kept list

    /// Reads the kept list once (later calls wait for the same read), drops rows whose file is
    /// gone, and empties the staging folder of what an earlier launch left. Off the main thread.
    public func load() async {
        if let loading { return await loading.value }
        let task = Task { [store, directory, stagingDirectory] in
            let running = Set(downloads.map(\.id.uuidString))
            await Self.removeStaging(in: stagingDirectory, keeping: running)
            guard let store else { return }
            let entries = await store.entries()
            let existing = await Self.existing(entries.map { directory.appending(path: $0.fileName) })
            var kept: [Download] = []
            var gone: [UUID] = []
            for entry in entries {
                let file = directory.appending(path: entry.fileName)
                if existing.contains(file) { kept.append(Download(entry: entry, file: file)) } else { gone.append(entry.id) }
            }
            await store.remove(gone)
            let known = Set(downloads.map(\.id))
            kept.removeAll { known.contains($0.id) }
            for item in kept { item.coordinator = self }
            downloads.insert(contentsOf: kept, at: 0)
        }
        loading = task
        await task.value
    }

    /// The list opened: rows whose file was deleted in Files go. Off the main thread.
    public func refreshFiles() async {
        let finished = downloads.compactMap { item in item.fileURL.map { (item, $0) } }
        guard !finished.isEmpty else { return }
        let existing = await Self.existing(finished.map(\.1))
        let gone = finished.filter { !existing.contains($0.1) }.map(\.0)
        guard !gone.isEmpty else { return }
        remove(gone)
    }

    /// Clear List: every row that ended goes; the files stay, and running downloads keep going.
    public func clearList() {
        Signposts.signposter.emitEvent(Signposts.downloadsClear)
        remove(downloads.filter { !$0.isInProgress })
    }

    /// Clear History and Data: the list goes as with Clear List, and every kept row with it.
    public func forgetEnded() {
        downloads.removeAll { !$0.isInProgress }
        guard let store else { return }
        Task { await store.removeAll() }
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
        remove([item])
        Task { await Self.delete(file) }
    }

    private func remove(_ items: [Download]) {
        let ids = Set(items.map(\.id))
        downloads.removeAll { ids.contains($0.id) }
        let kept = items.filter { !$0.isPrivate }.map(\.id)
        guard let store, !kept.isEmpty else { return }
        Task { await store.remove(kept) }
    }

    // MARK: Starting

    func adopt(_ download: WKDownload, from tab: Tab?, in pool: WebViewPool?) {
        download.delegate = self
        let item = Download(
            sourceURL: download.originalRequest?.url, tabID: tab?.id, isPrivate: tab?.isPrivate ?? false,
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
        guard let url = item.sourceURL, let tab = item.tab, let pool = item.pool else { return }
        Signposts.signposter.emitEvent(Signposts.downloadRetry)
        downloads.removeAll { $0.id == item.id }
        pool.startDownload(url, from: tab)
    }

    // MARK: WKDownloadDelegate

    public func download(
        _ download: WKDownload, decideDestinationUsing response: URLResponse, suggestedFilename: String
    ) async -> URL? {
        guard let item = active[ObjectIdentifier(download)] else { return nil }
        let name = NavigationRules.sanitizedFilename(suggestedFilename)
        item.filename = name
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
            do {
                let (file, bytes) = try await moveIntoDownloads(staging, named: item.filename)
                if item.progress.completedUnitCount <= 0 { item.progress.completedUnitCount = bytes }
                item.filename = file.lastPathComponent
                end(item, .finished(file))
            } catch {
                await Self.delete(staging.deletingLastPathComponent())
                end(item, .failed(error.localizedDescription))
            }
        }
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

    func readBlob(_ url: URL, from webView: WKWebView, frame: WKFrameInfo, into item: Download) {
        blobReads[item.id] = item.tabID
        Task {
            do {
                let value = try await webView.callAsyncJavaScript(
                    UserScripts.readBlobSource, arguments: ["url": url.absoluteString], in: frame,
                    contentWorld: UserScripts.world
                )
                guard let result = value as? [String: Any], let base64 = result["data"] as? String else {
                    throw URLError(.cannotDecodeContentData)
                }
                guard let destination = await reserveDestination(for: item.filename) else {
                    throw URLError(.cannotCreateFile)
                }
                defer { reserved.remove(destination) }
                let bytes = try await Self.write(base64: base64, to: destination)
                // The list shows the size from the progress, as for WebKit's downloads.
                item.progress.totalUnitCount = Int64(bytes)
                item.progress.completedUnitCount = Int64(bytes)
                item.filename = destination.lastPathComponent
                end(item, .finished(destination))
            } catch {
                end(item, .failed(error.localizedDescription))
            }
        }
    }

    // MARK: Helpers

    private func take(_ download: WKDownload) -> Download? {
        frames[ObjectIdentifier(download)] = nil
        return active.removeValue(forKey: ObjectIdentifier(download))
    }

    func hasActiveDownload(fromTab id: UUID) -> Bool {
        active.values.contains { $0.tabID == id } || blobReads.values.contains(id)
    }

    /// Whether any download is running (the background task, a test's wait).
    var isRunning: Bool { !active.isEmpty || !blobReads.isEmpty }

    private func end(_ item: Download, _ state: Download.State) {
        blobReads[item.id] = nil
        if !isRunning {
            backgroundTask?.end()
            backgroundTask = nil
        }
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
            bytes: item.progress.completedUnitCount, finishedAt: item.finishedAt ?? Date()
        )
        Task { await store.save(entry) }
    }

    /// Moves a finished staging file into the downloads folder under a free name.
    private func moveIntoDownloads(_ staging: URL, named name: String) async throws -> (URL, Int64) {
        guard let destination = await reserveDestination(for: name) else { throw URLError(.cannotCreateFile) }
        defer { reserved.remove(destination) }
        let bytes = try await Self.move(staging, to: destination)
        return (destination, bytes)
    }

    /// A free file name, reserved until the caller writes it. The disk check runs off the main
    /// thread; the reservation is checked again after it, so concurrent picks never collide.
    private func reserveDestination(for name: String) async -> URL? {
        while true {
            let taken = reserved
            guard let candidate = try? await Self.uniqueDestination(in: directory, filename: name, excluding: taken) else {
                return nil
            }
            if !reserved.contains(candidate) {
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

    /// Moves `staging` to `destination` and removes its staging folder; returns the file's size.
    @concurrent
    nonisolated static func move(_ staging: URL, to destination: URL) async throws -> Int64 {
        let files = FileManager.default
        try files.moveItem(at: staging, to: destination)
        try? files.removeItem(at: staging.deletingLastPathComponent())
        let size = (try? files.attributesOfItem(atPath: destination.path)[.size] as? NSNumber)?.int64Value
        return size ?? 0
    }

    /// The staging folders but those of running downloads (`keeping`, by id).
    @concurrent
    nonisolated static func removeStaging(in folder: URL, keeping running: Set<String>) async {
        let files = FileManager.default
        guard let names = try? files.contentsOfDirectory(atPath: folder.path) else { return }
        for name in names where !running.contains(name) {
            try? files.removeItem(at: folder.appending(path: name))
        }
    }

    /// Which of `files` exist.
    @concurrent
    nonisolated static func existing(_ files: [URL]) async -> Set<URL> {
        Set(files.filter { FileManager.default.fileExists(atPath: $0.path) })
    }

    @concurrent
    nonisolated static func delete(_ url: URL) async {
        try? FileManager.default.removeItem(at: url)
    }

    @concurrent
    nonisolated static func write(base64: String, to destination: URL) async throws -> Int {
        guard let data = Data(base64Encoded: base64) else { throw URLError(.cannotDecodeContentData) }
        try data.write(to: destination, options: .withoutOverwriting)
        return data.count
    }
}
#endif
