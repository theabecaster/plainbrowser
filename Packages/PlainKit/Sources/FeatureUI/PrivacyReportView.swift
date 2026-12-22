import BrowserCore
import Observation
#if os(iOS)
import DesignSystem
import SwiftUI
#endif

/// Reads the window's profile's last 30 days (docs/decisions.md, "Privacy Report").
public nonisolated protocol PrivacyReportStoring: Sendable {
    func privacyReport() async throws -> PrivacyReportSummary
}

/// The last 30 days, loaded off the main thread.
@MainActor
@Observable
public final class PrivacyReportModel {
    public private(set) var summary: PrivacyReportSummary?
    public private(set) var loadFailed = false
    private let store: any PrivacyReportStoring

    public init(store: any PrivacyReportStoring) {
        self.store = store
    }

    public func load() async {
        do {
            summary = try await store.privacyReport()
            loadFailed = false
        } catch {
            loadFailed = true
        }
    }
}

/// Host names as the report shows them: they wrap between any two characters and never gain a
/// hyphen. Text hyphenates a long word at the large sizes ("googletagman-ager.com" reads as a
/// different host), so a zero-width space between the characters gives every place a break and
/// no word to hyphenate; VoiceOver and the UI tests read the host itself.
nonisolated enum HostWrapping {
    static func breakable(_ host: String) -> String {
        host.map(String.init).joined(separator: "\u{200B}")
    }
}

#if os(iOS)
/// A host name (`HostWrapping`), read by VoiceOver as itself.
struct HostText: View {
    let host: String

    init(_ host: String) { self.host = host }

    var body: some View {
        Text(verbatim: HostWrapping.breakable(host)).accessibilityLabel(host)
    }
}

/// `ValueLabel` with a host name for its title.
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

/// The page's trackers, for the sheet Site Settings opens.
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
    /// "3 trackers", "1 tracker": one plural key each.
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
            .paperSheet()
            .sheetTitle(String(localized: "Privacy Report"), onDone: onDone)
        }
        .tint(Style.accent)
        .task { await model?.load() }
    }

    /// The hosts the page asked, where they say more than the tracker's name.
    private static func detail(_ item: (tracker: String, hosts: [String])) -> String? {
        // "www.example.com" under "example.com" says nothing more.
        let others = item.hosts.filter { $0 != item.tracker && $0 != "www." + item.tracker }
        return others.isEmpty ? nil : others.joined(separator: ", ")
    }
}

/// The last 30 days: how many trackers on how many sites, then each tracker (by the sites it
/// was blocked on) and each site (by its trackers). Pushed from Settings and from a page's report.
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
        .paperSheet()
        .overlay {
            if model.loadFailed {
                ReadFailedView(message: Wording.privacyReportReadFailed, systemImage: "shield.lefthalf.filled") { await model.load() }
            } else if model.summary?.isEmpty == true {
                PaperEmptyState(message: Wording.privacyReportEmpty, systemImage: "shield.lefthalf.filled")
            }
        }
        .sheetTitle(String(localized: "Last 30 Days"))
        .task { await model.load() }
    }
}

/// A tracker: its name, and the hosts the page asked under it when they differ.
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
