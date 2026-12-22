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
/// (docs/research/messages-placement.md §4). A paper card at the foot of the screen, sized to
/// what it holds (owner, 2026-12-09: "less bulky"): a pinned header (Cancel), the link as a
/// compact line, then the people to send to as a grid of faces with their names, which is what
/// the sheet is for. Its foot holds what to do with the link: Read Later and Add to Favorites
/// while nobody is picked, then, in the same place, the note with Send inside it
/// (docs/decisions.md, "Share sheet: a card sized to its content").
///
/// The card is the extension's own: iOS gives a share extension's sheet only its large detent
/// (Apple, developer forums 694643), so the extension asks to be presented over the full screen
/// and draws the card, its dim, the swipe down and the tap outside itself.
///
/// Send sends, from here (owner, 2026-12-07; docs/decisions.md, "Share sheet: Send sends"): the
/// plate shows the wait, then a check, and the card goes back to the app it came from. Plain
/// never opens. What could not go says why in one line, with Try Again and Send Later from
/// Plain (the app's outbox). It holds no database and no web view.
///
/// A link can also be kept, signed in or not: Read Later and Add to Favorites (docs/decisions.md,
/// "Share sheet: Read Later and Add to Favorites"). Each leaves a record in the App Group
/// (`ShareSaveInbox`) that Plain puts in its reading list or favorites.
final class ShareViewController: UIViewController, UICollectionViewDataSource, UICollectionViewDelegate, UISearchBarDelegate, UITextFieldDelegate {
    private enum Phase: Equatable { case loading, signedOut, ended(MessagesSessionFile.Ended), ready, done }
    /// Signed in and setting Messages up (the app's mark): the signed-out line says to finish.
    private var isSettingUp = false

    /// The App Group and the shared Keychain; nil when the extension is not signed with them, which
    /// shows as signed out. A test sets it, with `input`, before the view loads.
    var source: (any ShareSource)? = MessagesSharedEnvironment.current().map {
        ShareSession(environment: $0, secrets: KeychainSecretStore.make(configuration: $0.keychain, process: .appExtension))
    }
    /// Where Read Later and Add to Favorites go: the App Group's inbox, which needs no sign-in.
    /// Nil when the extension is not signed with the group: the two are not offered.
    var saves: (any ShareSaving)? = ShareSaveInbox.shared
    /// What was shared; nil reads the host app's items.
    var input: HandoffRecord.Content?
    /// Ends the extension: `true` after a send or a save, `false` on Cancel. Called once the
    /// card has gone (`leave`).
    lazy var close: (Bool) -> Void = { [weak self] done in
        if done {
            self?.extensionContext?.completeRequest(returningItems: nil)
        } else {
            self?.extensionContext?.cancelRequest(withError: CocoaError(.userCancelled))
        }
    }
    /// The card rises when its content is laid out, and goes down before the extension ends. A
    /// test turns it off to lay the card out at rest at once.
    var moves = true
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

    /// The host app under the card, a step dimmer; a tap on it is Cancel.
    let dim = UIControl()
    /// The paper card: the header, the link and the people, and its foot.
    let card = UIView()
    private let grabber = UIView()
    private let header = UIView()
    let cancelButton = UIButton(configuration: .plain())
    /// Send: the accent plate with the arrow, inside the note's field.
    let sendButton = PlateButton(configuration: .filled())
    /// After a send that did not go: Try Again, or Send Later from Plain when another try cannot
    /// work. The main button of the card's foot then.
    let retryButton = UIButton(configuration: .filled())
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
    /// The card's foot, above the keyboard: Read Later and Add to Favorites, or the note and Send
    /// once someone is picked, or what to do about a send that did not go.
    let composer = UIView()
    private let footStack = UIStackView()
    /// The note's field, with Send inside it.
    let noteRow = UIView()
    /// How many are picked, on Send's plate from two picks on: who it goes to stays countable
    /// when a search or a scroll hides some of the picked faces (Telegram's count on Send).
    let pickCount = UILabel()
    let status = StatusView()
    /// What the last Send could not do, above the link, while the sheet stays open for the rest.
    let notice = NoticeView()
    /// Under the note when it was cut to fit beside the link or the shared text (review M7).
    let noteLine = UILabel()
    /// Read Later and Add to Favorites, side by side in the card's foot, whenever a web link was
    /// shared and nobody is picked.
    let savesRow = UIStackView()
    let readLaterButton = UIButton(configuration: .filled())
    let favoriteButton = UIButton(configuration: .filled())
    /// Why there is no one to send to (signed out, the session ended, nobody listed yet), in the
    /// people's place, while the link's two choices are the sheet's.
    let hint = NoticeView(quiet: true)
    private let searchHolder = UIView()
    /// The card's body: as tall as what it holds, up to the room under the status bar.
    private var bodyHeight: NSLayoutConstraint!
    /// The foot's two layouts: open (its content over the keyboard) or gone.
    private var footOpen: [NSLayoutConstraint] = []
    private var footGone: NSLayoutConstraint!
    /// The card has risen (or a test laid it out at rest).
    private var arrived = false

    override init(nibName: String?, bundle: Bundle?) {
        super.init(nibName: nibName, bundle: bundle)
        presentOverHost()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        presentOverHost()
    }

    /// Over the host app, which stays in sight under the dim: the host reads the style before
    /// the view loads, so it is set here. The card itself rises; the dim fades in.
    private func presentOverHost() {
        modalPresentationStyle = .overFullScreen
        modalTransitionStyle = .crossDissolve
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        openInterval = Signposts.signposter.beginInterval(Signposts.messagesShareOpen)
        view.backgroundColor = .clear
        view.tintColor = Palette.accent
        avatars.totalCostLimit = ShareChoices.avatarCacheBytes
        buildCard()
        buildHeader()
        buildBody()
        buildComposer()
        render()
        registerForTraitChanges([UITraitPreferredContentSizeCategory.self]) { (self: Self, _) in
            self.sizeFootRows()
            self.grid.collectionViewLayout.invalidateLayout()
            self.render()
        }
        loading = Task { await load() }
    }

    /// The first load, for a test to wait on.
    private(set) var loading: Task<Void, Never>?

    // MARK: Layout

