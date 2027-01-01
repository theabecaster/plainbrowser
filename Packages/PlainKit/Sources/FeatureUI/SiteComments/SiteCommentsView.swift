#if os(iOS)
import BrowserCore
import DesignSystem
import SwiftUI
import UIKit

/// The Site Comments sheet: one host's public thread. The shell presents it and sets the detents.
public struct SiteCommentsView: View {
    @Bindable private var model: SiteCommentsModel
    /// The field took the caret, or a person card opens: the shell moves a phone's sheet to its large detent.
    private let onFieldFocus: () -> Void
    /// A plain reference box, so scroll updates never re-evaluate `body`.
    @MainActor
    private final class ScrollAnchorTracker {
        var visibleThreads: Set<UUID> = []
    }

    @State private var sheetHeight: CGFloat = 600
    /// The first visible row before a window replace, so the reader's place stays anchored.
    @State private var scrollTracker = ScrollAnchorTracker()
    @Environment(\.dynamicTypeSize) private var typeSize

    public init(model: SiteCommentsModel, onFieldFocus: @escaping () -> Void = {}) {
        self.model = model
        self.onFieldFocus = onFieldFocus
    }

    public var body: some View {
        VStack(spacing: 0) {
            if model.scope == .hidden {
                SiteCommentsHeader(title: SiteCommentsWording.hiddenTitle(host: model.host), host: nil, onDone: model.onDone) {}
            } else {
                SiteCommentsHeader(host: model.host, onDone: model.onDone) { SiteCommentsMenu(model: model) }
            }
            content
        }
        .paperSheet()
        .tint(Style.accent)
        // Reduce Motion: what would move changes at once inside one crossfade of the sheet.
        .background { SiteCommentsCrossfade(structure: structure) }
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { sheetHeight = $0 }
        .task { await model.loadIfNeeded() }
        .onDisappear { model.close() }
        // A failed post or action is heard once, where it is shown, without moving the focus.
        .onChange(of: model.postFailure) { _, failure in
            guard let failure else { return }
            let message = SiteCommentsWording.message(failure)
            if !message.isEmpty { AccessibilityNotification.Announcement(message).post() }
        }
        .onChange(of: model.isFieldFocused) { _, focused in if focused { onFieldFocus() } }
        .alert(SiteCommentsWording.couldNotRemoveName, isPresented: $model.removeNameFailed) {
            Button(SiteCommentsWording.ok, role: .cancel) {}
        }
        .alert(SiteCommentsWording.couldNotChange, isPresented: $model.modeFailed) {
            Button(SiteCommentsWording.ok, role: .cancel) {}
        }
        // What the site's owner hid, over the thread: this sheet again, on that list.
        .sheet(item: $model.hiddenList) { SiteCommentsView(model: $0.model) }
        .onChange(of: model.didEmpty) { _, empty in if empty { model.onDone() } }
        .sheet(item: $model.claimSheet) { shown in
            NavigationStack { SiteClaimView(model: shown.model) { model.claimSheet = nil } }
                .tint(Style.accent)
                .onDisappear { model.claimClosed(shown) }
        }
        // The thread takes its full height first, so the person card stays over the comment it came from.
        .onChange(of: model.person != nil) { _, shows in if shows { onFieldFocus() } }
        .sheet(item: $model.reporting) { comment in
            SiteCommentReportView(comment: comment, model: model)
        }
        .sheet(item: $model.person, onDismiss: { model.personClosed() }) { shown in
            FoundCardView(model: shown.card, outside: FoundCardOutside(
                openConversation: { conversation in
                    if let message = model.onMessageFriend { message(conversation) } else { model.person = nil }
                },
                prepareOpenConversation: model.prepareMessageFriend,
                // Plain reports the comment's writer, from the comment's menu, never a mentioned person.
                report: !shown.isMention && model.canReport(shown.comment) ? { model.reportFromCard(shown) } : nil,
                block: model.canBlock(shown.comment) ? { model.blockFromCard(shown) } : nil
            ))
            .onAppear { model.personShown(shown) }
        }
        // A container of its own: SwiftUI hands an identifier on a plain container down to the elements inside,
        // replacing the list's and the field's own.
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("siteCommentsSheet")
    }

