#if os(iOS)
import BrowserCore
import DesignSystem
import Messages
import MessagesCore
import PerfSignposts
import Observation
import UIKit

/// A person's or a group's round picture: the photo, else the initial on a wash that is the same
/// for the same person everywhere, or the group glyph. Without `person.avatar` it follows
/// `ProfilePhotos` by itself. Plain Team wears the app icon the person chose, as a rounded square.
final class ChatAvatarView: UIView {
    private let imageView = AvatarImageView()
    private let label = UILabel()
    private let glyph = UIImageView()
    private var shown: UUID?
    private var shownPhoto: String?
    private var person: ChatPerson?
    /// Its photo is looked up by the conversation's id.
    private var group: ChatSummary?
    private var observing = false
    private let teamPicture: PlainTeamPicture
    /// Set while this is Plain Team's avatar.
    private(set) var shownIcon: AppIconChoice?
    private var photoSource: (data: Data?, file: ProfilePhotoFile?) = (nil, nil)
    /// The sharper decode on its way, as "<photo>@<pixels>".
    private var sharpening: String?
    private var shownPixels = 0

    override convenience init(frame: CGRect) { self.init(frame: frame, teamPicture: .shared) }

    init(frame: CGRect, teamPicture: PlainTeamPicture) {
        self.teamPicture = teamPicture
        super.init(frame: frame)
        clipsToBounds = true
        imageView.contentMode = .scaleAspectFill
        label.textAlignment = .center
        label.textColor = Palette.ink
        label.adjustsFontSizeToFitWidth = true
        glyph.contentMode = .center
        glyph.tintColor = Palette.ink
        for view in [label, glyph, imageView] { addSubview(view) }
        isAccessibilityElement = false
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func show(_ person: ChatPerson) {
        self.person = person
        group = nil
        observePhotos()
        if let icon = teamPicture.icon(for: person.id) { return showIcon(icon, of: person.id) }
        if shownIcon != nil { leaveIcon() }
        // The name can change under the same person (the handle first, then the profile's name).
        let initial = person.name.first.map { String($0).uppercased() } ?? "?"
        let file = person.avatar == nil ? ProfilePhotos.shared.file(for: person.id.uuidString) : nil
        let photo = person.avatar.map(AvatarImages.key(for:)) ?? file?.id
        guard shown != person.id || label.text != initial || shownPhoto != photo else { return }
        let samePerson = shown == person.id
        let samePhoto = samePerson && shownPhoto == photo
        shown = person.id
        shownPhoto = photo
        photoSource = (person.avatar, file)
        backgroundColor = MessagesDesign.avatarTint(for: person.id)
        glyph.isHidden = true
        label.isHidden = false
        label.text = initial
        guard let photo else {
            imageView.image = nil
            return
        }
        // Only the name changed.
        if samePhoto, imageView.image != nil { return }
        let pixels = AvatarImages.pixels(for: bounds.width)
        if let ready = AvatarImages.shared.cached(photo, pixels: pixels) {
            imageView.image = ready.image
            shownPixels = ready.pixels
            sharpen()
            return
        }
        if !samePerson { imageView.image = nil }
        let data = person.avatar
        Task { [weak self] in
            let image: UIImage? = if let data {
                await AvatarImages.shared.image(data: data, key: photo, pixels: pixels)
            } else if let file {
                await AvatarImages.shared.image(file: file, pixels: pixels)
            } else {
                nil
            }
            guard let self, self.shownPhoto == photo, let image else { return }
            self.shownPixels = pixels
            UIView.transition(with: self.imageView, duration: Motion.crossfadeDuration, options: .transitionCrossDissolve) {
                self.imageView.image = image
            }
        }
    }

    func show(_ summary: ChatSummary) {
        if !summary.isGroup, let person = summary.people.first {
            group = nil
            return show(person)
        }
        person = nil
        group = summary
        observePhotos()
        if shownIcon != nil { leaveIcon() }
        let file = ProfilePhotos.shared.file(forGroup: summary.id.uuidString)
        guard shown != summary.id || shownPhoto != file?.id || glyph.image == nil else { return }
        let sameGroup = shown == summary.id
        shown = summary.id
        shownPhoto = file?.id
        photoSource = (nil, file)
        backgroundColor = MessagesDesign.avatarTint(for: summary.id)
        label.isHidden = true
        glyph.isHidden = false
        glyph.image = UIImage(systemName: "person.2.fill")
        guard let file else {
            if sameGroup, imageView.image != nil, window != nil {
                UIView.transition(with: imageView, duration: Motion.crossfadeDuration, options: .transitionCrossDissolve) { self.imageView.image = nil }
            } else {
                imageView.image = nil
            }
            return
        }
        let pixels = AvatarImages.pixels(for: bounds.width)
        if let ready = AvatarImages.shared.cached(file.id, pixels: pixels), !sameGroup || window == nil {
            imageView.image = ready.image
            shownPixels = ready.pixels
            sharpen()
            return
        }
        // A new photo of the same group fades over the one before.
        if !sameGroup { imageView.image = nil }
        let photo = file.id
        Task { [weak self] in
            let image = await AvatarImages.shared.image(file: file, pixels: pixels)
            guard let self, self.shownPhoto == photo, self.group?.id == summary.id, let image else { return }
            self.shownPixels = pixels
            UIView.transition(with: self.imageView, duration: Motion.crossfadeDuration, options: .transitionCrossDissolve) {
                self.imageView.image = image
            }
        }
    }

    /// A smaller decode shown in a view that wants the photo's own size (a header, a pinned face before
    /// its first layout): the sharper one replaces it in place, with no fade.
    private func sharpen() {
        guard bounds.width > 0, shownIcon == nil, let photo = shownPhoto, imageView.image != nil else { return }
        let pixels = AvatarImages.pixels(for: bounds.width)
        guard shownPixels < pixels else { return }
        let wanted = "\(photo)@\(pixels)"
        guard sharpening != wanted else { return }
        sharpening = wanted
        let source = photoSource
        Task { [weak self] in
            let image: UIImage? = if let data = source.data {
                await AvatarImages.shared.image(data: data, key: photo, pixels: pixels)
            } else if let file = source.file {
                await AvatarImages.shared.image(file: file, pixels: pixels)
            } else {
                nil
            }
            guard let self, self.sharpening == wanted else { return }
            self.sharpening = nil
            guard self.shownPhoto == photo, self.imageView.image != nil, let image else { return }
            self.shownPixels = pixels
            self.imageView.image = image
        }
    }

    private func showIcon(_ icon: AppIconChoice, of id: UUID) {
        guard shownIcon != icon || shown != id else { return }
        let changed = shownIcon != nil && shown == id
        shown = id
        shownIcon = icon
        shownPhoto = nil
        backgroundColor = .clear
        label.isHidden = true
        glyph.isHidden = true
        setNeedsLayout()
        if let ready = teamPicture.cached(icon) {
            if changed, window != nil {
                UIView.transition(with: imageView, duration: Motion.crossfadeDuration, options: .transitionCrossDissolve) { self.imageView.image = ready }
            } else {
                imageView.image = ready
            }
            return
        }
        if !changed { imageView.image = nil }
        Task { [weak self] in
            guard let image = await self?.teamPicture.image(icon), let self, self.shownIcon == icon, self.shown == id else { return }
            UIView.transition(with: self.imageView, duration: Motion.crossfadeDuration, options: .transitionCrossDissolve) {
                self.imageView.image = image
            }
        }
    }

    var initialForTest: String? { label.isHidden ? nil : label.text }
    #if DEBUG
    /// Every change of the picture, in order: "photo" or "clear", with " fade" when it crossfades.
    var drawsForTest: [String] { imageView.drawsForTest }
    /// Animations on the avatar's own layers.
    var animationsForTest: [String] {
        [layer, imageView.layer, label.layer].flatMap { $0.animationKeys() ?? [] }
    }
    #endif
    var photoKeyForTest: String? { shownPhoto }
    var imageForTest: UIImage? { imageView.image }

    private func leaveIcon() {
        shownIcon = nil
        shown = nil
        shownPhoto = nil
        imageView.image = nil
        setNeedsLayout()
    }

    private func observePhotos() {
        guard !observing else { return }
        observing = true
        withObservationTracking {
            _ = ProfilePhotos.shared.files
            _ = teamPicture.icon
            _ = teamPicture.accountID
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.observing = false
                if let person = self.person { self.show(person) } else if let group = self.group { self.show(group) }
            }
        }
    }

    /// Zero until its first layout.
    private var laidOutSize = CGSize.zero

    override func layoutSubviews() {
        super.layoutSubviews()
        let place = { [self] in
            if shownIcon != nil {
                layer.cornerCurve = .continuous
                layer.cornerRadius = bounds.width * FixedChoices.plainTeamAvatarCornerShare
            } else {
                layer.cornerCurve = .circular
                layer.cornerRadius = bounds.width / 2
            }
            for view in [label, glyph, imageView] { view.frame = bounds }
        }
        // A first layout is never animated: inside an animation (Info's tab change rebuilds its cells in a
        // crossfade) the photo would slide out of its corner as a square. Later size changes move with
        // whatever animates them.
        if laidOutSize == .zero {
            UIView.performWithoutAnimation(place)
        } else {
            place()
        }
        if bounds.size != .zero { laidOutSize = bounds.size }
        sharpen()
        label.font = MessagesDesign.avatarInitialFont(side: bounds.width)
        glyph.preferredSymbolConfiguration = GlyphSize.plate(diameter: Double(bounds.width)).configuration
    }

    private static let placeKeys: Set<String> = ["bounds", "position", "cornerRadius"]

    /// The view's own frame takes no animation before its first layout in a window either; a fade or a
    /// scale still plays.
    override func action(for layer: CALayer, forKey event: String) -> (any CAAction)? {
        if layer === self.layer, laidOutSize == .zero, Self.placeKeys.contains(event) { return NSNull() }
        return super.action(for: layer, forKey: event)
    }
}

final class AvatarImageView: UIImageView {
    #if DEBUG
    var drawsForTest: [String] = []
    override var image: UIImage? {
        didSet {
            guard image !== oldValue else { return }
            let fades = layer.animationKeys()?.isEmpty == false || UIView.inheritedAnimationDuration > 0
            drawsForTest.append((image == nil ? "clear" : "photo") + (fades ? " fade" : ""))
        }
    }
    #endif
}

private final class PillLabel: UILabel {
    override func drawText(in rect: CGRect) {
        super.drawText(in: rect.insetBy(dx: 8, dy: 4))
    }
}

/// One row of a conversation: a separator, a notice, or a message. Every frame comes measured
/// (`ChatRowLayout`), so showing a row is assigning frames and strings: no Auto Layout and no text
/// measuring while scrolling.
final class ChatMessageCell: UICollectionViewCell {
    static let reuseID = "chat.message"

    /// Everything that moves with a swipe (the times stay behind, at the trailing edge).
    private let body = UIView()
    /// The message itself: a hold lifts this view and nothing else, so the sender's name and face, the
    /// footer and the seen faces stay in the row. It fills `body`, so its parts keep the row's
    /// coordinates.
    let liftView = LiftView()
    /// The menu shows `liftView` through a portal that keeps it by its centre: a pill that makes the row
    /// taller under the menu would shift the lifted words out of their outline and show them twice.
    var holdsLiftSize = false {
        didSet { if !holdsLiftSize, oldValue, liftView.superview === body { liftView.frame = body.bounds } }
    }
    private let lineLabel = UILabel()
    private let nameLabel = UILabel()
    private let avatar = ChatAvatarView()
    private(set) lazy var cardView: MessageCardView = {
        let view = MessageCardView()
        liftView.insertSubview(view, at: 0)
        return view
    }()
    private var hasCardView = false
    private(set) lazy var mediaView: ChatMediaView = {
        let view = ChatMediaView()
        liftView.insertSubview(view, at: 0)
        return view
    }()
    private var hasMediaView = false
    var mediaViewIfLoaded: ChatMediaView? { hasMediaView ? mediaView : nil }
    /// Earlier versions of an edited message, reused.
    private var editBubbles: [(bubble: UIView, label: UILabel)] = []
    let bubbleView = UIView()
    private let textLabel = UILabel()
    private let quoteRule = UIView()
    private let quoteAuthor = UILabel()
    private let quoteText = UILabel()
    private let reactions = PillLabel()
    private let footerLabel = UILabel()
    /// Beside "Sending…" after Retry.
    private let footerSpinner = UIActivityIndicatorView(style: .medium)
    /// The clock before "Sends when Ana accepts".
    private let footerGlyph = UIImageView()
    /// After "Sent", once the message is on the other person's phone.
    private let footerMark = UIImageView()
    /// Not filled in since it was last reused: what it shows first is simply there, nothing comes.
    private var isFresh = true
    private let timeLabel = UILabel()
    private let replyGlyph = UIImageView(image: UIImage(systemName: "arrowshape.turn.up.left.circle.fill"))