    private func buildCard() {
        dim.backgroundColor = Palette.sheetScrim
        dim.translatesAutoresizingMaskIntoConstraints = false
        dim.accessibilityIdentifier = "share.dim"
        dim.isAccessibilityElement = false
        // A plain control sends only its touch events (`primaryActionTriggered` is a button's).
        dim.addAction(UIAction { [weak self] _ in self?.dismiss(by: "outside") }, for: .touchUpInside)
        view.addSubview(dim)
        Paper.apply(to: card)
        card.layer.cornerRadius = ShareChoices.cardRadius
        card.layer.cornerCurve = .continuous
        card.layer.maskedCorners = [.layerMinXMinYCorner, .layerMaxXMinYCorner]
        card.clipsToBounds = true
        card.translatesAutoresizingMaskIntoConstraints = false
        card.accessibilityIdentifier = "share.card"
        // VoiceOver stays on the card, and its two-finger scrub is Cancel.
        card.accessibilityViewIsModal = true
        view.addSubview(card)
        grabber.backgroundColor = Palette.inkSecondary.withAlphaComponent(0.35)
        grabber.layer.cornerRadius = ShareChoices.grabber.height / 2
        grabber.translatesAutoresizingMaskIntoConstraints = false
        grabber.isUserInteractionEnabled = false
        card.addSubview(grabber)
        NSLayoutConstraint.activate([
            dim.topAnchor.constraint(equalTo: view.topAnchor),
            dim.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            dim.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            dim.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            card.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            card.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            card.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            // The host app's status bar and a strip of it stay in sight: this is a sheet over it.
            card.topAnchor.constraint(greaterThanOrEqualTo: view.safeAreaLayoutGuide.topAnchor, constant: ShareChoices.cardTopGap),
            grabber.topAnchor.constraint(equalTo: card.topAnchor, constant: Spacing.xs + Spacing.xxs),
            grabber.centerXAnchor.constraint(equalTo: card.centerXAnchor),
            grabber.widthAnchor.constraint(equalToConstant: ShareChoices.grabber.width),
            grabber.heightAnchor.constraint(equalToConstant: ShareChoices.grabber.height),
        ])
    }

