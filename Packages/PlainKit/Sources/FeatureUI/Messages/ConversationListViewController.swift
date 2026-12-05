#if os(iOS)
import BrowserCore
import DesignSystem
import PerfSignposts
import SwiftUI
import UIKit
import os

/// The pinned header of a Messages screen, as every sheet's (`sheetTitle` in Style.swift, in
/// UIKit): opaque paper, the title in New York centered between a leading and a trailing control
/// in the accent, a hairline once rows run under it. Never the system's bar, which hides on
/// scroll at a compact height.
final class ChatHeaderView: UIView {
    private let titleLabel = UILabel()
    private var titleView: UIView?
    private let leading = UIButton(type: .system)
    private let trailing = UIButton(type: .system)
    private let hairline = UIView()
    private let row = UIView()

    override init(frame: CGRect) {
        super.init(frame: frame)
        Paper.apply(to: self)
        titleLabel.font = MessagesDesign.titleFont()
        titleLabel.adjustsFontForContentSizeCategory = true
        titleLabel.maximumContentSizeCategory = .accessibilityMedium
        titleLabel.textColor = Palette.ink
        titleLabel.textAlignment = .center
        titleLabel.accessibilityTraits = .header
        hairline.backgroundColor = Palette.paperHairline
        hairline.alpha = 0
        leading.isHidden = true
        trailing.isHidden = true
        for view in [row, hairline] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
        }
        for view in [titleLabel, leading, trailing] {
            view.translatesAutoresizingMaskIntoConstraints = false
            row.addSubview(view)
        }
        let centered = titleLabel.centerXAnchor.constraint(equalTo: row.centerXAnchor)
        centered.priority = .defaultHigh
        // As short as its controls allow: the header never takes the list's room.
        let short = row.heightAnchor.constraint(equalToConstant: Metrics.tapTarget)
        short.priority = .defaultHigh
        NSLayoutConstraint.activate([
            short,
            row.topAnchor.constraint(equalTo: safeAreaLayoutGuide.topAnchor, constant: 8),
            row.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -6),
            row.leadingAnchor.constraint(equalTo: safeAreaLayoutGuide.leadingAnchor, constant: Spacing.l),
            row.trailingAnchor.constraint(equalTo: safeAreaLayoutGuide.trailingAnchor, constant: -Spacing.l),
            row.heightAnchor.constraint(greaterThanOrEqualToConstant: Metrics.tapTarget),
            leading.leadingAnchor.constraint(equalTo: row.leadingAnchor),
            leading.centerYAnchor.constraint(equalTo: row.centerYAnchor),
            trailing.trailingAnchor.constraint(equalTo: row.trailingAnchor),
            trailing.centerYAnchor.constraint(equalTo: row.centerYAnchor),
            centered,
            titleLabel.centerYAnchor.constraint(equalTo: row.centerYAnchor),
            titleLabel.leadingAnchor.constraint(greaterThanOrEqualTo: leading.trailingAnchor, constant: Spacing.s),
            titleLabel.trailingAnchor.constraint(lessThanOrEqualTo: trailing.leadingAnchor, constant: -Spacing.s),
            hairline.leadingAnchor.constraint(equalTo: leadingAnchor),
            hairline.trailingAnchor.constraint(equalTo: trailingAnchor),
            hairline.bottomAnchor.constraint(equalTo: bottomAnchor),
            hairline.heightAnchor.constraint(equalToConstant: 0.5),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func setTitle(_ title: String) {
        titleLabel.text = title
    }

    /// A view in the title's place (the conversation's avatar and name).
    func setTitleView(_ view: UIView) {
        titleLabel.isHidden = true
        titleView?.removeFromSuperview()
        titleView = view
        view.translatesAutoresizingMaskIntoConstraints = false
        row.addSubview(view)
        let centered = view.centerXAnchor.constraint(equalTo: row.centerXAnchor)
        centered.priority = .defaultHigh
        NSLayoutConstraint.activate([
            centered,
            view.topAnchor.constraint(equalTo: row.topAnchor),
            view.bottomAnchor.constraint(equalTo: row.bottomAnchor),
            view.leadingAnchor.constraint(greaterThanOrEqualTo: leading.trailingAnchor, constant: Spacing.s),
            view.trailingAnchor.constraint(lessThanOrEqualTo: trailing.leadingAnchor, constant: -Spacing.s),
        ])
    }

    func setLeading(symbol: String, label: String, identifier: String, action: @escaping () -> Void) {
        configure(leading, symbol: symbol, title: nil, label: label, identifier: identifier, alignment: .leading, action: action)
    }

    /// A second control after the leading one (the list's Passport, after New Message).
    func addLeading(symbol: String, label: String, identifier: String, action: @escaping () -> Void) {
        let button = UIButton(type: .system)
        button.translatesAutoresizingMaskIntoConstraints = false
        row.addSubview(button)
        configure(button, symbol: symbol, title: nil, label: label, identifier: identifier, alignment: .leading, action: action)
        NSLayoutConstraint.activate([
            button.leadingAnchor.constraint(equalTo: leading.trailingAnchor, constant: Spacing.s),
            button.centerYAnchor.constraint(equalTo: row.centerYAnchor),
            titleLabel.leadingAnchor.constraint(greaterThanOrEqualTo: button.trailingAnchor, constant: Spacing.s),
        ])
    }

    func setTrailing(title: String, identifier: String, action: @escaping () -> Void) {
        configure(trailing, symbol: nil, title: title, label: title, identifier: identifier, alignment: .trailing, action: action)
    }

    func setTrailing(symbol: String, label: String, identifier: String, action: @escaping () -> Void) {
        configure(trailing, symbol: symbol, title: nil, label: label, identifier: identifier, alignment: .trailing, action: action)
    }

    private func configure(
        _ button: UIButton, symbol: String?, title: String?, label: String, identifier: String,
        alignment: UIControl.ContentHorizontalAlignment, action: @escaping () -> Void
    ) {
        var configuration = UIButton.Configuration.plain()
        configuration.baseForegroundColor = Palette.accentOnPaper
        configuration.contentInsets = .zero
        if let symbol {
            configuration.image = UIImage(systemName: symbol)
            configuration.preferredSymbolConfigurationForImage = UIImage.SymbolConfiguration(textStyle: .body, scale: .large)
                .applying(UIImage.SymbolConfiguration(weight: .semibold))
        }
        if let title {
            configuration.attributedTitle = AttributedString(title, attributes: AttributeContainer([
                .font: UIFont.preferredFont(forTextStyle: .headline),
            ]))
        }
        button.configuration = configuration
        button.contentHorizontalAlignment = alignment
        button.maximumContentSizeCategory = .accessibilityMedium
        button.accessibilityLabel = label
        button.accessibilityIdentifier = identifier
        button.showsLargeContentViewer = true
        button.isHidden = false
        button.removeTarget(nil, action: nil, for: .allEvents)
        button.addAction(UIAction { _ in action() }, for: .primaryActionTriggered)
        NSLayoutConstraint.activate([
            button.widthAnchor.constraint(greaterThanOrEqualToConstant: Metrics.tapTarget),
            button.heightAnchor.constraint(greaterThanOrEqualToConstant: Metrics.tapTarget),
        ])
        Pointer.highlight(button, .rounded(Radius.large))
    }

    /// A control immediately before the trailing one, in a slot that is always kept (the
    /// music's glyph before Done: nothing moves when it comes or goes).
    func setAccessory(_ view: UIView) {
        view.translatesAutoresizingMaskIntoConstraints = false
        view.backgroundColor = .clear
        row.addSubview(view)
        NSLayoutConstraint.activate([
            view.trailingAnchor.constraint(equalTo: trailing.leadingAnchor),
            view.centerYAnchor.constraint(equalTo: row.centerYAnchor),
            view.widthAnchor.constraint(equalToConstant: Metrics.tapTarget),
            view.heightAnchor.constraint(equalToConstant: Metrics.tapTarget),
            titleLabel.trailingAnchor.constraint(lessThanOrEqualTo: view.leadingAnchor, constant: -Spacing.s),
        ])
    }

    func setSeparated(_ separated: Bool) {
        guard (hairline.alpha > 0.5) != separated else { return }
        hairline.alpha = separated ? 1 : 0
    }
}

/// What the list asks of whoever shows it.
@MainActor
protocol ConversationListHost: AnyObject {
    func listOpen(_ conversation: UUID)
    func listNewMessage()
    func listDone()
    func listAddFriend()
    /// The Passport: the account, friends, Sign Out and Delete Account.
    func listShowPassport()
    func listShowRequests()
    /// More items for a conversation's menu (Report, Block).
    func listMenuItems(for conversation: UUID) -> [UIMenuElement]
    var listShowsDone: Bool { get }
    var listCanAddFriend: Bool { get }
    var listCanShowPassport: Bool { get }
}

/// The conversation list: pinned people as large avatars on top, then rows by recency, bold with
/// a dot when unread, with what waits (requests, an unsent message, no connection) said once at
/// the top. Swipe a row for Pin, Mark Unread, Mute and Delete; hold it for the same as a menu.
final class ConversationListViewController: UIViewController, UICollectionViewDelegate, UISearchTextFieldDelegate {
    private let model: any MessagesUIModel
    private weak var host: (any ConversationListHost)?
    private let header = ChatHeaderView()
    private var collectionView: UICollectionView!
    private var dataSource: UICollectionViewDiffableDataSource<Int, Item>!
    private let emptyState = ListEmptyView()
    private var summaries: [UUID: ChatSummary] = [:]
    private var pinned: [ChatSummary] = []
    private var query = ""
    private var openInterval: OSSignpostIntervalState?
    private var hasDrawn = false
    private var banner: String?
    private var requestCount = 0