    /// Everything whose change moves or swaps something on screen; under Reduce Motion each is one crossfade.
    private var structure: Int {
        guard Motion.prefersCrossfade else { return 0 }
        var hasher = Hasher()
        for thread in model.threads {
            hasher.combine(thread.id)
            hasher.combine(thread.isExpanded)
            hasher.combine(thread.root.isLiked)
            hasher.combine(thread.root.isPending)
            hasher.combine(thread.root.isPinned)
            hasher.combine(thread.replies.count)
            for reply in thread.replies {
                hasher.combine(reply.id)
                hasher.combine(reply.isLiked)
                hasher.combine(reply.isPending)
            }
        }
        hasher.combine(model.replyTarget?.handle)
        hasher.combine(model.postFailure != nil)
        hasher.combine(model.hasText)
        hasher.combine(model.showsCounter)
        hasher.combine(model.showsPage)
        hasher.combine(model.isClaimed)
        hasher.combine(model.hiddenCount)
        return hasher.finalize()
    }

    /// One state at a time: a state that replaces another waits for it to leave, so two states' words never
    /// show at once.
    @ViewBuilder private var content: some View {
        ZStack {
            switch model.phase {
            case .loading:
                Color.clear
                    .overlay {
                        if model.showsSpinner {
                            ProgressView().controlSize(.small).accessibilityIdentifier("siteComments.loading")
                        }
                    }
            case .thread:
                thread.transition(stateChange)
            case .failed(let failure):
                SiteCommentsNotice(
                    message: SiteCommentsWording.message(failure),
                    systemImage: failure == .offline ? "wifi.slash" : "exclamationmark.bubble",
                    retry: { await model.load() }
                )
                .transition(stateChange)
            case .off(let off):
                SiteCommentsNotice(
                    message: SiteCommentsWording.message(off), systemImage: "text.bubble",
                    // The owner turned it off here, and nothing else keeps it off.
                    button: model.canTurnOn ? SiteCommentsWording.turnOn : nil, retry: model.canTurnOn ? { model.setMode(.open) } : nil
                )
                    .transition(stateChange)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var stateChange: AnyTransition {
        .asymmetric(
            insertion: .opacity.animation(model.replacesPreviousState ? SiteCommentsMotion.stateArrive : SiteCommentsMotion.arrive),
            removal: .opacity.animation(SiteCommentsMotion.stateLeave)
        )
    }

    // MARK: The thread

    private var thread: some View {
        // Not a Group: it hands its modifiers to each branch, so the empty thread and the list would each have a
        // composer with the one text view between them, and the field could end up in the one that goes.
        ZStack {
            if model.threads.isEmpty {
                VStack(spacing: 0) {
                    listHead
                    switch model.emptyFoot {
                    case nil:
                        PaperEmptyState(message: SiteCommentsWording.empty, systemImage: "text.bubble")
                    case .loading where model.scope == .hidden:
                        DelayedSpinner()
                    case .loading:
                        // The next page is on its way: not "no comments" yet.
                        ProgressView().controlSize(.small)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            .accessibilityIdentifier("siteComments.loadingMore")
                    case .failed:
                        moreFailed.frame(maxHeight: .infinity).transition(.opacity)
                    case .more:
                        Button(SiteCommentsWording.loadMore) { model.loadMore() }
                            .font(.footnote.weight(.semibold))
                            .foregroundStyle(Style.accent)
                            .frame(minHeight: Metrics.tapTarget)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            .accessibilityIdentifier("siteComments.loadMore")
                    }
                }
            } else {
                list
            }
        }
        .toast($model.shownToast)
        .safeAreaInset(edge: .bottom, spacing: 0) {
            // The hidden list is for reading: its field comes with a reply.
            if model.scope == .thread || model.replyTarget != nil {
                SiteCommentsComposer(model: model, sheetHeight: sheetHeight)
            }
        }
    }

    private var list: some View {
        let isManaged = model.canManage
        return ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    listHead
                    ForEach(model.threads) { thread in
                        SiteCommentThreadView(thread: thread, model: model, isManaged: isManaged, isLast: thread.id == model.threads.last?.id)
                            .id(thread.id)
                            .transition(.siteCommentsReveal)
                            .onAppear { if thread.id == model.threads.last?.id { model.loadMore() } }
                            .onScrollVisibilityChange(threshold: 0.01) { visible in
                                if visible { scrollTracker.visibleThreads.insert(thread.id) } else { scrollTracker.visibleThreads.remove(thread.id) }
                            }
                    }
                    if model.moreFailed { moreFailed.transition(.opacity) }
                    // A page of the hidden list may only add replies to a comment already on screen: the list's foot asks
                    // for the next one.
                    if model.scope == .hidden, model.hasMore, !model.moreFailed {
                        Color.clear.frame(height: 1).id(model.loadedTopPages).onAppear { model.loadMore() }
                    }
                }
                .padding(.bottom, Spacing.s)
            }
            .scrollDismissesKeyboard(.interactively)
            .accessibilityIdentifier("siteComments.list")
            .onDisappear {
                scrollTracker.visibleThreads.removeAll()
            }
            // Keep the first visible row in place when a window re-read changes rows above it.
            .onChange(of: model.windowVersion) { _, _ in
                if let target = SiteCommentsModel.windowScrollAnchor(
                    previous: model.previousWindowThreadIDs,
                    current: model.threads,
                    visible: scrollTracker.visibleThreads
                ) {
                    proxy.scrollTo(target, anchor: .top)
                }
            }
            // Also as the list first shows: a thread opened at a shared comment has its target
            // before it has rows.
            .task(id: model.scrollTarget?.request) {
                guard let target = model.scrollTarget else { return }
                // One turn, so the rows the target names are in the list.
                await Task.yield()
                let id = typeSize.isAccessibilitySize ? target.reply ?? target.id : target.id
                withAnimation(SiteCommentsMotion.reflow) { proxy.scrollTo(id, anchor: target.atTop ? .top : .center) }
                // A shared reply: the parent stays at the top when both fit; otherwise the least more scrolling that
                // shows all of the reply.
                guard let reply = target.reply, reply != id else { return }
                await Task.yield()
                withAnimation(SiteCommentsMotion.reflow) { proxy.scrollTo(reply, anchor: nil) }
            }
        }
    }

