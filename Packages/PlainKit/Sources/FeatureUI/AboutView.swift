#if os(iOS)
import DesignSystem
import SwiftUI

/// Settings > About: the version, the source code link and the license texts.
public struct AboutView: View {
    private let info: AboutInfo

    public init(info: AboutInfo = .current) {
        self.info = info
    }

    public var body: some View {
        List {
            // The name on the paper itself, in the intro's New York with its coral fold.
            Section {
                VStack(spacing: 6) {
                    DisplayText(emphasis: info.name)
                    Text(info.versionLine).font(.subheadline).foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 4)
                .accessibilityElement(children: .combine)
                .listRowBackground(Color.clear)
            }

            Section {
                // Sharing acts on the app, and About is the app's own page (share-plain §2).
                SharePlainRow()
                linkRow("Source Code", info.sourceURL)
                linkRow("Privacy Policy", info.privacyPolicyURL, id: "aboutPrivacy")
                linkRow("Terms of Use", info.termsURL, id: "aboutTerms")
                linkRow("Support", info.supportURL, id: "aboutSupport")
                ForEach(info.documents) { document in
                    NavigationLink(document.title) {
                        if document.source == .introMusic {
                            CreditsView(title: document.title, credits: AboutInfo.introMusicCredits)
                        } else {
                            DocumentView(document: document)
                        }
                    }
                }
            } footer: {
                Text("Plain is free software under the GNU Affero General Public License 3.0.")
                    .foregroundStyle(.secondary)
            }
            .paperRows()

            // Plain Dev and Debug only: a fresh install is a new user, who never meets the
            // update intro, so the owner replays it here (docs/decisions.md, "Update intros").
            if UpdateIntroReplay.isAvailable {
                Section {
                    Button("Show Update Intro") { UpdateIntroReplay.request() }
                        .tint(.primary)
                        .accessibilityIdentifier("aboutShowUpdateIntro")
                }
                .paperRows()
            }
        }
        .paperList()
        .sheetTitle(String(localized: "About"))
    }

    /// A row that opens a page: its name, and the arrow that says it leaves the sheet.
    private func linkRow(_ title: LocalizedStringKey, _ url: URL, id: String? = nil) -> some View {
        Link(destination: url) {
            EdgeSymbolLabel(title: Text(title), symbol: "arrow.up.right")
        }
        .tint(.primary)
        .accessibilityIdentifier(id ?? "")
    }
}

/// A row's name with a symbol that says what a tap does, at the row's edge at every text size
/// (`LabeledContent` puts it under the name at the large ones).
struct EdgeSymbolLabel: View {
    let title: Text
    let symbol: String

    var body: some View {
        HStack(spacing: Spacing.m) {
            title.frame(maxWidth: .infinity, alignment: .leading)
            Image(systemName: symbol).foregroundStyle(.secondary).accessibilityHidden(true)
        }
    }
}

/// Credits as rows, in the Source Code row's style: what it is, where it is from and its license,
/// and the source's page one tap away.
struct CreditsView: View {
    let title: String
    let credits: [AboutInfo.Credit]

    var body: some View {
        List {
            Section {
                ForEach(credits) { credit in
                    Link(destination: credit.url) {
                        // The arrow keeps its place at the trailing edge, centered on the row,
                        // however long the source line wraps.
                        HStack(spacing: 12) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(credit.part)
                                Text("\(credit.source) · \(credit.license)")
                                    .font(.subheadline)
                                    .foregroundStyle(.secondary)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            Image(systemName: "arrow.up.right").foregroundStyle(.secondary)
                        }
                        .accessibilityElement(children: .combine)
                    }
                    .tint(.primary)
                    .accessibilityIdentifier("credit.\(credit.part)")
                }
            }
            .paperRows()
        }
        .paperList()
        .sheetTitle(title)
    }
}

/// One license or notice text, read off the main thread when it opens.
struct DocumentView: View {
    let document: AboutInfo.Document
    @State private var text: String?
    @State private var failed = false

    var body: some View {
        ScrollView {
            if let text {
                Text(text)
                    .font(.footnote.monospaced())
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding()
            } else if failed {
                ContentUnavailableView("Plain couldn't open this file.", systemImage: "doc")
            }
        }
        .paperSheet()
        .sheetTitle(document.title)
        .task {
            text = await AboutInfo.text(of: document)
            failed = text == nil
        }
    }
}

#if DEBUG
#Preview("About") {
    NavigationStack { AboutView(info: PreviewData.about) }
}

#Preview("Intro Music") {
    NavigationStack { CreditsView(title: "Intro Music", credits: AboutInfo.introMusicCredits) }
}
#endif
#endif