    nonisolated enum Item: Hashable, Sendable {
        case search
        case banner
        case requests
        case pinned
        case conversation(UUID)
        case noMatches
    }

    init(model: any MessagesUIModel, host: any ConversationListHost) {
        self.model = model
        self.host = host
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func viewDidLoad() {
        super.viewDidLoad()
        openInterval = Signposts.signposter.beginInterval(Signposts.messagesOpen)
        Paper.apply(to: view)
        view.accessibilityIdentifier = "messages.list"
        // Beside the page the pane's own picker already says "Messages".
        if host?.listShowsDone == true { header.setTitle(MessagesWording.title) }
        header.setLeading(symbol: "square.and.pencil", label: MessagesWording.newMessage, identifier: "messages.new") { [weak self] in
            self?.host?.listNewMessage()
        }
        // Signed in, the Passport is here: the chip opens Messages, and the empty list's Add a
        // Friend goes once there is a conversation.
        if host?.listCanShowPassport == true {
            header.addLeading(symbol: "person.crop.circle", label: MessagesWording.passport, identifier: "messages.passport") { [weak self] in
                self?.host?.listShowPassport()
            }
        }
        if host?.listShowsDone == true {
            header.setTrailing(title: MessagesWording.done, identifier: "messages.done") { [weak self] in self?.host?.listDone() }
            // The full-screen list is one of Plain's places: the music's glyph, before Done.
            let glyph = UIHostingController(rootView: LobbyGlyph())
            addChild(glyph)
            header.setAccessory(glyph.view)
            glyph.didMove(toParent: self)
        }

        var configuration = UICollectionLayoutListConfiguration(appearance: .plain)
        configuration.backgroundColor = .clear
        configuration.showsSeparators = true
        configuration.separatorConfiguration.color = Palette.paperHairline
        configuration.itemSeparatorHandler = { [weak self] indexPath, separator in
            var separator = separator
            guard let self, let item = self.dataSource.itemIdentifier(for: indexPath) else { return separator }
            // Lines only between conversations, starting at the text's edge.
            if case .conversation = item {
                separator.topSeparatorVisibility = .hidden
                separator.bottomSeparatorInsets.leading = Spacing.l + 12 + MessagesDesign.listAvatar + Spacing.m
            } else {
                separator.topSeparatorVisibility = .hidden
                separator.bottomSeparatorVisibility = .hidden
            }
            return separator
        }
        configuration.leadingSwipeActionsConfigurationProvider = { [weak self] indexPath in self?.swipeActions(at: indexPath, leading: true) }
        configuration.trailingSwipeActionsConfigurationProvider = { [weak self] indexPath in self?.swipeActions(at: indexPath, leading: false) }
        collectionView = UICollectionView(frame: .zero, collectionViewLayout: UICollectionViewCompositionalLayout.list(using: configuration))
        collectionView.backgroundColor = .clear
        collectionView.delegate = self
        collectionView.keyboardDismissMode = .onDrag
        collectionView.contentInsetAdjustmentBehavior = .never
        collectionView.accessibilityIdentifier = "messages.rows"

        let row = UICollectionView.CellRegistration<ConversationRowCell, UUID> { [weak self] cell, _, id in
            guard let self, let summary = self.summaries[id] else { return }
            cell.show(summary, now: Date(), showsPin: summary.isPinned && self.pinned.isEmpty)
        }
        let search = UICollectionView.CellRegistration<ListSearchCell, Int> { [weak self] cell, _, _ in
            cell.field.delegate = self
            cell.onChange = { [weak self] text in self?.search(text) }
        }
        let line = UICollectionView.CellRegistration<ListLineCell, Item> { [weak self] cell, _, item in
            guard let self else { return }
            switch item {
            case .banner: cell.show(symbol: "wifi.slash", text: self.banner ?? "", isAction: false, identifier: "messages.banner")
            case .requests:
                cell.show(symbol: "person.crop.circle.badge.questionmark", text: MessagesWording.requests(self.requestCount), isAction: true,
                          identifier: "messages.requests")
            case .noMatches: cell.show(symbol: nil, text: MessagesWording.noMatches, isAction: false, identifier: "messages.noMatches")
            default: break
            }
        }
        let pinnedCell = UICollectionView.CellRegistration<PinnedCell, Int> { [weak self] cell, _, _ in
            guard let self else { return }
            cell.show(self.pinned, open: { [weak self] id in self?.host?.listOpen(id) }, menu: { [weak self] id in self?.menu(for: id) })
        }
        dataSource = UICollectionViewDiffableDataSource(collectionView: collectionView) { collectionView, indexPath, item in
            switch item {
            case .conversation(let id): collectionView.dequeueConfiguredReusableCell(using: row, for: indexPath, item: id)
            case .search: collectionView.dequeueConfiguredReusableCell(using: search, for: indexPath, item: 0)
            case .pinned: collectionView.dequeueConfiguredReusableCell(using: pinnedCell, for: indexPath, item: 0)
            case .banner, .requests, .noMatches: collectionView.dequeueConfiguredReusableCell(using: line, for: indexPath, item: item)
            }
        }

        emptyState.onAction = { [weak self] in self?.host?.listAddFriend() }
        for subview in [collectionView!, emptyState, header] {
            subview.translatesAutoresizingMaskIntoConstraints = false
            view.addSubview(subview)
        }
        NSLayoutConstraint.activate([
            header.topAnchor.constraint(equalTo: view.topAnchor),
            header.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            header.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            collectionView.topAnchor.constraint(equalTo: header.bottomAnchor),
            collectionView.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor),
            collectionView.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor),
            collectionView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            emptyState.topAnchor.constraint(equalTo: header.bottomAnchor),
            emptyState.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor),
            emptyState.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor),
            emptyState.bottomAnchor.constraint(equalTo: view.keyboardLayoutGuide.topAnchor),
        ])
        registerForTraitChanges([UITraitPreferredContentSizeCategory.self]) { (controller: ConversationListViewController, _) in
            controller.refresh(animated: false)
        }
        MessagesObservation.track(self) { [weak self] in self?.refresh(animated: self?.hasDrawn ?? false) }
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        collectionView.contentInset.bottom = view.safeAreaInsets.bottom + Spacing.l
        collectionView.verticalScrollIndicatorInsets.bottom = view.safeAreaInsets.bottom
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        if let openInterval {
            Signposts.signposter.endInterval(Signposts.messagesOpen, openInterval)
            self.openInterval = nil
        }
        hasDrawn = true
    }

    // MARK: Rows

    private func refresh(animated: Bool) {
        let all = model.conversations
        let connection = model.connection
        requestCount = model.requestCount
        let waiting = all.filter(\.isWaitingToSend).count
        banner = MessagesWording.connection(connection).map { waiting > 0 ? "\($0) \(MessagesWording.waiting(waiting))" : $0 }
        let old = summaries
        summaries = Dictionary(all.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let searching = !query.isEmpty
        let shown = searching ? all.filter { Self.matches($0, query) } : all
        // The pinned people are large avatars on top; at accessibility sizes, and while searching,
        // they are rows like the rest, in front (`messages-placement.md`, "Large text").
        let large = traitCollection.preferredContentSizeCategory.isAccessibilityCategory
        let grid = !searching && !large
        pinned = grid ? Array(shown.filter(\.isPinned).prefix(FixedChoices.messagesMaxPinned)) : []
        let pinnedIDs = Set(pinned.map(\.id))
        let rows = shown.filter { !pinnedIDs.contains($0.id) }.sorted { first, second in
            first.isPinned != second.isPinned ? first.isPinned : first.date > second.date
        }

        var snapshot = NSDiffableDataSourceSnapshot<Int, Item>()
        snapshot.appendSections([0])
        let isEmpty = all.isEmpty && requestCount == 0
        emptyState.isHidden = !isEmpty
        emptyState.showsAction = host?.listCanAddFriend ?? false
        collectionView.isHidden = isEmpty
        if !isEmpty {
            snapshot.appendItems([.search])
            if banner != nil { snapshot.appendItems([.banner]) }
            if requestCount > 0, !searching { snapshot.appendItems([.requests]) }
            if !pinned.isEmpty { snapshot.appendItems([.pinned]) }
            snapshot.appendItems(rows.map { .conversation($0.id) })
            if searching, rows.isEmpty { snapshot.appendItems([.noMatches]) }
            var changed: [Item] = rows.filter { old[$0.id] != nil && old[$0.id] != $0 }.map { .conversation($0.id) }
            for fixed in [Item.banner, .requests, .pinned] where snapshot.indexOfItem(fixed) != nil
                && dataSource.snapshot().indexOfItem(fixed) != nil { changed.append(fixed) }
            snapshot.reconfigureItems(changed)
        }
        dataSource.apply(snapshot, animatingDifferences: animated && !Motion.prefersCrossfade)
    }

    static func matches(_ summary: ChatSummary, _ query: String) -> Bool {
        summary.title.localizedCaseInsensitiveContains(query) || summary.preview.localizedCaseInsensitiveContains(query)
            || summary.people.contains { $0.handle.localizedCaseInsensitiveContains(query) || $0.name.localizedCaseInsensitiveContains(query) }
    }

    private func search(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        guard trimmed != query else { return }
        query = trimmed
        Signposts.signposter.emitEvent(Signposts.messagesSearch)
        refresh(animated: false)
    }

    func textFieldShouldReturn(_ textField: UITextField) -> Bool {
        textField.resignFirstResponder()
        return true
    }

    func collectionView(_ collectionView: UICollectionView, didSelectItemAt indexPath: IndexPath) {
        collectionView.deselectItem(at: indexPath, animated: true)
        switch dataSource.itemIdentifier(for: indexPath) {
        case .conversation(let id): host?.listOpen(id)
        case .requests: host?.listShowRequests()
        default: break
        }
    }

    func collectionView(_ collectionView: UICollectionView, shouldSelectItemAt indexPath: IndexPath) -> Bool {
        switch dataSource.itemIdentifier(for: indexPath) {
        case .conversation, .requests: true
        default: false
        }
    }

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        header.setSeparated(scrollView.contentOffset.y > 1)
    }

    // MARK: Actions

    private func swipeActions(at indexPath: IndexPath, leading: Bool) -> UISwipeActionsConfiguration? {
        guard case .conversation(let id) = dataSource.itemIdentifier(for: indexPath), let summary = summaries[id] else { return nil }
        var actions: [UIContextualAction] = []
        func action(_ title: String, _ symbol: String, _ color: UIColor, style: UIContextualAction.Style = .normal, _ run: @escaping () -> Void) {
            let action = UIContextualAction(style: style, title: title) { _, _, done in
                run()
                done(true)
            }
            action.image = UIImage(systemName: symbol)
            action.backgroundColor = color
            actions.append(action)
        }
        let capabilities = model.capabilities
        if leading {
            if capabilities.contains(.markUnread) || summary.isUnread {
                action(summary.isUnread ? MessagesWording.markRead : MessagesWording.markUnread,
                       summary.isUnread ? "message" : "message.badge", Palette.accent) { [weak self] in self?.toggleUnread(id) }
            }
            if capabilities.contains(.pin) {
                action(summary.isPinned ? MessagesWording.unpin : MessagesWording.pin, summary.isPinned ? "pin.slash" : "pin",
                       Palette.swipePin) { [weak self] in self?.togglePin(id) }
            }
        } else {
            action(MessagesWording.delete, "trash", .systemRed) { [weak self] in self?.confirmDelete(id) }
            action(summary.isMuted() ? MessagesWording.unmute : MessagesWording.mute, summary.isMuted() ? "bell" : "bell.slash",
                   Palette.swipeMute) { [weak self] in self?.toggleMute(id, from: indexPath) }
        }
        guard !actions.isEmpty else { return nil }
        let configuration = UISwipeActionsConfiguration(actions: actions)
        // Delete asks first: a full swipe must not run it.
        configuration.performsFirstActionWithFullSwipe = leading
        return configuration
    }

    private func toggleUnread(_ id: UUID) {
        guard let summary = summaries[id] else { return }
        Signposts.signposter.emitEvent(Signposts.messagesListAction, "\(summary.isUnread ? "markRead" : "markUnread")")
        if summary.isUnread { model.markRead(id) } else { model.markUnread(id) }
    }

    private func togglePin(_ id: UUID) {
        guard let summary = summaries[id] else { return }
        if !summary.isPinned, model.conversations.filter(\.isPinned).count >= FixedChoices.messagesMaxPinned {
            return Haptic.nothingThere.play(in: view)
        }
        Signposts.signposter.emitEvent(Signposts.messagesListAction, "\(summary.isPinned ? "unpin" : "pin")")
        model.setPinned(!summary.isPinned, for: id)
    }

    private func toggleMute(_ id: UUID, from indexPath: IndexPath?) {
        guard let summary = summaries[id] else { return }
        if summary.isMuted() {
            Signposts.signposter.emitEvent(Signposts.messagesListAction, "unmute")
            return model.setMute(nil, for: id)
        }
        let sheet = UIAlertController(title: nil, message: summary.isGroup ? MessagesWording.mutedGroupNote : nil, preferredStyle: .actionSheet)
        for mute in ChatMute.allCases {
            sheet.addAction(UIAlertAction(title: MessagesWording.mute(mute), style: .default) { [weak self] _ in
                Signposts.signposter.emitEvent(Signposts.messagesListAction, "mute")
                self?.model.setMute(mute, for: id)
            })
        }
        sheet.addAction(UIAlertAction(title: MessagesWording.cancel, style: .cancel))
        sheet.popoverPresentationController?.sourceView = indexPath.flatMap { collectionView.cellForItem(at: $0) } ?? header
        present(sheet, animated: true)
    }

    private func confirmDelete(_ id: UUID) {
        guard let summary = summaries[id] else { return }
        let alert = UIAlertController(title: nil, message: MessagesWording.deleteConfirm(summary.title), preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: MessagesWording.delete, style: .destructive) { [weak self] _ in
            Signposts.signposter.emitEvent(Signposts.messagesListAction, "delete")
            self?.model.delete(id)
            Haptic.close.play(in: self?.view)
        })
        alert.addAction(UIAlertAction(title: MessagesWording.cancel, style: .cancel))
        present(alert, animated: true)
    }

    /// The same actions as the swipes, for a long press and for VoiceOver.
    private func menu(for id: UUID) -> UIMenu? {
        guard let summary = summaries[id] else { return nil }
        let capabilities = model.capabilities
        var top: [UIMenuElement] = []
        if capabilities.contains(.pin) {
            top.append(UIAction(title: summary.isPinned ? MessagesWording.unpin : MessagesWording.pin,
                                image: UIImage(systemName: summary.isPinned ? "pin.slash" : "pin")) { [weak self] _ in self?.togglePin(id) })
        }
        if capabilities.contains(.markUnread) || summary.isUnread {
            top.append(UIAction(title: summary.isUnread ? MessagesWording.markRead : MessagesWording.markUnread,
                                image: UIImage(systemName: summary.isUnread ? "message" : "message.badge")) { [weak self] _ in self?.toggleUnread(id) })
        }
        if summary.isMuted() {
            top.append(UIAction(title: MessagesWording.unmute, image: UIImage(systemName: "bell")) { [weak self] _ in self?.toggleMute(id, from: nil) })
        } else {
            top.append(UIMenu(title: MessagesWording.mute, subtitle: summary.isGroup ? MessagesWording.mutedGroupNote : nil,
                              image: UIImage(systemName: "bell.slash"), children: ChatMute.allCases.map { mute in
                UIAction(title: MessagesWording.mute(mute)) { [weak self] _ in
                    Signposts.signposter.emitEvent(Signposts.messagesListAction, "mute")
                    self?.model.setMute(mute, for: id)
                }
            }))
        }
        let delete = UIAction(title: MessagesWording.delete, image: UIImage(systemName: "trash"), attributes: .destructive) { [weak self] _ in
            self?.confirmDelete(id)
        }
        let more = host?.listMenuItems(for: id) ?? []
        return UIMenu(children: [
            UIMenu(options: .displayInline, children: top), UIMenu(options: .displayInline, children: more), delete,
        ])
    }

    func collectionView(
        _ collectionView: UICollectionView, contextMenuConfigurationForItemsAt indexPaths: [IndexPath], point: CGPoint
    ) -> UIContextMenuConfiguration? {
        guard let indexPath = indexPaths.first, case .conversation(let id) = dataSource.itemIdentifier(for: indexPath) else { return nil }
        return UIContextMenuConfiguration(identifier: id as NSUUID, previewProvider: nil) { [weak self] _ in self?.menu(for: id) }
    }
}