    private var moreFailed: some View {
        VStack(spacing: Spacing.xs) {
            Text(SiteCommentsWording.moreFailed)
                .font(.footnote)
                .foregroundStyle(Style.inkSecondary)
            Button(SiteCommentsWording.tryAgain) { model.loadMore() }
                .font(.footnote.weight(.semibold))
                .foregroundStyle(Style.accent)
                .frame(minHeight: Metrics.tapTarget)
                .accessibilityIdentifier("siteComments.moreAgain")
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, Spacing.s)
        .accessibilityIdentifier("siteComments.moreFailed")
    }

    /// Above the first comment: whose words these are, and that a shared comment is gone.
    private var listHead: some View {
        VStack(alignment: .leading, spacing: Spacing.s) {
            if model.showsGoneNotice {
                Text(SiteCommentsWording.gone)
                    .font(.subheadline)
                    .foregroundStyle(Style.ink)
                    .padding(.horizontal, Spacing.m)
                    .padding(.vertical, Spacing.s)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Style.card, in: RoundedRectangle(cornerRadius: Radius.large, style: .continuous))
                    .overlay { RoundedRectangle(cornerRadius: Radius.large, style: .continuous).strokeBorder(Style.hairline, lineWidth: 0.5) }
                    .accessibilityIdentifier("siteComments.gone")
            }
            if model.scope == .thread {
                VStack(alignment: .leading, spacing: 0) {
                    Text(model.isClaimed
                        ? SiteCommentsWording.claimedLine(host: model.host) : SiteCommentsWording.publicLine(host: model.host))
                        .font(.footnote)
                        .foregroundStyle(Style.inkSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("siteComments.publicLine")
                    if model.hiddenCount > 0 { hiddenRow }
                }
            }
        }
        .padding(.horizontal, Spacing.l)
        .padding(.top, model.scope == .thread || model.showsGoneNotice ? Spacing.m : 0)
        .frame(maxWidth: CGFloat(FixedChoices.commentReadingWidth), alignment: .leading)
        .frame(maxWidth: .infinity)
    }

    private var hiddenRow: some View {
        Button { model.openHidden() } label: {
            HStack(spacing: Spacing.xs) {
                Text(SiteCommentsWording.hiddenRow(model.hiddenCount, host: model.host))
                    .monospacedDigit()
                    .contentTransition(.numericText(value: Double(model.hiddenCount)))
                    // One line, a very long name cut in its middle; at the accessibility sizes even
                    // a short one needs a second.
                    .lineLimit(typeSize.isAccessibilitySize ? 2 : 1)
                    .multilineTextAlignment(.leading)
                    .truncationMode(.middle)
                Image(systemName: "chevron.forward").imageScale(.small)
            }
        }
        .buttonStyle(SiteCommentActionStyle(color: Style.accent, alignment: .leading))
        .transition(.opacity)
        .accessibilityLabel(SiteCommentsWording.spokenHiddenRow(model.hiddenCount, host: model.host))
        .accessibilityIdentifier("siteComments.hidden")
    }
}