    private func buildHeader() {
        header.translatesAutoresizingMaskIntoConstraints = false
        // As a navigation bar does: the header's text stops growing where two buttons still fit
        // a phone's width, so Cancel is whole at every text size.
        header.maximumContentSizeCategory = .extraExtraExtraLarge
        card.addSubview(header)
        // A swipe down on the header (or the grabber over it) takes the card down with the finger.
        header.addGestureRecognizer(UIPanGestureRecognizer(target: self, action: #selector(drag(_:))))

        cancelButton.configuration?.title = String(localized: "Cancel")
        cancelButton.configuration?.titleLineBreakMode = .byTruncatingTail
        cancelButton.setContentCompressionResistancePriority(.required, for: .horizontal)
        cancelButton.addAction(UIAction { [weak self] _ in self?.dismiss(by: "cancel") }, for: .primaryActionTriggered)
        // The app's own name ("Plain", "Plain Dev"): which app's card this is.
        titleLabel.text = Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String ?? "Plain"
        titleLabel.font = .preferredFont(forTextStyle: .headline)
        titleLabel.adjustsFontForContentSizeCategory = true
        titleLabel.textColor = Palette.textPrimary
        titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        for v in [cancelButton, titleLabel] as [UIView] {
            v.translatesAutoresizingMaskIntoConstraints = false
            header.addSubview(v)
        }
        // The card spans the screen's width: Cancel lines up with the screen's margins.
        let guide = view.layoutMarginsGuide
        NSLayoutConstraint.activate([
            header.topAnchor.constraint(equalTo: card.topAnchor, constant: Spacing.xs),
            header.leadingAnchor.constraint(equalTo: card.leadingAnchor),
            header.trailingAnchor.constraint(equalTo: card.trailingAnchor),
            header.heightAnchor.constraint(greaterThanOrEqualToConstant: ShareChoices.headerHeight),
            header.heightAnchor.constraint(equalToConstant: ShareChoices.headerHeight).withPriority(.defaultLow),
            cancelButton.bottomAnchor.constraint(lessThanOrEqualTo: header.bottomAnchor, constant: -Spacing.xs),
            cancelButton.leadingAnchor.constraint(equalTo: guide.leadingAnchor, constant: -Spacing.m),
            cancelButton.centerYAnchor.constraint(equalTo: header.centerYAnchor),
            cancelButton.topAnchor.constraint(greaterThanOrEqualTo: header.topAnchor, constant: Spacing.xs),
            titleLabel.centerXAnchor.constraint(equalTo: header.centerXAnchor).withPriority(.defaultLow),
            titleLabel.centerYAnchor.constraint(equalTo: header.centerYAnchor),
            titleLabel.leadingAnchor.constraint(greaterThanOrEqualTo: cancelButton.trailingAnchor, constant: Spacing.s),
            titleLabel.trailingAnchor.constraint(lessThanOrEqualTo: guide.trailingAnchor),
        ])
    }

    private func buildBody() {
        search.searchBarStyle = .minimal
        search.placeholder = String(localized: "Search")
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
        // field lines up with the link above it and the faces under it.
        search.translatesAutoresizingMaskIntoConstraints = false
        searchHolder.addSubview(search)
        NSLayoutConstraint.activate([
            search.topAnchor.constraint(equalTo: searchHolder.topAnchor, constant: -Spacing.xs),
            search.bottomAnchor.constraint(equalTo: searchHolder.bottomAnchor, constant: Spacing.xs),
            search.leadingAnchor.constraint(equalTo: searchHolder.leadingAnchor, constant: -Spacing.s),
            search.trailingAnchor.constraint(equalTo: searchHolder.trailingAnchor, constant: Spacing.s),
        ])
        searchHolder.isHidden = true
        notice.isHidden = true
        hint.isHidden = true
        hint.accessibilityIdentifier = "share.hint"
        top.addArrangedSubview(notice)
        top.addArrangedSubview(preview)
        top.addArrangedSubview(hint)
        top.addArrangedSubview(searchHolder)
        top.addArrangedSubview(noMatch)
        top.axis = .vertical
        top.spacing = Spacing.m
        top.setCustomSpacing(Spacing.l, after: preview)
        top.isLayoutMarginsRelativeArrangement = true
        top.directionalLayoutMargins = .init(top: Spacing.s, leading: Spacing.l, bottom: 0, trailing: Spacing.l)
        top.translatesAutoresizingMaskIntoConstraints = false

        grid.dataSource = self
        grid.delegate = self
        grid.backgroundColor = .clear
        grid.allowsMultipleSelection = false
        grid.keyboardDismissMode = .interactive
        grid.alwaysBounceVertical = false
        grid.accessibilityIdentifier = "share.grid"
        grid.register(TopCell.self, forCellWithReuseIdentifier: "top")
        grid.register(TargetCell.self, forCellWithReuseIdentifier: "target")
        grid.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(grid)

        status.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(status)
        // As tall as its content (`fitBody`), until the card meets the room's top.
        // Under the foot's buttons' compression resistance (750): when the room runs out the body
        // gives way and scrolls, never Try Again or Send (an SE at AX3 squeezed them to nothing).
        bodyHeight = grid.heightAnchor.constraint(equalToConstant: ShareChoices.bodyAtOpen).withPriority(.defaultHigh - 50)
        NSLayoutConstraint.activate([
            grid.topAnchor.constraint(equalTo: header.bottomAnchor),
            grid.leadingAnchor.constraint(equalTo: card.leadingAnchor),
            grid.trailingAnchor.constraint(equalTo: card.trailingAnchor),
            bodyHeight,
            status.topAnchor.constraint(equalTo: grid.topAnchor),
            status.bottomAnchor.constraint(equalTo: grid.bottomAnchor),
            status.leadingAnchor.constraint(equalTo: card.readableContentGuide.leadingAnchor),
            status.trailingAnchor.constraint(equalTo: card.readableContentGuide.trailingAnchor),
        ])
    }

    /// Read Later and Add to Favorites: quiet capsules side by side, the symbol before the name
    /// (one under the other at the accessibility sizes). The page actions people know from
    /// Safari's share sheet, in Plain's own words (the page sheet's "Read Later", the keyboard's
    /// "Add to Favorites"). Second to sending: they sit in the card's foot, out of the people's
    /// way, and give it to the note and Send once someone is picked.
    private func buildSaves() {
        for (button, place) in [(readLaterButton, ShareSave.Place.readingList), (favoriteButton, .favorites)] {
            var chip = UIButton.Configuration.filled()
            chip.baseBackgroundColor = Palette.paperCard
            chip.baseForegroundColor = Palette.textPrimary
            chip.cornerStyle = .capsule
            chip.title = Self.saveTitle(place)
            chip.image = UIImage(systemName: place == .readingList ? "eyeglasses" : "star")
            chip.preferredSymbolConfigurationForImage = UIImage.SymbolConfiguration(textStyle: .subheadline)
            chip.imagePlacement = .leading
            chip.imagePadding = Spacing.s
            chip.titleLineBreakMode = .byWordWrapping
            chip.titleAlignment = .center
            chip.contentInsets = .init(top: Spacing.s, leading: Spacing.m, bottom: Spacing.s, trailing: Spacing.m)
            // The row's own traits (capped below), which the app-wide text size would ignore.
            chip.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { [weak button] attributes in
                var attributes = attributes
                attributes.font = UIFont.preferredFont(forTextStyle: .subheadline, compatibleWith: button?.traitCollection)
                return attributes
            }
            chip.imageColorTransformer = UIConfigurationColorTransformer { _ in Palette.accentOnPaper }
            button.configuration = chip
            button.accessibilityIdentifier = place == .readingList ? "share.readLater" : "share.favorite"
            button.addAction(UIAction { [weak self] _ in self?.save(to: place) }, for: .primaryActionTriggered)
            let height = button.heightAnchor.constraint(greaterThanOrEqualToConstant: Metrics.tapTarget).withPriority(.required - 1)
            height.isActive = true
            footRows.append(height)
            savesRow.addArrangedSubview(button)
        }
        savesRow.spacing = Spacing.s
        savesRow.distribution = .fillEqually
        savesRow.isHidden = true
        // As a toolbar's buttons: their words stop growing at the largest standard size, so at the
        // accessibility sizes the two stay one row and the people keep the card; a long press
        // shows each large with its name (the Large Content Viewer).
        savesRow.maximumContentSizeCategory = .extraExtraExtraLarge
        for (button, place) in [(readLaterButton, ShareSave.Place.readingList), (favoriteButton, .favorites)] {
            LargeContent.show(button, title: Self.saveTitle(place), image: button.configuration?.image)
        }
    }

    /// Side by side; one under the other at the accessibility sizes, where "Add to Favorites"
    /// would break inside a word (their words stop at the largest standard size either way).
    private func layoutSaves() {
        savesRow.axis = traitCollection.preferredContentSizeCategory.isAccessibilityCategory ? .vertical : .horizontal
    }

    /// The card's foot, pinned above the keyboard: Read Later and Add to Favorites while nobody
    /// is picked; the note with Send inside it once someone is, in the same place, so nothing
    /// above it moves; Try Again and Send Later from Plain after a send that did not go.
    private func buildComposer() {
        composer.translatesAutoresizingMaskIntoConstraints = false
        composer.accessibilityIdentifier = "share.composer"
        card.addSubview(composer)
        let line = UIView()
        line.backgroundColor = Palette.paperHairline
        line.translatesAutoresizingMaskIntoConstraints = false
        composer.addSubview(line)
        buildSaves()

        // The placeholder is the field's only sign that it is a field: the secondary ink, not the
        // fainter system placeholder.
        note.attributedPlaceholder = NSAttributedString(
            string: String(localized: "Add a message…"), attributes: [.foregroundColor: Palette.textSecondary]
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
        noteRow.layer.cornerCurve = .circular
        noteRow.addSubview(note)

        var plate = UIButton.Configuration.filled()
        plate.cornerStyle = .capsule
        plate.baseBackgroundColor = Palette.accentFill
        plate.baseForegroundColor = .white
        plate.image = UIImage(glyph: .send)
        plate.preferredSymbolConfigurationForImage = UIImage.SymbolConfiguration(textStyle: .body, scale: .medium)
            .applying(UIImage.SymbolConfiguration(weight: .bold))
        plate.contentInsets = .init(top: Spacing.s, leading: Spacing.s, bottom: Spacing.s, trailing: Spacing.s)
        sendButton.configuration = plate
        sendButton.accessibilityIdentifier = "share.send"
        sendButton.translatesAutoresizingMaskIntoConstraints = false
        sendButton.setContentHuggingPriority(.required, for: .horizontal)
        sendButton.setContentCompressionResistancePriority(.required, for: .horizontal)
        sendButton.addAction(UIAction { [weak self] _ in self?.send() }, for: .primaryActionTriggered)
        noteRow.addSubview(sendButton)
        // A mark on the plate, not text: its size is fixed, as a badge's on an icon is.
        pickCount.font = .monospacedDigitSystemFont(ofSize: ShareChoices.countFont, weight: .bold)
        pickCount.adjustsFontForContentSizeCategory = false
        pickCount.textColor = .white
        pickCount.textAlignment = .center
        pickCount.backgroundColor = Palette.accentFill
        pickCount.layer.borderColor = UIColor.white.cgColor
        pickCount.layer.borderWidth = ShareChoices.countRing
        pickCount.layer.cornerRadius = ShareChoices.countSide / 2
        pickCount.layer.masksToBounds = true
        pickCount.isHidden = true
        pickCount.isAccessibilityElement = false
        pickCount.accessibilityIdentifier = "share.count"
        pickCount.translatesAutoresizingMaskIntoConstraints = false
        noteRow.addSubview(pickCount)
        let inset = ShareChoices.plateInset
        // Just under required: a hidden row is held at no height by its stack.
        noteHeight = noteRow.heightAnchor.constraint(equalToConstant: ShareChoices.noteMinHeight).withPriority(.required - 1)
        plateSide = sendButton.widthAnchor.constraint(equalToConstant: ShareChoices.plate)
        NSLayoutConstraint.activate([
            note.topAnchor.constraint(equalTo: noteRow.topAnchor),
            note.bottomAnchor.constraint(equalTo: noteRow.bottomAnchor),
            note.leadingAnchor.constraint(equalTo: noteRow.leadingAnchor, constant: Spacing.l),
            note.trailingAnchor.constraint(equalTo: sendButton.leadingAnchor, constant: -Spacing.s),
            sendButton.trailingAnchor.constraint(equalTo: noteRow.trailingAnchor, constant: -inset),
            sendButton.bottomAnchor.constraint(equalTo: noteRow.bottomAnchor, constant: -inset).withPriority(.required - 1),
            sendButton.widthAnchor.constraint(equalTo: sendButton.heightAnchor),
            plateSide,
            sendButton.topAnchor.constraint(greaterThanOrEqualTo: noteRow.topAnchor, constant: inset).withPriority(.required - 1),
            noteHeight,
            pickCount.centerXAnchor.constraint(equalTo: sendButton.leadingAnchor, constant: Spacing.xs),
            pickCount.centerYAnchor.constraint(equalTo: sendButton.topAnchor, constant: Spacing.xs),
            pickCount.heightAnchor.constraint(equalToConstant: ShareChoices.countSide),
            pickCount.widthAnchor.constraint(greaterThanOrEqualToConstant: ShareChoices.countSide),
        ])
        sizeFootRows()
        noteLine.text = Self.noteCut
        noteLine.font = .preferredFont(forTextStyle: .footnote)
        noteLine.adjustsFontForContentSizeCategory = true
        noteLine.textColor = Palette.textSecondary
        noteLine.numberOfLines = 0
        noteLine.isHidden = true
        noteLine.accessibilityIdentifier = "share.noteCut"

        var retry = UIButton.Configuration.filled()
        retry.cornerStyle = .capsule
        retry.buttonSize = .medium
        retry.baseBackgroundColor = Palette.accentFill
        retry.baseForegroundColor = .white
        // The longest title, "Send Later from Plain", wraps at large text sizes; it is never cut.
        retry.titleLineBreakMode = .byWordWrapping
        retry.titleAlignment = .center
        retry.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { [weak owner = retryButton] attributes in
            var attributes = attributes
            attributes.font = UIFont.preferredFont(forTextStyle: .headline, compatibleWith: owner?.traitCollection)
            return attributes
        }
        retryButton.configuration = retry
        retryButton.accessibilityIdentifier = "share.retry"
        // A medium capsule, a finger's height at the least (the medium size alone is 34 pt).
        let retryHeight = retryButton.heightAnchor.constraint(greaterThanOrEqualToConstant: Metrics.tapTarget).withPriority(.required - 1)
        retryHeight.isActive = true
        footRows.append(retryHeight)
        retryButton.isHidden = true
        retryButton.addAction(UIAction { [weak self] _ in self?.primaryAction() }, for: .primaryActionTriggered)
        laterButton.configuration?.title = Self.sendLaterTitle
        laterButton.configuration?.titleLineBreakMode = .byWordWrapping
        laterButton.configuration?.titleAlignment = .center
        laterButton.configuration?.buttonSize = .large
        laterButton.accessibilityIdentifier = "share.later"
        laterButton.isHidden = true
        laterButton.addAction(UIAction { [weak self] _ in self?.sendLater() }, for: .primaryActionTriggered)

        for v in [savesRow, noteRow, noteLine, retryButton, laterButton] as [UIView] { footStack.addArrangedSubview(v) }
        noteRow.isHidden = true
        footStack.axis = .vertical
        footStack.spacing = Spacing.s
        footStack.translatesAutoresizingMaskIntoConstraints = false
        composer.addSubview(footStack)
        footOpen = [
            composer.topAnchor.constraint(equalTo: footStack.topAnchor, constant: -Spacing.m),
            footStack.bottomAnchor.constraint(equalTo: view.keyboardLayoutGuide.topAnchor, constant: -Spacing.s),
        ]
        // No foot: the body runs to the keyboard (or the home indicator).
        footGone = composer.topAnchor.constraint(equalTo: view.keyboardLayoutGuide.topAnchor)
        NSLayoutConstraint.activate(footOpen + [
            composer.topAnchor.constraint(equalTo: grid.bottomAnchor),
            composer.leadingAnchor.constraint(equalTo: card.leadingAnchor),
            composer.trailingAnchor.constraint(equalTo: card.trailingAnchor),
            composer.bottomAnchor.constraint(equalTo: card.bottomAnchor),
            line.topAnchor.constraint(equalTo: composer.topAnchor),
            line.leadingAnchor.constraint(equalTo: composer.leadingAnchor),
            line.trailingAnchor.constraint(equalTo: composer.trailingAnchor),
            line.heightAnchor.constraint(equalToConstant: ShareChoices.hairline),
            footStack.leadingAnchor.constraint(equalTo: card.readableContentGuide.leadingAnchor),
            footStack.trailingAnchor.constraint(equalTo: card.readableContentGuide.trailingAnchor),
        ])
        footStack.isHidden = true
        setFootShown(false)
    }

    /// The foot's rows (the two saves, the note's field) share one height, the tap target's at the
    /// default text size and growing with it, so the note taking the saves' place moves nothing.
    private var footRows: [NSLayoutConstraint] = []
    private var noteHeight: NSLayoutConstraint!
    private var plateSide: NSLayoutConstraint!

    private func sizeFootRows() {
        let metrics = UIFontMetrics(forTextStyle: .body)
        let row = ceil(metrics.scaledValue(for: Metrics.tapTarget, compatibleWith: traitCollection))
        for constraint in footRows where constraint.constant != row { constraint.constant = row }
        let noteHeightValue = ceil(metrics.scaledValue(for: ShareChoices.noteMinHeight, compatibleWith: traitCollection))
        if noteHeight.constant != noteHeightValue { noteHeight.constant = noteHeightValue }
        plateSide.constant = noteHeightValue - 2 * ShareChoices.plateInset
        noteRow.layer.cornerRadius = plateSide.constant / 2 + ShareChoices.plateInset
    }

    /// The foot's content, or none: with none, the body runs to the keyboard's top.
    private func setFootShown(_ shown: Bool) {
        guard footStack.isHidden == shown || footGone.isActive == shown else { return }
        footStack.isHidden = !shown
        composer.subviews.first?.isHidden = !shown // the hairline
        if shown {
            footGone.isActive = false
            NSLayoutConstraint.activate(footOpen)
        } else {
            NSLayoutConstraint.deactivate(footOpen)
            footGone.isActive = true
        }
    }

    /// Four faces to a phone's row (five on the widest), two at the accessibility sizes, more on
    /// a wide card: from the grid's own width (`ShareGrid.Card`).
    private func makeLayout() -> UICollectionViewLayout {
        UICollectionViewCompositionalLayout { section, environment in
            if section == 0 {
                let size = NSCollectionLayoutSize(widthDimension: .fractionalWidth(1), heightDimension: .estimated(120))
                return NSCollectionLayoutSection(group: .vertical(layoutSize: size, subitems: [NSCollectionLayoutItem(layoutSize: size)]))
            }
            let accessible = environment.traitCollection.preferredContentSizeCategory.isAccessibilityCategory
            let width = environment.container.effectiveContentSize.width - 2 * Spacing.l
            let columns = ShareGrid.columns(width: width, accessible: accessible, narrowest: ShareGrid.Card.minColumnWidth)
            // Each column an equal share of the row; the gap between faces is each item's own
            // inset, half on either side, so the outer faces sit on the margins less half a gap.
            let item = NSCollectionLayoutItem(layoutSize: .init(widthDimension: .fractionalWidth(1 / CGFloat(columns)), heightDimension: .estimated(96)))
            item.contentInsets = .init(top: 0, leading: Spacing.xs, bottom: 0, trailing: Spacing.xs)
            let row = NSCollectionLayoutGroup.horizontal(
                layoutSize: .init(widthDimension: .fractionalWidth(1), heightDimension: .estimated(96)), subitems: [item]
            )
            let grid = NSCollectionLayoutSection(group: row)
            grid.interGroupSpacing = ShareGrid.Card.rowSpacing
            grid.contentInsets = .init(top: Spacing.l, leading: Spacing.l - Spacing.xs, bottom: Spacing.l, trailing: Spacing.l - Spacing.xs)
            return grid
        }
    }

    /// The notice, the link, the hint, the search field and the no-match line: the grid's first
    /// item, so it sizes itself at every text size and scrolls with the faces.
    private let top = UIStackView()

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        let wantsSearch = searchWanted
        if searchHolder.isHidden == wantsSearch {
            searchHolder.isHidden = !wantsSearch
            grid.collectionViewLayout.invalidateLayout()
        }
        // The body's height comes from the grid's laid-out content, which a new height can change
        // (faces measured, not estimated): a few passes settle it in this one layout, so the card
        // is drawn at its height from its first frame.
        guard fitting < ShareChoices.fitPasses, fitBody() else { return }
        fitting += 1
        view.layoutIfNeeded()
        fitting -= 1
    }

    /// The layout passes `viewDidLayoutSubviews` is inside of, to settle the body's height.
    private var fitting = 0

    override func viewIsAppearing(_ animated: Bool) {
        super.viewIsAppearing(animated)
        // Before its content is laid out the card waits below the screen and the host app is not
        // dimmed yet (`arrive` brings both). A load that takes longer than a moment does not hold
        // the card back: it rises with what it has and takes its height when the rest comes.
        guard !arrived, moves else { return }
        card.transform = CGAffineTransform(translationX: 0, y: view.bounds.height)
        dim.alpha = 0
        Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(ShareChoices.arriveAtLatestMs))
            self?.arrive()
        }
    }