// MARK: - Cells

/// A conversation's row: the unread dot, the avatar, the name and the time, two lines of the
/// last message, and what stands out about it (muted, waiting, not sent).
final class ConversationRowCell: UICollectionViewListCell {
    private let dot = UIView()
    private let avatar = ChatAvatarView()
    private let title = UILabel()
    private let time = UILabel()
    private let preview = UILabel()
    private let state = UIImageView()
    private let count = UILabel()
    private let top = UIStackView()

    override init(frame: CGRect) {
        super.init(frame: frame)
        dot.backgroundColor = MessagesDesign.unreadDot
        dot.layer.cornerRadius = 5
        title.adjustsFontForContentSizeCategory = true
        title.textColor = Palette.ink
        time.font = .preferredFont(forTextStyle: .footnote)
        time.adjustsFontForContentSizeCategory = true
        time.textColor = Palette.inkSecondary
        time.setContentHuggingPriority(.required, for: .horizontal)
        time.setContentCompressionResistancePriority(.required, for: .horizontal)
        preview.adjustsFontForContentSizeCategory = true
        preview.numberOfLines = 2
        state.contentMode = .center
        state.preferredSymbolConfiguration = UIImage.SymbolConfiguration(textStyle: .footnote)
        state.setContentHuggingPriority(.required, for: .horizontal)
        state.setContentCompressionResistancePriority(.required, for: .horizontal)
        count.font = .monospacedDigitSystemFont(ofSize: 12, weight: .semibold)
        count.textColor = .white
        count.backgroundColor = MessagesDesign.unreadDot
        count.textAlignment = .center
        count.clipsToBounds = true
        count.layer.cornerRadius = 9
        count.setContentHuggingPriority(.required, for: .horizontal)
        count.setContentCompressionResistancePriority(.required, for: .horizontal)

        let meta = UIStackView(arrangedSubviews: [state, time])
        meta.spacing = Spacing.xs + Spacing.xxs
        meta.alignment = .firstBaseline
        top.addArrangedSubview(title)
        top.addArrangedSubview(meta)
        top.spacing = Spacing.xs + Spacing.xxs
        top.alignment = .firstBaseline
        let bottom = UIStackView(arrangedSubviews: [preview, count])
        bottom.spacing = Spacing.s
        bottom.alignment = .top
        let text = UIStackView(arrangedSubviews: [top, bottom])
        text.axis = .vertical
        text.spacing = 2
        for view in [dot, avatar, text] {
            view.translatesAutoresizingMaskIntoConstraints = false
            contentView.addSubview(view)
        }
        let minHeight = contentView.heightAnchor.constraint(greaterThanOrEqualToConstant: 76)
        minHeight.priority = .init(999)
        NSLayoutConstraint.activate([
            dot.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: 7),
            dot.centerYAnchor.constraint(equalTo: avatar.centerYAnchor),
            dot.widthAnchor.constraint(equalToConstant: 10),
            dot.heightAnchor.constraint(equalToConstant: 10),
            avatar.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: Spacing.l + 8),
            avatar.centerYAnchor.constraint(equalTo: contentView.centerYAnchor),
            avatar.widthAnchor.constraint(equalToConstant: MessagesDesign.listAvatar),
            avatar.heightAnchor.constraint(equalToConstant: MessagesDesign.listAvatar),
            text.leadingAnchor.constraint(equalTo: avatar.trailingAnchor, constant: Spacing.m),
            text.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -Spacing.l),
            text.topAnchor.constraint(greaterThanOrEqualTo: contentView.topAnchor, constant: Spacing.m),
            text.centerYAnchor.constraint(equalTo: contentView.centerYAnchor),
            count.heightAnchor.constraint(equalToConstant: 18),
            count.widthAnchor.constraint(greaterThanOrEqualToConstant: 18),
            minHeight,
        ])
        var background = UIBackgroundConfiguration.clear()
        background.backgroundColor = .clear
        backgroundConfiguration = background
        Pointer.highlight(self, .rounded(Radius.large))
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func updateConfiguration(using state: UICellConfigurationState) {
        var background = UIBackgroundConfiguration.clear()
        background.backgroundColor = state.isHighlighted || state.isSelected ? Palette.pressed : .clear
        backgroundConfiguration = background
    }

    func show(_ summary: ChatSummary, now: Date, showsPin: Bool) {
        let unread = summary.isUnread
        // At the accessibility sizes the name has its own line: beside the time it was cut to a word.
        let large = traitCollection.preferredContentSizeCategory.isAccessibilityCategory
        top.axis = large ? .vertical : .horizontal
        top.alignment = large ? .leading : .firstBaseline
        top.spacing = large ? 0 : Spacing.xs + Spacing.xxs
        title.numberOfLines = large ? 2 : 1
        dot.isHidden = !unread
        avatar.show(summary)
        title.font = MessagesDesign.font(.body, weight: .semibold)
        title.text = summary.title
        time.text = MessagesDates.row(summary.date, now: now)
        preview.font = unread ? MessagesDesign.font(.subheadline, weight: .medium) : .preferredFont(forTextStyle: .subheadline)
        preview.textColor = unread ? Palette.ink : Palette.inkSecondary
        if let draft = summary.draft, !unread {
            let text = NSMutableAttributedString(
                string: "\(MessagesWording.draft): ", attributes: [.foregroundColor: Palette.accentOnPaper]
            )
            text.append(NSAttributedString(string: draft))
            preview.attributedText = text
        } else {
            preview.attributedText = nil
            preview.text = summary.hasFailed ? MessagesWording.notSent : (summary.isWaitingToSend ? MessagesWording.waitingToSend : summary.preview)
            if summary.hasFailed { preview.textColor = MessagesDesign.failed }
        }
        let muted = summary.isMuted(at: now)
        var symbol: String?
        var tint = Palette.inkSecondary
        if summary.hasFailed {
            symbol = "exclamationmark.circle.fill"
            tint = MessagesDesign.failed
        } else if summary.isWaitingToSend {
            symbol = "clock"
        } else if muted {
            symbol = "bell.slash.fill"
        } else if showsPin {
            symbol = "pin.fill"
        }
        state.image = symbol.flatMap { UIImage(systemName: $0) }
        state.tintColor = tint
        state.isHidden = symbol == nil
        // The dot says unread; the count shows from two on.
        count.isHidden = summary.unreadCount < 2
        count.text = summary.unreadCount > 99 ? "99+" : " \(summary.unreadCount) "
        isAccessibilityElement = true
        accessibilityLabel = [
            summary.title, unread ? MessagesWording.unread : nil, preview.attributedText?.string ?? preview.text, time.text,
            muted ? MessagesWording.muted : nil,
        ].compactMap { $0 }.joined(separator: ", ")
        accessibilityTraits = .button
        accessibilityIdentifier = "messages.row"
    }
}

