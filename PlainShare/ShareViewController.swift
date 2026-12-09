import BrowserCore
import DesignSystem
import ImageIO
import Messages
import MessagesCore
import PerfSignposts
import PlainShared
import SwiftUI
import os
import UIKit
import UniformTypeIdentifiers

/// "Plain" in every app's share sheet: send a link into a Plain chat
/// (docs/research/messages-placement.md §4). A paper sheet with a pinned header (Cancel), the
/// link, a search field, and the conversations as a grid of faces with their names under them,
/// as Send in Plain shows them (owner, 2026-12-07). Once someone is picked, a note and Send rise
/// from the bottom, above the keyboard.
///
/// Send sends, from here (owner, 2026-12-07; docs/decisions.md, "Share sheet: Send sends"): the
/// button shows the wait, then a check, and the sheet goes back to the app it came from. Plain
/// never opens. What could not go says why in one line, with Try Again and Send Later from
/// Plain (the app's outbox). It holds no database and no web view.
///
/// A link can also be kept, signed in or not: Read Later and Add to Favorites under the link
/// (docs/decisions.md, "Share sheet: Read Later and Add to Favorites"). Each leaves a record in
/// the App Group (`ShareSaveInbox`) that Plain puts in its reading list or favorites.
final class ShareViewController: UIViewController, UICollectionViewDataSource, UICollectionViewDelegate, UISearchBarDelegate, UITextFieldDelegate {
    private enum Phase: Equatable { case loading, signedOut, ended(MessagesSessionFile.Ended), ready, done }

    /// The App Group and the shared Keychain; nil when the extension is not signed with them, which
    /// shows as signed out. A test sets it, with `input`, before the view loads.
    /// Nil too in a test build that sits on real data (`TestBuildGuard`): no session, no Keychain.
    var source: (any ShareSource)? = TestBuildGuard.currentExtensionIsInert ? nil : MessagesSharedEnvironment.current().map {
        ShareSession(environment: $0, secrets: KeychainSecretStore.make(configuration: $0.keychain, process: .appExtension))
    }
    /// Where Read Later and Add to Favorites go: the App Group's inbox, which needs no sign-in.
    /// Nil when the extension is not signed with the group: the two are not offered.
    var saves: (any ShareSaving)? = TestBuildGuard.currentExtensionIsInert ? nil : ShareSaveInbox.shared
    /// What was shared; nil reads the host app's items.
    var input: HandoffRecord.Content?
    /// Closes the sheet: `true` after a send or a save, `false` on Cancel.
    lazy var close: (Bool) -> Void = { [weak self] done in
        if done {
            self?.extensionContext?.completeRequest(returningItems: nil)
        } else {
            self?.extensionContext?.cancelRequest(withError: CocoaError(.userCancelled))
        }
    }
    private var phase = Phase.loading
    private var content = HandoffRecord.Content(url: nil, text: nil)
    private var targets: [ShareTarget] = []
    private var shown: [ShareTarget] = []
    private(set) var picks = SharePicks<ID16>()
    /// The picks, in pick order, as targets (a pick a search hides still counts).
    private var picked: [ShareTarget] { picks.picked(in: targets) }
    /// Decoded avatars by file name, held up to `ShareChoices.avatarCacheBytes`: the extension's
    /// memory is capped (messages-placement.md §4), and a face scrolled away is decoded again.
    private let avatars = NSCache<NSString, UIImage>()
    private var loadingAvatars: Set<String> = []
    private var openInterval: OSSignpostIntervalState?

    private let header = UIView()
    let cancelButton = UIButton(configuration: .plain())
    let sendButton = UIButton(configuration: .borderedProminent())
    /// "Send Later from Plain", under Try Again, while something was not sent.
    let laterButton = UIButton(configuration: .plain())
    /// Something was not sent and its record is kept: the sheet offers Try Again (when another
    /// try can work) and Send Later from Plain, and Cancel drops it. The picks and the note are
    /// fixed meanwhile: they are what the kept records hold.
    private(set) var notSent: (retry: Bool, later: Bool)?
    private let titleLabel = UILabel()
    private let preview = LinkPreviewView()
    let note = UITextField()
    let search = UISearchBar()
    /// The grid: section 0 holds the link and the search field, section 1 the conversations.
    private(set) lazy var grid = UICollectionView(frame: .zero, collectionViewLayout: makeLayout())
    /// "No one matches …" under the search field, while a search finds nobody.
    let noMatch = UILabel()
    /// The note and Send, risen from the bottom once someone is picked.
    let composer = UIView()
    private let noteRow = UIView()
    let status = StatusView()
    /// What the last Send could not do, above the link, while the sheet stays open for the rest.
    let notice = NoticeView()
    /// Under the note when it was cut to fit beside the link or the shared text (review M7).
    let noteLine = UILabel()
    /// Read Later and Add to Favorites, under the link, whenever a web link was shared.
    let savesRow = UIStackView()
    let readLaterButton = UIButton(configuration: .filled())
    let favoriteButton = UIButton(configuration: .filled())
    /// Why there is no one to send to (signed out, the session ended, nobody listed yet), under
    /// the two, while they are the sheet's choices.
    let hint = UILabel()
    private let searchHolder = UIView()

    override func viewDidLoad() {
        super.viewDidLoad()
        // A test build on real data (`TestBuildGuard`): the sheet says so and does nothing. It
        // reads no shared item, no App Group file and no Keychain, and sends and saves nothing.
        if TestBuildGuard.currentExtensionIsInert { return showTestBuild() }
        openInterval = Signposts.signposter.beginInterval(Signposts.messagesShareOpen)
        Paper.apply(to: view)
        view.tintColor = Palette.accent
        avatars.totalCostLimit = ShareChoices.avatarCacheBytes
        buildHeader()
        buildBody()
        buildComposer()
        render()
        registerForTraitChanges([UITraitPreferredContentSizeCategory.self]) { (self: Self, _) in
            self.grid.collectionViewLayout.invalidateLayout()
            self.render()
        }
        loading = Task { await load() }
    }

    /// The first load, for a test to wait on.
    private(set) var loading: Task<Void, Never>?

