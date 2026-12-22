#if os(iOS)
import BrowserCore
import DesignSystem
import Messages
import SwiftUI

/// Passport > Your Name in Comments (docs/research/comment-mentions-design.md §1.4a): the site,
/// who wrote it and when, newest first; Remove My Name on a swipe and in the row's menu, as
/// Unblock in Blocked; a tap opens the comment where it stands. No footer, no hint.
public struct CommentNamesView: View {
    let model: PassportNamesModel
    let onDone: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    public init(model: PassportNamesModel, onDone: @escaping () -> Void) {
        self.model = model
        self.onDone = onDone
    }

    public var body: some View {
        @Bindable var model = model
        Group {
            switch model.phase {
            case .loading:
                DelayedSpinner()
            case .unavailable:
                // A server without the list (its 404 came while the list was open): an end, never
                // a spinner (independent round 38, item 3).
                ReadFailedView(message: String(localized: "Couldn't load."), systemImage: "at") { await model.refresh() }
            case .failed:
                ReadFailedView(message: String(localized: "Couldn't load."), systemImage: "at") { await model.load() }
            case .loaded where model.isEmpty:
                PaperEmptyState(message: String(localized: "No comments show your name."), systemImage: "at")
            case .loaded:
                List {
                    Section {
                        ForEach(model.rows) { row in
                            CommentNameRowView(row: row, open: { model.open(row) }) {
                                Task { await model.remove(row) }
                            }
                            .onAppear { if row == model.rows.last { Task { await model.loadMore() } } }
                        }
                        if model.isPaging || (model.rows.isEmpty && model.hasMore && !model.pagingFailed) {
                            HStack { Spacer(); ProgressView(); Spacer() }
                                .listRowBackground(Color.clear)
                                .accessibilityIdentifier("commentNames.paging")
                                // Every loaded row removed with more to come: the next page now.
                                .onAppear { if model.rows.isEmpty { Task { await model.loadMore() } } }
                        } else if model.pagingFailed {
                            Button(String(localized: "Try Again")) { Task { await model.loadMore() } }
                                .foregroundStyle(Style.accent)
                                .accessibilityIdentifier("commentNames.pageAgain")
                        }
                    }
                    .paperRows()
                }
                .paperListSpacing()
                // The row leaves on the content spring; under Reduce Motion it goes inside a
                // crossfade (below).
                .animation(reduceMotion ? nil : Motion.content, value: model.rows)
            }
        }
        .paperSheet()
        .crossfadesUnderReduceMotion("\(model.phase) \(model.rows.map(\.id))")
        .sheetTitle(String(localized: "Your Name in Comments"), onDone: onDone)
        .alert(SiteCommentsWording.couldNotRemoveName, isPresented: $model.removalFailed) {
            Button(String(localized: "OK"), role: .cancel) {}
        }
        // Read anew each time it opens: a list kept from before (rows removed since) is never
        // shown as all there is.
        .task { await model.refresh() }
        .accessibilityIdentifier("commentNames")
    }
}

/// The system spinner, once the wait has lasted `commentNamesSpinnerDelay`: a quick answer
/// shows nothing.
private struct DelayedSpinner: View {
    @State private var shows = false

    var body: some View {
        ZStack {
            Color.clear
            if shows { ProgressView() }
        }
        .task {
            try? await Task.sleep(for: FixedChoices.commentNamesSpinnerDelay)
            shows = true
        }
    }
}

private struct CommentNameRowView: View {
    let row: CommentNameRow
    let open: () -> Void
    let remove: () -> Void

    var body: some View {
        let now = Date()
        Button(action: open) {
            VStack(alignment: .leading, spacing: Spacing.xxs) {
                Text(row.host).font(.headline).foregroundStyle(Style.ink)
                Text("@\(row.authorHandle) · \(SiteCommentsWording.age(of: row.createdAt, now: now))")
                    .font(.footnote)
                    .foregroundStyle(Style.inkSecondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(String(localized: "\(row.host), by @\(row.authorHandle), \(SiteCommentsWording.spokenAge(of: row.createdAt, now: now))"))
        .accessibilityAddTraits(.isButton)
        .accessibilityAction(named: SiteCommentsWording.removeMyName, remove)
        .accessibilityIdentifier("commentNames.row")
        .swipeActions(edge: .trailing) {
            Button(SiteCommentsWording.removeMyName, action: remove).tint(Style.accent)
        }
        .contextMenu {
            Button(SiteCommentsWording.removeMyName, systemImage: SiteCommentsWording.removeMyNameGlyph, action: remove)
        }
    }
}
#endif