/// The list's first row: the search field. It scrolls away with the rows.
final class ListSearchCell: UICollectionViewListCell {
    /// The sheets' search row (`SheetSearchRow`) in UIKit: a flat capsule a step darker than the
    /// paper, the magnifying glass in the secondary ink. Not the system's search field, whose
    /// lifted glass no other Plain sheet shows.
    let field = UITextField()
    var onChange: (String) -> Void = { _ in }

    override init(frame: CGRect) {
        super.init(frame: frame)
        field.attributedPlaceholder = NSAttributedString(
            string: MessagesWording.search, attributes: [.foregroundColor: Palette.placeholderInk])
        field.font = .preferredFont(forTextStyle: .body)
        field.adjustsFontForContentSizeCategory = true
        field.textColor = Palette.ink
        field.borderStyle = .none
        field.backgroundColor = Palette.iconLetterFill
        field.clipsToBounds = true
        field.clearButtonMode = .whileEditing
        let glass = UIImageView(image: UIImage(systemName: "magnifyingglass"))
        glass.tintColor = Palette.inkSecondary
        glass.preferredSymbolConfiguration = UIImage.SymbolConfiguration(textStyle: .body)
        glass.contentMode = .center
        let lead = UIView()
        glass.translatesAutoresizingMaskIntoConstraints = false
        lead.addSubview(glass)
        NSLayoutConstraint.activate([
            glass.leadingAnchor.constraint(equalTo: lead.leadingAnchor, constant: 10),
            glass.trailingAnchor.constraint(equalTo: lead.trailingAnchor, constant: -6),
            glass.centerYAnchor.constraint(equalTo: lead.centerYAnchor),
            glass.topAnchor.constraint(greaterThanOrEqualTo: lead.topAnchor),
        ])
        field.leftView = lead
        field.leftViewMode = .always
        field.accessibilityTraits.insert(.searchField)
        field.tintColor = Palette.accentOnPaper
        field.returnKeyType = .search
        field.autocorrectionType = .no
        field.accessibilityIdentifier = "messages.search"
        field.addAction(UIAction { [weak self] _ in self?.onChange(self?.field.text ?? "") }, for: .editingChanged)
        field.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(field)
        let height = field.heightAnchor.constraint(greaterThanOrEqualToConstant: 36)
        NSLayoutConstraint.activate([
            field.topAnchor.constraint(equalTo: contentView.topAnchor, constant: Spacing.s),
            field.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -Spacing.s),
            field.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: Spacing.l),
            field.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -Spacing.l),
            height,
        ])
        backgroundConfiguration = .clear()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func layoutSubviews() {
        super.layoutSubviews()
        // A capsule at every text size.
        field.layer.cornerRadius = field.bounds.height / 2
    }
}