    /// All a test build's share sheet shows: what it is, and Close.
    private func showTestBuild() {
        view.backgroundColor = .systemBackground
        let label = UILabel()
        label.text = TestBuildGuard.stoppedTitle + ". Sharing is off."
        label.textAlignment = .center
        label.numberOfLines = 0
        var configuration = UIButton.Configuration.bordered()
        configuration.title = "Close"
        let button = UIButton(configuration: configuration, primaryAction: UIAction { [weak self] _ in
            self?.extensionContext?.cancelRequest(withError: CocoaError(.userCancelled))
        })
        let stack = UIStackView(arrangedSubviews: [label, button])
        stack.axis = .vertical
        stack.alignment = .center
        stack.spacing = 16
        stack.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.centerYAnchor.constraint(equalTo: view.centerYAnchor),
            stack.leadingAnchor.constraint(equalTo: view.layoutMarginsGuide.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: view.layoutMarginsGuide.trailingAnchor),
        ])
    }

    // MARK: Layout

    private func buildHeader() {
        header.translatesAutoresizingMaskIntoConstraints = false
        // As a navigation bar does: the header's text stops growing where two buttons still fit
        // a phone's width, so Cancel and Send are whole at every text size.
        header.maximumContentSizeCategory = .extraExtraExtraLarge
        view.addSubview(header)

        cancelButton.configuration?.title = "Cancel"
        cancelButton.configuration?.titleLineBreakMode = .byTruncatingTail
        cancelButton.setContentCompressionResistancePriority(.required, for: .horizontal)
        cancelButton.addAction(UIAction { [weak self] _ in self?.cancel() }, for: .primaryActionTriggered)
        // The app's own name ("Plain", "Plain Dev"): which app's list this is.
        titleLabel.text = Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String ?? "Plain"
        titleLabel.font = .preferredFont(forTextStyle: .headline)
        titleLabel.adjustsFontForContentSizeCategory = true
        titleLabel.textColor = Palette.textPrimary
        titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        for v in [cancelButton, titleLabel] as [UIView] {
            v.translatesAutoresizingMaskIntoConstraints = false
            header.addSubview(v)
        }
        let line = UIView()
        line.backgroundColor = Palette.paperHairline
        line.translatesAutoresizingMaskIntoConstraints = false
        header.addSubview(line)
        let guide = view.layoutMarginsGuide
        NSLayoutConstraint.activate([
            header.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
            header.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            header.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            header.heightAnchor.constraint(greaterThanOrEqualToConstant: Metrics.rowHeight),
            header.heightAnchor.constraint(equalToConstant: Metrics.rowHeight).withPriority(.defaultLow),
            cancelButton.bottomAnchor.constraint(lessThanOrEqualTo: header.bottomAnchor, constant: -Spacing.xs),
            cancelButton.leadingAnchor.constraint(equalTo: guide.leadingAnchor, constant: -Spacing.m),
            cancelButton.centerYAnchor.constraint(equalTo: header.centerYAnchor),
            cancelButton.topAnchor.constraint(greaterThanOrEqualTo: header.topAnchor, constant: Spacing.xs),
            titleLabel.centerXAnchor.constraint(equalTo: header.centerXAnchor).withPriority(.defaultLow),
            titleLabel.centerYAnchor.constraint(equalTo: header.centerYAnchor),
            titleLabel.leadingAnchor.constraint(greaterThanOrEqualTo: cancelButton.trailingAnchor, constant: Spacing.s),
            titleLabel.trailingAnchor.constraint(lessThanOrEqualTo: guide.trailingAnchor),
            line.leadingAnchor.constraint(equalTo: header.leadingAnchor),
            line.trailingAnchor.constraint(equalTo: header.trailingAnchor),
            line.bottomAnchor.constraint(equalTo: header.bottomAnchor),
            line.heightAnchor.constraint(equalToConstant: ShareChoices.hairline),
        ])
    }

    private func buildBody() {
        search.searchBarStyle = .minimal
        search.placeholder = "Search"
        search.delegate = self
        search.autocapitalizationType = .none
        search.autocorrectionType = .no
        search.accessibilityIdentifier = "share.search"
        noMatch.font = .preferredFont(forTextStyle: .body)
        noMatch.adjustsFontForContentSizeCategory = true
        noMatch.textColor = Palette.textSecondary
        noMatch.textAlignment = .center
        noMatch.numberOfLines = 0
        noMatch.isHidden = true

        // The link and the search field scroll with the faces, so at large text and with the
        // keyboard up Cancel and Send stay reachable.
        // The search bar draws its field 8 pt inside its own edges: a holder pulls it out, so the
        // field lines up with the card above it and the faces under it.
        search.translatesAutoresizingMaskIntoConstraints = false
        searchHolder.addSubview(search)
        NSLayoutConstraint.activate([
            search.topAnchor.constraint(equalTo: searchHolder.topAnchor),
            search.bottomAnchor.constraint(equalTo: searchHolder.bottomAnchor),
            search.leadingAnchor.constraint(equalTo: searchHolder.leadingAnchor, constant: -Spacing.s),
            search.trailingAnchor.constraint(equalTo: searchHolder.trailingAnchor, constant: Spacing.s),
        ])
        notice.isHidden = true
        buildSaves()
        hint.font = .preferredFont(forTextStyle: .subheadline)
        hint.adjustsFontForContentSizeCategory = true
        hint.textColor = Palette.textSecondary
        hint.numberOfLines = 0
        hint.isHidden = true
        hint.accessibilityIdentifier = "share.hint"
        top.addArrangedSubview(notice)
        top.addArrangedSubview(preview)
        top.addArrangedSubview(savesRow)
        top.addArrangedSubview(hint)
        top.addArrangedSubview(searchHolder)
        top.addArrangedSubview(noMatch)
        top.axis = .vertical
        top.spacing = Spacing.s
        top.setCustomSpacing(Spacing.l, after: savesRow)
        top.setCustomSpacing(Spacing.l, after: noMatch)
        top.isLayoutMarginsRelativeArrangement = true
        top.directionalLayoutMargins = .init(top: Spacing.m, leading: Spacing.l, bottom: 0, trailing: Spacing.l)
        top.translatesAutoresizingMaskIntoConstraints = false

        grid.dataSource = self
        grid.delegate = self
        grid.backgroundColor = .clear
        grid.allowsMultipleSelection = false
        grid.keyboardDismissMode = .interactive
        grid.alwaysBounceVertical = true
        grid.accessibilityIdentifier = "share.grid"
        grid.register(TopCell.self, forCellWithReuseIdentifier: "top")
        grid.register(TargetCell.self, forCellWithReuseIdentifier: "target")
        grid.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(grid)

        status.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(status)
        NSLayoutConstraint.activate([
            grid.topAnchor.constraint(equalTo: header.bottomAnchor),
            grid.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            grid.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            grid.bottomAnchor.constraint(equalTo: view.keyboardLayoutGuide.topAnchor),
            status.topAnchor.constraint(equalTo: header.bottomAnchor),
            status.leadingAnchor.constraint(equalTo: view.readableContentGuide.leadingAnchor),
            status.trailingAnchor.constraint(equalTo: view.readableContentGuide.trailingAnchor),
            status.bottomAnchor.constraint(equalTo: view.keyboardLayoutGuide.topAnchor),
        ])
    }

    /// Two tiles side by side, each its symbol over its name (stacked rows at the accessibility
    /// sizes): the page actions people know from Safari's share sheet, in Plain's own words (the
    /// page sheet's "Read Later", the keyboard's "Add to Favorites").
    private func buildSaves() {
        for (button, place) in [(readLaterButton, ShareSave.Place.readingList), (favoriteButton, .favorites)] {
            var tile = UIButton.Configuration.filled()
            tile.baseBackgroundColor = Palette.paperCard
            tile.baseForegroundColor = Palette.textPrimary
            tile.background.cornerRadius = Radius.large
            tile.cornerStyle = .fixed
            tile.title = Self.saveTitle(place)
            tile.image = UIImage(systemName: place == .readingList ? "eyeglasses" : "star")
            tile.preferredSymbolConfigurationForImage = UIImage.SymbolConfiguration(textStyle: .title3)
            tile.imagePadding = Spacing.xs
            tile.titleLineBreakMode = .byWordWrapping
            tile.titleAlignment = .center
            tile.contentInsets = .init(top: Spacing.m, leading: Spacing.s, bottom: Spacing.m, trailing: Spacing.s)
            tile.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { attributes in
                var attributes = attributes
                attributes.font = UIFont.preferredFont(forTextStyle: .subheadline)
                return attributes
            }
            button.configuration = tile
            // Off (someone picked): the symbol greys with the name, so the tile never looks half on.
            button.configurationUpdateHandler = { button in
                let enabled = button.isEnabled
                button.configuration?.imageColorTransformer = UIConfigurationColorTransformer { _ in
                    enabled ? Palette.accentOnPaper : Palette.textSecondary
                }
            }
            button.accessibilityIdentifier = place == .readingList ? "share.readLater" : "share.favorite"
            button.addAction(UIAction { [weak self] _ in self?.save(to: place) }, for: .primaryActionTriggered)
            savesRow.addArrangedSubview(button)
        }
        savesRow.spacing = Spacing.s
        savesRow.distribution = .fillEqually
        savesRow.isHidden = true
    }

    /// Side by side with the symbol above the name; one under the other, symbol leading, where
    /// two would not fit the width.
    private func layoutSaves() {
        let stacked = traitCollection.preferredContentSizeCategory.isAccessibilityCategory
        savesRow.axis = stacked ? .vertical : .horizontal
        for button in [readLaterButton, favoriteButton] where button.configuration?.imagePlacement != (stacked ? .leading : .top) {
            button.configuration?.imagePlacement = stacked ? .leading : .top
            button.configuration?.imagePadding = stacked ? Spacing.s : Spacing.xs
            button.contentHorizontalAlignment = stacked ? .leading : .center
        }
    }

    /// The note and Send: hidden until someone is picked, then pinned over the grid's foot, above
    /// the keyboard. While the search field has the keyboard only Send shows, so the faces keep
    /// the room.
    private func buildComposer() {
        Paper.apply(to: composer)
        composer.translatesAutoresizingMaskIntoConstraints = false
        composer.accessibilityIdentifier = "share.composer"
        view.addSubview(composer)
        let line = UIView()
        line.backgroundColor = Palette.paperHairline
        line.translatesAutoresizingMaskIntoConstraints = false
        composer.addSubview(line)

        // The placeholder is the field's only sign that it is a field: the secondary ink, not the
        // fainter system placeholder.
        note.attributedPlaceholder = NSAttributedString(
            string: "Add a message…", attributes: [.foregroundColor: Palette.textSecondary]
        )
        note.font = .preferredFont(forTextStyle: .body)
        note.adjustsFontForContentSizeCategory = true
        note.textColor = Palette.textPrimary
        note.returnKeyType = .done
        note.delegate = self
        note.accessibilityIdentifier = "share.note"
        note.addAction(UIAction { [weak self] _ in self?.fitNote() }, for: .editingChanged)
        note.translatesAutoresizingMaskIntoConstraints = false
        noteRow.backgroundColor = Palette.ink.withAlphaComponent(0.07)
        noteRow.layer.cornerRadius = ShareChoices.noteRadius
        noteRow.layer.cornerCurve = .continuous
        noteRow.addSubview(note)
        NSLayoutConstraint.activate([
            note.topAnchor.constraint(equalTo: noteRow.topAnchor),
            note.bottomAnchor.constraint(equalTo: noteRow.bottomAnchor),
            note.leadingAnchor.constraint(equalTo: noteRow.leadingAnchor, constant: Spacing.m),
            note.trailingAnchor.constraint(equalTo: noteRow.trailingAnchor, constant: -Spacing.m),
            noteRow.heightAnchor.constraint(greaterThanOrEqualToConstant: Metrics.tapTarget),
        ])
        noteLine.text = Self.noteCut
        noteLine.font = .preferredFont(forTextStyle: .footnote)
        noteLine.adjustsFontForContentSizeCategory = true
        noteLine.textColor = Palette.textSecondary
        noteLine.numberOfLines = 0
        noteLine.isHidden = true
        noteLine.accessibilityIdentifier = "share.noteCut"

        var send = UIButton.Configuration.filled()
        send.cornerStyle = .capsule
        send.buttonSize = .large
        send.baseBackgroundColor = Palette.accentFill
        send.baseForegroundColor = .white
        // The longest title, "Send Later from Plain", wraps at large text sizes; it is never cut.
        send.titleLineBreakMode = .byWordWrapping
        send.titleAlignment = .center
        send.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { attributes in
            var attributes = attributes
            attributes.font = UIFont.preferredFont(forTextStyle: .headline)
            return attributes
        }
        sendButton.configuration = send
        sendButton.accessibilityIdentifier = "share.send"
        sendButton.addAction(UIAction { [weak self] _ in self?.primaryAction() }, for: .primaryActionTriggered)
        laterButton.configuration?.title = Self.sendLaterTitle
        laterButton.configuration?.titleLineBreakMode = .byWordWrapping
        laterButton.configuration?.titleAlignment = .center
        laterButton.configuration?.buttonSize = .large
        laterButton.accessibilityIdentifier = "share.later"
        laterButton.isHidden = true
        laterButton.addAction(UIAction { [weak self] _ in self?.sendLater() }, for: .primaryActionTriggered)

        let stack = UIStackView(arrangedSubviews: [noteRow, noteLine, sendButton, laterButton])
        stack.axis = .vertical
        stack.spacing = Spacing.s
        stack.translatesAutoresizingMaskIntoConstraints = false
        composer.addSubview(stack)
        NSLayoutConstraint.activate([
            composer.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            composer.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            composer.bottomAnchor.constraint(equalTo: view.keyboardLayoutGuide.topAnchor),
            line.topAnchor.constraint(equalTo: composer.topAnchor),
            line.leadingAnchor.constraint(equalTo: composer.leadingAnchor),
            line.trailingAnchor.constraint(equalTo: composer.trailingAnchor),
            line.heightAnchor.constraint(equalToConstant: ShareChoices.hairline),
            stack.topAnchor.constraint(equalTo: composer.topAnchor, constant: Spacing.m),
            stack.bottomAnchor.constraint(equalTo: composer.bottomAnchor, constant: -Spacing.s),
            stack.leadingAnchor.constraint(equalTo: view.readableContentGuide.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: view.readableContentGuide.trailingAnchor),
        ])
        composer.isHidden = true
    }

    /// Three faces to a phone's row, two at the accessibility sizes, more on a wide sheet: from
    /// the grid's own width (`ShareGrid`).
    private func makeLayout() -> UICollectionViewLayout {
        UICollectionViewCompositionalLayout { section, environment in
            if section == 0 {
                let size = NSCollectionLayoutSize(widthDimension: .fractionalWidth(1), heightDimension: .estimated(160))
                return NSCollectionLayoutSection(group: .vertical(layoutSize: size, subitems: [NSCollectionLayoutItem(layoutSize: size)]))
            }
            let accessible = environment.traitCollection.preferredContentSizeCategory.isAccessibilityCategory
            let width = environment.container.effectiveContentSize.width - 2 * Spacing.l
            let columns = ShareGrid.columns(width: width, accessible: accessible)
            // Each column an equal share of the row; the gap between faces is each item's own
            // inset, half on either side, so the outer faces sit on the margins less half a gap.
            let item = NSCollectionLayoutItem(layoutSize: .init(widthDimension: .fractionalWidth(1 / CGFloat(columns)), heightDimension: .estimated(110)))
            item.contentInsets = .init(top: 0, leading: Spacing.s / 2, bottom: 0, trailing: Spacing.s / 2)
            let row = NSCollectionLayoutGroup.horizontal(
                layoutSize: .init(widthDimension: .fractionalWidth(1), heightDimension: .estimated(110)), subitems: [item]
            )
            let grid = NSCollectionLayoutSection(group: row)
            grid.interGroupSpacing = ShareGrid.rowSpacing
            grid.contentInsets = .init(top: Spacing.l, leading: Spacing.l - Spacing.s / 2, bottom: Spacing.xl, trailing: Spacing.l - Spacing.s / 2)
            return grid
        }
    }

    /// The notice, the link, the search field and the no-match line: the grid's first item, so
    /// it sizes itself at every text size and scrolls with the faces.
    private let top = UIStackView()

    /// The composer's height over the grid's foot, so the last row scrolls clear of it.
    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        if TestBuildGuard.currentExtensionIsInert { return }
        let covered = composer.isHidden ? 0 : composer.frame.height
        if grid.contentInset.bottom != covered {
            grid.contentInset.bottom = covered
            grid.verticalScrollIndicatorInsets.bottom = covered
        }
    }

    // MARK: State

    private func load() async {
        if let input { content = input } else { content = await SharedInput.read(extensionContext?.inputItems ?? []) }
        preview.show(content)
        // The snapshot is read and verified off the main thread.
        let source = source
        let state = await Task.detached(priority: .userInitiated) { source?.state() ?? .signedOut }.value
        switch state {
        case .signedOut:
            phase = .signedOut
        case .ended(let ended):
            phase = .ended(ended)
        case .ready(let all):
            targets = all
            shown = all
            phase = .ready
            // The link's card is built while the person picks, so Send rarely waits for it.
            if content.url != nil, !all.isEmpty, let source {
                let content = content
                Task.detached(priority: .userInitiated) { await source.warm(content) }
            }
        }
        grid.reloadData()
        render()
        if let openInterval { Signposts.signposter.endInterval(Signposts.messagesShareOpen, openInterval) }
        openInterval = nil
        // With no recents there is nothing to tap: nothing takes focus either, the empty state says why.
    }

    /// A web link can be kept (Read Later, Add to Favorites), signed in or not.
    private var canSave: Bool { saves != nil && content.url.map(ShareSaveInbox.canHold) == true }
    /// There is someone to send to: the faces, the search field and Send.
    private var hasPicker: Bool { phase == .ready && !targets.isEmpty && !content.isEmpty }

    /// Why there is nobody to send to, under Read Later and Add to Favorites; nil with the picker,
    /// or when the line above the link already says it.
    private var hintText: String? {
        switch phase {
        case .signedOut: Self.signedOutLine
        case .ended(.signInAgain): Self.signInAgain
        case .ended(.banned): ShareSession.bannedLine
        case .ready where targets.isEmpty && notice.isHidden: Self.noOneYet
        case .loading, .ready, .done: nil
        }
    }

    /// Each control shows only in the state it works in (docs/state-rules.md).
    private func render() {
        let empty = content.isEmpty
        // At accessibility text sizes the header holds Cancel only.
        titleLabel.isHidden = traitCollection.preferredContentSizeCategory.isAccessibilityCategory
        layoutSaves()
        // The outcome is on screen (the check on the button, or the line): nothing redraws it.
        if phase == .done { return }
        let picker = hasPicker
        // The link and its choices: the faces when there is someone to send to, and Read Later and
        // Add to Favorites for a link, whatever Messages' state.
        grid.isHidden = phase == .loading || empty || !(picker || canSave)
        let topBefore = [savesRow.isHidden, hint.isHidden, searchHolder.isHidden]
        savesRow.isHidden = !canSave
        let hintText = picker ? nil : hintText
        hint.text = hintText
        hint.isHidden = hintText == nil || !canSave
        searchHolder.isHidden = !picker
        if !picker { noMatch.isHidden = true }
        if topBefore != [savesRow.isHidden, hint.isHidden, searchHolder.isHidden] { grid.collectionViewLayout.invalidateLayout() }
        let picked = picked
        sendButton.isHidden = !picker
        // One button, one meaning per state: Send, the wait, or what to do about what did not go.
        var send = sendButton.configuration
        send?.showsActivityIndicator = sending && !saving
        send?.image = nil
        if sending, !saving {
            send?.title = "Sending"
        } else if let notSent {
            send?.title = notSent.retry ? "Try Again" : Self.sendLaterTitle
        } else {
            send?.title = ShareTargets.sendTitle(picked)
        }
        sendButton.configuration = send
        // The wait keeps the button's fill (a grey one would read as "can't"); it takes no taps.
        sendButton.isEnabled = !picked.isEmpty
        sendButton.isUserInteractionEnabled = !sending
        laterButton.isHidden = !(notSent?.retry == true && notSent?.later == true) || sending
        cancelButton.isEnabled = !sending
        // While sending, and while something waits for Try Again, the picks are what was sent.
        let fixed = sending || notSent != nil
        // Keeping the page closes the sheet: never while picks or a send would be dropped by it.
        for button in [readLaterButton, favoriteButton] { button.isEnabled = !fixed && picked.isEmpty }
        grid.allowsSelection = !fixed
        search.isUserInteractionEnabled = !fixed
        search.alpha = fixed ? Self.fixedAlpha : 1
        note.isEnabled = !fixed
        // After a send that did not go the note stays, read-only: it is part of what waits. With no
        // note there is no field (an "Add a message" that takes none would be a dead control).
        noteRow.isHidden = search.searchTextField.isFirstResponder || (notSent != nil && (note.text ?? "").isEmpty)
        if notSent != nil { noteLine.isHidden = true }
        for case let cell as TargetCell in grid.visibleCells { cell.setLocked(fixed) }
        // The full names, which the button's short title may cut.
        sendButton.accessibilityLabel = sending || notSent != nil ? nil : ShareTargets.sendLabel(picked.map(\.title))
        showComposer(picker && !picked.isEmpty)
        // The states with no link card to stand on: one line in the middle, and Cancel.
        guard grid.isHidden else { return status.show(nil) }
        switch phase {
        case .loading:
            status.show(nil)
        case .ready where empty:
            status.show(.init(symbol: "link", text: "Plain can send links and text.", action: nil))
        case .signedOut:
            // Shared text: nothing to keep it in, only a chat.
            status.show(.init(symbol: "person.crop.circle", text: Self.signedOutLine, action: nil))
        case .ended(.signInAgain):
            // The session ended on the server: Plain's Passport has Sign In Again.
            status.show(.init(symbol: "person.crop.circle.badge.exclamationmark", text: Self.signInAgain, action: nil))
        case .ended(.banned):
            status.show(.init(symbol: "nosign", text: ShareSession.bannedLine, action: nil))
        case .ready where targets.isEmpty && !notice.isHidden:
            // Every chat left the list: the failure is the whole story, with Cancel to leave.
            status.show(.init(symbol: "exclamationmark.circle", text: notice.label.text ?? "", action: nil))
        case .ready:
            // Nobody to list: Plain has not written its list here since the person's friends
            // came, or they have none yet. Opening Plain covers both, and never tells someone
            // with friends that they have none (TestFlight 2612070846).
            status.show(.init(symbol: Glyph.messages.rawValue, text: Self.noOneYet, action: nil))
        case .done:
            break
        }
    }

    // MARK: Actions

    /// Cancel. After a send that did not go, what was kept for another try is dropped: Cancel
    /// never sends later.
    private func cancel() {
        guard notSent != nil, let source else { return close(false) }
        // The sheet closes only once the records are gone: the extension may be ended the moment
        // it closes, and a record still there would go to Plain.
        view.isUserInteractionEnabled = false
        sendTask = Task { [weak self] in
            await Task.detached(priority: .userInitiated) { source.discardKept() }.value
            self?.close(false)
        }
    }

    private func primaryAction() {
        if let notSent, !notSent.retry { return sendLater() }
        send()
    }

    func send() {
        guard let source, !picks.isEmpty, !sending, phase == .ready else { return }
        let interval = Signposts.signposter.beginInterval(Signposts.messagesShareSend)
        var message = content
        let typed = MessagesNote.prefix((note.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines), scalars: noteRoom)
        if content.url != nil {
            message.text = typed.isEmpty ? nil : typed
        } else if !typed.isEmpty {
            // The shared text (and any link in it) stays whole; the note gave way (review M7).
            message.text = MessagesNote.join(typed, content.text ?? "").text
        }
        // Sealed and posted off the main thread; Send shows the wait and is off meanwhile, so a
        // second tap sends nothing twice.
        sending = true
        view.endEditing(true)
        notice.show(nil)
        render()
        UIAccessibility.post(notification: .announcement, argument: "Sending")
        let targets = self.picked
        let outgoing = message
        sendTask = Task { [weak self] in
            // A send the session's end stopped: which end (signed out, "Sign in again", banned)
            // is read here too, off the main thread, so the sheet shows it once.
            let (result, state) = await Task.detached(priority: .userInitiated) { () -> (ShareResult, ShareSession.State?) in
                let result = await source.send(outgoing, to: targets)
                return (result, result.isSignedOut ? source.state() : nil)
            }.value
            Signposts.signposter.endInterval(Signposts.messagesShareSend, interval)
            self?.sending = false
            self?.show(result, state: state)
        }
    }

    /// The outcome of one Send. Every pick sent: the button says so and the sheet closes. The
    /// session ended: the signed-out state. Otherwise the sheet names what failed and why. A pick
    /// whose record is kept can be tried again or handed to Plain; one that could not be saved
    /// stays picked for Send; a gone chat leaves the list; the sent ones are never sent again.
    private func show(_ result: ShareResult, state: ShareSession.State? = nil) {
        if result.failed.isEmpty { return sent() }
        if result.isSignedOut {
            picks = SharePicks()
            notSent = nil
            notice.show(nil)
            // Nobody to send to under this session: the faces go (a link keeps its two choices).
            targets = []
            shown = []
            if case .ended(let ended) = state {
                phase = .ended(ended)
            } else {
                phase = result.failed.contains { $0.reason == .banned } ? .ended(.banned) : .signedOut
            }
            grid.reloadData()
            return render()
        }
        let text = ShareTargets.outcome(result)
        let gone = Set(result.failed.filter { $0.reason == .conversationGone }.map(\.target.id))
        let kept = result.failed.filter(\.reason.keepsRecord)
        picks = SharePicks(result.failed.filter { $0.reason == .notSaved || $0.reason.keepsRecord }.map(\.target.id))
        // Another try can work when the cause may pass (no connection, a server that was busy,
        // a full phone); a request not accepted or a key to check only Plain can settle.
        notSent = kept.isEmpty ? nil : (
            retry: result.failed.contains { [.offline, .needsPlain, .notSaved].contains($0.reason) }, later: true
        )
        if picks.isEmpty, !result.sent.isEmpty {
            // Nothing left to try again: the outcome stands alone, as a full send's does.
            return finish(symbol: Glyph.notSent.rawValue, text: text, tinted: false)
        }
        targets.removeAll { gone.contains($0.id) }
        shown.removeAll { gone.contains($0.id) }
        notice.show(text)
        // Some picks did not go: the outcome of a wait, said with its line (docs/ui-motion.md §4.5).
        Haptic.failed.playOutcome(in: view)
        grid.reloadData()
        grid.scrollToItem(at: IndexPath(item: 0, section: 0), at: .top, animated: !UIAccessibility.isReduceMotionEnabled)
        render()
        UIAccessibility.post(notification: .announcement, argument: text)
    }

    /// Every pick has it: the button turns into the check, the phone marks it, and the sheet
    /// goes back to the app it came from. Nothing else on the sheet moves.
    private func sent() {
        phase = .done
        notSent = nil
        notice.show(nil)
        cancelButton.isHidden = true
        laterButton.isHidden = true
        grid.allowsSelection = false
        noteRow.isUserInteractionEnabled = false
        // Still the accent fill, no longer a button.
        sendButton.isEnabled = true
        sendButton.isUserInteractionEnabled = false
        sendButton.accessibilityLabel = nil
        var done = sendButton.configuration
        done?.showsActivityIndicator = false
        done?.title = "Sent"
        done?.image = UIImage(glyph: .checked)
        done?.imagePadding = Spacing.s
        if view.window != nil {
            UIView.animate(Motion.orCrossfade(Motion.quick), changes: {
                self.sendButton.configuration = done
                self.sendButton.layoutIfNeeded()
            })
        } else {
            sendButton.configuration = done
        }
        // Once, for a step the person waited for (docs/ui-motion.md §2.4).
        if !UIAccessibility.isReduceMotionEnabled { sendButton.imageView?.addSymbolEffect(.bounce, options: .nonRepeating) }
        Haptic.success.playOutcome(in: view)
        UIAccessibility.post(notification: .announcement, argument: "Sent")
        Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(UIAccessibility.isVoiceOverRunning ? ShareChoices.sentHoldVoiceOverMs : ShareChoices.sentHoldMs))
            self?.close(true)
        }
    }

    /// "Send Later from Plain": what was not sent goes to Plain's outbox, which sends it the next
    /// time Plain runs. The sheet says so and closes.
    func sendLater() {
        guard let source, notSent != nil, !sending else { return }
        Signposts.signposter.emitEvent(Signposts.messagesShareLater)
        sending = true
        render()
        sendTask = Task { [weak self] in
            await Task.detached(priority: .userInitiated) { source.sendLater() }.value
            guard let self else { return }
            self.sending = false
            self.notSent = nil
            self.finish(symbol: Glyph.waiting.rawValue, text: "Saved. Open Plain to send it.", tinted: false, quiet: true)
        }
    }

    /// The send or save in flight, for a test to wait on.
    private(set) var sendTask: Task<Void, Never>?
    /// A send or a save is under way: nothing else starts, Cancel waits.
    private var sending = false
    /// What is under way is a save: Send keeps its title.
    private var saving = false

    /// Read Later or Add to Favorites: the record is written durably, Plain is told, and the
    /// sheet says where the page went and closes. A record that could not be written leaves
    /// nothing: the line above the link says so and both stay to try again.
    func save(to place: ShareSave.Place) {
        guard let saves, let url = content.url, canSave, !sending, notSent == nil, picks.isEmpty else { return }
        Signposts.signposter.emitEvent(Signposts.shareSave, "\(place.rawValue)")
        sending = true
        saving = true
        view.endEditing(true)
        notice.show(nil)
        render()
        let save = ShareSave(place: place, url: url, title: content.title, savedAt: Date())
        sendTask = Task { [weak self] in
            let failure: String? = await Task.detached(priority: .userInitiated) {
                do {
                    try saves.save(save)
                    return nil
                } catch {
                    return Self.notSavedLine(error)
                }
            }.value
            guard let self else { return }
            self.sending = false
            self.saving = false
            if let failure {
                // Nothing of it is left. Say so above the link, where the eye is, and keep both.
                self.notice.show(failure)
                Haptic.failed.playOutcome(in: self.view)
                self.grid.scrollToItem(at: IndexPath(item: 0, section: 0), at: .top, animated: !UIAccessibility.isReduceMotionEnabled)
                self.render()
                self.grid.collectionViewLayout.invalidateLayout()
                UIAccessibility.post(notification: .announcement, argument: failure)
                return
            }
            self.finish(
                symbol: place == .readingList ? "eyeglasses" : "star.fill", text: Self.savedLine(place),
                hold: (ShareChoices.savedHoldMs, ShareChoices.doneHoldVoiceOverMs)
            )
        }
    }

    /// Says what happened, once, and closes. It never promises a delivery time.
    /// `hold`: how long it stays (ms), and under VoiceOver; nil by the length of what it says.
    private func finish(symbol: String, text: String, tinted: Bool = true, quiet: Bool = false, hold custom: (Int, Int)? = nil) {
        phase = .done
        view.endEditing(true)
        grid.isHidden = true
        sendButton.isHidden = true
        laterButton.isHidden = true
        showComposer(false)
        cancelButton.isHidden = true
        notice.show(nil)
        status.show(.init(symbol: symbol, text: text, action: nil), tinted: tinted)
        // The sheet closes on its own, so the outcome is felt as it shows: `success` when all
        // went (or was saved), `failed` when some did not (docs/ui-motion.md §4.5).
        // A choice the person just made (Send Later) is on screen already: no haptic.
        if !quiet { (tinted ? Haptic.success : Haptic.failed).playOutcome(in: view) }
        UIAccessibility.post(notification: .announcement, argument: text)
        Task { [weak self] in
            // One sentence (saved, or handed to Plain) or the two of a send that reached only some.
            let short = tinted || quiet
            let hold = UIAccessibility.isVoiceOverRunning
                ? custom?.1 ?? (short ? ShareChoices.doneHoldVoiceOverMs : ShareChoices.outcomeHoldVoiceOverMs)
                : custom?.0 ?? (short ? ShareChoices.doneHoldMs : ShareChoices.outcomeHoldMs)
            try? await Task.sleep(for: .milliseconds(hold))
            self?.close(true)
        }
    }

    // MARK: Picker

    /// Section 0 is the link and the search field; section 1 the conversations.
    static let targetsSection = 1

    /// Whether the note and Send are meant to show (the view may still be animating).
    private var composerShown = false

    /// Shows or hides the note and Send, rising from the bottom.
    private func showComposer(_ show: Bool) {
        guard composerShown != show else { return }
        composerShown = show
        if !show, note.isFirstResponder { note.resignFirstResponder() }
        let rise = composer.bounds.height > 0 ? composer.bounds.height : ShareChoices.composerRise
        let animated = viewIfLoaded?.window != nil
        // A pick during the hide reverses it from where it is (`beginFromCurrentState`).
        if show, composer.isHidden {
            composer.isHidden = false
            composer.alpha = 0
            composer.transform = UIAccessibility.isReduceMotionEnabled ? .identity : CGAffineTransform(translationX: 0, y: rise)
        }
        let change = {
            self.composer.alpha = show ? 1 : 0
            self.composer.transform = show || UIAccessibility.isReduceMotionEnabled ? .identity : CGAffineTransform(translationX: 0, y: rise)
        }
        let done = { (_: Bool) in
            // A later change of mind owns the composer now.
            guard self.composerShown == show else { return }
            if !show { self.composer.isHidden = true }
            self.composer.transform = .identity
            self.view.setNeedsLayout()
        }
        if animated {
            UIView.animate(Motion.orCrossfade(Motion.content), changes: change) { done(true) }
        } else {
            change()
            done(true)
        }
        view.setNeedsLayout()
    }

    func numberOfSections(in collectionView: UICollectionView) -> Int { 2 }

    func collectionView(_ collectionView: UICollectionView, numberOfItemsInSection section: Int) -> Int {
        section == Self.targetsSection ? (hasPicker ? shown.count : 0) : 1
    }

    func collectionView(_ collectionView: UICollectionView, shouldHighlightItemAt indexPath: IndexPath) -> Bool {
        indexPath.section == Self.targetsSection && !sending
    }

    func collectionView(_ collectionView: UICollectionView, cellForItemAt indexPath: IndexPath) -> UICollectionViewCell {
        guard indexPath.section == Self.targetsSection else {
            let cell = collectionView.dequeueReusableCell(withReuseIdentifier: "top", for: indexPath) as! TopCell
            cell.hold(top)
            return cell
        }
        let cell = collectionView.dequeueReusableCell(withReuseIdentifier: "target", for: indexPath) as! TargetCell
        let target = shown[indexPath.item]
        cell.show(target, picked: picks.contains(target.id), images: image(named:))
        cell.setLocked(sending || notSent != nil)
        for name in ShareAvatarView.files(of: target) where image(named: name) == nil { loadAvatar(name) }
        return cell
    }

    private func image(named name: String?) -> UIImage? {
        name.flatMap { avatars.object(forKey: $0 as NSString) }
    }

    /// Decoded off the main thread, one at a time and straight to the grid's size (ImageIO's
    /// thumbnail, never the whole photo), so a fast scroll through hundreds of faces never holds
    /// more than one photo's bytes at once. A file whose name is not its hash is not shown.
    private func loadAvatar(_ name: String) {
        guard let source, !loadingAvatars.contains(name) else { return }
        loadingAvatars.insert(name)
        let pixels = ShareGrid.avatarSide * max(traitCollection.displayScale, 1)
        Self.decoder.async { [weak self] in
            let image = autoreleasepool { source.avatar(named: name).flatMap { Self.thumbnail($0, pixels: pixels) } }
            Task { @MainActor [weak self] in self?.loaded(image, name: name) }
        }
    }

    private static let decoder = DispatchQueue(label: "plain.share.avatars", qos: .userInitiated)

    nonisolated static func thumbnail(_ data: Data, pixels: CGFloat) -> UIImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary) else { return nil }
        let options = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: pixels,
        ] as CFDictionary
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options).map { UIImage(cgImage: $0) }
    }

    private func loaded(_ image: UIImage?, name: String) {
        loadingAvatars.remove(name)
        guard let image else { return }
        let size = image.size.width * image.scale * image.size.height * image.scale * 4
        avatars.setObject(image, forKey: name as NSString, cost: Int(size))
        for case let cell as TargetCell in grid.visibleCells {
            guard let target = cell.target, ShareAvatarView.files(of: target).contains(name) else { continue }
            cell.avatar.show(target, images: image(named:))
        }
    }

    func collectionView(_ collectionView: UICollectionView, didSelectItemAt indexPath: IndexPath) {
        guard indexPath.section == Self.targetsSection, !sending, notSent == nil else { return }
        collectionView.deselectItem(at: indexPath, animated: false)
        let target = shown[indexPath.item]
        let now = picks.toggle(target.id)
        Signposts.signposter.emitEvent(Signposts.messagesSharePick, "\(now ? "pick" : "unpick")")
        (collectionView.cellForItem(at: indexPath) as? TargetCell)?.setPicked(now, animated: true)
        render()
        if now { reveal(indexPath) }
    }

    /// A face the rising composer would cover scrolls up above it, so the pick stays in sight
    /// (the accessibility sizes, where the save tiles push the faces low).
    private func reveal(_ indexPath: IndexPath) {
        view.layoutIfNeeded()
        guard let frame = grid.layoutAttributesForItem(at: indexPath)?.frame else { return }
        let bottom = grid.contentOffset.y + grid.bounds.height - grid.adjustedContentInset.bottom
        guard frame.maxY > bottom else { return }
        grid.scrollToItem(at: indexPath, at: .bottom, animated: !UIAccessibility.isReduceMotionEnabled)
    }

    func searchBar(_ searchBar: UISearchBar, textDidChange searchText: String) {
        shown = ShareTargets.search(targets, searchText)
        Signposts.signposter.emitEvent(Signposts.messagesShareSearch)
        let query = searchText.trimmingCharacters(in: .whitespaces)
        noMatch.text = "No one matches “\(query)”."
        let nobody = shown.isEmpty && !query.isEmpty
        // Only the conversations: the search field's own item stays, with its focus.
        UIView.performWithoutAnimation {
            grid.reloadSections([Self.targetsSection])
        }
        if noMatch.isHidden == nobody {
            noMatch.isHidden = !nobody
            grid.collectionViewLayout.invalidateLayout()
        }
    }

    func searchBarSearchButtonClicked(_ searchBar: UISearchBar) { searchBar.resignFirstResponder() }

    /// While the search field has the keyboard the composer holds only Send.
    func searchBarTextDidBeginEditing(_ searchBar: UISearchBar) {
        setNoteShown(false)
        // The link scrolls away: the field leads and the faces it finds stay above the keyboard.
        guard let holder = search.superview else { return }
        let farthest = grid.contentSize.height + grid.adjustedContentInset.bottom - grid.bounds.height
        let top = min(holder.convert(holder.bounds, to: grid).minY - Spacing.s - grid.adjustedContentInset.top, farthest)
        if grid.contentOffset.y < top {
            grid.setContentOffset(CGPoint(x: 0, y: top), animated: !UIAccessibility.isReduceMotionEnabled)
        }
    }
    func searchBarTextDidEndEditing(_ searchBar: UISearchBar) { setNoteShown(true) }

    private func setNoteShown(_ shown: Bool) {
        noteRow.isHidden = !shown || (notSent != nil && (note.text ?? "").isEmpty)
        noteLine.isHidden = !shown || !noteWasCut
        view.setNeedsLayout()
    }

    // MARK: The note's length (review M7)

    static let noteCut = "Your note was shortened to fit."
    static let sendLaterTitle = "Send Later from Plain"
    /// The search field while the picks are fixed: there, and plainly not in use.
    static let fixedAlpha: CGFloat = 0.4
    /// Signed out of Messages: what sending needs (an extension cannot open Plain).
    static let signedOutLine = "Open Plain and sign in to Messages to send this."
    /// The session ended on the server.
    static let signInAgain = "Open Plain and sign in again to send this."
    /// A save that could not be written.
    /// Space is named only when the system said it ran out; otherwise just try again.
    nonisolated static func notSavedLine(_ error: any Error) -> String {
        let full = (error as? CocoaError)?.code == .fileWriteOutOfSpace
            || (error as NSError).domain == NSPOSIXErrorDomain && [Int(ENOSPC), Int(EDQUOT)].contains((error as NSError).code)
        return full ? "Couldn't save this. Free up space on your iPhone, then try again." : "Couldn't save this. Try again."
    }
    /// The tiles' names: the page sheet's "Read Later", the keyboard's "Add to Favorites".
    static func saveTitle(_ place: ShareSave.Place) -> String {
        place == .readingList ? "Read Later" : "Add to Favorites"
    }
    /// Where the page went, as the app's own toasts say it.
    static func savedLine(_ place: ShareSave.Place) -> String {
        place == .readingList ? "Added to Reading List" : "Added to Favorites"
    }
    /// The sheet with nobody to list.
    static let noOneYet = "Open Plain to load your friends, then share this again."
    /// The note was cut once: the line under it stays while the note shows.
    private var noteWasCut = false

    /// What the note may hold beside what it goes with: a link that is not https goes in the same
    /// text as the note (the engine's `linkAsTextUnlessHTTPS`), as does a shared text; both are
    /// kept whole. An https link goes as its card, and the note has a message to itself.
    var noteRoom: Int {
        if let url = content.url {
            return url.scheme?.lowercased() == "https" ? MessagesRules.maxTextScalars : MessagesNote.room(beside: url.absoluteString)
        }
        return MessagesNote.room(beside: content.text ?? "")
    }

    /// A note past its room is cut as it is typed or pasted, and the line under it says so.
    func fitNote() {
        let typed = note.text ?? ""
        guard typed.unicodeScalars.count > noteRoom else { return }
        note.text = MessagesNote.prefix(typed, scalars: noteRoom)
        guard !noteWasCut else { return }
        noteWasCut = true
        noteLine.isHidden = false
        view.setNeedsLayout()
        UIAccessibility.post(notification: .announcement, argument: Self.noteCut)
    }

    func textFieldShouldReturn(_ textField: UITextField) -> Bool {
        textField.resignFirstResponder()
        return true
    }
}