/// A top-level comment and, once opened, its sub-thread.
struct SiteCommentThreadView: View {
    let thread: SiteCommentThread
    let model: SiteCommentsModel
    let isManaged: Bool
    var isLast = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            SiteCommentRow(comment: thread.root, model: model, thread: thread, isManaged: isManaged)
            // Only once it has something to show: the button reads "Hide" while the first replies load.
            if thread.isExpanded, !thread.replies.isEmpty || thread.earlierReplies > 0 || thread.hasMoreReplies {
                VStack(alignment: .leading, spacing: 0) {
                    if thread.earlierReplies > 0 {
                        more(SiteCommentsWording.moreReplies(thread.earlierReplies))
                    }
                    ForEach(thread.replies) { reply in
                        SiteCommentRow(comment: reply, model: model, isManaged: isManaged)
                            .id(reply.id)
                            .transition(.siteCommentsReveal)
                    }
                    if thread.hasMoreReplies {
                        more(SiteCommentsWording.moreReplies)
                    }
                }
                .transition(.siteCommentsReveal)
            }
            if !isLast {
                Rectangle().fill(Style.hairline).frame(height: 0.5)
                    .padding(.horizontal, Spacing.l)
                    .frame(maxWidth: CGFloat(FixedChoices.commentReadingWidth))
                    .frame(maxWidth: .infinity)
            }
        }
    }

    private func more(_ title: String) -> some View {
        Button(title) { model.moreReplies(of: thread.id) }
            .buttonStyle(SiteCommentActionStyle(color: Style.accent, alignment: .leading))
            .padding(.leading, CGFloat(FixedChoices.commentReplyIndent))
            .padding(.horizontal, Spacing.l)
            .frame(maxWidth: CGFloat(FixedChoices.commentReadingWidth), alignment: .leading)
            .frame(maxWidth: .infinity)
            .accessibilityIdentifier("siteComment.moreReplies")
    }
}

/// How a row comes into the list and leaves it: uncovered and covered at the edge the other rows move
/// from, on the same animation, so a row's words never show through another's.
private struct SiteCommentsReveal: ViewModifier, Animatable {
    var shown: CGFloat

    var animatableData: CGFloat {
        get { shown }
        set { shown = newValue }
    }

    func body(content: Content) -> some View {
        content.mask(alignment: .top) {
            Rectangle().scaleEffect(x: 1, y: max(0, min(1, shown)), anchor: .top)
        }
    }
}

/// Reduce Motion's form of every move in the sheet: its layer crossfades from how it was to how it is. The
/// fade is added in the same update that applies the change, so both pictures belong to one transition.
private struct SiteCommentsCrossfade: UIViewRepresentable {
    let structure: Int

    final class Coordinator {
        var structure: Int?
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.isUserInteractionEnabled = false
        view.isAccessibilityElement = false
        return view
    }

    func updateUIView(_ view: UIView, context: Context) {
        defer { context.coordinator.structure = structure }
        guard let before = context.coordinator.structure, before != structure, Motion.prefersCrossfade else { return }
        // The sheet's own view: the hosting view this marker sits in.
        var host: UIView = view
        while let parent = host.superview, !(parent is UIWindow) {
            host = parent
            if String(describing: type(of: host)).contains("HostingView") { break }
        }
        let fade = CATransition()
        fade.type = .fade
        fade.duration = Motion.crossfadeDuration
        fade.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        host.layer.add(fade, forKey: "siteComments.crossfade")
    }
}

extension AnyTransition {
    static var siteCommentsReveal: AnyTransition {
        let reveal = AnyTransition.modifier(active: SiteCommentsReveal(shown: 0), identity: SiteCommentsReveal(shown: 1))
        // Its ink goes at once, so the rows rising over its place never cross its words.
        return .asymmetric(insertion: reveal, removal: reveal.combined(with: .opacity.animation(.easeOut(duration: Motion.stepFadeOut))))
    }
}

/// The sheet's pinned header: `SheetHeader`'s layout with the host as a second line. The claim screen
/// uses it too.
struct SiteCommentsHeader<Leading: View>: View {
    var title = SiteCommentsWording.sheetTitle
    let host: String?
    /// Nil: a pushed screen, with no Done.
    let onDone: (() -> Void)?
    @ViewBuilder let leading: Leading
    @State private var safeInsets = EdgeInsets()

