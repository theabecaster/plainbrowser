import BrowserCore
import BrowserImport
import DesignSystem
import Foundation
import Observation
import PerfSignposts
import Storage

/// The import screen's state (docs/research/import.md): choose a file (or the system's import
/// sheet), read it off the main thread, show what it holds, import it into the window's profile.
///
/// The shell keeps one per window, so leaving the screen never stops an import: it shows its
/// progress again when reopened. Only Cancel stops it, between batches; what was written stays.
@Observable
public final class ImportModel {
    public enum Phase: Equatable {
        /// Nothing chosen yet (or a failure, `failure`).
        case idle
        /// Reading the chosen files.
        case reading
        /// Read: the summary and Import.
        case ready
        case importing
        case done(ImportResult)
    }

    /// Where the import goes, said under the summary when it matters.
    public struct Destination: Equatable, Sendable {
        /// The window's profile, named only when there are two or more.
        public var profileName: String?
        /// Started from a private window: it still goes into the profile's regular data.
        public var fromPrivateWindow: Bool

        public init(profileName: String?, fromPrivateWindow: Bool) {
            self.profileName = profileName
            self.fromPrivateWindow = fromPrivateWindow
        }
    }

    public private(set) var phase = Phase.idle
    /// What the chosen files hold, once read.
    public private(set) var contents: ImportContents?
    /// The history file to import when the files hold several (Safari's profiles).
    public var historySource: HistorySource.ID?
    /// The share written so far, 0 to 1.
    public private(set) var progress = 0.0
    /// A read or an import has taken longer than `FixedChoices.importProgressDelay`: its row
    /// shows. A quick one never flashes a bar.
    public private(set) var showsProgress = false
    /// Why the last read or import failed, one sentence; nil otherwise.
    public private(set) var failure: String?
    public private(set) var destination: Destination
    /// The system's import sheet can show (the browser entitlement); otherwise the screen offers
    /// Safari's export and the file picker.
    public let offersSystemImport: Bool

    /// The shell's actions: the file picker, the system's import sheet, Safari's export in Settings.
    @ObservationIgnored public var chooseFiles: () -> Void = {}
    @ObservationIgnored public var chooseFromBrowser: () -> Void = {}
    @ObservationIgnored public var openSafariExport: () -> Void = {}
    /// Where an import would go now (the window's profile can change while the screen is kept):
    /// read when the summary shows and when Import starts.
    @ObservationIgnored public var currentDestination: (() -> Destination)?
    /// Runs as Import is tapped, before the write starts: the shell fixes the database the write
    /// goes to at the same moment as the destination the screen names.
    @ObservationIgnored public var willImport: (() -> Void)?
    /// Runs when an import ends: the shell reads what the profile keeps again, so the favorites
    /// above the keyboard and the start screen are current before the sheet closes.
    @ObservationIgnored public var didImport: ((ImportResult) -> Void)?

    public typealias Reader = @Sendable ([URL]) async throws -> ImportContents
    public typealias Writer = @Sendable (ImportContents, HistorySource.ID?, @escaping @Sendable (Double) -> Void) async throws -> ImportResult

    private let read: Reader
    private let write: Writer
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var progressDelay: Task<Void, Never>?

    public init(destination: Destination, offersSystemImport: Bool, read: @escaping Reader, write: @escaping Writer) {
        self.destination = destination
        self.offersSystemImport = offersSystemImport
        self.read = read
        self.write = write
    }

    /// The window closed: an import still running stops between batches (what was written stays).
    isolated deinit {
        task?.cancel()
        progressDelay?.cancel()
    }

    /// Reading or writing: the screen holds its rows still and a new file waits.
    public var isBusy: Bool { phase == .reading || phase == .importing }

    /// The window's profile or mode changed while nothing runs: the next import goes there.
    public func update(destination: Destination) {
        guard !isBusy else { return }
        self.destination = destination
    }

    /// Reads the picked files. `removeAfter`: they are the picker's copies, deleted once read.
    public func read(_ files: [URL], removeAfter: Bool = true) {
        guard !files.isEmpty else { return }
        guard !isBusy else {
            failure = Wording.importBusy
            if removeAfter { Self.remove(files) }
            return
        }
        begin(.reading)
        let read = read
        task = Task { [weak self] in
            let outcome: Result<ImportContents, any Error>
            do { outcome = .success(try await read(files)) } catch { outcome = .failure(error) }
            if removeAfter { await Self.removeOffMain(files) }
            guard let self, !Task.isCancelled else { return }
            switch outcome {
            case .success(let contents): self.show(contents)
            case .failure(let error): self.fail(Self.message(for: error))
            }
        }
    }