    /// The body as tall as what it holds: the link and the faces (or the one line of a state
    /// with no faces), so a few friends make a short card. While the search field is in use the
    /// card takes all the room it has, so the faces it finds are not squeezed above the keyboard.
    /// Returns whether the height changed.
    @discardableResult
    private func fitBody() -> Bool {
        guard view.bounds.height > 0 else { return false }
        let wanted: CGFloat
        if expanded {
            wanted = view.bounds.height
        } else if grid.isHidden {
            let width = status.bounds.width > 0 ? status.bounds.width : card.readableContentGuide.layoutFrame.width
            wanted = status.fittingHeight(width: width) + 2 * Spacing.xl
        } else {
            // The grid is laid out after this view's own pass: lay it out now (it has its frame),
            // so its content's height is the faces measured at this width, not nothing.
            grid.layoutIfNeeded()
            wanted = grid.collectionViewLayout.collectionViewContentSize.height
        }
        let height = max(ShareChoices.bodyMinimum, ceil(wanted))
        guard abs(bodyHeight.constant - height) > 0.5 else { return false }
        bodyHeight.constant = height
        view.setNeedsLayout()
        return true
    }

    /// The search field is in use: it has the keyboard or a query.
    private var expanded: Bool {
        search.searchTextField.isFirstResponder || !(search.text ?? "").isEmpty
    }