/// One quiet line in the list: why nothing sends, how many requests wait, no matches.
final class ListLineCell: UICollectionViewListCell {
    private let symbol = UIImageView()
    private let label = UILabel()
    private let chevron = UIImageView(image: UIImage(systemName: "chevron.forward"))

    override init(frame: CGRect) {
        super.init(frame: frame)
        symbol.contentMode = .center
        symbol.preferredSymbolConfiguration = UIImage.SymbolConfiguration(textStyle: .subheadline)
        symbol.setContentHuggingPriority(.required, for: .horizontal)
        label.font = .preferredFont(forTextStyle: .subheadline)
        label.adjustsFontForContentSizeCategory = true
        label.numberOfLines = 0
        chevron.tintColor = Palette.inkSecondary
        chevron.preferredSymbolConfiguration = UIImage.SymbolConfiguration(textStyle: .footnote, scale: .small)
        chevron.setContentHuggingPriority(.required, for: .horizontal)
        let row = UIStackView(arrangedSubviews: [symbol, label, chevron])
        row.spacing = Spacing.s
        row.alignment = .center
        row.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(row)
        NSLayoutConstraint.activate([
            row.topAnchor.constraint(equalTo: contentView.topAnchor, constant: Spacing.s),
            row.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -Spacing.s),
            row.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: Spacing.l + 4),
            row.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -Spacing.l),
            row.heightAnchor.constraint(greaterThanOrEqualToConstant: 28),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func updateConfiguration(using state: UICellConfigurationState) {
        var background = UIBackgroundConfiguration.clear()
        background.backgroundColor = state.isHighlighted ? Palette.pressed : .clear
        backgroundConfiguration = background
    }