/// What the sheet needs from Messages: `ShareSession` in the extension, a fake in tests.
protocol ShareSource: Sendable {
    func state() -> ShareSession.State
    /// Seals and posts to each pick, off the main thread; a pick whose record an earlier try
    /// kept is sent from that record.
    func send(_ content: HandoffRecord.Content, to targets: [ShareTarget]) async -> ShareResult
    /// Hands what was kept to Plain's outbox.
    func sendLater()
    /// Drops what was kept: it is never sent.
    func discardKept()
    func avatar(named name: String) -> Data?
    /// Starts building the shared link's card ahead of Send.
    func warm(_ content: HandoffRecord.Content) async
}

extension ShareSource {
    func warm(_ content: HandoffRecord.Content) async {}
}

extension ShareSession: ShareSource {
    func avatar(named name: String) -> Data? { environment.files.avatar(named: name) }
    func warm(_ content: HandoffRecord.Content) async { _ = await prepare(content) }
}

/// Where Read Later and Add to Favorites write: `ShareSaveInbox` in the extension, a fake in tests.
protocol ShareSaving: Sendable {
    /// Writes the record durably and tells a running Plain; throws when nothing was written.
    func save(_ save: ShareSave) throws
}

extension ShareSaveInbox: ShareSaving {
    func save(_ save: ShareSave) throws {
        try write(save)
        Self.notifyApp()
    }
}