    var body: some View {
        SheetHeaderLayout(gap: Spacing.m) {
            ZStack { leading }
                .lineLimit(1)
                .dynamicTypeSize(...DynamicTypeSize.accessibility1)
                .fixedSize()
            VStack(spacing: 0) {
                Text(title)
                    .font(.system(.headline, design: .serif))
                    .foregroundStyle(Style.ink)
                if let host {
                    Text(host)
                        .font(.footnote)
                        .foregroundStyle(Style.inkSecondary)
                        .truncationMode(.middle)
                }
            }
            .lineLimit(1)
            .minimumScaleFactor(SheetHeader<EmptyView, EmptyView>.titleScaleFloor)
            .dynamicTypeSize(...DynamicTypeSize.accessibility1)
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.isHeader)
            ZStack { if let onDone { SheetDone(onDone: onDone) } }
                .lineLimit(1)
                .dynamicTypeSize(...DynamicTypeSize.accessibility1)
                .fixedSize()
        }
        .frame(minHeight: Metrics.tapTarget)
        .padding(.leading, max(0, Spacing.l - safeInsets.leading))
        .padding(.trailing, max(0, Spacing.l - safeInsets.trailing))
        .onGeometryChange(for: EdgeInsets.self) { $0.safeAreaInsets } action: { safeInsets = $0 }
        .padding(.top, 12)
        .padding(.bottom, 6)
        .background { PaperBackground().ignoresSafeArea(edges: [.top, .horizontal]) }
        .overlay(alignment: .bottom) { Rectangle().fill(Style.hairline).frame(height: 0.5) }
    }
}

/// The thread's own menu (docs/state-rules.md): This Is My Site, or Your Site with the owner's switches.
private struct SiteCommentsMenu: View {
    @Bindable var model: SiteCommentsModel
    @State private var asksOff = false

    var body: some View {
        if model.siteMenu != .none {
            Menu {
                switch model.siteMenu {
                case .none: EmptyView()
                case .claim:
                    Button(SiteCommentsWording.thisIsMySite, systemImage: "globe") { model.openClaim() }
                case .own(let manages):
                    Button(SiteCommentsWording.yourSite, systemImage: "globe") { model.openClaim() }
                    if manages { switches }
                }
            } label: {
                Label(String(localized: "More"), systemImage: "ellipsis").labelStyle(.iconOnly)
            }
            .menuStyle(.button)
            .buttonStyle(SheetHeaderButtonStyle(font: .body.weight(.semibold), alignment: .leading))
            .accessibilityIdentifier("siteComments.menu")
            .confirmationDialog(
                SiteCommentsWording.turnOffQuestion(host: model.host), isPresented: $asksOff, titleVisibility: .visible
            ) {
                Button(SiteCommentsWording.turnOff, role: .destructive) { model.setMode(.off) }
            }
        }
    }

    @ViewBuilder private var switches: some View {
        let mode = model.ownClaim?.mode ?? .open
        Section {
            if mode == .off {
                if model.canTurnOn {
                    Button(SiteCommentsWording.turnOn, systemImage: "text.bubble") { model.setMode(.open) }
                }
            } else {
                Toggle(SiteCommentsWording.slowMode, systemImage: "tortoise", isOn: Binding(
                    get: { mode == .slow }, set: { model.setMode($0 ? .slow : .open) }
                ))
                Button(SiteCommentsWording.turnOff, systemImage: "nosign", role: .destructive) { asksOff = true }
            }
        }
        .disabled(model.isChangingMode)
    }
}

/// A thread that can't show: the symbol and one sentence, and Try Again only where a second try can help.
struct SiteCommentsNotice: View {
    let message: String
    let systemImage: String
    var button: String?
    let retry: (() async -> Void)?
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        VStack(spacing: Spacing.l) {
            VStack(spacing: Spacing.s) {
                Image(systemName: systemImage)
                    .font(.title)
                    .foregroundStyle(Style.inkSecondary)
                    .accessibilityHidden(true)
                    .padding(.bottom, Spacing.xs)
                Text(message)
                    .font(.body)
                    .foregroundStyle(Style.inkSecondary)
                    .accessibilityIdentifier("siteComments.notice")
            }
            if let retry {
                Button(button ?? SiteCommentsWording.tryAgain) { Task { await retry() } }
                    .buttonStyle(.borderedProminent)
                    .tint(Style.accent)
                    // By night the accent on paper is pale, so the label is the paper's deep tone.
                    .foregroundStyle(colorScheme == .dark ? Color(uiColor: Palette.background) : .white)
                    .controlSize(.large)
                    .accessibilityIdentifier("siteComments.tryAgain")
            }
        }
        .multilineTextAlignment(.center)
        .padding(.horizontal, Spacing.xl)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
#endif