    func show(symbol name: String?, text: String, isAction: Bool, identifier: String) {
        symbol.image = name.flatMap { UIImage(systemName: $0) }
        symbol.isHidden = name == nil
        symbol.tintColor = isAction ? Palette.accentOnPaper : Palette.inkSecondary
        label.text = text
        label.textColor = isAction ? Palette.ink : Palette.inkSecondary
        label.textAlignment = name == nil ? .center : .natural
        chevron.isHidden = !isAction
        accessibilityIdentifier = identifier
        isAccessibilityElement = true
        accessibilityLabel = text
        accessibilityTraits = isAction ? .button : .staticText
    }
}

/// The pinned conversations: large avatars with the name under each, three to a row, as the
/// people one talks to most (`messages.md` §4, "Screens").
final class PinnedCell: UICollectionViewListCell {
    private let stack = UIStackView()

    override init(frame: CGRect) {
        super.init(frame: frame)
        stack.axis = .vertical
        stack.spacing = Spacing.m
        stack.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: contentView.topAnchor, constant: Spacing.m),
            stack.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -Spacing.m),
            stack.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: Spacing.l),
            stack.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -Spacing.l),
        ])
        backgroundConfiguration = .clear()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func show(_ pinned: [ChatSummary], open: @escaping (UUID) -> Void, menu: @escaping (UUID) -> UIMenu?) {
        for view in stack.arrangedSubviews { view.removeFromSuperview() }
        let perRow = 3
        var index = 0
        while index < pinned.count {
            let row = UIStackView()
            row.distribution = .fillEqually
            row.alignment = .top
            let slice = pinned[index..<min(index + perRow, pinned.count)]
            for summary in slice {
                let tile = PinnedTile()
                tile.show(summary)
                tile.addAction(UIAction { _ in open(summary.id) }, for: .touchUpInside)
                tile.menuProvider = { menu(summary.id) }
                row.addArrangedSubview(tile)
            }
            // Every tile keeps a third of the width; a short row (one or two pinned, or the
            // last row) sits centered, so two avatars stay a pair, not the screen's two ends.
            let holder = UIView()
            row.translatesAutoresizingMaskIntoConstraints = false
            holder.addSubview(row)
            NSLayoutConstraint.activate([
                row.topAnchor.constraint(equalTo: holder.topAnchor),
                row.bottomAnchor.constraint(equalTo: holder.bottomAnchor),
                row.centerXAnchor.constraint(equalTo: holder.centerXAnchor),
                row.widthAnchor.constraint(equalTo: holder.widthAnchor, multiplier: CGFloat(slice.count) / CGFloat(perRow)),
            ])
            stack.addArrangedSubview(holder)
            index += perRow
        }
    }
}