/// The values the Share extension fixes.
enum ShareChoices {
    /// How long the check stays on the button before the sheet closes: one word and a mark, long
    /// enough to register, short enough that the app underneath is back at once.
    static let sentHoldMs = 900
    /// The same under VoiceOver: "Sent" is heard whole.
    static let sentHoldVoiceOverMs = 2000
    /// How long an outcome with a line to read stays before the sheet closes
    /// (0.9 s was too short for a sentence: design review, 2026-12-05).
    static let doneHoldMs = 2200
    /// A send that reached only some picks: two sentences to read, what failed and who it still goes to.
    static let outcomeHoldMs = 4000
    /// The same under VoiceOver: two sentences with full names take longer to hear.
    static let outcomeHoldVoiceOverMs = 9000
    /// Under VoiceOver: long enough for the announcement to be heard in full.
    static let doneHoldVoiceOverMs = 4500
    /// "Added to Reading List": four words and the mark, read at a glance; the 0.9 s of "Sent"
    /// cut it off, the 2.2 s of a sentence held the person back from the app they came from.
    static let savedHoldMs = 1500
    /// A shared text is cut here (the protocol's text limit is 4,000 scalars; a note may join it).
    static let maxTextScalars = 3000
    /// Decoded faces kept at once: about a hundred at the grid's size (64 pt at 3x, 147 KB each),
    /// far inside the extension's 60 MB budget (messages-placement.md §4); more are decoded again.
    static let avatarCacheBytes = 16 * 1024 * 1024
    /// The note field's corner: a rounded field, as Send in Plain's.
    static let noteRadius: CGFloat = 22
    /// How far the composer rises from before its first layout.
    static let composerRise: CGFloat = 140
    /// The line under the header: the hairline Plain's paper sheets draw between rows.
    static let hairline: CGFloat = 0.5
}

private extension NSLayoutConstraint {
    func withPriority(_ p: UILayoutPriority) -> NSLayoutConstraint {
        priority = p
        return self
    }
}