    private(set) var layout: ChatRowLayout?
    private var picturedMessage: UUID?
    /// Plain Team's cards inside the bubble.
    private(set) lazy var teamCardView: TeamCardView = {
        let view = TeamCardView()
        liftView.addSubview(view)
        return view
    }()
    private var hasTeamCardView = false
    var teamCardViewIfLoaded: TeamCardView? { hasTeamCardView && !teamCardView.isHidden ? teamCardView : nil }
    private lazy var bylineLabel: UILabel = {
        let label = UILabel()
        label.textColor = Palette.inkSecondary
        label.accessibilityIdentifier = "team.byline"
        body.addSubview(label)
        return label
    }()
    private var hasBylineLabel = false
    /// The chips in the text, or the strip that is the whole message. In `liftView`, so a hold lifts
    /// them.
    private var packageStripViews: [ChatPackageStripView] = []
    var packageState: ((String) -> (saved: Bool, name: String?))?
    var packageStrips: [ChatPackageStripView] { packageStripViews.filter { !$0.isHidden } }
    /// Where a place card reads its value and whether it opens now.
    weak var teamPlaces: (any TeamCardPlaces)?
    var onTeamAction: ((ChatMessage, TeamCardAction) -> Void)?
    /// VoiceOver's reading of a message with cards: the message, then each card's controls.
    private lazy var spokenMessage = UIAccessibilityElement(accessibilityContainer: self)
    private lazy var coverView: HiddenCoverView = {
        let view = HiddenCoverView()
        liftView.addSubview(view)
        return view
    }()
    private var hasCoverView = false
    /// A group's faces under the message.
    private(set) lazy var seenView: ChatSeenFacesView = {
        let view = ChatSeenFacesView()
        body.addSubview(view)
        return view
    }()
    private var hasSeenView = false
    var seenViewIfLoaded: ChatSeenFacesView? { hasSeenView ? seenView : nil }
    /// The ring and the time (or the settled record) are the message's own: in `liftView`, over the
    /// bubble and its text and under the reactions' pill and any cover, so a hold lifts them. The
    /// answers under the bubble are the row's, as the footer is.
    private lazy var countdownRing: CountdownRingView = {
        let view = CountdownRingView()
        liftView.insertSubview(view, aboveSubview: textLabel)
        return view
    }()
    private lazy var countdownTime: UILabel = {
        let label = UILabel()
        label.isAccessibilityElement = false
        liftView.insertSubview(label, aboveSubview: textLabel)
        return label
    }()
    private var countdownCapsules: [CountdownCapsule] = []
    private var hasCountdownViews = false
    /// The one-time line over the answers ("Ana started a countdown. Tap one to answer.").
    private lazy var countdownIntro: UILabel = {
        let label = UILabel()
        label.numberOfLines = 0
        label.textColor = Palette.inkSecondary
        body.addSubview(label)
        return label
    }()
    private var hasCountdownIntro = false
    private var hasAnswersGroup = false
    private lazy var answersGroup: CountdownAnswersGroup = {
        let view = CountdownAnswersGroup()
        body.addSubview(view)
        return view
    }()
    private var reactionsBefore: String?
    private var reactionsMessage: UUID?
    /// An answer's snapshots in the air, and the configuration they belong to.
    private var flightViews: [UIView] = []
    private var flightToken: UUID?
    private var emojiInFlight = false
    private var introSweptFor: UUID?
    var onCountdownIntroShown: ((ChatMessageCell) -> Void)?
    var onCountdownAnswer: ((ChatMessage, CountdownAnswer) -> Void)?
    /// The answer the conversation is taking on a message, until the bubble shows it. Read at every
    /// configure, so a row drawn again keeps the wait.
    var countdownWaiting: ((ChatMessage) -> CountdownAnswer?)?
    /// An answer that went back while the row was off screen, shown once when it is drawn.
    var countdownRefused: ((UUID) -> CountdownAnswer?)?
    /// VoiceOver's message element while the answers are their own elements.
    private lazy var spokenCountdown = CountdownSpokenElement(accessibilityContainer: self)
    /// The message whose capsules were showing: an answer turns them into faces in place.
    private var capsulesShownFor: UUID?
    /// `countdownSaidNow`: the flip to "Now" plays once.
    private(set) var countdown: ChatCountdown?
    private var countdownSaidNow = false
    private var spokenAround: (before: [String], after: [String])?
    /// The cover is moving (`beginCover`, `beginReveal`): a reconfigure leaves its frame to the
    /// transition.
    private var coverHeld = false
    /// The message's parts waiting under a lifting cover, with their own alpha.
    private var heldAlphas: [(view: UIView, alpha: CGFloat)] = []