final class PinnedTile: UIControl {
    private let avatar = ChatAvatarView()
    private let name = UILabel()
    private let dot = UIView()
    var menuProvider: () -> UIMenu? = { nil }

    override init(frame: CGRect) {
        super.init(frame: frame)
        name.font = .preferredFont(forTextStyle: .caption1)
        name.adjustsFontForContentSizeCategory = true
        name.textColor = Palette.ink
        name.textAlignment = .center
        dot.backgroundColor = MessagesDesign.unreadDot
        dot.layer.cornerRadius = 6
        dot.layer.borderWidth = 2
        for view in [avatar, name, dot] {
            view.translatesAutoresizingMaskIntoConstraints = false
            view.isUserInteractionEnabled = false
            addSubview(view)
        }
        NSLayoutConstraint.activate([
            avatar.topAnchor.constraint(equalTo: topAnchor),
            avatar.centerXAnchor.constraint(equalTo: centerXAnchor),
            avatar.widthAnchor.constraint(equalToConstant: MessagesDesign.pinnedAvatar),
            avatar.heightAnchor.constraint(equalToConstant: MessagesDesign.pinnedAvatar),
            name.topAnchor.constraint(equalTo: avatar.bottomAnchor, constant: Spacing.xs + Spacing.xxs),
            name.leadingAnchor.constraint(equalTo: leadingAnchor, constant: Spacing.xs),
            name.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -Spacing.xs),
            name.bottomAnchor.constraint(equalTo: bottomAnchor),
            dot.widthAnchor.constraint(equalToConstant: 12),
            dot.heightAnchor.constraint(equalToConstant: 12),
            dot.trailingAnchor.constraint(equalTo: avatar.trailingAnchor, constant: -2),
            dot.topAnchor.constraint(equalTo: avatar.topAnchor, constant: 2),
        ])
        isContextMenuInteractionEnabled = true
        isAccessibilityElement = true
        accessibilityTraits = .button
        accessibilityIdentifier = "messages.pinned"
        showsLargeContentViewer = true
        registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (tile: PinnedTile, _) in tile.ringDot() }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    private func ringDot() {
        dot.layer.borderColor = Palette.background.resolvedColor(with: traitCollection).cgColor
    }

    func show(_ summary: ChatSummary) {
        avatar.show(summary)
        // The first name is enough under an avatar.
        name.text = summary.isGroup ? summary.title : (summary.title.split(separator: " ").first.map(String.init) ?? summary.title)
        name.font = summary.isUnread ? MessagesDesign.font(.caption1, weight: .semibold) : .preferredFont(forTextStyle: .caption1)
        dot.isHidden = !summary.isUnread
        ringDot()
        accessibilityLabel = [summary.title, summary.isUnread ? MessagesWording.unread : nil, summary.preview]
            .compactMap { $0 }.joined(separator: ", ")
        largeContentTitle = summary.title
    }

    override var isHighlighted: Bool {
        didSet { alpha = isHighlighted ? 0.55 : 1 }
    }

    override func contextMenuInteraction(_ interaction: UIContextMenuInteraction, configurationForMenuAtLocation location: CGPoint)
        -> UIContextMenuConfiguration? {
        UIContextMenuConfiguration(identifier: nil, previewProvider: nil) { [weak self] _ in self?.menuProvider() }
    }
}