    /// What the system's import stream delivered (another browser's data): the same summary,
    /// nothing written before Import.
    public func receive(_ contents: ImportContents) {
        guard !isBusy else {
            failure = Wording.importBusy
            return
        }
        if contents.isEmpty {
            fail(Wording.importNothing)
        } else {
            show(contents)
        }
    }

    /// The stream failed or had nothing: said like a file that couldn't be read.
    public func receiveFailed() {
        guard !isBusy else { return }
        fail(Wording.importUnreadable)
    }

    /// Another transfer arrived while one is being read or written.
    public func reportBusy() {
        failure = Wording.importBusy
    }

    /// Safari's export couldn't open from here: the screen says where it is.
    public func reportSafariExportUnavailable() {
        failure = Wording.importSafariExportUnavailable
    }

    public func startImport() {
        guard phase == .ready, let contents else { return }
        if let currentDestination { destination = currentDestination() }
        willImport?()
        begin(.importing)
        progress = 0
        let write = write
        let source = historySource
        // Progress comes from the writer's queue; it lands on the main actor.
        let progress: @Sendable (Double) -> Void = { [weak self] value in
            Task { @MainActor [weak self] in
                guard let self, self.phase == .importing else { return }
                self.progress = min(1, max(self.progress, value))
            }
        }
        task = Task { [weak self] in
            let outcome: Result<ImportResult, any Error>
            do { outcome = .success(try await write(contents, source, progress)) } catch { outcome = .failure(error) }
            guard let self else { return }
            switch outcome {
            case .success(let result): self.finish(result)
            case .failure: self.fail(Wording.importFailed, keepContents: true)
            }
        }
    }

    /// Stops an import between batches (what was written stays), or a read.
    public func cancel() {
        task?.cancel()
        if phase == .reading {
            task = nil
            end(.idle)
        }
    }

    /// Back to choosing a file.
    public func chooseAnother() {
        guard !isBusy else { return }
        contents = nil
        failure = nil
        phase = .idle
    }

    // MARK: Steps

    private func begin(_ phase: Phase) {
        failure = nil
        self.phase = phase
        showsProgress = false
        progressDelay?.cancel()
        progressDelay = Task { [weak self] in
            try? await Task.sleep(for: .seconds(FixedChoices.importProgressDelay))
            guard !Task.isCancelled, let self, self.phase == phase else { return }
            self.showsProgress = true
        }
    }

    private func end(_ phase: Phase) {
        progressDelay?.cancel()
        showsProgress = false
        self.phase = phase
    }

    private func show(_ contents: ImportContents) {
        if let currentDestination { destination = currentDestination() }
        self.contents = contents
        historySource = contents.defaultHistorySource(profileName: destination.profileName)
        end(.ready)
    }

    private func finish(_ result: ImportResult) {
        end(.done(result))
        task = nil
        didImport?(result)
        if result.historyCleared {
            Haptic.failed.play()
        } else if !result.stopped {
            // It worked and ended a wait: the success tick (docs/ui-reference.md, "Haptics").
            Haptic.success.play()
        }
    }

    private func fail(_ message: String, keepContents: Bool = false) {
        if !keepContents { contents = nil }
        end(keepContents ? .ready : .idle)
        failure = message
        task = nil
        Haptic.failed.play()
    }

    static func message(for error: any Error) -> String {
        switch error as? ImportFailure {
        case .tooLarge: Wording.importTooLarge
        case .nothingToImport: Wording.importNothing
        default: Wording.importUnreadable
        }
    }

    private static func remove(_ files: [URL]) {
        Task { await removeOffMain(files) }
    }

    @concurrent
    private static func removeOffMain(_ files: [URL]) async {
        for file in files { try? FileManager.default.removeItem(at: file) }
    }

    // MARK: Words

    /// The summary's rows: what the files hold, kinds with nothing left out.
    public var summary: [SummaryRow] {
        guard let contents else { return [] }
        var rows: [SummaryRow] = []
        if !contents.favorites.isEmpty { rows.append(.init(kind: .favorites, count: contents.favorites.count)) }
        let pages = contents.history(historySource).count
        if pages > 0 || contents.historySources.count > 1 { rows.append(.init(kind: .history, count: pages)) }
        if !contents.readingList.isEmpty { rows.append(.init(kind: .readingList, count: contents.readingList.count)) }
        return rows
    }

    public struct SummaryRow: Equatable, Identifiable {
        public enum Kind { case favorites, history, readingList }
        public var kind: Kind
        public var count: Int
        public var id: Kind { kind }