    /// The search field shows once the faces pass three rows of the grid (so it is never a row
    /// of its own above a few friends), and while it holds a query.
    private var searchWanted: Bool {
        guard hasPicker else { return false }
        if !(search.text ?? "").isEmpty { return true }
        let accessible = traitCollection.preferredContentSizeCategory.isAccessibilityCategory
        let width = (grid.bounds.width > 0 ? grid.bounds.width : view.bounds.width) - 2 * Spacing.l
        let columns = ShareGrid.columns(width: width, accessible: accessible, narrowest: ShareGrid.Card.minColumnWidth)
        return targets.count > columns * ShareChoices.rowsBeforeSearch
    }

    /// The card rises from the foot of the screen once its content is laid out, so it arrives
    /// at its own height. Under Reduce Motion it fades in where it rests.
    private func arrive() {
        guard !arrived, !closing else { return }
        arrived = true
        view.layoutIfNeeded()
        guard moves, view.window != nil else {
            card.transform = .identity
            dim.alpha = 1
            return
        }
        if Motion.prefersCrossfade {
            card.transform = .identity
            card.alpha = 0
            UIView.animate(withDuration: Motion.crossfadeDuration) {
                self.card.alpha = 1
                self.dim.alpha = 1
            }
        } else {
            card.transform = CGAffineTransform(translationX: 0, y: card.bounds.height)
            UIView.animate(Motion.surfaceArrive) {
                self.card.transform = .identity
                self.dim.alpha = 1
            }
        }
    }

    /// The card goes down (fades under Reduce Motion) with the dim, then the extension ends.
    private func leave(_ done: Bool) {
        closing = true
        view.isUserInteractionEnabled = false
        view.endEditing(true)
        guard !ended else { return }
        ended = true
        guard moves, view.window != nil else { return close(done) }
        let gone = {
            self.dim.alpha = 0
            if Motion.prefersCrossfade {
                self.card.alpha = 0
            } else {
                self.card.transform = CGAffineTransform(translationX: 0, y: self.card.bounds.height + self.view.safeAreaInsets.bottom)
            }
        }
        if Motion.prefersCrossfade {
            UIView.animate(withDuration: Motion.crossfadeDuration, animations: gone) { _ in self.close(done) }
        } else {
            // A Core Animation spring (the same curve as `Motion.surfaceLeave`), not the SwiftUI
            // animation: that one's completion never came once in a few loaded test runs
            // (ShareSheetTests.testTheCardClosesOnce waited 30 s for it, ci-green-3), as other
            // SwiftUI-bridged animations in Plain never closed, and without it the extension never
            // ends. A UIKit spring's completion comes when it ends or is cut short.
            UIView.animate(
                springDuration: Motion.surfaceLeaveSpring.duration, bounce: Motion.surfaceLeaveSpring.bounce,
                initialSpringVelocity: 0, delay: 0, options: [.beginFromCurrentState], animations: gone
            ) { _ in self.close(done) }
        }
    }

    /// The card follows a finger down from its header, 1:1; let go past a quarter of its height
    /// (or flicked down) it goes, as Cancel; otherwise it springs back.
    @objc private func drag(_ pan: UIPanGestureRecognizer) {
        guard canDismiss else { return }
        let down = max(0, pan.translation(in: view).y)
        let height = max(card.bounds.height, 1)
        switch pan.state {
        case .changed:
            card.transform = CGAffineTransform(translationX: 0, y: down)
            dim.alpha = 1 - min(1, down / height)
        case .ended, .cancelled:
            let velocity = pan.velocity(in: view).y
            if pan.state == .ended, down > height * ShareChoices.dragCommit || velocity > ShareChoices.dragFlick {
                dismiss(by: "swipe")
            } else {
                Motion.animate(Motion.cardReturn) {
                    self.card.transform = .identity
                    self.dim.alpha = 1
                }
            }
        default:
            break
        }
    }

    /// The outcome shows: Cancel has nothing left to cancel and steps back (its place stays, so
    /// the header does not move).
    private func endHeader() {
        cancelButton.isEnabled = false
        UIView.animate(withDuration: view.window == nil ? 0 : Motion.crossfadeDuration) { self.cancelButton.alpha = 0 }
    }

    /// Nothing under way: Cancel, the dim and the swipe can close the card.
    private var canDismiss: Bool { !sending && !closing && phase != .done }
    /// Cancel or an outcome has begun to close the card: nothing starts again, and nothing
    /// brings the card back (a late load, a second Cancel).
    private var closing = false
    /// The extension's end (`close`) has been asked for: once only.
    private var ended = false