/// The empty list: the symbol, one sentence, one button (`docs/state-rules.md`, empty states).
final class ListEmptyView: UIView {
    var onAction: () -> Void = {}
    private let button = UIButton(type: .system)

    var showsAction = false {
        didSet { button.isHidden = !showsAction }
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        let symbol = UIImageView(image: UIImage(systemName: "bubble.left.and.bubble.right"))
        symbol.preferredSymbolConfiguration = UIImage.SymbolConfiguration(textStyle: .title1)
        symbol.tintColor = Palette.inkSecondary
        symbol.isAccessibilityElement = false
        let label = UILabel()
        label.text = MessagesWording.emptyList
        label.font = .preferredFont(forTextStyle: .body)
        label.adjustsFontForContentSizeCategory = true
        label.textColor = Palette.inkSecondary
        label.textAlignment = .center
        label.numberOfLines = 0
        label.accessibilityIdentifier = "messages.empty"
        // The Passport's main button (`passportMainButton`): the accent a step deeper for a
        // white label at 4.5:1, headline type, a capsule.
        var configuration = UIButton.Configuration.filled()
        configuration.title = MessagesWording.addFriend
        configuration.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { attributes in
            var attributes = attributes
            attributes.font = UIFont.preferredFont(forTextStyle: .headline)
            return attributes
        }
        configuration.baseBackgroundColor = Palette.accentFill
        configuration.baseForegroundColor = .white
        configuration.cornerStyle = .capsule
        configuration.contentInsets = NSDirectionalEdgeInsets(top: 14, leading: 28, bottom: 14, trailing: 28)
        button.configuration = configuration
        button.accessibilityIdentifier = "messages.addFriend"
        button.addAction(UIAction { [weak self] _ in self?.onAction() }, for: .primaryActionTriggered)
        let stack = UIStackView(arrangedSubviews: [symbol, label, button])
        stack.axis = .vertical
        stack.alignment = .center
        stack.spacing = Spacing.m
        stack.setCustomSpacing(Spacing.xl, after: label)
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.centerYAnchor.constraint(equalTo: centerYAnchor, constant: -Spacing.xl),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: Spacing.xl * 2),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -Spacing.xl * 2),
            stack.topAnchor.constraint(greaterThanOrEqualTo: topAnchor, constant: Spacing.l),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }
}
#endif