        public var title: String { Wording.importCount(count, kind) }
        public var symbol: String {
            switch kind {
            case .favorites: "star"
            case .history: "clock"
            case .readingList: "eyeglasses"
            }
        }
    }

    /// Under the summary: where it goes (when that isn't obvious) and that nothing doubles.
    public var summaryFooter: String {
        var lines: [String] = []
        if destination.fromPrivateWindow { lines.append(Wording.importIntoRegular) }
        if let name = destination.profileName { lines.append(Wording.importInto(name)) }
        lines.append(Wording.importNoDoubles)
        return lines.joined(separator: " ")
    }

    /// The result in one or two sentences.
    public static func resultText(_ result: ImportResult) -> String {
        if result.historyCleared { return Wording.importStoppedByClear }
        var parts: [String] = []
        if result.favorites > 0 { parts.append(Wording.importCount(result.favorites, .favorites, sentence: true)) }
        if result.historyPages > 0 { parts.append(Wording.importCount(result.historyPages, .history, sentence: true)) }
        if result.readingList > 0 { parts.append(Wording.importCount(result.readingList, .readingList, sentence: true)) }
        if parts.isEmpty {
            return result.stopped ? Wording.importStoppedNothing : Wording.importAllThere
        }
        let added = Wording.importAdded(parts.formatted(.list(type: .and)))
        if result.stopped { return Wording.importStopped + " " + added }
        var text = added
        let already = result.offered - result.added - result.overLimit
        if already > 0 { text += " " + Wording.importAlreadyThere(already) }
        if result.overLimit > 0 { text += " " + Wording.importFavoritesLimit }
        return text
    }
}

extension Wording {
    static let importUnreadable = String(localized: "Plain can't read this file.")
    static let importTooLarge = String(localized: "This file is too large to import.")
    static let importNothing = String(localized: "This file has nothing Plain can import.")
    static let importFailed = String(localized: "Plain couldn't finish the import. Try again.")
    static let importBusy = String(localized: "An import is already running.")
    static let importSafariExportUnavailable = String(localized: "Plain couldn't open Safari's export. In Settings, open Apps, then Safari, then Export Browsing Data.")
    static let importNoDoubles = String(localized: "Pages you already have aren't added twice.")
    static let importIntoRegular = String(localized: "They go into your regular favorites, history and reading list, not private browsing.")
    static func importInto(_ profile: String) -> String { String(localized: "Into \(profile).") }
    static let importFavoritesLimit = String(localized: "Plain keeps up to \(FixedChoices.importMaxFavorites.formatted()) favorites from one import.")
    static let importAllThere = String(localized: "Everything in this file is already in Plain.")
    static let importStopped = String(localized: "Import stopped.")
    static let importStoppedNothing = String(localized: "Import stopped before anything was added.")
    static let importStoppedByClear = String(localized: "The import stopped because history was cleared.")
    static func importAdded(_ list: String) -> String { String(localized: "Added \(list).") }
    static func importAlreadyThere(_ count: Int) -> String {
        count == 1 ? String(localized: "1 was already in Plain.") : String(localized: "\(count.formatted()) were already in Plain.")
    }

    /// "212 Favorites", "1 History Page"; in a sentence, lowercase: "212 favorites".
    static func importCount(_ count: Int, _ kind: ImportModel.SummaryRow.Kind, sentence: Bool = false) -> String {
        let number = count.formatted()
        let text: String = switch (kind, count == 1) {
        case (.favorites, true): String(localized: "\(number) Favorite")
        case (.favorites, false): String(localized: "\(number) Favorites")
        case (.history, true): String(localized: "\(number) History Page")
        case (.history, false): String(localized: "\(number) History Pages")
        case (.readingList, true): String(localized: "\(number) Reading List Page")
        case (.readingList, false): String(localized: "\(number) Reading List Pages")
        }
        guard sentence else { return text }
        // Title Case labels, sentence case in a sentence (docs/ui-reference.md, "Wording").
        return switch kind {
        case .favorites: text.replacingOccurrences(of: "Favorite", with: "favorite")
        case .history: text.replacingOccurrences(of: "History Page", with: "history page")
        case .readingList: text.replacingOccurrences(of: "Reading List Page", with: "reading list page")
        }
    }

    static let importFilesFooter = String(localized: "Safari's export, or a bookmarks or history file from another browser.")
    static let importSafariFooter = String(localized: "Save it in Files, then choose it below.")
    static let importBrowserFooter = String(localized: "Another browser on this device, or a file such as Safari's export.")
}