    /// Cancel, a tap above the card, or a swipe down.
    private func dismiss(by how: String) {
        guard canDismiss else { return }
        Signposts.signposter.emitEvent(Signposts.messagesShareDismiss, "\(how)")
        cancel()
    }

    override func accessibilityPerformEscape() -> Bool {
        guard canDismiss else { return false }
        dismiss(by: "cancel")
        return true
    }

    // MARK: State

    private func load() async {
        if let input { content = input } else { content = await SharedInput.read(extensionContext?.inputItems ?? []) }
        preview.show(content)
        // The snapshot is read and verified off the main thread.
        let source = source
        let (state, settingUp) = await Task.detached(priority: .userInitiated) {
            (source?.state() ?? .signedOut, Self.readSettingUp())
        }.value
        isSettingUp = settingUp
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
        // The card rises at the height of what it holds, the faces' names and photos laid out.
        view.setNeedsLayout()
        view.layoutIfNeeded()
        arrive()
        if let openInterval { Signposts.signposter.endInterval(Signposts.messagesShareOpen, openInterval) }
        openInterval = nil
        // With no recents there is nothing to tap: nothing takes focus either, the empty state says why.
    }

    /// A web link can be kept (Read Later, Add to Favorites), signed in or not.
    private var canSave: Bool { saves != nil && content.url.map(ShareSaveInbox.canHold) == true }
    /// There is someone to send to: the faces, the search field and Send.
    private var hasPicker: Bool { phase == .ready && !targets.isEmpty && !content.isEmpty }

    /// Why there is nobody to send to, in the people's place, with its symbol; nil with the
    /// picker, or when the line above the link already says it.
    private var hintLine: (text: String, symbol: String)? {
        switch phase {
        case .signedOut: (isSettingUp ? Self.settingUpLine : Self.signedOutLine, Glyph.passport.rawValue)
        case .ended(.signInAgain): (Self.signInAgain, Self.signInAgainSymbol)
        case .ended(.banned): (ShareSession.bannedLine, Glyph.block.rawValue)
        case .ready where targets.isEmpty && notice.isHidden: (Self.noOneYet, Glyph.messages.rawValue)
        case .loading, .ready, .done: nil
        }
    }