    override init(frame: CGRect) {
        super.init(frame: frame)
        contentView.addSubview(timeLabel)
        contentView.addSubview(replyGlyph)
        contentView.addSubview(body)
        bubbleView.layer.cornerCurve = .continuous
        bubbleView.layer.borderColor = Palette.paperHairline.cgColor
        registerForTraitChanges([UITraitUserInterfaceStyle.self, UITraitAccessibilityContrast.self]) { (cell: ChatMessageCell, _) in
            let hairline = Palette.paperHairline.resolvedColor(with: cell.traitCollection).cgColor
            cell.bubbleView.layer.borderColor = hairline
            cell.reactions.layer.borderColor = hairline
        }
        lineLabel.textAlignment = .center
        lineLabel.textColor = Palette.inkSecondary
        lineLabel.numberOfLines = 0
        nameLabel.textColor = Palette.inkSecondary
        textLabel.numberOfLines = 0
        quoteText.numberOfLines = 2
        quoteRule.layer.cornerRadius = 1.5
        Self.stylePill(reactions)
        timeLabel.textColor = Palette.inkSecondary
        timeLabel.font = MessagesDesign.font(.caption2)
        timeLabel.adjustsFontForContentSizeCategory = true
        timeLabel.alpha = 0
        replyGlyph.tintColor = Palette.inkSecondary
        replyGlyph.contentMode = .center
        replyGlyph.alpha = 0
        liftView.home = body
        for view in [lineLabel, nameLabel, avatar, liftView, footerLabel] {
            body.addSubview(view)
        }
        for view in [bubbleView, quoteRule, quoteAuthor, quoteText, textLabel, reactions] {
            liftView.addSubview(view)
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func prepareForReuse() {
        super.prepareForReuse()
        setSwipe(reply: 0, armed: false, times: 0)
        if hasMediaView { mediaView.setItemHidden(nil) }
        if hasCoverView {
            coverHeld = false
            coverPending = false
            moveID = nil
            endRevealClip()
            heldChrome = []
            chromeBefore = []
            coverView.layer.removeAllAnimations()
            coverView.isHidden = true
            coverView.alpha = 1
            // A fade still waiting to bring in the last message's parts never holds the next one's unseen.
            var waiting: [UIView] = [textLabel, reactions]
            for (bubble, label) in editBubbles { waiting += [bubble, label] }
            for part in waiting { part.layer.removeAnimation(forKey: "opacity") }
            releaseContent()
        }
        restComing()
        // A row reused as a separator or a notice clears what only a message sets.
        if hasSeenView { seenView.clear() }
        reactions.layer.removeAllAnimations()
        reactions.alpha = 1
        reactions.transform = .identity
        leavingReactions?.layer.removeAllAnimations()
        leavingReactions?.isHidden = true
        holdsLiftSize = false
        countdown = nil
        countdownSaidNow = false
        countdownTime.layer.removeAllAnimations()
        countdownTime.alpha = 1
        capsulesShownFor = nil
        introSweptFor = nil
        reactionsMessage = nil
        cancelFlights()
        countdownCapsules.forEach { $0.layer.sublayers?.filter { $0 is CAGradientLayer }.forEach { $0.removeFromSuperlayer() } }
        onCountdownAnswer = nil
        countdownWaiting = nil
        countdownRefused = nil
        countdownCapsules.forEach { $0.setWaiting(.none); $0.clearRefused() }
        footerSpinner.stopAnimating()
        footerGlyph.isHidden = true
        restMark()
        isFresh = true
        sendingBarMessage = nil
        sendingBar?.reset()
        bubbleView.alpha = 1
        body.alpha = 1
        alpha = 1
        transform = .identity
    }

    /// The bar under a photo, a video or a file on its way up, or on its way here. When the row says
    /// "Sent" it fills and gives way to the word in the same place; under what came here
    /// it fills and fades.
    private var sendingBar: ProgressBar?
    private var sendingBarMessage: UUID?
    static let wordComes = "footerWordComes"
    #if DEBUG
    var sendingBarForTest: ProgressBar? { sendingBar }
    #endif

    private func showSendingBar(_ frame: CGRect?, message: ChatMessage, transfer: Double?) -> Bool {
        guard let frame else {
            if message.isCovered || coverPending {
                sendingBarMessage = nil
                sendingBar?.reset()
            }
            guard sendingBarMessage != nil else { return false }
            // It fills only for a message the server has, never one held for an accept or waiting its turn
            // again; for someone's, only once all of it is here.
            let left = !message.isOwn ? message.media.allSatisfy { $0.state == .ready } : message.delivery == .sent || message.delivery == .delivered || message.delivery == .read
            let gaveWay = sendingBarMessage == message.id && left && window != nil
            sendingBarMessage = nil
            if gaveWay { sendingBar?.finish() } else { sendingBar?.reset() }
            return gaveWay
        }
        let transfer = message.isOwn ? transfer : ChatTimeline.received(message, transfer: transfer)
        let bar = sendingBar ?? {
            let bar = ProgressBar(track: Palette.paperHairline)
            bar.layer.cornerRadius = CGFloat(FixedChoices.messagesSendingBarHeight) / 2
            body.addSubview(bar)
            sendingBar = bar
            return bar
        }()
        bar.frame = frame
        // A row that was a separator or a notice hid every part.
        bar.isHidden = false
        if sendingBarMessage != message.id {
            sendingBarMessage = message.id
            bar.begin()
            // A row that comes into view: put there, not run there.
            bar.setProgress(transfer ?? (message.itemsAreUp ? FixedChoices.messagesUploadedShare : 0), animated: false)
        } else if let transfer {
            // Nil: the transfer ended a moment before the message's own word for it came.
            bar.setProgress(transfer)
        }
        return false
    }

    #if DEBUG
    var markForTest: UIImageView? { footerMark.superview == nil || footerMark.isHidden ? nil : footerMark }
    private(set) var marksDrawnForTest = 0
    #endif

    /// - Parameter comes: the receipt came while the row is on screen, under a "Sent" that stands there.
    private func showMark(_ layout: ChatRowLayout, fonts: ChatFonts, comes: Bool) {
        // In the row from the first "Sent": a word still on its way in takes the mark along.
        if layout.footerMark != nil, footerMark.superview == nil {
            footerMark.tintColor = Palette.inkSecondary
            footerMark.isHidden = true
            body.addSubview(footerMark)
        }
        guard layout.footerReceived, let place = layout.footerMark else { return restMark() }
        // Set again, an image that draws itself would start over.
        if footerMark.image != fonts.receivedMark { footerMark.image = fonts.receivedMark }
        // On whole pixels, or its thin lines blur.
        let scale = max(1, traitCollection.displayScale), frame = placed(place)
        footerMark.frame = CGRect(
            x: (frame.minX * scale).rounded() / scale, y: (frame.minY * scale).rounded() / scale, width: frame.width, height: frame.height
        )
        footerMark.isHidden = false
        guard comes else { return }
        if Motion.prefersCrossfade {
            let fade = CABasicAnimation(keyPath: "opacity")
            fade.fromValue = 0
            fade.toValue = 1
            fade.duration = Motion.crossfadeDuration
            footerMark.layer.add(fade, forKey: Self.markComes)
        } else {
            footerMark.addSymbolEffect(.drawOff, options: .default, animated: false)
            footerMark.addSymbolEffect(.drawOn, options: .nonRepeating)
            #if DEBUG
            marksDrawnForTest += 1
            #endif
        }
    }

    private func restMark() {
        guard !footerMark.isHidden, footerMark.superview != nil else { return }
        footerMark.isHidden = true
        footerMark.removeAllSymbolEffects(options: .default, animated: false)
        footerMark.layer.removeAnimation(forKey: Self.markComes)
    }

    static let markComes = "footerMarkComes"

    /// Nil for a separator or a notice. Covered by Hide before its new layout came (`beginCover`): the
    /// cover's copy, so a menu, a tap or VoiceOver can only treat it as a cover.
    var message: ChatMessage? {
        guard case .bubble(_, let bubble) = layout?.row else { return nil }
        return coverPending ? HiddenMessages.covered(bubble.message) : bubble.message
    }

    private(set) var coverPending = false
    /// The cover is the message's whole face: a covered row, or one covered early.
    private var coverShows: Bool { hasCoverView && !coverView.isHidden && (layout?.cover != nil || coverPending) }

    func configure(_ layout: ChatRowLayout, fonts: ChatFonts, pictures: ChatPictures, media: ChatMediaContext = .empty) {
        // The same message no longer held for an accept: its footer crossfades.
        if self.layout?.id != layout.id {
            for layer in [footerLabel.layer, footerGlyph.layer, footerMark.layer] { layer.removeAnimation(forKey: Self.wordComes) }
            restMark()
        }
        let markComes = !isFresh && self.layout?.id == layout.id && self.layout?.footerMark != nil && self.layout?.footerReceived == false
            && window != nil && UIView.areAnimationsEnabled && footerLabel.layer.animation(forKey: Self.wordComes) == nil
        isFresh = false
        let leftWaiting = self.layout?.footerWaits == true && !layout.footerWaits && self.layout?.id == layout.id && window != nil
        self.layout = layout
        let width = columnWidth
        let rtl = effectiveUserInterfaceLayoutDirection == .rightToLeft
        func placed(_ rect: CGRect) -> CGRect { self.placed(rect) }
        body.frame = CGRect(x: 0, y: 0, width: width, height: layout.height)
        if liftView.superview === body {
            let size = holdsLiftSize && liftView.bounds.width == body.bounds.width ? liftView.bounds.size : body.bounds.size
            liftView.frame = CGRect(origin: .zero, size: size)
        }

        guard case .bubble(_, let bubble) = layout.row else {
            coverHeld = false
            coverPending = false
            moveID = nil
            endRevealClip()
            heldChrome = []
            chromeBefore = []
            for view in body.subviews where view !== lineLabel { view.isHidden = true }
            lineLabel.isHidden = false
            lineLabel.frame = layout.line
            let isNotice = if case .notice = layout.row { true } else { false }
            lineLabel.font = isNotice ? fonts.footer : fonts.separator
            if case .separator(_, let text) = layout.row { lineLabel.text = text }
            if case .notice(_, let text) = layout.row { lineLabel.text = text }
            restComing()
            timeLabel.text = nil
            isAccessibilityElement = true
            accessibilityElements = nil
            accessibilityLabel = lineLabel.text
            accessibilityTraits = isNotice ? .staticText : .header
            return
        }
        let message = bubble.message
        let own = message.isOwn
        lineLabel.isHidden = true
        liftView.isHidden = false

        nameLabel.isHidden = layout.name == nil
        if let frame = layout.name {
            nameLabel.frame = placed(frame)
            nameLabel.font = fonts.name
            nameLabel.text = message.sender.name
            nameLabel.textAlignment = rtl ? .right : .left
        }
        avatar.isHidden = layout.avatar == nil
        if let frame = layout.avatar {
            avatar.frame = placed(frame)
            avatar.show(message.sender)
        }

        if let frame = layout.card, let cardLayout = layout.cardLayout, let card = message.card {
            hasCardView = true
            cardView.isHidden = false
            cardView.frame = placed(frame)
            cardView.configure(card, layout: cardLayout, fonts: fonts)
            showPicture(of: message, pictures: pictures)
        } else if hasCardView {
            cardView.isHidden = true
            picturedMessage = nil
        }

        if let frame = layout.media, let mediaLayout = layout.mediaLayout {
            hasMediaView = true
            mediaView.isHidden = false
            mediaView.frame = placed(frame)
            let fraction = media.transfer(message.id), items = media.transfers(message.id)
            shownTransfer = (fraction, items)
            mediaView.configure(
                message, layout: mediaLayout, fonts: fonts, pictures: media.pictures, stackTop: media.stackTop(message.id),
                transfer: fraction, items: items
            )
        } else if hasMediaView {
            mediaView.isHidden = true
        }
        for (index, edit) in layout.edits.enumerated() {
            if editBubbles.count <= index {
                let bubble = UIView()
                bubble.layer.cornerCurve = .continuous
                let label = UILabel()
                label.numberOfLines = 0
                body.addSubview(bubble)
                body.addSubview(label)
                editBubbles.append((bubble, label))
            }
            let (bubble, label) = editBubbles[index]
            bubble.isHidden = false
            label.isHidden = false
            bubble.frame = placed(edit.bubble)
            // Earlier versions: the same bubble, faded.
            bubble.backgroundColor = (own ? MessagesDesign.ownBubble : MessagesDesign.theirBubble).withAlphaComponent(own ? 0.45 : 0.6)
            bubble.layer.cornerRadius = min(MessagesDesign.bubbleRadius, edit.bubble.height / 2)
            label.frame = placed(edit.text)
            label.attributedText = edit.string
            label.alpha = 0.7
        }
        for index in layout.edits.count..<max(layout.edits.count, editBubbles.count) {
            editBubbles[index].bubble.isHidden = true
            editBubbles[index].label.isHidden = true
        }

        bubbleView.isHidden = layout.bubble == nil
        if let frame = layout.bubble {
            bubbleView.frame = placed(frame)
            if layout.packageOnly {
                bubbleView.backgroundColor = Palette.paperCard
                bubbleView.layer.borderWidth = 0.5
                bubbleView.layer.cornerRadius = frame.height / 2
            } else if layout.teamCardOnly {
                // Only the AI card, which draws its own frame.
                bubbleView.backgroundColor = .clear
                bubbleView.layer.borderWidth = 0
            } else {
                bubbleView.backgroundColor = own ? MessagesDesign.ownBubble : MessagesDesign.theirBubble
                bubbleView.layer.borderWidth = own ? 0 : 0.5
                bubbleView.layer.cornerRadius = min(MessagesDesign.bubbleRadius, frame.height / 2)
            }
        }
        if let frame = layout.teamCard, let mark = message.team {
            hasTeamCardView = true
            teamCardView.isHidden = false
            teamCardView.frame = placed(frame)
            teamCardView.onAction = { [weak self] action in
                guard let self, let message = self.message else { return }
                self.onTeamAction?(message, action)
            }
            teamCardView.configure(mark, width: frame.width, fonts: fonts, places: teamPlaces)
            liftView.bringSubviewToFront(teamCardView)
        } else if hasTeamCardView {
            teamCardView.isHidden = true
        }
        if let frame = layout.byline {
            hasBylineLabel = true
            bylineLabel.isHidden = false
            bylineLabel.font = fonts.footer
            bylineLabel.text = layout.bylineText
            bylineLabel.frame = placed(frame)
            bylineLabel.textAlignment = own != rtl ? .right : .left
        } else if hasBylineLabel {
            bylineLabel.isHidden = true
        }
        if layout.cover != nil || !coverHeld { coverPending = false }
        // No cover moving: what was held under one comes back.
        if !coverHeld { releaseContent() }
        if let frame = layout.cover {
            hasCoverView = true
            coverView.isHidden = false
            coverView.setStyle(own: own)
            if coverHeld, revealing {
                // A reveal cut short by Hide Again: the cover is opaque now and closes from the outline as drawn,
                // never snapping out to the whole message first.
                let moving = !(coverView.layer.animationKeys() ?? []).isEmpty
                endRevealClip()
                coverView.pinDrawn()
                coverView.layer.removeAllAnimations()
                coverView.alpha = 1
                if !moving { coverView.frame = placed(frame) }
                coverView.setGlyphShown(true)
                holdContent()
                // Hold the drawn outline until the covered layout arrives and `beginCover` starts the close: the
                // cancelled reveal's completion can fire first and must not snap the cover out to `coveredInPlace`.
                moveID = nil
                coverPending = true
            }
            if !coverHeld {
                coverView.frame = placed(frame)
                coverView.alpha = 1
                coverView.setGlyphShown(true)
            }
            liftView.bringSubviewToFront(coverView)
        } else if hasCoverView, !coverHeld {
            coverView.isHidden = true
        } else if hasCoverView, coverHeld {
            // Show, mid-way: the message waits under its cover until the cover lifts.
            liftView.bringSubviewToFront(coverView)
        }
        textLabel.isHidden = layout.text == nil
        if let frame = layout.text {
            textLabel.frame = placed(frame)
            textLabel.attributedText = layout.attributedText
            textLabel.textAlignment = layout.isEmojiOnly ? (own != rtl ? .right : .left) : .natural
        }
        let quote = message.quote
        for view in [quoteRule, quoteAuthor, quoteText] { view.isHidden = layout.quote == nil || quote == nil }
        if let frame = layout.quote, let quote {
            let box = placed(frame)
            let secondary = own ? MessagesDesign.ownTextSecondary : Palette.inkSecondary
            quoteRule.backgroundColor = secondary
            quoteRule.frame = CGRect(x: rtl ? box.maxX - 3 : box.minX, y: box.minY + 1, width: 3, height: box.height - 2)
            let inner = CGRect(x: rtl ? box.minX : box.minX + 10, y: box.minY, width: box.width - 10, height: box.height)
            quoteAuthor.frame = CGRect(x: inner.minX, y: inner.minY, width: inner.width, height: layout.quoteAuthor.height)
            quoteText.frame = CGRect(x: inner.minX, y: inner.minY + layout.quoteText.minY, width: inner.width, height: layout.quoteText.height)
            quoteAuthor.font = fonts.quoteAuthor
            quoteAuthor.textColor = own ? MessagesDesign.ownText : Palette.ink
            quoteAuthor.text = quote.author
            quoteText.font = quote.text == nil ? fonts.quote.italic : fonts.quote
            quoteText.textColor = secondary
            quoteText.text = quote.text ?? MessagesWording.originalGone
        }

        // An answer's emoji in the air: the chip keeps what it shows until it lands, whatever came in
        // meanwhile (the landing reads the row's text then).
        let holdsChip = emojiInFlight && reactionsMessage == message.id
        reactionsBefore = reactions.isHidden || reactionsMessage != message.id ? nil : reactions.text
        let pillBefore = reactionsBefore.map { (text: $0, frame: reactions.frame, opacity: reactions.layer.presentation()?.opacity ?? 1) }
        // An answer's own flight brings its chip (`showCountdown`); under a moving cover nothing shows.
        let pillMoves = reactionsMessage == message.id && window != nil && !holdsChip && !coverHeld && !coverPending && layout.cover == nil
            && reactionsBefore != layout.reactionText && !(capsulesShownFor == message.id && layout.answerCapsules.isEmpty)
        reactionsMessage = message.id
        reactions.isHidden = layout.reactions == nil
        if let frame = layout.reactions {
            reactions.frame = placed(frame)
            reactions.font = fonts.reaction
            reactions.textColor = Palette.ink
            if !holdsChip { reactions.text = layout.reactionText }
            reactions.numberOfLines = 0
            // A wrapped pill (the largest text) keeps the one-line pill's corners.
            reactions.layer.cornerRadius = min(frame.height, ceil(fonts.reaction.lineHeight) + 8) / 2
        }
        if pillMoves { moveReactions(from: pillBefore) }
        showPackages(layout, fonts: fonts)
        footerLabel.numberOfLines = 0
        footerLabel.isHidden = layout.footer == nil
        if let frame = layout.footer {
            footerLabel.frame = placed(frame)
            footerLabel.textAlignment = own != rtl ? .right : .left
            footerLabel.attributedText = Self.footer(
                layout.footerText ?? "", retries: layout.footerRetries, warns: layout.footerWarns, edits: layout.footerEdits, fonts: fonts
            )
        }
        if layout.footerWaits, let frame = layout.footer {
            if footerGlyph.superview == nil {
                footerGlyph.tintColor = Palette.inkSecondary
                footerGlyph.contentMode = .center
                body.addSubview(footerGlyph)
            }
            footerGlyph.image = UIImage(glyph: .waiting)
            footerGlyph.preferredSymbolConfiguration = UIImage.SymbolConfiguration(font: fonts.footer, scale: .small)
            // Alone, at the bubble's edge.
            let side = ChatRowLayout.footerGlyphSide(fonts)
            let whole = placed(frame)
            let gap = layout.footerText == nil ? 0 : ChatRowLayout.footerGlyphGap
            let trailing = footerLabel.textAlignment == .right
            var text = whole
            text.size.width -= side + gap
            if trailing { text.origin.x += side + gap }
            footerLabel.frame = text
            let words = layout.footerText == nil ? 0 : min(ceil(footerLabel.attributedText?.size().width ?? 0), text.width)
            let x = trailing ? text.maxX - words - gap - side : text.minX + words + gap
            footerGlyph.frame = CGRect(x: x, y: whole.minY + (ceil(fonts.footer.lineHeight) - side) / 2, width: side, height: side)
            footerGlyph.isHidden = false
        } else {
            footerGlyph.isHidden = true
        }
        showMark(layout, fonts: fonts, comes: markComes)
        let barGaveWay = showSendingBar(message.isCovered || coverPending ? nil : layout.footerBar.map(placed), message: message, transfer: media.transfer(message.id))
        if barGaveWay {
            // The word stands in the bar's own row: it waits until the bar is full and half gone.
            let come = CABasicAnimation(keyPath: "opacity")
            come.fromValue = 0
            come.toValue = 1
            come.duration = Motion.crossfadeDuration
            come.beginTime = footerLabel.layer.convertTime(CACurrentMediaTime(), from: nil) + Motion.quickSpring.settlingDuration + Motion.crossfadeDuration / 2
            come.fillMode = .backwards
            for layer in [footerLabel.layer, footerGlyph.layer, footerMark.layer] { layer.add(come, forKey: Self.wordComes) }
        } else if leftWaiting {
            // A new status line in the same place: a crossfade, nothing moves.
            for layer in [footerLabel.layer, footerGlyph.layer, footerMark.layer] {
                let fade = CATransition()
                fade.type = .fade
                fade.duration = Motion.crossfadeDuration
                layer.add(fade, forKey: "footerState")
            }
        }
        if layout.footerBusy, !footerLabel.isHidden {
            if footerSpinner.superview == nil {
                footerSpinner.transform = CGAffineTransform(scaleX: 0.6, y: 0.6)
                footerSpinner.hidesWhenStopped = true
                body.addSubview(footerSpinner)
            }
            let text = footerLabel.frame
            let words = ceil(footerLabel.attributedText?.size().width ?? 0)
            let start = footerLabel.textAlignment == .right ? text.maxX - words : text.minX + words
            footerSpinner.center = CGPoint(x: footerLabel.textAlignment == .right ? start - 9 : start + 9, y: text.midY)
            footerSpinner.startAnimating()
        } else {
            footerSpinner.stopAnimating()
        }
        // A covered message keeps its seen faces: they say nothing about what it holds.
        if let frame = layout.seen {
            hasSeenView = true
            seenView.isHidden = false
            let strip = placed(frame)
            seenView.frame = strip
            func local(_ rect: CGRect) -> CGRect { placed(rect).offsetBy(dx: -strip.minX, dy: -strip.minY) }
            seenView.show(
                message.seenBy, faces: layout.seenFaces.map(local), more: layout.seenMore.map(local), moreText: layout.seenMoreText,
                font: fonts.footerStrong
            )
        } else if hasSeenView {
            seenView.clear()
        }
        comingFont = fonts.footer
        mediaPictures = media.pictures
        if hasMediaView {
            mediaView.onFront = { [weak self] in
                guard let self, let id = self.message?.id else { return }
                // The card in front may have had bytes come while it was out of sight.
                self.mediaView.setTransfer(media.transfer(id), items: media.transfers(id), animated: false)
                self.showComing(media.transfer(id), items: media.transfers(id))
            }
        }
        showComing(media.transfer(message.id), items: media.transfers(message.id))
        showCountdown(message, layout: layout, fonts: fonts, own: own)
        let failed = bubble.status == .failed || bubble.status == .failedAgain || bubble.status == .refused
        // Lightly, so its text keeps its contrast.
        bubbleView.alpha = failed ? 0.82 : 1
        if hasCardView { cardView.alpha = failed ? 0.7 : 1 }
        if hasMediaView { mediaView.alpha = failed ? 0.7 : 1 }
        // A reveal shows the message through its opening cover (`holdShapeForMove`).
        if coverHeld, layout.cover == nil, !revealing { holdContent() }

        timeLabel.text = layout.time
        timeLabel.sizeToFit()
        let focus = layout.focus ?? layout.text ?? .zero
        timeLabel.center = CGPoint(x: rtl ? -timeLabel.bounds.width / 2 - 4 : width + timeLabel.bounds.width / 2 + 4, y: focus.midY)
        // Grows with the text, as every glyph beside messages does.
        replyGlyph.preferredSymbolConfiguration = UIImage.SymbolConfiguration(textStyle: .title2)
        replyGlyph.bounds = CGRect(x: 0, y: 0, width: 32, height: 32)
        replyGlyph.center = CGPoint(x: rtl ? width - 24 : 24, y: focus.midY)

        isAccessibilityElement = true
        accessibilityElements = nil
        accessibilityHint = nil
        if message.isCovered || coverPending {
            // Who and when, never what (docs/ui-reference.md, "Hidden messages").
            accessibilityTraits = .button
            accessibilityHint = MessagesWording.showHint
            accessibilityLabel = [
                MessagesWording.hiddenMessage, own ? MessagesWording.youName : message.sender.name, layout.time ?? "",
                (coverPending && !layout.footerReceived ? nil : layout.footerSpoken) ?? layout.footerText ?? "", MessagesWording.seenBy(message.seenBy) ?? "",
            ].filter { !$0.isEmpty }.joined(separator: ", ")
            accessibilityIdentifier = "chat.cover"
            return
        }
        accessibilityTraits = message.card != nil || !message.media.isEmpty || message.file != nil ? .button : .staticText
        var spoken: [String] = [own ? MessagesWording.youName : message.sender.name]
        if let quote { spoken.append("\(MessagesWording.reply): \(quote.text ?? MessagesWording.originalGone)") }
        if hasCardView, !cardView.isHidden, let label = cardView.accessibilityLabel { spoken.append(label) }
        if hasMediaView, !mediaView.isHidden { spoken.append(mediaView.spokenDescription) }
        if layout.packageOnly, let only = layout.packageStrips.first {
            spoken.append(only.code.written)
        } else if let text = layout.attributedText?.string {
            spoken.append(Self.spokenWithCodes(text, strips: layout.packageStrips))
        }
        // A live countdown's 👍, ⏳ and 👎 are its answers, said by name below, never as "thumbs up". Once it
        // has ended they are plain reactions again.
        if let c = message.countdown, c.isRunning(at: Date()) || c.isNow(at: Date()) {
            let answerEmoji = Set(CountdownAnswer.allCases.map(\.emoji))
            let others = message.reactions.filter { !answerEmoji.contains($0.emoji) && $0.count > 0 }
                .map { $0.count > 1 ? "\($0.emoji) \($0.count)" : $0.emoji }.joined(separator: "  ")
            if !others.isEmpty { spoken.append(others) }
        } else if let reactionText = layout.reactionText {
            spoken.append(reactionText)
        }
        spoken.append(layout.time ?? "")
        if let footer = layout.footerSpoken ?? layout.footerText { spoken.append(footer) }
        if let seen = MessagesWording.seenBy(message.seenBy) { spoken.append(seen) }
        spokenAround = nil
        if let c = message.countdown {
            let now = Date()
            var after: [String] = []
            // Who answered what, each once ("Ana Reyes: In"; the user's own as "Your answer").
            if c.isRunning(at: now) || c.isNow(at: now) {
                let answers = CountdownWording.answersByName(c)
                if !answers.isEmpty { after.append(answers) }
                if let mine = c.myAnswer { after.append(CountdownWording.yourAnswer(mine)) }
            }
            spokenAround = (spoken, after)
            // Settled: who was in, from the record ("Ended 9:20 PM · Ana, Leo in").
            if c.phase != .cancelled, c.phase != .replaced, let record = layout.countdownRecord, let dot = record.range(of: " · ") {
                after.append(String(record[dot.upperBound...]))
            }
            spoken += [CountdownWording.spoken(c, at: now)] + after
        }
        if let byline = layout.bylineText { spoken.append(byline) }
        accessibilityLabel = spoken.filter { !$0.isEmpty }.joined(separator: ", ")
        accessibilityIdentifier = own ? "chat.bubble.own" : "chat.bubble.theirs"
        // The message is read first, then each card's controls, each its own element.
        if !packageStrips.isEmpty {
            spokenMessage.accessibilityLabel = accessibilityLabel
            spokenMessage.accessibilityValue = accessibilityValue
            spokenMessage.accessibilityFrameInContainerSpace = layout.bubble.map(placed) ?? bounds
            spokenMessage.accessibilityTraits = accessibilityTraits
            spokenMessage.accessibilityIdentifier = accessibilityIdentifier
            isAccessibilityElement = false
            accessibilityElements = [spokenMessage] + packageStrips
        } else if let cards = teamCardViewIfLoaded {
            spokenMessage.accessibilityLabel = accessibilityLabel
            spokenMessage.accessibilityFrameInContainerSpace = layout.bubble.map(placed) ?? bounds
            spokenMessage.accessibilityTraits = .staticText
            spokenMessage.accessibilityIdentifier = accessibilityIdentifier
            isAccessibilityElement = false
            accessibilityElements = [spokenMessage] + cards.controls
        } else if let answers = layout.answers, countdownCapsules.contains(where: { !$0.isHidden }) {
            // Someone else's running countdown not answered yet: the message, then its three buttons as one
            // group, with the one-time line first when it shows.
            spokenCountdown.accessibilityLabel = accessibilityLabel
            spokenCountdown.accessibilityFrameInContainerSpace = layout.bubble.map(placed) ?? bounds
            spokenCountdown.accessibilityTraits = accessibilityTraits
            spokenCountdown.accessibilityIdentifier = accessibilityIdentifier
            hasAnswersGroup = true
            answersGroup.isHidden = false
            answersGroup.frame = placed(answers)
            answersGroup.accessibilityLabel = CountdownWording.answersGroup(sender: message.sender.name)
            answersGroup.accessibilityElements = (showsCountdownIntro ? [countdownIntro] : []) + countdownCapsules.filter { !$0.isHidden }
            isAccessibilityElement = false
            accessibilityElements = [spokenCountdown, answersGroup]
        } else {
            accessibilityElements = nil
            if hasAnswersGroup {
                answersGroup.accessibilityElements = nil
                answersGroup.isHidden = true
            }
        }
    }

    var teamControls: [UIView] { teamCardViewIfLoaded?.controls ?? [] }

    /// The width the row was measured for. The cell's own may still be the last column's: rows that
    /// move are filled in before the layout pass that sizes the cells.
    private var columnWidth: CGFloat {
        if let width = layout?.width, width > 0 { width } else { bounds.width }
    }

    func placed(_ rect: CGRect) -> CGRect {
        let width = columnWidth
        return effectiveUserInterfaceLayoutDirection == .rightToLeft
            ? CGRect(x: width - rect.maxX, y: rect.minY, width: rect.width, height: rect.height) : rect
    }

    // MARK: The cover (docs/ui-reference.md, "Hidden messages")

    /// Hide: the cover is over the whole message at once, opaque from this frame on. `settleCover` then
    /// closes it to its own size with the row.
    func beginCover() {
        // Nothing of an answer's flight or a send's bar stays outside the cover.
        cancelFlights()
        sendingBarMessage = nil
        sendingBar?.reset()
        endComingAtOnce()
        guard let layout, let content = layout.contentFrame, case .bubble(_, let bubble) = layout.row else { return }
        let own = bubble.message.isOwn
        // A reveal still opening, or stopped by a reconfigure: the cover closes from its outline as drawn.
        let fromDrawn = coverHeld && (revealing || coverView.frame != placed(content))
        endRevealClip()
        if fromDrawn { coverView.pinDrawn() }
        hasCoverView = true
        coverHeld = true
        holdChrome()
        coverPending = layout.cover == nil
        // VoiceOver never hears the message under it.
        accessibilityLabel = MessagesWording.hiddenMessage
        accessibilityValue = nil
        accessibilityHint = MessagesWording.showHint
        accessibilityIdentifier = "chat.cover"
        coverView.layer.removeAllAnimations()
        coverView.setStyle(own: own)
        coverView.isHidden = false
        coverView.alpha = 1
        if !fromDrawn { coverView.frame = placed(content) }
        coverView.setGlyphShown(false)
        liftView.bringSubviewToFront(coverView)
        holdContent()
    }

    /// Show: the cover opens from its own size to the message's with the row (`settleCover`), and the
    /// message shows through it: `liftView` is cut to the opening outline (`holdShapeForMove`) while
    /// the cover's tint lifts off in a short crossfade.
    func beginReveal() {
        guard hasCoverView, layout?.cover != nil else { return }
        coverHeld = true
        coverPending = false
        revealing = true
        holdChrome()
        // A cover still closing opens again from where it is drawn.
        coverView.pinDrawn()
        coverView.layer.removeAllAnimations()
        coverView.alpha = 1
        UIView.animate(withDuration: Motion.suggestionFade, delay: 0, options: [.curveLinear, .allowUserInteraction, .beginFromCurrentState]) {
            self.coverView.alpha = 0
        }
    }

    /// After the row took its new layout, before the move: what moves starts from where it was. What lies
    /// outside the message's outline (its reactions, earlier versions) waits for the end.
    /// - Parameter carried: the row's move was under way (`carryMove`): a caption already coming in is left
    ///   to finish.
    func holdShapeForMove(carried: Bool = false) {
        // Laid out at its new size now, or a photo's grid or a card would grow from a corner in the move.
        if revealing { UIView.performWithoutAnimation { liftView.layoutIfNeeded() } }
        heldChrome = chromeBefore.compactMap { view, from in
            let to = view.center
            return abs(from.x - to.x) < 0.5 && abs(from.y - to.y) < 0.5 ? nil : (view, from, to)
        }
        chromeBefore = []
        for (view, from, _) in heldChrome { view.center = from }
        guard revealing, coverHeld, layout?.cover == nil else { return }
        // The message's own parts show again, cut to the cover; the rest waits.
        releaseContent()
        var waiting: [UIView] = [reactions]
        for (bubble, label) in editBubbles { waiting += [bubble, label] }
        holdContent(waiting)
        clipLift(to: coverView.frame, radius: coverView.layer.cornerRadius)
        // Carried: a caption already coming in keeps its fade when its words still lie inside the outline
        // as drawn; a longer one waits for the outline again.
        if captionView != nil, let target = layout?.contentFrame,
           !(carried && captionComingIn && coverView.frame.insetBy(dx: -1, dy: -1).contains(captionLines(in: textLabel.frame))) {
            holdCaptionWords(opening: coverView.frame, to: placed(target))
        }
        // It comes in once the outline has reached it (the spring's perceptual duration), not at the end
        // of the spring's long settling tail. A Hide meanwhile stops this fade (`holdContent`).
        UIView.animate(withDuration: Motion.suggestionFade, delay: Motion.contentSpring.duration, options: [.curveLinear, .allowUserInteraction]) {
            self.releaseContent()
        }
    }

    /// Inside the row's animation: the cover takes its new size, the outline a reveal shows through
    /// opens with it, and the parts around the message move.
    func settleCover() {
        for (view, _, to) in heldChrome { view.center = to }
        heldChrome = []
        guard coverHeld, !coverPending, let layout, let target = layout.cover ?? layout.contentFrame else { return }
        coverView.frame = placed(target)
        coverView.setGlyphShown(layout.cover != nil)
        if revealing, liftClipped { clipLift(to: placed(target), radius: contentRadius) }
    }

    /// A photo's caption under an opening cover: its words come in once the outline, going from `from`
    /// to `to` on `Motion.contentSpring`, holds their whole line, never cut by its moving edge. A Hide
    /// meanwhile stops this fade (`holdContent`).
    private func holdCaptionWords(opening from: CGRect, to: CGRect) {
        // Two points of room at the sides for the outline's rounded corners; never more than the outline at
        // rest holds.
        let drawn = captionLines(in: textLabel.frame).insetBy(dx: -2, dy: 0)
        let words = drawn.intersection(to).isNull ? drawn : drawn.intersection(to)
        let needed = Self.shareToHold(words, opening: from, to: to)
        let delay = Motion.time(of: Motion.contentSpring, toReach: needed)
        #if DEBUG
        debugCaptionHolds.append("from \(from) to \(to) words \(words) share \(needed) delay \(delay)")
        #endif
        // The wait runs in the label's own layer time, as the outline's spring does: a `UIView.animate`
        // delay passes in wall time, wrong in a slowed window (`-PlainAnimationSpeed`). The group has no
        // begin time, so it starts when the transaction commits, as the spring does; timed from "now", the
        // rest of the layout pass would make the words early.
        let layer = textLabel.layer
        layer.removeAnimation(forKey: "opacity")
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = 0
        fade.toValue = Float(textLabel.alpha)
        fade.duration = Motion.suggestionFade
        fade.beginTime = delay
        fade.fillMode = .backwards
        fade.timingFunction = CAMediaTimingFunction(name: .linear)
        let group = CAAnimationGroup()
        group.animations = [fade]
        group.duration = delay + Motion.suggestionFade
        layer.add(group, forKey: "opacity")
        #if DEBUG
        Self.afterCaptionHoldForTests?()
        #endif
    }

    private var captionComingIn: Bool { (textLabel.layer.presentation()?.opacity ?? 0) > 0.01 }

    /// The label centers its lines in `frame`, whose spare height is empty.
    private func captionLines(in frame: CGRect) -> CGRect {
        let lines = min(frame.height, textLabel.textRect(forBounds: textLabel.bounds, limitedToNumberOfLines: textLabel.numberOfLines).height)
        return CGRect(x: frame.minX, y: frame.midY - lines / 2, width: frame.width, height: lines)
    }

    /// How far along its way (0 to 1) an outline opening from `from` to `to` must be before it holds
    /// all of `words`: the latest of its four edges. An edge that ends short of the words gives 1; one
    /// past them from the start gives 0.
    nonisolated static func shareToHold(_ words: CGRect, opening from: CGRect, to: CGRect) -> Double {
        // `outward`: a trailing or bottom edge, which must reach past the words.
        func share(_ start: CGFloat, _ end: CGFloat, _ words: CGFloat, outward: Bool) -> Double {
            let past = { (edge: CGFloat) in outward ? edge >= words : edge <= words }
            guard past(end) else { return 1 }
            if past(start) { return 0 }
            return Double((words - start) / (end - start))
        }
        return max(
            share(from.minX, to.minX, words.minX, outward: false), share(from.maxX, to.maxX, words.maxX, outward: true),
            share(from.minY, to.minY, words.minY, outward: false), share(from.maxY, to.maxY, words.maxY, outward: true)
        )
    }

    func endCoverTransition() {
        // Covered early and still waiting for its covered layout: the cover stays.
        guard coverHeld, !coverPending else { return }
        coverHeld = false
        moveID = nil
        endRevealClip()
        if let frame = layout?.cover {
            coverView.layer.removeAllAnimations()
            coverView.alpha = 1
            coverView.frame = placed(frame)
            coverView.setGlyphShown(true)
            return
        }
        coverView.isHidden = true
        coverView.alpha = 1
        // What waited outside the message's outline comes in where it stands.
        UIView.animate(withDuration: Motion.suggestionFade, delay: 0, options: [.curveLinear, .allowUserInteraction, .beginFromCurrentState]) {
            self.releaseContent()
        }
    }

    /// The move this row's cover is part of (`ConversationViewController.apply`): a move's end touches
    /// only its own rows, so a second tap mid-flight is not cut short by the first's.
    var moveID: Int?

    private var revealing = false
    private var liftClipped = false
    /// The opening cover's outline as a mask: `liftView` itself never moves for it, so a menu holding
    /// it keeps its own geometry and animations.
    private lazy var revealMask: UIView = {
        let mask = UIView()
        mask.backgroundColor = .black
        mask.layer.cornerCurve = .continuous
        return mask
    }()
    /// The parts around the message, where they stood before the move and where they go.
    private var chromeBefore: [(UIView, CGPoint)] = []
    private var heldChrome: [(UIView, CGPoint, CGPoint)] = []

    private func holdChrome() {
        var views: [UIView] = [nameLabel, avatar, footerLabel, footerGlyph, footerMark, footerSpinner, timeLabel, replyGlyph]
        if let sendingBar, sendingBar.alpha > 0 { views.append(sendingBar) }
        if hasSeenView { views.append(seenView) }
        // Only what is drawn now, from where it is drawn: a part that comes in with the new shape appears
        // where it goes.
        chromeBefore = views.filter { !$0.isHidden && !$0.bounds.isEmpty }.map { view in
            if let drawn = view.layer.presentation(), Self.stopMoves(of: view.layer) { view.center = drawn.position }
            return (view, view.center)
        }
    }

    /// Stops the moves (place, size, corner) running on `layer`, not its fades or its transform.
    /// Returns whether one was running.
    @discardableResult
    static func stopMoves(of layer: CALayer) -> Bool {
        let moves = (layer.animationKeys() ?? []).filter { $0.hasPrefix("position") || $0.hasPrefix("bounds") || $0.hasPrefix("cornerRadius") }
        for key in moves { layer.removeAnimation(forKey: key) }
        return !moves.isEmpty
    }

    private func pinDrawnOutline() {
        guard liftClipped, let drawn = revealMask.layer.presentation(), Self.stopMoves(of: revealMask.layer) else { return }
        revealMask.frame = drawn.frame
        revealMask.layer.cornerRadius = drawn.cornerRadius
    }

    /// This row's cover is on its way and the move has not ended.
    var coverMoving: Bool { coverHeld && !coverPending && moveID != nil }

    /// The row changes again while its cover moves (an edit, a picture's size, another row's Show or
    /// Hide): the move goes on from where it is drawn to the new shape, as part of the next move, which
    /// ends it. Call before the row takes its new layout.
    func carryMove() {
        guard coverMoving else { return }
        coverView.pinDrawn()
        pinDrawnOutline()
        holdChrome()
    }

    /// The bubble's corner, which its photos and its card share.
    private var contentRadius: CGFloat {
        guard let frame = layout?.contentFrame else { return 0 }
        return min(MessagesDesign.bubbleRadius, frame.height / 2)
    }

    private func clipLift(to rect: CGRect, radius: CGFloat) {
        if !liftClipped {
            liftClipped = true
            revealMask.layer.removeAllAnimations()
            liftView.mask = revealMask
        }
        revealMask.layer.cornerRadius = radius
        revealMask.frame = rect
    }

    private func endRevealClip() {
        revealing = false
        guard liftClipped else { return }
        liftClipped = false
        revealMask.layer.removeAllAnimations()
        liftView.mask = nil
    }

    #if DEBUG
    var countdownPartsForTest: (ring: CountdownRingView, time: UILabel, answers: [UIView])? {
        guard hasCountdownViews else { return nil }
        return (countdownRing, countdownTime, countdownCapsules)
    }

    /// What a held countdown shows, for a UI test (`-PlainHoldProbe`): whether the time is part of what
    /// lifts and inside its outline, its words and opacity, and where it is drawn (points, the scene's
    /// space).
    func countdownHoldProbe() -> String {
        guard hasCountdownViews, !countdownTime.isHidden, let window = countdownTime.window else { return "time none" }
        let inLift = countdownTime.isDescendant(of: liftView)
        let center = countdownTime.convert(CGPoint(x: countdownTime.bounds.midX, y: countdownTime.bounds.midY), to: liftView)
        let inPath = inLift && (liftPath()?.path.contains(center) ?? false)
        let space: UICoordinateSpace = window.windowScene?.coordinateSpace ?? window
        // Lifted, the system draws `liftView` through a portal in its menu, so the time's place is read
        // through that. On the simulator the place is off by tens of points (the portal's container is
        // offset): it tells only that the time stands still between readings.
        let mirror = Self.mirror(of: liftView)
        let screen: CGRect
        if let mirror {
            let inLiftView = countdownTime.convert(countdownTime.bounds, to: liftView)
            screen = mirror.convert(inLiftView, to: mirror.window?.windowScene?.coordinateSpace ?? space)
        } else {
            screen = countdownTime.convert(countdownTime.bounds, to: space)
        }
        let drawn = countdownTime.layer.presentation()?.opacity ?? countdownTime.layer.opacity
        return String(
            format: "mirror %d inLift %d inPath %d alpha %.2f frame %.1f %.1f %.1f %.1f text %@",
            mirror != nil ? 1 : 0, inLift ? 1 : 0, inPath ? 1 : 0, drawn, screen.minX, screen.minY, screen.width, screen.height, countdownTime.text ?? ""
        )
    }

    /// The portal in any window of this scene whose `sourceView` is `source`. Test builds only.
    static func mirror(of source: UIView) -> UIView? {
        guard let scene = source.window?.windowScene else { return nil }
        func find(_ view: UIView) -> UIView? {
            if view !== source, String(describing: type(of: view)).contains("Portal"), view.responds(to: NSSelectorFromString("sourceView")),
               (view.value(forKey: "sourceView") as? UIView) === source {
                return view
            }
            for sub in view.subviews { if let found = find(sub) { return found } }
            return nil
        }
        for window in scene.windows { if let found = find(window) { return found } }
        return nil
    }

    var debugCaptionHolds: [String] = []
    /// Runs right after a caption hold is set up, in the same layout pass (tests: the main thread's
    /// other work before the commit).
    static var afterCaptionHoldForTests: (() -> Void)?

    /// A photo's caption as drawn now: its lines, their opacity, and the opening outline (nil once it
    /// is gone), in `liftView`'s space.
    func debugCaptionClip() -> (words: CGRect, opacity: Float, outline: CGRect?)? {
        // Nil before its first frame.
        guard captionView != nil, !textLabel.isHidden, let words = textLabel.layer.presentation() else { return nil }
        if liftClipped {
            guard let outline = revealMask.layer.presentation() else { return nil }
            return (captionLines(in: words.frame), words.opacity, outline.frame)
        }
        return (captionLines(in: words.frame), words.opacity, nil)
    }

    /// The outline a reveal shows through as drawn now (nil when there is none), the cover as drawn,
    /// and where the content stands at rest, in `liftView`'s space.
    func debugRevealOutline() -> (outline: CGRect?, cover: CGRect?, content: CGRect?) {
        let outline = liftClipped ? (revealMask.layer.presentation() ?? revealMask.layer).frame : nil
        let cover = hasCoverView && !coverView.isHidden ? (coverView.layer.presentation() ?? coverView.layer).frame : nil
        return (outline, cover, layout?.contentFrame.map(placed))
    }

    /// The cover and the message's parts as drawn now, in the row.
    func debugCoverParts() -> (cover: CGRect?, coverAlpha: CGFloat?, glyphAlpha: CGFloat?, contentAlpha: CGFloat?, footerY: CGFloat?) {
        func shown(_ view: UIView) -> CALayer { view.layer.presentation() ?? view.layer }
        let cover = hasCoverView && !coverView.isHidden ? coverView : nil
        let content: UIView? = hasMediaView && !mediaView.isHidden ? mediaView : hasCardView && !cardView.isHidden ? cardView
            : !bubbleView.isHidden ? bubbleView : nil
        return (
            cover.map { shown($0).frame }, cover.map { CGFloat(shown($0).opacity) }, cover.map { CGFloat(shown($0.glyphView).opacity) },
            content.map { CGFloat(shown($0).opacity) }, footerLabel.isHidden ? nil : shown(footerLabel).frame.minY
        )
    }
    #endif

    /// What the message holds waits unseen, each part keeping the alpha it comes back to.
    private func holdContent(_ only: [UIView]? = nil) {
        var parts: [UIView] = [bubbleView, textLabel, quoteRule, quoteAuthor, quoteText, reactions]
        if hasCardView { parts.append(cardView) }
        if hasMediaView { parts.append(mediaView) }
        for (bubble, label) in editBubbles { parts += [bubble, label] }
        parts += packageStripViews.filter { !$0.isHidden } as [UIView]
        if let only { parts = only }
        for part in parts { part.layer.removeAnimation(forKey: "opacity") }
        // A part this configure set again (a failed send's dimming) keeps the new value.
        heldAlphas = parts.map { part in (part, part.alpha > 0 ? part.alpha : heldAlphas.first { $0.view === part }?.alpha ?? 1) }
        for part in parts { part.alpha = 0 }
        if only == nil { leavingReactions?.isHidden = true }
    }

    private func releaseContent() {
        for (view, alpha) in heldAlphas { view.alpha = alpha }
        heldAlphas = []
    }

    /// With no motion: Reduce Motion, or a cell that was not on screen.
    func endCoverNow() {
        // A move still under way is its own to end.
        guard coverHeld, !coverPending, moveID == nil else { return }
        coverHeld = false
        moveID = nil
        endRevealClip()
        for (view, _, to) in heldChrome { view.center = to }
        heldChrome = []
        chromeBefore = []
        coverView.layer.removeAllAnimations()
        coverView.alpha = 1
        if let frame = layout?.cover {
            coverView.frame = placed(frame)
            coverView.setGlyphShown(true)
        } else {
            coverView.isHidden = true
            releaseContent()
        }
    }

    private static func footer(_ text: String, retries: Bool, warns: Bool, edits: Bool, fonts: ChatFonts) -> NSAttributedString {
        let attributed = NSMutableAttributedString(string: text, attributes: [
            .font: fonts.footer, .foregroundColor: retries || warns ? MessagesDesign.failed : Palette.inkSecondary,
        ])
        if edits {
            // The accent says it can be tapped.
            for word in [MessagesWording.edited, MessagesWording.hideEdits] {
                let range = (text as NSString).range(of: word)
                if range.location != NSNotFound { attributed.addAttribute(.foregroundColor, value: Palette.accentOnPaper, range: range) }
            }
        }
        if retries || warns {
            var range = (text as NSString).range(of: retries ? MessagesWording.retry : MessagesWording.review, options: .backwards)
            if retries, range.location == NSNotFound { range = (text as NSString).range(of: MessagesWording.tryAgain, options: .backwards) }
            if range.location != NSNotFound {
                attributed.addAttributes([.font: fonts.footerStrong, .foregroundColor: Palette.accentOnPaper], range: range)
            }
        }
        return attributed
    }

    /// At once when it is decoded, else the blurred stand-in now and the picture fading in.
    private func showPicture(of message: ChatMessage, pictures: ChatPictures) {
        let id = message.id
        if let image = pictures.cached(id) {
            picturedMessage = id
            return cardView.setPicture(image, fades: false)
        }
        if picturedMessage != id {
            // Set first: a stand-in decoded before answers at once.
            picturedMessage = id
            cardView.setPicture(nil, fades: false)
            pictures.loadThumb(message) { [weak self] thumb in
                // Only while the picture itself has not landed.
                guard let self, self.picturedMessage == id, let thumb, pictures.cached(id) == nil else { return }
                self.cardView.setPicture(thumb, fades: false)
            }
        }
        guard ChatPictures.Source(message) != nil else { return }
        pictures.load(message) { [weak self] image in
            guard let self, self.picturedMessage == id, let image else { return }
            self.cardView.setPicture(image, fades: true)
        }
    }

    // MARK: VoiceOver

    var accessibilityActionsProvider: (() -> [UIAccessibilityCustomAction])?

    override var accessibilityCustomActions: [UIAccessibilityCustomAction]? {
        get {
            guard let message else { return nil }
            var actions = accessibilityActionsProvider?() ?? []
            if let layout, let open = onOpenMention, !message.isCovered {
                let text = (layout.attributedText?.string ?? "") as NSString
                var seen = Set<UUID>()
                let id = message.id
                for (range, mention) in layout.mentions where seen.insert(mention.person).inserted && NSMaxRange(range) <= text.length {
                    let name = text.substring(with: range)
                    actions.append(UIAccessibilityCustomAction(name: MessagesWording.openPerson(name)) { [weak self] _ in
                        // Held by VoiceOver: it runs only while this row still shows that message.
                        guard let shown = self?.message, shown.id == id, !shown.isCovered else { return false }
                        open(mention)
                        return true
                    })
                }
            }
            if !message.seenBy.isEmpty {
                let people = message.seenBy
                actions.append(UIAccessibilityCustomAction(name: MessagesWording.seenByTitle) { _ in
                    UIAccessibility.post(notification: .announcement, argument: MessagesWording.seenByList(people))
                    return true
                })
            }
            return actions
        }
        set {}
    }

    var onActivateCover: (() -> Bool)?

    override func accessibilityActivate() -> Bool {
        ActivationWithoutTouch.announce(self)
        if message?.isCovered == true, let onActivateCover, onActivateCover() { return true }
        return super.accessibilityActivate()
    }

    /// On the bubble or the card, not on the row's empty half, so a double tap opens what a finger's
    /// tap would.
    override var accessibilityActivationPoint: CGPoint {
        get {
            guard let view = focusView, view.window != nil else { return super.accessibilityActivationPoint }
            let frame = UIAccessibility.convertToScreenCoordinates(view.bounds, in: view)
            return CGPoint(x: frame.midX, y: frame.midY)
        }
        set {}
    }

    var links: [URL] { coverPending ? [] : layout?.links.map(\.url) ?? [] }

    // MARK: Hit testing

    enum Part {
        case card, bubble, quote, footer, link(URL), mention(ChatMention), media(ChatMediaView.Part), cover, countdownAnswer(CountdownAnswer), reactions, none
        /// A code in the text, or a strip's words.
        case packageTrack(PackageCode)
        /// A strip's glyph.
        case packageSave(PackageCode)
    }

    /// Where the message is drawn in the cell, as placed: what a menu about it points at.
    var focusFrame: CGRect? {
        guard let focus = layout?.focus ?? layout?.text else { return nil }
        let rtl = effectiveUserInterfaceLayoutDirection == .rightToLeft
        let placed = rtl ? CGRect(x: columnWidth - focus.maxX, y: focus.minY, width: focus.width, height: focus.height) : focus
        return body.convert(placed, to: self)
    }

    func part(at point: CGPoint) -> Part {
        guard let layout, case .bubble = layout.row else { return .none }
        let inBody = convert(point, to: body)
        if coverShows {
            if !footerLabel.isHidden, footerLabel.frame.insetBy(dx: -12, dy: -14).contains(inBody) { return .footer }
            return coverView.frame.insetBy(dx: -8, dy: -8).contains(inBody) ? .cover : .none
        }
        // 44 pt tall whatever its drawn height.
        if !reactions.isHidden {
            let extra = max(0, (44 - reactions.frame.height) / 2)
            if reactions.frame.insetBy(dx: -4, dy: -extra).contains(inBody) { return .reactions }
        }
        // A strip's own bounds first, then its reach: 44 pt for the strip that is the whole message, a few
        // points for a chip, so the lines above and below it keep their links.
        for reach in [false, true] {
            for strip in packageStrips {
                guard let code = strip.code else { continue }
                let local = liftView.convert(body.convert(inBody, to: liftView), to: strip)
                let grow = reach ? (layout.packageOnly ? max(0, (44 - strip.bounds.height) / 2) : 4) : 0
                guard strip.bounds.insetBy(dx: reach ? -2 : 0, dy: -grow).contains(local) else { continue }
                return strip.saveTarget.contains(local) ? .packageSave(code) : .packageTrack(code)
            }
        }
        if !footerLabel.isHidden, footerLabel.frame.insetBy(dx: -12, dy: -14).contains(inBody) { return .footer }
        if hasCardView, !cardView.isHidden, cardView.frame.contains(inBody) { return .card }
        if hasMediaView, !mediaView.isHidden, mediaView.frame.insetBy(dx: -4, dy: -4).contains(inBody) {
            let part = mediaView.part(at: body.convert(inBody, to: mediaView))
            if part != .none { return .media(part) }
        }
        if !quoteText.isHidden, quoteAuthor.frame.union(quoteText.frame).insetBy(dx: -10, dy: -6).contains(inBody) { return .quote }
        // 44 pt tall whatever its drawn height.
        for capsule in countdownCapsules where !capsule.isHidden {
            let extra = max(0, (44 - capsule.frame.height) / 2)
            if capsule.frame.insetBy(dx: -2, dy: -extra).contains(inBody) { return .countdownAnswer(capsule.answer) }
        }
        if !textLabel.isHidden, textLabel.frame.insetBy(dx: -12, dy: -8).contains(inBody) {
            let inText = body.convert(inBody, to: textLabel)
            if let mention = mention(at: inText) { return .mention(mention) }
            if let url = link(at: inText) { return .link(url) }
            if let code = packageCode(at: inText) { return .packageTrack(code) }
            return .bubble
        }
        if !countdownTime.isHidden, countdownTime.frame.union(countdownRing.frame).insetBy(dx: -12, dy: -8).contains(inBody) { return .bubble }
        return .none
    }

    /// Whether `point` (in the cell) is on the message itself, not the empty side of its row: a
    /// trailing swipe there is a reply, anywhere else it is Back. Frames only: asked as a swipe begins.
    func isOnMessage(at point: CGPoint) -> Bool {
        guard let layout, case .bubble = layout.row else { return false }
        let inBody = convert(point, to: body)
        let parts: [UIView?] = [
            hasCardView ? cardView : nil, hasMediaView ? mediaView : nil, bubbleView, quoteText, quoteAuthor, hasCoverView ? coverView : nil,
        ]
        let slop = -CGFloat(FixedChoices.messagesReplySwipeSlop)
        return parts.contains { part in
            guard let part, !part.isHidden, part.superview === liftView else { return false }
            return part.frame.insetBy(dx: slop, dy: slop).contains(inBody)
        }
    }

    private func link(at point: CGPoint) -> URL? {
        guard let layout, !layout.links.isEmpty, let character = character(at: point) else { return nil }
        return layout.links.first { NSLocationInRange(character, $0.range) }?.url
    }

    private func packageCode(at point: CGPoint) -> PackageCode? {
        guard let layout, !layout.packageCodes.isEmpty, let character = character(at: point) else { return nil }
        return layout.packageCodes.first { NSLocationInRange(character, $0.range) }
    }

    /// Each strip's glyph follows the saved state, filling with its motion when `animated`.
    func refreshPackages(animated: Bool) {
        for strip in packageStrips {
            guard let key = strip.code?.key else { continue }
            let state = packageState?(key) ?? (saved: false, name: nil)
            strip.setSaved(state.saved, name: state.name, animated: animated && window != nil)
        }
    }

    /// The last reactions going as the new ones come: a pill of its own, so each has its text and size.
    private var leavingReactions: PillLabel?

    #if DEBUG
    /// Nil once it is gone.
    var leavingReactionsForTests: String? { leavingReactions.flatMap { $0.isHidden ? nil : $0.text } }
    #endif

    /// The pill grows out of the bubble's edge on the rows' own spring, gives way in place to another
    /// text, or shrinks back. A later configure with the same text never comes here, so nothing starts
    /// again. Reduce Motion: the conversation crossfades it all.
    private func moveReactions(from old: (text: String, frame: CGRect, opacity: Float)?) {
        guard UIView.areAnimationsEnabled, !Motion.prefersCrossfade else { return }
        func folded(_ height: CGFloat) -> CGAffineTransform {
            CGAffineTransform(translationX: 0, y: -height * (1 - Motion.popoverStartScale) / 2)
                .scaledBy(x: Motion.popoverStartScale, y: Motion.popoverStartScale)
        }
        if let old {
            let pill = leavingReactions ?? {
                let pill = PillLabel()
                Self.stylePill(pill)
                pill.isAccessibilityElement = false
                leavingReactions = pill
                return pill
            }()
            UIView.performWithoutAnimation {
                pill.layer.removeAllAnimations()
                pill.transform = .identity
                pill.frame = old.frame
                pill.text = old.text
                pill.font = reactions.font
                pill.textColor = Palette.ink
                pill.layer.borderColor = reactions.layer.borderColor
                pill.layer.cornerRadius = reactions.layer.cornerRadius
                pill.alpha = CGFloat(old.opacity)
                pill.isHidden = false
                liftView.insertSubview(pill, aboveSubview: reactions)
            }
            let goes = reactions.isHidden
            UIView.animate(withDuration: Motion.suggestionFade, delay: 0, options: [.curveLinear, .allowUserInteraction]) {
                pill.alpha = 0
                if goes { pill.transform = folded(old.frame.height) }
            } completion: { done in
                if done { pill.isHidden = true }
            }
        }
        // Under the old one, a pill of the same shape needs no fade: nothing shows through.
        guard !reactions.isHidden, old?.frame != reactions.frame else { return }
        UIView.performWithoutAnimation {
            reactions.layer.removeAllAnimations()
            reactions.alpha = 0
            reactions.transform = old == nil ? folded(reactions.bounds.height) : .identity
        }
        UIView.animate(withDuration: Motion.suggestionFade, delay: 0, options: [.curveLinear, .allowUserInteraction]) {
            self.reactions.alpha = 1
        }
        Motion.animate(spring: Motion.contentSpring) { self.reactions.transform = .identity }
    }

    private static func stylePill(_ pill: UILabel) {
        pill.textAlignment = .center
        pill.backgroundColor = Palette.paperCard
        pill.numberOfLines = 0
        pill.layer.borderWidth = 0.5
        pill.layer.borderColor = Palette.paperHairline.cgColor
        pill.clipsToBounds = true
    }

    private func showPackages(_ layout: ChatRowLayout, fonts: ChatFonts) {
        while packageStripViews.count < layout.packageStrips.count {
            let strip = ChatPackageStripView()
            // Over the bubble and its words, under the reactions' pill and any cover.
            liftView.insertSubview(strip, aboveSubview: textLabel)
            packageStripViews.append(strip)
        }
        for (index, strip) in packageStripViews.enumerated() {
            guard index < layout.packageStrips.count else {
                strip.isHidden = true
                continue
            }
            let item = layout.packageStrips[index]
            strip.isHidden = false
            if !layout.packageOnly, let text = layout.text {
                // The words read left to right whatever the interface: a chip is placed with the text, then at its
                // offset in it, never mirrored alone.
                let words = placed(text)
                strip.frame = item.frame.offsetBy(dx: words.minX - text.minX, dy: words.minY - text.minY)
            } else {
                strip.frame = placed(item.frame)
            }
            let state = packageState?(item.code.key) ?? (saved: false, name: nil)
            strip.configure(item.code, saved: state.saved, savedName: state.name, fonts: fonts, isWholeMessage: layout.packageOnly)
        }
    }

    /// Each chip's placeholder (an attachment character) as its code again, in order.
    nonisolated static func spokenWithCodes(_ text: String, strips: [(code: PackageCode, frame: CGRect)]) -> String {
        guard !strips.isEmpty else { return text }
        var codes = strips.map(\.code.written).makeIterator()
        var spoken = ""
        for character in text {
            if character == "\u{FFFC}", let code = codes.next() {
                spoken += code
            } else if character != "\u{2060}" { // A chip's glue (`chipGlue`): not spoken.
                spoken.append(character)
            }
        }
        return spoken
    }

    private func mention(at point: CGPoint) -> ChatMention? {
        guard let layout, !layout.mentions.isEmpty, let character = character(at: point) else { return nil }
        return layout.mentions.first { NSLocationInRange(character, $0.range) }?.mention
    }

    private func character(at point: CGPoint) -> Int? {
        guard let layout, let text = layout.attributedText else { return nil }
        let storage = NSTextStorage(attributedString: text)
        let manager = NSLayoutManager()
        let container = NSTextContainer(size: textLabel.bounds.size)
        container.lineFragmentPadding = 0
        manager.addTextContainer(container)
        storage.addLayoutManager(manager)
        let glyph = manager.glyphIndex(for: point, in: container)
        guard manager.boundingRect(forGlyphRange: NSRange(location: glyph, length: 1), in: container).insetBy(dx: -4, dy: -4).contains(point)
        else { return nil }
        return manager.characterIndexForGlyph(at: glyph)
    }

    var onOpenMention: ((ChatMention) -> Void)?

    /// The pill overlaps the bubble's foot, so a lifted message takes it whole.
    var reactionsView: UIView? { reactions.isHidden ? nil : reactions }

    var focusView: UIView? {
        guard let layout, case .bubble = layout.row else { return nil }
        if hasMediaView, !mediaView.isHidden, layout.bubble == nil { return mediaView }
        if hasMediaView, !mediaView.isHidden, layout.media != nil { return mediaView }
        if hasCardView, !cardView.isHidden, layout.bubble == nil { return cardView }
        if coverShows { return coverView }
        if layout.bubble != nil { return bubbleView }
        if hasCardView, !cardView.isHidden { return cardView }
        return textLabel
    }

    // MARK: Swipes

    /// - Parameters:
    ///   - reply: how far the row has been pulled toward a reply, in points.
    ///   - times: how far the conversation has been pulled to show its times.
    func setSwipe(reply: CGFloat, armed: Bool, times: CGFloat) {
        let rtl = effectiveUserInterfaceLayoutDirection == .rightToLeft
        let direction: CGFloat = rtl ? -1 : 1
        let own = message?.isOwn ?? false
        // The user's bubbles make room for the times.
        let shift = reply * direction - (own ? times * direction : 0)
        body.transform = shift == 0 ? .identity : CGAffineTransform(translationX: shift, y: 0)
        timeLabel.transform = times == 0 ? .identity : CGAffineTransform(translationX: -times * direction, y: 0)
        timeLabel.alpha = min(1, times / 24)
        let arm = CGFloat(FixedChoices.messagesReplySwipeArm)
        replyGlyph.alpha = message == nil ? 0 : min(1, max(0, (reply - 12) / (arm - 12)))
        replyGlyph.tintColor = armed ? Palette.accentOnPaper : Palette.inkSecondary
        let scale = armed ? 1.15 : 0.7 + 0.3 * min(1, reply / arm)
        replyGlyph.transform = CGAffineTransform(scaleX: scale, y: scale)
    }

    /// Only the bar, or a file's ring, changes: nothing is measured again.
    func setTransfer(_ fraction: Double?, items: [Int: Double] = [:]) {
        if sendingBarMessage != nil, let message, sendingBarMessage == message.id, let fraction {
            sendingBar?.setProgress(message.isOwn ? fraction : ChatTimeline.received(message, transfer: fraction))
        }
        guard hasMediaView, !mediaView.isHidden else { return }
        shownTransfer = (fraction, items)
        mediaView.setTransfer(fraction, items: items)
        showComing(fraction, items: items)
    }

    private var shownTransfer: (fraction: Double?, items: [Int: Double])?

    /// What being in sight adds to a row that was filled in before: its words' clock and light. One made ready a
    /// while ago hears what came since.
    func showInSight(_ fraction: Double?, items: [Int: Double]) {
        if let shownTransfer, shownTransfer == (fraction, items) { showComing(fraction, items: items) } else { setTransfer(fraction, items: items) }
    }

    // MARK: Photos on their way

    /// The words in the bar's place, under what comes here.
    private var coming: ChatComingLine?
    private var comingMessage: UUID?
    private var comingFont: UIFont?
    private var comingTask: Task<Void, Never>?
    /// In sight, as the chat says: one made ready ahead starts no clock and hears nothing.
    private(set) var isInSight = false
    /// Bytes for another message end it.
    var waitsForSignal: Bool { coming?.words == .waiting }
    private weak var mediaPictures: ChatMediaPictures?
    #if DEBUG
    var comingForTest: ChatComingLine? { coming }
    #endif

    private func showComing(_ fraction: Double?, items: [Int: Double]) {
        comingTask?.cancel()
        comingTask = nil
        guard let message, !message.isCovered, !coverPending, let layout, layout.footerIsSendRow, let frame = layout.footer,
              ChatTimeline.receives(message), let mediaPictures
        else { return endComing() }
        let now = CACurrentMediaTime()
        guard var state = mediaPictures.comings[message.id] ?? (isInSight ? PhotoComing(since: now) : nil) else {
            coming?.hide(over: 0)
            return
        }
        let before = state.share
        state.report(
            ChatTimeline.received(message, transfer: fraction, items: items),
            rest: mediaView.showsOneThatIsHere ? message.media.count { $0.state == .loading } : nil, isClear: mediaView.showsMiddle, at: now
        )
        if isInSight, state.share > before { mediaPictures.heardAt = now }
        let shown = state.line(at: now, heardAt: mediaPictures.heardAt)
        if isInSight { mediaPictures.comings[message.id] = state }
        sayComing(MessagesWording.share(Int(state.share * 100)))
        if isInSight, let next = state.nextChange(after: now, heardAt: mediaPictures.heardAt) {
            comingTask = Task { [weak self] in
                try? await Task.sleep(for: .seconds(next - now))
                guard !Task.isCancelled, let self else { return }
                self.showComing(fraction, items: items)
            }
        }
        let isNew = comingMessage != message.id
        comingMessage = message.id
        guard let shown else {
            coming?.hide(over: 0)
            return
        }
        let line = coming ?? {
            let line = ChatComingLine()
            body.addSubview(line)
            coming = line
            return line
        }()
        // From the picture's own edge as far as the row goes: never cut by a narrow picture, and nothing moves for it.
        let trailing = footerLabel.textAlignment == .right, own = placed(frame), edge = CGFloat(12)
        line.frame = trailing ? CGRect(x: edge, y: own.minY, width: own.maxX - edge, height: own.height)
            : CGRect(x: own.minX, y: own.minY, width: columnWidth - edge - own.minX, height: own.height)
        line.rests = !isInSight
        line.say(
            MessagesWording.coming(shown, video: message.media.allSatisfy { $0.kind == .video }), words: shown.words, font: comingFont ?? .preferredFont(forTextStyle: .caption1),
            trailing: trailing, animated: !isNew && window != nil
        )
    }

    /// Its photos are here (the line goes as the last one turns sharp), or the cell shows something else.
    private func endComing() {
        sayComing(nil)
        // None is on its way: here, or waiting for a tap, which starts anew.
        if let message, !ChatTimeline.receives(message) { mediaPictures?.comings[message.id] = nil }
        guard let id = comingMessage else { return }
        // One just covered or unsent has no media left: its line goes at once.
        if let message, message.id == id, !message.media.isEmpty, message.media.allSatisfy({ $0.state == .ready }), !coverPending {
            coming?.hide(over: window != nil ? Motion.unblur : 0)
        } else {
            comingMessage = nil
            coming?.hide(over: 0)
        }
    }

    private func sayComing(_ share: String?) {
        guard share != accessibilityValue || share == nil else { return }
        accessibilityValue = share
        if !isAccessibilityElement { spokenMessage.accessibilityValue = share }
    }

    func comeInSight() { isInSight = true }

    /// Off screen nothing moves and no clock runs.
    func restComing() {
        isInSight = false
        endComingAtOnce()
    }

    private func endComingAtOnce() {
        sayComing(nil)
        comingTask?.cancel()
        comingTask = nil
        coming?.hide(over: 0)
        comingMessage = nil
    }

    /// `top`: the header's lower edge, in the cell.
    func keepCancelInSight(below top: CGFloat) {
        guard hasMediaView, !mediaView.isHidden else { return }
        mediaView.keepCancelInSight(below: top - mediaView.frame.minY)
    }

    var captionView: UIView? { layout?.media != nil && layout?.bubble != nil ? bubbleView : nil }

    // MARK: Countdowns

    private func showCountdown(_ message: ChatMessage, layout: ChatRowLayout, fonts: ChatFonts, own: Bool) {
        let c = coverShows ? nil : message.countdown
        // Nothing of an answer's flight stays outside the cover, from this configure on.
        if coverShows { cancelFlights() }
        countdown = c
        guard let c, let line = layout.countdownLine else {
            if hasCountdownViews {
                countdownRing.isHidden = true
                countdownTime.isHidden = true
                countdownCapsules.forEach { $0.isHidden = true }
            }
            if hasCountdownIntro { countdownIntro.isHidden = true }
            return
        }
        hasCountdownViews = true
        let ink = own ? fonts.ownText : fonts.theirText
        let now = Date()
        if let ring = layout.countdownRing, let time = layout.countdownTime {
            countdownRing.isHidden = false
            countdownRing.frame = placed(ring)
            countdownRing.setColors(ink: ink, track: ink.withAlphaComponent(0.22))
            countdownRing.show(c, now: now, reduceMotion: Motion.prefersCrossfade)
            countdownTime.isHidden = false
            countdownTime.frame = placed(time)
            countdownTime.font = ChatMeasurer.countdownFont(fonts)
            countdownTime.textColor = ink
            countdownTime.textAlignment = effectiveUserInterfaceLayoutDirection == .rightToLeft ? .right : .left
            countdownSaidNow = c.isNow(at: now)
            // Zero re-measures the row while the digits fade: the flip puts "Now" in itself, after they are
            // gone.
            if countdownTime.layer.animationKeys()?.isEmpty ?? true {
                countdownTime.text = countdownSaidNow ? CountdownWording.now : CountdownWording.clock(c.end.timeIntervalSince(now))
            }
        } else {
            countdownRing.isHidden = true
            countdownTime.isHidden = false
            countdownTime.frame = placed(line)
            countdownTime.font = fonts.footer
            countdownTime.textColor = own ? ink.withAlphaComponent(0.75) : Palette.inkSecondary
            countdownTime.numberOfLines = 0
            countdownTime.text = layout.countdownRecord
        }
        // An answer turns the buttons into its reaction: the chosen emoji flies to the chip, which pops as
        // it lands; the buttons and the one-time line fade in place. Reduce Motion: everything fades in
        // place.
        let answered = capsulesShownFor == message.id && layout.answerCapsules.isEmpty && window != nil
        if answered {
            // One flight per answer, owned by this configuration: a reuse takes its snapshots away and its
            // completions do nothing.
            let token = UUID()
            flightToken = token
            let chip = layout.reactions.map(placed)
            var fading: [UIView] = countdownCapsules.filter { !$0.isHidden }
            if hasCountdownIntro, !countdownIntro.isHidden { fading.append(countdownIntro) }
            for view in fading {
                guard let ghost = view.snapshotView(afterScreenUpdates: false) else { continue }
                ghost.frame = view.frame
                body.addSubview(ghost)
                flightViews.append(ghost)
                UIView.animate(withDuration: Motion.crossfadeDuration, delay: 0, options: [.beginFromCurrentState]) {
                    ghost.alpha = 0
                } completion: { [weak self] _ in self?.land(ghost) }
            }
            if let capsule = countdownCapsules.first(where: { !$0.isHidden && $0.answer == c.myAnswer }), let chip, !Motion.prefersCrossfade,
               let emoji = capsule.emojiView.snapshotView(afterScreenUpdates: false) {
                emoji.frame = capsule.convert(capsule.emojiView.frame, to: body)
                body.addSubview(emoji)
                flightViews.append(emoji)
                emojiInFlight = true
                // The chip counts the answer when the emoji lands: until then it reads as it did.
                let landed = reactions.text
                if let before = reactionsBefore { reactions.text = before } else { reactions.alpha = 0 }
                let scale = min(1, fonts.reaction.pointSize / max(1, fonts.answer.pointSize))
                let landing = CGPoint(x: chip.minX + 8 + emoji.bounds.width * scale / 2, y: chip.midY)
                Motion.animate(spring: Motion.contentSpring) {
                    emoji.center = landing
                    emoji.transform = CGAffineTransform(scaleX: scale, y: scale)
                } completion: { [weak self] in
                    guard let self, self.flightToken == token, self.message?.id == message.id else { return }
                    self.emojiInFlight = false
                    UIView.animate(withDuration: Motion.crossfadeDuration, delay: 0, options: [.beginFromCurrentState]) {
                        emoji.alpha = 0
                    } completion: { [weak self] _ in self?.land(emoji) }
                    // As the row has it now: a reaction that came in during the flight is not undone.
                    self.reactions.text = self.layout?.reactionText ?? landed
                    self.reactions.alpha = 1
                    self.reactions.transform = CGAffineTransform(scaleX: 1.15, y: 1.15)
                    Motion.animate(spring: Motion.quickSpring) { self.reactions.transform = .identity }
                }
            }
        }
        capsulesShownFor = layout.answerCapsules.isEmpty ? nil : message.id
        while countdownCapsules.count < layout.answerCapsules.count {
            // Tapped through the conversation's recognizer (`part(at:)`), which would cancel a button's own
            // touch.
            let capsule = CountdownCapsule(type: .custom)
            capsule.onActivate = { [weak self] answer in
                guard let self, let message = self.message else { return }
                self.onCountdownAnswer?(message, answer)
            }
            body.addSubview(capsule)
            countdownCapsules.append(capsule)
        }
        for (i, capsule) in countdownCapsules.enumerated() {
            guard i < layout.answerCapsules.count else {
                capsule.isHidden = true
                continue
            }
            let item = layout.answerCapsules[i]
            capsule.isHidden = false
            capsule.alpha = 1
            capsule.frame = placed(item.frame)
            capsule.show(item.answer, font: fonts.answer, leading: layout.answerColumn)
        }
        showCountdownWaiting(countdownWaiting?(message))
        if !layout.answerCapsules.isEmpty, let refused = countdownRefused?(message.id) { showCountdownRefused(refused) }
        if let frame = layout.answerIntro, let text = layout.answerIntroText {
            hasCountdownIntro = true
            countdownIntro.isHidden = false
            countdownIntro.alpha = 1
            countdownIntro.font = fonts.answerIntro
            countdownIntro.text = text
            countdownIntro.frame = placed(frame)
            countdownIntro.textAlignment = own == (effectiveUserInterfaceLayoutDirection == .leftToRight) ? .right : .left
            // Also when a re-measure configures the visible row in place.
            if window != nil { onCountdownIntroShown?(self) }
        } else if hasCountdownIntro {
            countdownIntro.isHidden = true
        }
    }

    /// Whether the row still draws an answer waiting (its button held, the others calm).
    var isShowingCountdownWait: Bool {
        countdownCapsules.contains { !$0.isHidden && $0.waiting != .none }
    }

    func showCountdownWaiting(_ answer: CountdownAnswer?) {
        for capsule in countdownCapsules {
            guard !capsule.isHidden, let answer else {
                capsule.setWaiting(.none)
                continue
            }
            capsule.setWaiting(capsule.answer == answer ? .waiting : .calm)
        }
    }

    /// The answer could not be taken: the answers come back, the tapped one's edge Coral for a moment.
    func showCountdownRefused(_ answer: CountdownAnswer) {
        showCountdownWaiting(nil)
        countdownCapsules.first { !$0.isHidden && $0.answer == answer }?.showRefused()
    }

    private func cancelFlights() {
        flightToken = nil
        emojiInFlight = false
        for view in flightViews {
            view.layer.removeAllAnimations()
            view.removeFromSuperview()
        }
        flightViews = []
        reactions.alpha = 1
    }

    private func land(_ view: UIView) {
        view.removeFromSuperview()
        flightViews.removeAll { $0 === view }
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil, showsCountdownIntro { onCountdownIntroShown?(self) }
    }

    var showsCountdownIntro: Bool { hasCountdownIntro && !countdownIntro.isHidden }

    /// One sweep of light across the three buttons as the row first comes on screen (once a visit);
    /// none under Reduce Motion.
    func playIntroSweep() {
        guard let id = message?.id, introSweptFor != id, showsCountdownIntro, !Motion.prefersCrossfade else { return }
        let shown = countdownCapsules.filter { !$0.isHidden }
        guard !shown.isEmpty else { return }
        introSweptFor = id
        let span = shown.map(\.frame).reduce(shown[0].frame) { $0.union($1) }
        for capsule in shown {
            let light = CAGradientLayer()
            light.frame = capsule.bounds
            light.cornerRadius = capsule.bounds.height / 2
            light.startPoint = CGPoint(x: 0, y: 0.5)
            light.endPoint = CGPoint(x: 1, y: 0.5)
            // White is lost on the paper face, so the light is the accent.
            let lagoon = Palette.accentOnPaper.resolvedColor(with: traitCollection)
            let glow = lagoon.withAlphaComponent(traitCollection.userInterfaceStyle == .dark ? 0.4 : 0.3).cgColor
            // The same Lagoon at no alpha: `clear` is black at no alpha, and the band would fade through gray.
            let edge = lagoon.withAlphaComponent(0).cgColor
            light.colors = [edge, glow, edge]
            light.locations = [0, 0.5, 1]
            // One band the width of a button crosses the row: each button sees it while it passes over that
            // button.
            let band = shown[0].frame.width / max(1, span.width)
            let from = -band + (span.minX - capsule.frame.minX) / max(1, capsule.frame.width)
            let to = 1 + band + (span.maxX - capsule.frame.maxX) / max(1, capsule.frame.width)
            let move = CABasicAnimation(keyPath: "locations")
            move.fromValue = [from - band, from, from + band].map { NSNumber(value: Double($0)) }
            move.toValue = [to - band, to, to + band].map { NSNumber(value: Double($0)) }
            move.duration = FixedChoices.messagesCountdownIntroSweepSeconds
            move.fillMode = .backwards
            move.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            light.locations = [NSNumber(value: Double(to - band)), NSNumber(value: Double(to)), NSNumber(value: Double(to + band))]
            // Over the pill's fill, under the emoji and the word.
            capsule.layer.insertSublayer(light, at: 0)
            // In the layer's own time, so a slowed window starts it as late as everything else.
            move.beginTime = light.convertTime(CACurrentMediaTime(), from: nil) + FixedChoices.messagesCountdownIntroSweepDelay
            CATransaction.begin()
            CATransaction.setCompletionBlock { light.removeFromSuperlayer() }
            light.add(move, forKey: "sweep")
            CATransaction.commit()
        }
    }

    /// Once a second while on screen: the time moves on; at zero the digits crossfade to "Now" and the
    /// bubble pulses once (not under Reduce Motion). Returns true when the row needs a new layout.
    /// `held`: the message is lifted in its menu, whose outline would cut the pulse, so there is none.
    @discardableResult
    func tickCountdown(now: Date, held: Bool = false) -> Bool {
        guard let c = countdown, !countdownTime.isHidden, layout?.countdownRing != nil else { return false }
        if Motion.prefersCrossfade, c.isRunning(at: now) { countdownRing.show(c, now: now, reduceMotion: true) }
        // VoiceOver hears the time as it is when it reads the bubble.
        if let around = spokenAround {
            accessibilityLabel = (around.before + [CountdownWording.spoken(c, at: now)] + around.after).filter { !$0.isEmpty }.joined(separator: ", ")
            if !isAccessibilityElement, accessibilityElements?.first as? CountdownSpokenElement === spokenCountdown {
                spokenCountdown.accessibilityLabel = accessibilityLabel
            }
        }
        if c.isNow(at: now) {
            // Shown already at "Now" but from a layout measured while it ran: the answers row must still go.
            guard !countdownSaidNow else { return layout?.answerCapsules.isEmpty == false }
            countdownSaidNow = true
            Signposts.signposter.emitEvent(Signposts.messagesCountdownZero)
            if UIAccessibility.isVoiceOverRunning { UIAccessibility.post(notification: .announcement, argument: CountdownWording.endedAnnouncement) }
            // The digits go, then "Now" comes: two words never share pixels.
            let half = Motion.crossfadeDuration / 2
            UIView.animate(withDuration: half, delay: 0, options: [.beginFromCurrentState, .curveEaseIn]) {
                self.countdownTime.alpha = 0
            } completion: { _ in
                self.countdownTime.text = CountdownWording.now
                UIView.animate(withDuration: half, delay: 0, options: [.beginFromCurrentState, .curveEaseOut]) { self.countdownTime.alpha = 1 }
            }
            countdownRing.show(c, now: now, reduceMotion: Motion.prefersCrossfade)
            if !held { flash() }
            return true
        }
        if c.isRunning(at: now) {
            countdownTime.text = CountdownWording.clock(c.end.timeIntervalSince(now))
            return false
        }
        return true
    }

    /// The outline a hold lifts, in `liftView`: the bubble (or the card, the photos, the cover) with a
    /// photo's caption, a link's card over its words and the reactions' pill; what is left outside goes
    /// blank for the length of the menu. `hasPlate`: false for text with no bubble behind it.
    /// A pill on its way out is part of it, so it fades instead of being cut; `pill` false leaves both out.
    func liftPath(pill: Bool = true) -> (path: UIBezierPath, hasPlate: Bool)? {
        guard let view = focusView else { return nil }
        let frame = view.convert(view.bounds, to: liftView)
        let radius = max(view.layer.cornerRadius, view is ChatMediaView ? MessagesDesign.bubbleRadius : 0)
        var parts = [UIBezierPath(roundedRect: frame, cornerRadius: min(radius, frame.height / 2))]
        if let caption = captionView {
            parts.append(UIBezierPath(roundedRect: caption.convert(caption.bounds, to: liftView), cornerRadius: caption.layer.cornerRadius))
        }
        if hasCardView, !cardView.isHidden, view !== cardView, cardView.superview === liftView {
            let card = cardView.convert(cardView.bounds, to: liftView)
            parts.append(UIBezierPath(roundedRect: card, cornerRadius: min(max(cardView.layer.cornerRadius, MessagesDesign.bubbleRadius), card.height / 2)))
        }
        for pill in pill ? [reactionsView, leavingReactions].compactMap(\.self) : [] where !pill.isHidden {
            let size = pill.bounds.size
            let pillFrame = CGRect(x: pill.center.x - size.width / 2, y: pill.center.y - size.height / 2, width: size.width, height: size.height)
            parts.append(UIBezierPath(roundedRect: pillFrame, cornerRadius: pill.layer.cornerRadius))
        }
        // The parts' union: appended shapes that overlap can wind against each other and leave a hole
        // where they meet.
        let union = parts.dropFirst().reduce(parts[0].cgPath) { $0.union($1.cgPath) }
        return (UIBezierPath(cgPath: union), view !== textLabel)
    }

    /// The row's furniture a hold leaves in place, where the row shows it (tests read it).
    var furnitureViews: [UIView] {
        var views: [UIView] = [nameLabel, avatar, footerLabel, footerGlyph, footerMark, footerSpinner]
        if hasSeenView { views.append(seenView) }
        if hasCountdownViews { views += countdownCapsules }
        if hasCountdownIntro, !countdownIntro.isHidden { views.append(countdownIntro) }
        for (bubble, label) in editBubbles { views += [bubble, label] }
        return views.filter { !$0.isHidden && $0.superview != nil }
    }

    var avatarView: UIView? { avatar.isHidden ? nil : avatar }

    /// A short pulse on the bubble a quote jumped to.
    func flash() {
        guard let view = focusView else { return }
        guard !Motion.prefersCrossfade else { return }
        Motion.animate(Motion.quick, changes: {
            view.transform = CGAffineTransform(scaleX: Motion.pulseScale, y: Motion.pulseScale)
        }, completion: Motion.ensured(Motion.quickSpring) {
            Motion.animate(Motion.zoomReturn) { view.transform = .identity }
        })
    }
}

/// The part of a row a hold lifts. The system may keep it for the length of a menu; back in its row
/// it fills the row again, whatever the row became meanwhile.
final class LiftView: UIView {
    weak var home: UIView?

    override func didMoveToSuperview() {
        super.didMoveToSuperview()
        if let home, superview === home, frame != home.bounds { frame = home.bounds }
    }
}

/// A hidden message's cover: opaque, in its sender's color, the same for every covered message.
final class HiddenCoverView: UIView {
    private let glyph = UIImageView(image: UIImage(systemName: "eye.slash"))
    private var own: Bool?
    #if DEBUG
    var glyphView: UIView { glyph }
    #endif

    override init(frame: CGRect) {
        super.init(frame: frame)
        layer.cornerCurve = .continuous
        clipsToBounds = true
        glyph.contentMode = .center
        glyph.tintColor = Palette.inkSecondary
        glyph.preferredSymbolConfiguration = UIImage.SymbolConfiguration(textStyle: .body)
        addSubview(glyph)
        isAccessibilityElement = false
        registerForTraitChanges([UITraitUserInterfaceStyle.self, UITraitAccessibilityContrast.self]) { (view: HiddenCoverView, _) in
            view.layer.borderColor = Palette.paperHairline.resolvedColor(with: view.traitCollection).cgColor
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func setStyle(own: Bool) {
        guard self.own != own else { return }
        self.own = own
        backgroundColor = own ? MessagesDesign.ownBubble : MessagesDesign.theirBubble
        glyph.tintColor = own ? MessagesDesign.ownTextSecondary : Palette.inkSecondary
        layer.borderWidth = own ? 0 : 0.5
        layer.borderColor = Palette.paperHairline.resolvedColor(with: traitCollection).cgColor
    }

    func setGlyphShown(_ shown: Bool) {
        glyph.alpha = shown ? 1 : 0
        glyph.transform = shown ? .identity : CGAffineTransform(scaleX: 0.6, y: 0.6)
    }

    /// Where the cover is drawn now becomes where it is, and its move stops, so the next one starts
    /// from what is on screen. Its fades go on.
    func pinDrawn() {
        guard let drawn = layer.presentation(), ChatMessageCell.stopMoves(of: layer) else { return }
        ChatMessageCell.stopMoves(of: glyph.layer)
        frame = drawn.frame
        layoutIfNeeded()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        layer.cornerRadius = min(MessagesDesign.bubbleRadius, bounds.height / 2)
        glyph.bounds = CGRect(x: 0, y: 0, width: 32, height: 32)
        glyph.center = CGPoint(x: bounds.midX, y: bounds.midY)
    }
}

/// What a cell needs to show a message's photos beyond its row. The conversation owns them.
struct ChatMediaContext {
    var pictures: ChatMediaPictures
    var stackTop: (UUID) -> Int
    var transfer: (UUID) -> Double?
    var transfers: (UUID) -> [Int: Double] = { _ in [:] }

    @MainActor static let empty = ChatMediaContext(pictures: ChatMediaPictures(), stackTop: { _ in 0 }, transfer: { _ in nil })
}

/// One column of rows whose heights came measured. Finding the rows in a rectangle is a binary
/// search, so a long history costs no more to scroll.
final class ChatCollectionLayout: UICollectionViewLayout {
    private var tops: [CGFloat] = []
    private var heights: [CGFloat] = []
    private var total: CGFloat = 0
    private(set) var width: CGFloat = 0
    static let bottomPadding: CGFloat = Spacing.s

    func setHeights(_ heights: [CGFloat], width: CGFloat) {
        if self.width == width { before = (tops, self.heights) } else { forgetBefore() }
        self.heights = heights
        self.width = width
        tops = []
        tops.reserveCapacity(heights.count)
        var y: CGFloat = 0
        for height in heights {
            tops.append(y)
            y += height
        }
        rowsHeight = y
        total = y + footer + Self.bottomPadding
        invalidateLayout()
    }

    /// Heights and tops worked out already (`ChatRowsPlan`, off the main thread for a long history):
    /// nothing here walks the rows.
    func setLayout(heights: [CGFloat], tops: [CGFloat], rowsHeight: CGFloat, width: CGFloat) {
        if self.width == width { before = (self.tops, self.heights) } else { forgetBefore() }
        self.heights = heights
        self.tops = tops
        self.width = width
        self.rowsHeight = rowsHeight
        total = rowsHeight + footer + Self.bottomPadding
        invalidateLayout()
    }

    /// Replaces heights and tops from `start` to the end in place: nothing before `start` is walked or
    /// copied.
    func replaceTail(from start: Int, heights tailHeights: [CGFloat], width: CGFloat) {
        forgetBefore()
        let clamped = min(max(0, start), heights.count)
        var y: CGFloat = clamped == 0 ? 0 : (clamped < tops.count ? tops[clamped] : rowsHeight)
        heights.removeSubrange(clamped..<heights.count)
        tops.removeSubrange(clamped..<tops.count)
        for height in tailHeights {
            tops.append(y)
            heights.append(height)
            y += height
        }
        self.width = width
        rowsHeight = y
        total = y + footer + Self.bottomPadding
        invalidateLayout()
    }

    /// One row's new height in place: the rows after it shift, nothing else is worked out.
    func setHeight(_ height: CGFloat, at index: Int) {
        guard heights.indices.contains(index) else { return }
        before = (tops, heights)
        let shift = height - heights[index]
        guard shift != 0 else { return }
        heights[index] = height
        for later in (index + 1)..<max(index + 1, tops.count) { tops[later] += shift }
        rowsHeight += shift
        total += shift
        invalidateLayout()
    }

    func firstIndex(below y: CGFloat) -> Int? {
        guard !heights.isEmpty else { return nil }
        var low = 0
        var high = heights.count - 1
        while low < high {
            let mid = (low + high) / 2
            if tops[mid] + heights[mid] <= y { low = mid + 1 } else { high = mid }
        }
        return tops[low] + heights[low] > y ? low : nil
    }

    var rowCount: Int { heights.count }

    private var rowsHeight: CGFloat = 0
    /// The rows' places before the last `setHeights`, until the move after it is laid out
    /// (`forgetBefore`): a row that comes on or leaves the screen in that move slides with the others
    /// instead of fading where it stands.
    private var before: (tops: [CGFloat], heights: [CGFloat]) = ([], [])

    func forgetBefore() { before = ([], []) }

    override func initialLayoutAttributesForAppearingItem(at itemIndexPath: IndexPath) -> UICollectionViewLayoutAttributes? {
        let index = itemIndexPath.item
        guard before.heights.count == heights.count, before.heights.indices.contains(index) else {
            return super.initialLayoutAttributesForAppearingItem(at: itemIndexPath)
        }
        let item = UICollectionViewLayoutAttributes(forCellWith: itemIndexPath)
        item.frame = CGRect(x: originX, y: before.tops[index], width: width, height: before.heights[index])
        return item
    }

    override func finalLayoutAttributesForDisappearingItem(at itemIndexPath: IndexPath) -> UICollectionViewLayoutAttributes? {
        guard before.heights.count == heights.count, !before.heights.isEmpty else {
            return super.finalLayoutAttributesForDisappearingItem(at: itemIndexPath)
        }
        return layoutAttributesForItem(at: itemIndexPath)
    }
    /// Room kept under the last row for the typing bubble. Changing it moves no row.
    var footer: CGFloat = 0 {
        didSet {
            guard footer != oldValue else { return }
            total = rowsHeight + footer + Self.bottomPadding
            invalidateLayout()
        }
    }

    /// In the collection view's coordinates.
    var footerFrame: CGRect { CGRect(x: originX, y: rowsHeight, width: width, height: footer) }

    var contentHeight: CGFloat { total }

    func frame(at index: Int) -> CGRect? {
        guard heights.indices.contains(index) else { return nil }
        return CGRect(x: originX, y: tops[index], width: width, height: heights[index])
    }

    /// The column is centered where the view is wider than it.
    private var originX: CGFloat { max(0, (((collectionView?.bounds.width ?? width) - width) / 2).rounded()) }

    override var collectionViewContentSize: CGSize { CGSize(width: max(width, collectionView?.bounds.width ?? width), height: total) }

    override func layoutAttributesForElements(in rect: CGRect) -> [UICollectionViewLayoutAttributes]? {
        guard !heights.isEmpty else { return [] }
        var low = 0
        var high = heights.count - 1
        while low < high {
            let mid = (low + high) / 2
            if tops[mid] + heights[mid] < rect.minY { low = mid + 1 } else { high = mid }
        }
        var attributes: [UICollectionViewLayoutAttributes] = []
        var index = low
        let originX = originX
        while index < heights.count, tops[index] <= rect.maxY {
            let item = UICollectionViewLayoutAttributes(forCellWith: IndexPath(item: index, section: 0))
            item.frame = CGRect(x: originX, y: tops[index], width: width, height: heights[index])
            attributes.append(item)
            index += 1
        }
        return attributes
    }

    override func layoutAttributesForItem(at indexPath: IndexPath) -> UICollectionViewLayoutAttributes? {
        guard let frame = frame(at: indexPath.item) else { return nil }
        let item = UICollectionViewLayoutAttributes(forCellWith: indexPath)
        item.frame = frame
        return item
    }

    override func shouldInvalidateLayout(forBoundsChange newBounds: CGRect) -> Bool {
        newBounds.width != collectionView?.bounds.width
    }
}
#endif
