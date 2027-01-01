import BrowserCore
import Observation
#if os(iOS)
import DesignSystem
import SwiftUI
#endif

/// Reads the window's profile's last 30 days (docs/decisions.md, "Privacy Report").
public nonisolated protocol PrivacyReportStoring: Sendable {
    func privacyReport() async throws -> PrivacyReportSummary
    /// One value when it starts, then one after every change to what `privacyReport` reads.
    func privacyReportChanges() -> AsyncStream<Void>
}

@MainActor
@Observable
public final class PrivacyReportModel {
    public private(set) var summary: PrivacyReportSummary?
    public private(set) var loadFailed = false
    private let store: any PrivacyReportStoring
    @ObservationIgnored private var reads = 0

    public init(store: any PrivacyReportStoring) {
        self.store = store
    }

    /// Reads now and after every change (a clear in another window), until cancelled.
    public func follow() async {
        for await _ in store.privacyReportChanges() { await load() }
        // The changes can't be read: the report says so, or shows what it has.
        if reads == 0, !Task.isCancelled { await load() }
    }

    /// Only the newest read's answer counts, a failure too: what showed before may be cleared by now.
    public func load() async {
        reads += 1
        let read = reads
        do {
            let summary = try await store.privacyReport()
            guard read == reads else { return }
            self.summary = summary
            loadFailed = false
        } catch {
            guard read == reads, !Task.isCancelled else { return }
            summary = nil
            loadFailed = true
        }
    }
}

/// Host names that wrap between any two characters and never gain a hyphen, which would read as a
/// different host ("googletagman-ager.com"): a zero-width space between the characters. VoiceOver
/// and the UI tests read the host itself.
nonisolated enum HostWrapping {
    static func breakable(_ host: String) -> String {
        host.map(String.init).joined(separator: "\u{200B}")
    }
}

#if os(iOS)
struct HostText: View {
    let host: String

    init(_ host: String) { self.host = host }

    var body: some View {
        Text(verbatim: HostWrapping.breakable(host)).accessibilityLabel(host)
    }
}

struct HostValueLabel: View {
    let host: String
    let value: String

    var body: some View {
        LabeledContent {
            Text(value).foregroundStyle(.secondary)
        } label: {
            HostText(host)
        }
    }
}

public struct PageTrackersReport: Sendable {
    public let site: String
    public let trackers: [(tracker: String, hosts: [String])]
    public let isPrivate: Bool

    public init(site: String, trackers: [(tracker: String, hosts: [String])], isPrivate: Bool) {
        self.site = site
        self.trackers = trackers
        self.isPrivate = isPrivate
    }
}

extension Wording {
    static func trackers(_ count: Int) -> String { String(localized: "\(count) trackers") }
    static func sites(_ count: Int) -> String { String(localized: "\(count) sites") }
    static let privacyReportEmpty = String(localized: "No trackers blocked in the last 30 days.")
    static let privacyReportReadFailed = String(localized: "Plain couldn't load the Privacy Report.")
}

/// Privacy Report for one page, opened from Site Settings: the trackers blocked on it, and (in a
/// regular tab) the way to the last 30 days.
public struct PagePrivacyReportView: View {
    private let page: PageTrackersReport
    private let model: PrivacyReportModel?
    private let onDone: (() -> Void)?

    /// - Parameter model: the last 30 days; nil in a private tab, which never shows them.
    public init(page: PageTrackersReport, model: PrivacyReportModel?, onDone: (() -> Void)? = nil) {
        self.page = page
        self.model = model
        self.onDone = onDone
    }

    public var body: some View {
        NavigationStack {
            List {
                Group {
                    Section {
                        ForEach(page.trackers, id: \.tracker) { item in
                            TrackerRow(name: item.tracker, detail: Self.detail(item))
                        }
                    } header: {
                        HostText(page.site)
                    }
                    if let model {
                        Section {
                            NavigationLink {
                                PrivacyReportView(model: model)
                            } label: {
                                ValueLabel(String(localized: "Last 30 Days"), value: model.summary.map { Wording.trackers($0.trackerCount) } ?? "")
                            }
                            .accessibilityIdentifier("privacyReport.last30Days")
                        }
                    }
                }
                .paperRows()
            }
            .paperList()
            .sheetTitle(String(localized: "Privacy Report"), onDone: onDone)
        }
        .tint(Style.accent)
        .task { await model?.follow() }
    }

    private static func detail(_ item: (tracker: String, hosts: [String])) -> String? {
        let others = item.hosts.filter { $0 != item.tracker && $0 != "www." + item.tracker }
        return others.isEmpty ? nil : others.joined(separator: ", ")
    }
}

/// The last 30 days: how many trackers on how many sites, then each tracker by its sites and
/// each site by its trackers. The screen it is pushed from follows the model (`follow`).
public struct PrivacyReportView: View {
    @Bindable private var model: PrivacyReportModel

    public init(model: PrivacyReportModel) {
        self.model = model
    }

    public var body: some View {
        List {
            if let summary = model.summary, !summary.isEmpty {
                Group {
                    Section {
                        LabeledContent("Trackers Blocked") {
                            Text(summary.trackerCount.formatted()).foregroundStyle(.secondary)
                        }
                        LabeledContent("Sites") {
                            Text(summary.siteCount.formatted()).foregroundStyle(.secondary)
                        }
                    }
                    Section("Trackers") {
                        ForEach(summary.trackers) { entry in
                            HostValueLabel(host: entry.name, value: Wording.sites(entry.count))
                        }
                    }
                    Section("Sites") {
                        ForEach(summary.sites) { entry in
                            HostValueLabel(host: entry.name, value: Wording.trackers(entry.count))
                        }
                    }
                }
                .paperRows()
            }
        }
        .paperList()
        .overlay {
            if model.loadFailed {
                ReadFailedView(message: Wording.privacyReportReadFailed, systemImage: "shield.lefthalf.filled") { await model.load() }
            } else if model.summary?.isEmpty == true {
                PaperEmptyState(message: Wording.privacyReportEmpty, systemImage: "shield.lefthalf.filled")
            }
        }
        .sheetTitle(String(localized: "Last 30 Days"))
    }
}

private struct TrackerRow: View {
    let name: String
    let detail: String?
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HostText(name)
            if let detail {
                HostText(detail)
                    .font(.footnote)
                    .foregroundStyle(Style.inkSecondary)
                    // Every host at the accessibility sizes, where two lines hold a word or two.
                    .lineLimit(typeSize.isAccessibilitySize ? nil : 2)
                    .truncationMode(.middle)
            }
        }
        .accessibilityElement(children: .combine)
    }
}
#endif