    /// Each control shows only in the state it works in (docs/state-rules.md).
    private func render() {
        let empty = content.isEmpty
        // At accessibility text sizes the header holds Cancel only.
        titleLabel.isHidden = traitCollection.preferredContentSizeCategory.isAccessibilityCategory
        layoutSaves()
        // The outcome is on screen (the check on Send or the save, or the line): nothing redraws it.
        if phase == .done { return }
        let picker = hasPicker
        let picked = picked
        // The link and its choices: the faces when there is someone to send to, and Read Later and
        // Add to Favorites for a link, whatever Messages' state.
        grid.isHidden = phase == .loading || empty || !(picker || canSave)
        let topBefore = [hint.isHidden, searchHolder.isHidden]
        let line = picker || !canSave ? nil : hintLine
        hint.show(line?.text, symbol: line?.symbol)
        searchHolder.isHidden = !searchWanted
        if !picker { noMatch.isHidden = true }
        if topBefore != [hint.isHidden, searchHolder.isHidden] { grid.collectionViewLayout.invalidateLayout() }
        cancelButton.isEnabled = !sending
        // While sending, and while something waits for Try Again, the picks are what was sent.
        let fixed = sending || notSent != nil
        grid.allowsSelection = !fixed
        search.isUserInteractionEnabled = !fixed
        search.alpha = fixed ? Self.fixedAlpha : 1
        note.isEnabled = !fixed
        for case let cell as TargetCell in grid.visibleCells { cell.setLocked(fixed) }

        // The foot: one job per state, in one place.
        // Nobody picked: keep the link (Read Later, Add to Favorites). Keeping it closes the sheet,
        // so never while picks or a send would be dropped by it.
        let composing = picker && !picked.isEmpty
        let saveable = canSave && !composing && notSent == nil
        for button in [readLaterButton, favoriteButton] { button.isEnabled = saveable && !sending }
        // Someone picked: the note with Send inside it. After a send that did not go the note stays,
        // read-only: it is part of what waits. With no note there is no field (an "Add a message"
        // that takes none would be a dead control).
        let noteShown = composing && !(notSent != nil && (note.text ?? "").isEmpty)
        // Send while composing (its wait shows on the plate); after a send that did not go, Try
        // Again or Send Later from Plain is the main button and Send leaves the field.
        sendButton.isHidden = notSent != nil
        var send = sendButton.configuration
        send?.showsActivityIndicator = sending && !saving
        send?.image = UIImage(glyph: .send)
        sendButton.configuration = send
        // The wait keeps the plate's fill (a grey one would read as "can't"); it takes no taps.
        sendButton.isEnabled = !picked.isEmpty
        sendButton.isUserInteractionEnabled = !sending
        // Two picks or more: their count on the plate (the faces may be scrolled or searched away).
        pickCount.text = picked.count > 1 ? " \(picked.count) " : nil
        pickCount.isHidden = picked.count < 2 || sending || notSent != nil
        // The full names: the faces show who, the label says it.
        sendButton.accessibilityLabel = sending && !saving ? String(localized: "Sending") : ShareTargets.sendLabel(picked.map(\.title)) ?? String(localized: "Send")
        LargeContent.show(sendButton, title: String(localized: "Send"), image: UIImage(glyph: .send))
        var retry = retryButton.configuration
        retry?.showsActivityIndicator = sending && notSent != nil
        retry?.title = sending && notSent != nil ? String(localized: "Sending") : notSent?.retry == false ? Self.sendLaterTitle : String(localized: "Try Again")
        retryButton.configuration = retry
        retryButton.isUserInteractionEnabled = !sending
        let foot = {
            self.savesRow.isHidden = !saveable
            self.noteRow.isHidden = !noteShown
            self.retryButton.isHidden = !(composing && self.notSent != nil)
            // While Try Again sends, Send Later from Plain steps back in its place: the card keeps
            // its height through the wait.
            self.laterButton.isHidden = !(self.notSent?.retry == true && self.notSent?.later == true)
            self.laterButton.isEnabled = !self.sending
            self.laterButton.alpha = self.sending ? 0 : 1
            self.noteLine.isHidden = !noteShown || self.notSent != nil || !self.noteWasCut
        }
        // Read Later and Add to Favorites give their place to the note and Send (and back): the
        // same place, a new content, so a crossfade (docs/ui-motion.md §4.2).
        let swaps = savesRow.isHidden == saveable || noteRow.isHidden == noteShown
        if !noteShown, note.isFirstResponder { note.resignFirstResponder() }
        if swaps, arrived, view.window != nil {
            UIView.transition(with: footStack, duration: Motion.crossfadeDuration, options: [.transitionCrossDissolve, .allowUserInteraction], animations: foot)
        } else {
            foot()
        }
        setFootShown(!(savesRow.isHidden && noteRow.isHidden && retryButton.isHidden && laterButton.isHidden))
        // The states with no link to stand on: one line in the middle, and Cancel.
        guard grid.isHidden else { return status.show(nil) }
        switch phase {
        case .loading:
            status.show(nil)
        case .ready where empty:
            status.show(.init(symbol: Glyph.copyLink.rawValue, text: String(localized: "Plain can send links and text."), action: nil))
        case .signedOut:
            // Shared text: nothing to keep it in, only a chat.
            status.show(.init(symbol: Glyph.passport.rawValue, text: isSettingUp ? Self.settingUpLine : Self.signedOutLine, action: nil))
        case .ended(.signInAgain):
            // The session ended on the server: Plain's Passport has Sign In Again.
            status.show(.init(symbol: Self.signInAgainSymbol, text: Self.signInAgain, action: nil))
        case .ended(.banned):
            status.show(.init(symbol: Glyph.block.rawValue, text: ShareSession.bannedLine, action: nil))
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
        closing = true
        guard notSent != nil, let source else { return leave(false) }
        // The sheet closes only once the records are gone: the extension may be ended the moment
        // it closes, and a record still there would go to Plain.
        view.isUserInteractionEnabled = false
        sendTask = Task { [weak self] in
            await Task.detached(priority: .userInitiated) { source.discardKept() }.value
            self?.leave(false)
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
        UIAccessibility.post(notification: .announcement, argument: String(localized: "Sending"))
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
        // a full phone); a request not accepted or a key to check only Plain can settle. Send
        // Later is offered only when every pick still waiting has its record in the sheet: one
        // that failed before its record was written has nothing to hand to Plain, and Send
        // Later would leave it behind with "Saved" (bug audit D6).
        let later = !picks.isEmpty && picks.ids.allSatisfy(result.kept.contains)
        notSent = kept.isEmpty ? nil : (
            retry: !later || result.failed.contains { [.offline, .needsPlain, .notSaved].contains($0.reason) }, later: later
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

    /// Every pick has it: the button that sent turns its wait into a check (the plate's arrow, or
    /// Try Again after a send that did not go), the phone marks it, and the card goes back to the
    /// app it came from. Nothing on the card moves.
    private func sent() {
        phase = .done
        // Try Again sent it: its own place shows the check; Send Later from Plain under it steps
        // back without giving up its room.
        let button: UIButton = retryButton.isHidden ? sendButton : retryButton
        if !retryButton.isHidden {
            laterButton.isEnabled = false
            laterButton.alpha = 0
        }
        notSent = nil
        notice.show(nil)
        endHeader()
        grid.allowsSelection = false
        note.isEnabled = false
        // Still the accent fill, no longer a button.
        button.isEnabled = true
        button.isUserInteractionEnabled = false
        button.accessibilityLabel = String(localized: "Sent")
        var done = button.configuration
        done?.showsActivityIndicator = false
        done?.image = UIImage(systemName: Self.sentSymbol)
        if button === retryButton {
            done?.title = String(localized: "Sent")
            done?.imagePadding = Spacing.s
        }
        if view.window != nil {
            UIView.animate(Motion.orCrossfade(Motion.quick), changes: {
                button.configuration = done
                button.layoutIfNeeded()
            })
        } else {
            button.configuration = done
        }
        // Once, for a step the person waited for (docs/ui-motion.md §2.4).
        if !UIAccessibility.isReduceMotionEnabled { button.imageView?.addSymbolEffect(.bounce, options: .nonRepeating) }
        Haptic.success.playOutcome(in: view)
        UIAccessibility.post(notification: .announcement, argument: String(localized: "Sent"))
        Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(UIAccessibility.isVoiceOverRunning ? ShareChoices.sentHoldVoiceOverMs : ShareChoices.sentHoldMs))
            self?.leave(true)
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
            let handed = await Task.detached(priority: .userInitiated) { source.sendLater() }.value
            guard let self else { return }
            self.sending = false
            // Nothing was handed to Plain: the sheet never says it was saved. Try Again stays.
            guard handed > 0 else {
                self.notSent = (retry: true, later: false)
                return self.render()
            }
            self.notSent = nil
            self.finish(symbol: Glyph.waiting.rawValue, text: String(localized: "Saved. Open Plain to send it."), tinted: false, quiet: true)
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
            self.saved(place)
        }
    }

    /// Kept: the button that did it says where the page went, in the accent, its symbol filled
    /// with one bounce ("Added to Reading List", the app's own words), and takes the foot's whole
    /// width (the other goes), so the words fit on one line. The card stays its size and goes
    /// back to the app after `savedHoldMs`.
    private func saved(_ place: ShareSave.Place) {
        phase = .done
        notice.show(nil)
        endHeader()
        grid.allowsSelection = false
        let (button, other) = place == .readingList ? (readLaterButton, favoriteButton) : (favoriteButton, readLaterButton)
        var done = button.configuration
        done?.title = Self.savedLine(place)
        done?.image = UIImage(systemName: place == .readingList ? "eyeglasses" : "star.fill")
        done?.baseForegroundColor = Palette.accentOnPaper
        button.isEnabled = true
        button.isUserInteractionEnabled = false
        button.accessibilityTraits.insert(.selected)
        other.isEnabled = false
        // Side by side, the line takes the row (the other goes); one under the other, the other
        // fades in its place, so the card keeps its height either way.
        let stacked = savesRow.axis == .vertical
        let change = {
            if stacked { other.alpha = 0 } else { other.isHidden = true }
            button.configuration = done
        }
        if view.window != nil {
            UIView.transition(with: savesRow, duration: Motion.crossfadeDuration, options: [.transitionCrossDissolve], animations: change)
        } else {
            change()
        }
        if !UIAccessibility.isReduceMotionEnabled { button.imageView?.addSymbolEffect(.bounce, options: .nonRepeating) }
        Haptic.success.playOutcome(in: view)
        UIAccessibility.post(notification: .announcement, argument: Self.savedLine(place))
        Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(UIAccessibility.isVoiceOverRunning ? ShareChoices.doneHoldVoiceOverMs : ShareChoices.savedHoldMs))
            self?.leave(true)
        }
    }

    /// Says what happened, once, and closes. It never promises a delivery time.
    /// `hold`: how long it stays (ms), and under VoiceOver; nil by the length of what it says.
    private func finish(symbol: String, text: String, tinted: Bool = true, quiet: Bool = false, hold custom: (Int, Int)? = nil) {
        phase = .done
        view.endEditing(true)
        grid.isHidden = true
        setFootShown(false)
        endHeader()
        notice.show(nil)
        status.show(.init(symbol: symbol, text: text, action: nil), tinted: tinted)
        // The card takes the line's height (in place under Reduce Motion).
        if view.window != nil {
            Motion.animate(Motion.content, crossfading: card) { self.fitBody(); self.view.layoutIfNeeded() }
        }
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
            self?.leave(true)
        }
    }

    // MARK: Picker

    /// Section 0 is the link and the search field; section 1 the conversations.
    static let targetsSection = 1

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
        let pixels = ShareGrid.Card.avatarSide * max(traitCollection.displayScale, 1)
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

    /// A face half under the card's foot scrolls up into sight, so the pick is seen whole (the
    /// accessibility sizes, where a row of faces is taller than the room left).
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
        noMatch.text = String(localized: "No one matches “\(query)”.")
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

    /// The search field in use: the card takes all its room (the faces it finds are not
    /// squeezed above the keyboard) and the link scrolls away, so the field leads.
    func searchBarTextDidBeginEditing(_ searchBar: UISearchBar) {
        resize()
        guard let holder = search.superview else { return }
        let farthest = grid.contentSize.height + grid.adjustedContentInset.bottom - grid.bounds.height
        let top = min(holder.convert(holder.bounds, to: grid).minY - Spacing.s - grid.adjustedContentInset.top, farthest)
        if grid.contentOffset.y < top {
            grid.setContentOffset(CGPoint(x: 0, y: top), animated: !UIAccessibility.isReduceMotionEnabled)
        }
    }

    /// Done searching with nothing typed: the card goes back to its content's height.
    func searchBarTextDidEndEditing(_ searchBar: UISearchBar) { resize() }

    /// The card grows or shrinks to its body's new height on `Motion.content` (in place under
    /// Reduce Motion).
    private func resize() {
        guard arrived, view.window != nil else { return view.setNeedsLayout() }
        Motion.animate(Motion.content, crossfading: card) {
            self.fitBody()
            self.view.layoutIfNeeded()
        }
    }

    // MARK: The note's length (review M7)

    static let noteCut = String(localized: "Your note was shortened to fit.")
    static let sendLaterTitle = String(localized: "Send Later from Plain")
    /// The search field while the picks are fixed: there, and plainly not in use.
    static let fixedAlpha: CGFloat = 0.4
    /// Signed out of Messages: what sending needs (an extension cannot open Plain).
    /// In the fewest words that still say what to do and where: the extension cannot sign in or
    /// open Plain (owner, 2026-12-09: no explanatory hints).
    static let signedOutLine = String(localized: "Sign in to Messages in Plain to send.")
    /// Signed in, Messages still setting up on this phone (key-recovery-design §3, J19).
    static let settingUpLine = String(localized: "Finish setting up Messages in Plain.")
    /// Plain leaves this mark while the phone is signed in and setting up. Read off the main
    /// thread, with the session.
    nonisolated static func readSettingUp() -> Bool {
        guard let files = MessagesSharedEnvironment.current()?.files else { return false }
        return FileManager.default.fileExists(atPath: files.settingUp.path)
    }
    /// The session ended on the server.
    static let signInAgain = String(localized: "Sign in again in Plain to send.")
    static let signInAgainSymbol = "person.crop.circle.badge.exclamationmark"
    /// Send's plate once every pick has it.
    static let sentSymbol = "checkmark"
    /// A save that could not be written.
    /// Space is named only when the system said it ran out; otherwise just try again.
    nonisolated static func notSavedLine(_ error: any Error) -> String {
        let full = (error as? CocoaError)?.code == .fileWriteOutOfSpace
            || (error as NSError).domain == NSPOSIXErrorDomain && [Int(ENOSPC), Int(EDQUOT)].contains((error as NSError).code)
        return full ? String(localized: "Couldn't save this. Free up space, then try again.") : String(localized: "Couldn't save this. Try again.")
    }
    /// The two saves' names: the page sheet's "Read Later", the keyboard's "Add to Favorites".
    static func saveTitle(_ place: ShareSave.Place) -> String {
        place == .readingList ? String(localized: "Read Later") : String(localized: "Add to Favorites")
    }
    /// Where the page went, as the app's own toasts say it.
    static func savedLine(_ place: ShareSave.Place) -> String {
        place == .readingList ? String(localized: "Added to Reading List") : String(localized: "Added to Favorites")
    }
    /// The sheet with nobody to list: Plain writes the list the extension reads.
    static let noOneYet = String(localized: "Open Plain to load your friends.")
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
        render()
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
    /// Hands what was kept to Plain's outbox; returns how many records went.
    func sendLater() -> Int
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
    /// Decoded faces kept at once: over a hundred at the grid's size (56 pt at 3x, 113 KB each),
    /// far inside the extension's 60 MB budget (messages-placement.md §4); more are decoded again.
    static let avatarCacheBytes = 16 * 1024 * 1024
    /// Equal inset between Send's plate and the note field's top, bottom and trailing edges.
    static let plateInset: CGFloat = 5
    /// One-line note field height: the tap target's 44 pt (`Metrics.tapTarget`, written out because
    /// `ShareChoices` is not main-actor isolated), so every foot row shares one height.
    static let noteMinHeight: CGFloat = 44
    /// Send's plate inside the note's field: a 34 pt circle at the default text size, concentric with `noteMinHeight`.
    static let plate: CGFloat = noteMinHeight - 2 * plateInset
    /// Note field corner radius, concentric with Send (inner radius = outer radius − inset).
    static let noteRadius: CGFloat = plate / 2 + plateInset
    /// The hairline Plain's paper sheets draw between rows (here, over the card's foot).
    static let hairline: CGFloat = 0.5
    /// The card's top corners: the radius of Plain's own bottom sheets (the page sheet's
    /// `Radius.large * 2`), so it reads as a Plain sheet over the host app.
    static let cardRadius: CGFloat = 20
    /// The least of the host app kept in sight above the card, under its status bar: enough to
    /// read as a sheet over the app (the system leaves about as much above a large sheet).
    static let cardTopGap: CGFloat = 12
    /// The grabber at the card's top edge: the system sheet's size, so a swipe down reads as
    /// possible without a word.
    static let grabber = CGSize(width: 36, height: 5)
    /// The header's height under the grabber: Cancel's 44 pt touch area and a little air.
    static let headerHeight: CGFloat = 48
    /// The link's symbol plate: the size of a site icon tile in a row.
    static let linkPlate: CGFloat = 36
    /// A title takes up to two lines, then "…": the link is a header here, not the content.
    static let titleLines = 2
    /// The body's height before its content is laid out, and its least: the line of a state
    /// with no faces, with room around it.
    static let bodyAtOpen: CGFloat = 160
    static let bodyMinimum: CGFloat = 96
    /// The search field shows once the faces pass this many rows of the grid: up to it, every
    /// face is in sight at once and a field would be a row of its own for nothing.
    static let rowsBeforeSearch = 3
    /// A swipe down on the header closes the card past this share of its height, or faster than
    /// `dragFlick` (pt/s): the zoom's swipe rule (docs/ui-motion.md §4.1), for a sheet.
    static let dragCommit: CGFloat = 0.28
    static let dragFlick: CGFloat = 500
    /// The card rises with what it has if its content takes longer than this to read: the share
    /// sheet's tap is answered at once (reading the link and the friends takes a few ms).
    static let arriveAtLatestMs = 350
    /// Layout passes that may follow a new body height in one layout: the grid measures the faces
    /// a taller body shows, which can change its content's height once more.
    static let fitPasses = 3
    /// The pick count's badge on Send's plate: a caption-size number on the accent, a white ring
    /// to part it from the plate.
    static let countSide: CGFloat = 18
    static let countFont: CGFloat = 11
    static let countRing: CGFloat = 1.5
}

private extension NSLayoutConstraint {
    func withPriority(_ p: UILayoutPriority) -> NSLayoutConstraint {
        priority = p
        return self
    }
}
