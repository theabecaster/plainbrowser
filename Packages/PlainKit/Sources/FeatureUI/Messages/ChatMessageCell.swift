#if os(iOS)
import BrowserCore
import DesignSystem
import Messages
import MessagesCore
import PerfSignposts
import Observation
import UIKit

/// A person's or a group's round picture: the photo when there is one, else the initial on a soft
/// wash of the brand's colors (the same wash for the same person everywhere), or the group glyph.
/// A person's photo is the one in `person.avatar`, else the one Messages holds for their account
/// (`ProfilePhotos`); the view follows that one by itself, so a photo that arrives while it shows
/// fades in without the screen asking. Plain Team wears the app icon the person chose, as an icon:
/// a rounded square in the same frame (`PlainTeamPicture`), following a change of icon.
final class ChatAvatarView: UIView {
    private let imageView = AvatarImageView()
    private let label = UILabel()
    private let glyph = UIImageView()
    private var shown: UUID?
    /// The photo shown or on its way (`ProfilePhotoFile.id`, or the bytes' key).
    private var shownPhoto: String?
    private var person: ChatPerson?
    /// The group shown, when it is one: its photo is looked up by the conversation's id.
    private var group: ChatSummary?
    private var observing = false
    private let teamPicture: PlainTeamPicture
    /// The app icon shown, while this is Plain Team's avatar.
    private(set) var shownIcon: AppIconChoice?
    /// Where the shown photo comes from: its bytes, else its file.
    private var photoSource: (data: Data?, file: ProfilePhotoFile?) = (nil, nil)
    /// The sharper decode on its way (`sharpen`), as "<photo>@<pixels>".
    private var sharpening: String?
    /// The size the photo on screen was decoded for (`AvatarImages.sizes`); 0 with none.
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
        // Only the name changed: the photo on screen stays as it is.
        if samePhoto, imageView.image != nil { return }
        let pixels = AvatarImages.pixels(for: bounds.width)
        if let ready = AvatarImages.shared.cached(photo, pixels: pixels) {
            imageView.image = ready.image
            shownPixels = ready.pixels
            sharpen()
            return
        }
        // A new photo of the same person keeps the old one until the new one is ready.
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
        // A group's photo, where a person's would be; with none, the group's glyph as before.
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
            // The photo was removed: it fades back to the glyph where it stands.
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
        // A new photo of the same group keeps the one before until the new one is ready, then
        // fades over it (or over the glyph).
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

    /// A photo shown from a row's smaller decode in a view that wants the photo's own size (a
    /// header, a pinned face, shown before its first layout): the sharper decode replaces it in
    /// place when ready, with no fade. The same picture: nothing on screen moves or blinks.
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

    /// Plain Team's avatar: the chosen app icon, clipped as an icon. A new icon fades over the one
    /// before where it stands.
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
    /// Every change of the picture, in order (tests): "photo" or "clear", with " fade" when it
    /// crossfades.
    var drawsForTest: [String] { imageView.drawsForTest }
    /// Animations running on the avatar's own layers: a size growing from nothing, a fade.
    var animationsForTest: [String] {
        [layer, imageView.layer, label.layer].flatMap { $0.animationKeys() ?? [] }
    }
    #endif
    var photoKeyForTest: String? { shownPhoto }
    var imageForTest: UIImage? { imageView.image }

    /// Back to a person's or a group's round picture (a reused row).
    private func leaveIcon() {
        shownIcon = nil
        shown = nil
        shownPhoto = nil
        imageView.image = nil
        setNeedsLayout()
    }

    /// Shows again when Messages' photos change (one arrived, one was removed), or Plain Team's
    /// icon or account does.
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

    /// The size this view was last laid out at; zero until its first layout.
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
        // A new avatar's first layout is where it already stands, never grown from nothing: one
        // laid out inside an animation (Info's tab change rebuilds its cells inside a crossfade)
        // showed its photo as a square sliding out of its corner over its wash, its circle
        // rounding as it went (owner, TestFlight 2026-12-18). Later size changes move with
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

    /// The view's own frame takes no animation before its first layout in a window either: it
    /// starts where it is (a fade or a scale still plays).
    override func action(for layer: CALayer, forKey event: String) -> (any CAAction)? {
        if layer === self.layer, laidOutSize == .zero, Self.placeKeys.contains(event) { return NSNull() }
        return super.action(for: layer, forKey: event)
    }
}

/// The avatar's photo layer.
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

/// A label with room around its text: the reaction pill.
private final class PillLabel: UILabel {
    override func drawText(in rect: CGRect) {
        super.drawText(in: rect.insetBy(dx: 8, dy: 4))
    }
}

/// One row of a conversation: a separator or a notice (one centered line), or a message with its
/// card, bubble, quote, reactions and state. Every frame comes measured (`ChatRowLayout`), so
/// showing a row is assigning frames and strings: no Auto Layout, no text measuring while
/// scrolling.
final class ChatMessageCell: UICollectionViewCell {
    static let reuseID = "chat.message"

    /// Everything that moves with a swipe (the times stay behind, at the trailing edge).
    private let body = UIView()
    /// The message itself: its card, photos, bubble, quote, text, reactions and cover. A hold
    /// lifts this view and nothing else, so the row's furniture (the sender's name and face, the
    /// footer, who has read it, earlier versions) stays where it is behind the menu. It fills
    /// `body`, so its parts keep the row's own coordinates.
    let liftView = LiftView()
    private let lineLabel = UILabel()
    private let nameLabel = UILabel()
    private let avatar = ChatAvatarView()
    private(set) lazy var cardView: MessageCardView = {
        let view = MessageCardView()
        liftView.insertSubview(view, at: 0)
        return view
    }()
    private var hasCardView = false
    /// Photos, videos or a file (`ChatMediaView`), made the first time a row shows some.
    private(set) lazy var mediaView: ChatMediaView = {
        let view = ChatMediaView()
        liftView.insertSubview(view, at: 0)
        return view
    }()
    private var hasMediaView = false
    /// The media view when this row has made one (never makes it).
    var mediaViewIfLoaded: ChatMediaView? { hasMediaView ? mediaView : nil }
    /// Earlier versions of an edited message ("Edited" opened them), reused.
    private var editBubbles: [(bubble: UIView, label: UILabel)] = []
    let bubbleView = UIView()
    private let textLabel = UILabel()
    private let quoteRule = UIView()
    private let quoteAuthor = UILabel()
    private let quoteText = UILabel()
    private let reactions = PillLabel()
    private let footerLabel = UILabel()
    /// Beside "Sending…" after Retry: the send is moving (owner 2026-12-07: Retry "feels stuck").
    private let footerSpinner = UIActivityIndicatorView(style: .medium)
    /// The clock before "Sends when Ana accepts" (`Glyph.waiting`: in Messages, waiting to send).
    private let footerGlyph = UIImageView()
    private let timeLabel = UILabel()
    private let replyGlyph = UIImageView(image: UIImage(systemName: "arrowshape.turn.up.left.circle.fill"))

    private(set) var layout: ChatRowLayout?
    private var picturedMessage: UUID?
    /// Plain Team's cards inside the bubble, made the first time a row has some (design §6).
    private(set) lazy var teamCardView: TeamCardView = {
        let view = TeamCardView()
        liftView.addSubview(view)
        return view
    }()
    private var hasTeamCardView = false
    var teamCardViewIfLoaded: TeamCardView? { hasTeamCardView && !teamCardView.isHidden ? teamCardView : nil }
    /// "AI" or "Automatic" under a run in Plain Team's chat.
    private lazy var bylineLabel: UILabel = {
        let label = UILabel()
        label.textColor = Palette.inkSecondary
        label.accessibilityIdentifier = "team.byline"
        body.addSubview(label)
        return label
    }()
    private var hasBylineLabel = false
    /// The package strips (tracking-codes §7.2; packages-polish), reused: the chips in the text,
    /// or the strip that is the whole message. They are the message's own, so a hold lifts them.
    private var packageStripViews: [ChatPackageStripView] = []
    /// Whether a package key is saved, and its name: the strips' glyphs (set by the conversation).
    var packageState: ((String) -> (saved: Bool, name: String?))?
    /// The strips shown, for VoiceOver and the conversation's updates.
    var packageStrips: [ChatPackageStripView] { packageStripViews.filter { !$0.isHidden } }
    /// Where a place card reads its value and whether it opens now; what a card's tap asks for.
    weak var teamPlaces: (any TeamCardPlaces)?
    var onTeamAction: ((ChatMessage, TeamCardAction) -> Void)?
    /// VoiceOver's reading of a message with cards: the message, then each card's controls.
    private lazy var spokenMessage = UIAccessibilityElement(accessibilityContainer: self)
    /// A hidden message's cover (`HiddenMessages`), made the first time a row needs one.
    private lazy var coverView: HiddenCoverView = {
        let view = HiddenCoverView()
        liftView.addSubview(view)
        return view
    }()
    private var hasCoverView = false
    /// A group's faces under the message (group-seen), made the first time a row has some.
    private(set) lazy var seenView: ChatSeenFacesView = {
        let view = ChatSeenFacesView()
        body.addSubview(view)
        return view
    }()
    private var hasSeenView = false
    /// The faces' view when this row has made one (never makes it).
    var seenViewIfLoaded: ChatSeenFacesView? { hasSeenView ? seenView : nil }
    /// A countdown's parts (chat-timer-plan §4.1), made the first time a row has one. The ring
    /// and the time (or the settled record) are drawn inside the bubble, so they are the
    /// message's own: they sit in `liftView`, over the bubble and its text and under the
    /// reactions' pill and any cover, and a hold lifts them with it (owner, 2026-12-15: in the
    /// row they stayed behind, bare under the blur, while the bubble lifted without them). The
    /// answers row under the bubble (the capsules, the faces, "+N") is the row's, as the footer.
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
    /// The one-time line over the answers ("Ana started a countdown. Tap one to answer."), made the
    /// first time a row shows it, and the answers' group for VoiceOver.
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
    /// The reaction chip's words before the latest configure of the same message, or nil.
    private var reactionsBefore: String?
    private var reactionsMessage: UUID?
    /// An answer's snapshots in the air (the emoji, the fading buttons) and the configuration
    /// they belong to.
    private var flightViews: [UIView] = []
    private var flightToken: UUID?
    /// The tapped answer's emoji is on its way to the chip.
    private var emojiInFlight = false
    /// The message whose first-time sweep of light already played in this cell (once a visit).
    private var introSweptFor: UUID?
    /// The row shows the one-time line on screen (configured with it in a window, or moved into one).
    var onCountdownIntroShown: ((ChatMessageCell) -> Void)?
    /// An answer from VoiceOver's double tap on a button (the conversation answers as for a tap).
    var onCountdownAnswer: ((ChatMessage, CountdownAnswer) -> Void)?
    /// The answer the conversation is taking on a message, until the bubble shows it
    /// (countdown-answer-pending): read at every configure, so a row drawn again keeps the wait.
    var countdownWaiting: ((ChatMessage) -> CountdownAnswer?)?
    /// An answer that went back while the row was off screen, shown once when it is drawn.
    var countdownRefused: ((UUID) -> CountdownAnswer?)?
    /// VoiceOver's message element while the answers are their own elements: its actions are the
    /// row's (built only when VoiceOver asks, as the row's own).
    private lazy var spokenCountdown = CountdownSpokenElement(accessibilityContainer: self)
    /// The message whose capsules were showing: an answer turns them into faces in place, in a
    /// crossfade (ui-motion §4.2: the content changes, the place does not).
    private var capsulesShownFor: UUID?
    /// The countdown shown, and whether its time already said "Now" (the flip plays once).
    private(set) var countdown: ChatCountdown?
    private var countdownSaidNow = false
    /// What VoiceOver hears around the countdown's own words, which change as it counts (§14 A1).
    private var spokenAround: (before: [String], after: [String])?
    /// The cover is moving between the message's size and its own (`beginCover`, `beginReveal`):
    /// a reconfigure leaves its frame to the transition.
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
        reactions.textAlignment = .center
        reactions.backgroundColor = Palette.paperCard
        reactions.layer.borderWidth = 0.5
        reactions.layer.borderColor = Palette.paperHairline.cgColor
        reactions.clipsToBounds = true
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
            // A fade still waiting to bring in the last message's parts (its caption's words, its
            // reactions) never holds the next one's unseen.
            var waiting: [UIView] = [textLabel, reactions]
            for (bubble, label) in editBubbles { waiting += [bubble, label] }
            for part in waiting { part.layer.removeAnimation(forKey: "opacity") }
            releaseContent()
        }
        // A row reused as a separator or a notice never shows the last bubble's faces.
        if hasSeenView { seenView.clear() }
        // A chip coming in after an answer's capsule never fades the next message's chip.
        reactions.layer.removeAllAnimations()
        reactions.alpha = 1
        reactions.transform = .identity
        countdown = nil
        countdownSaidNow = false
        // A flip cut short by reuse never leaves the time invisible.
        countdownTime.layer.removeAllAnimations()
        countdownTime.alpha = 1
        capsulesShownFor = nil
        introSweptFor = nil
        reactionsMessage = nil
        // An answer's flight never lands in another message's row.
        cancelFlights()
        countdownCapsules.forEach { $0.layer.sublayers?.filter { $0 is CAGradientLayer }.forEach { $0.removeFromSuperlayer() } }
        onCountdownAnswer = nil
        countdownWaiting = nil
        countdownRefused = nil
        countdownCapsules.forEach { $0.setWaiting(.none); $0.clearRefused() }
        // A row reused as a separator or a notice never shows the last bubble's spinner.
        footerSpinner.stopAnimating()
        footerGlyph.isHidden = true
        sendingBarMessage = nil
        sendingBar?.reset()
        bubbleView.alpha = 1
        body.alpha = 1
        alpha = 1
        transform = .identity
    }

    /// The bar under a photo, a video or a file on its way up, or someone's photo or video on its
    /// way here, and the message it is of. When the row says "Sent" or "Delivered" the bar fills and
    /// gives way to the word, in the same place; under what came here it fills and fades.
    private var sendingBar: ProgressBar?
    private var sendingBarMessage: UUID?
    static let wordComes = "footerWordComes"
    #if DEBUG
    var sendingBarForTest: ProgressBar? { sendingBar }
    #endif

    /// - Returns: whether the bar gives way now, so the word fades in.
    private func showSendingBar(_ frame: CGRect?, message: ChatMessage, transfer: Double?) -> Bool {
        guard let frame else {
            if message.isCovered || coverPending {
                // At once, a bar that fills and fades included.
                sendingBarMessage = nil
                sendingBar?.reset()
            }
            guard sendingBarMessage != nil else { return false }
            // It fills only for a message the server has: one held for an accept, or waiting its
            // turn again, never went. Someone's: only once all of it is here.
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
            // Where it stands already, for a row that comes into view: put there, not run there.
            bar.setProgress(transfer ?? (message.itemsAreUp ? FixedChoices.messagesUploadedShare : 0), animated: false)
        } else if let transfer {
            // None: the transfer ended a moment before the message's own word for it came.
            bar.setProgress(transfer)
        }
        return false
    }

    /// The message this row shows, nil for a separator or a notice. Covered by Hide before its
    /// new layout came (`beginCover`): the cover's copy, so a menu, a tap or VoiceOver can only
    /// treat it as a cover.
    var message: ChatMessage? {
        guard case .bubble(_, let bubble) = layout?.row else { return nil }
        return coverPending ? HiddenMessages.covered(bubble.message) : bubble.message
    }

    /// Hide covered this row before its covered layout arrived (`beginCover`).
    private(set) var coverPending = false
    /// The cover is up and is the message's whole face: a covered row, or one covered early.
    private var coverShows: Bool { hasCoverView && !coverView.isHidden && (layout?.cover != nil || coverPending) }

    func configure(_ layout: ChatRowLayout, fonts: ChatFonts, pictures: ChatPictures, media: ChatMediaContext = .empty) {
        // The same message, no longer held for an accept: its footer changes in a crossfade.
        if self.layout?.id != layout.id {
            for layer in [footerLabel.layer, footerGlyph.layer] { layer.removeAnimation(forKey: Self.wordComes) }
        }
        let leftWaiting = self.layout?.footerWaits == true && !layout.footerWaits && self.layout?.id == layout.id && window != nil
        self.layout = layout
        let width = columnWidth
        let rtl = effectiveUserInterfaceLayoutDirection == .rightToLeft
        func placed(_ rect: CGRect) -> CGRect { self.placed(rect) }
        body.frame = CGRect(x: 0, y: 0, width: width, height: layout.height)
        // Lifted into a menu, it is the menu's to place until it lands.
        if liftView.superview === body { liftView.frame = body.bounds }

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
            mediaView.configure(
                message, layout: mediaLayout, fonts: fonts, pictures: media.pictures, stackTop: media.stackTop(message.id),
                transfer: media.transfer(message.id)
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
            // Quieter than the message: the same bubble, faded, as Messages shows earlier versions.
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
                // Only a code: the bubble is the strip's capsule, the same on both sides.
                bubbleView.backgroundColor = Palette.paperCard
                bubbleView.layer.borderWidth = 0.5
                bubbleView.layer.cornerRadius = frame.height / 2
            } else if layout.teamCardOnly {
                // Only the AI card: the card draws its own frame; the bubble holds it unseen.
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
        // No cover moving: what was held under one comes back (hidden anyway when covered).
        if !coverHeld { releaseContent() }
        if let frame = layout.cover {
            hasCoverView = true
            coverView.isHidden = false
            coverView.setStyle(own: own)
            if coverHeld, revealing {
                // A reveal cut short (Hide Again while it opened): the cover is opaque again now,
                // and closes from the outline as drawn, never snapping out to the whole message
                // first; the message's parts wait unseen (Codex round 50).
                let moving = !(coverView.layer.animationKeys() ?? []).isEmpty
                endRevealClip()
                coverView.pinDrawn()
                coverView.layer.removeAllAnimations()
                coverView.alpha = 1
                if !moving { coverView.frame = placed(frame) }
                coverView.setGlyphShown(true)
                holdContent()
                // Hold the drawn outline until the off-main covered layout arrives and `beginCover`
                // starts the close: the cancelled reveal's completion can fire first and must not
                // snap `coverView.frame` out to `coveredInPlace`.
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
            // Show, mid-way: the message waits under its cover until the cover lifts (below).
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

        // The chip as it read before this configure (an answer's flight lands its new count).
        // An answer's emoji in the air: the chip keeps what it shows until it lands, whatever
        // came in meanwhile (the landing reads the row's text then).
        let holdsChip = emojiInFlight && reactionsMessage == message.id
        reactionsBefore = reactions.isHidden || reactionsMessage != message.id ? nil : reactions.text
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
            // Before the words, on the side they start from; alone, at the bubble's edge.
            let side = ChatRowLayout.footerGlyphSide(fonts)
            let whole = placed(frame)
            let gap = layout.footerText == nil ? 0 : ChatRowLayout.footerGlyphGap
            let trailing = footerLabel.textAlignment == .right
            // The words get the footer less the clock's room, so lines that wrap (a long name,
            // large text) never run under it.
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
        let barGaveWay = showSendingBar(message.isCovered || coverPending ? nil : layout.footerBar.map(placed), message: message, transfer: media.transfer(message.id))
        if barGaveWay {
            // The word stands in the bar's own row: it waits until the bar is full and half gone, or
            // the bar would run through it like a line through a struck word.
            let come = CABasicAnimation(keyPath: "opacity")
            come.fromValue = 0
            come.toValue = 1
            come.duration = Motion.crossfadeDuration
            come.beginTime = footerLabel.layer.convertTime(CACurrentMediaTime(), from: nil) + Motion.quickSpring.settlingDuration + Motion.crossfadeDuration / 2
            come.fillMode = .backwards
            for layer in [footerLabel.layer, footerGlyph.layer] { layer.add(come, forKey: Self.wordComes) }
        } else if leftWaiting {
            // A new status line in the same place (ui-motion §4.2): a crossfade, nothing moves.
            for layer in [footerLabel.layer, footerGlyph.layer] {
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
            // Before the words, on the side they start from.
            let text = footerLabel.frame
            let words = ceil(footerLabel.attributedText?.size().width ?? 0)
            let start = footerLabel.textAlignment == .right ? text.maxX - words : text.minX + words
            footerSpinner.center = CGPoint(x: footerLabel.textAlignment == .right ? start - 9 : start + 9, y: text.midY)
            footerSpinner.startAnimating()
        } else {
            footerSpinner.stopAnimating()
        }
        // Who has read up to here (a group): their faces, at the trailing edge. A covered message
        // keeps them: they say nothing about what it holds.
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
        showCountdown(message, layout: layout, fonts: fonts, own: own)
        // A message that did not leave is dimmed: it is not in the conversation yet.
        let failed = bubble.status == .failed || bubble.status == .failedAgain || bubble.status == .refused
        // Lightly: its text keeps its contrast, and the red line under it says what happened.
        bubbleView.alpha = failed ? 0.82 : 1
        if hasCardView { cardView.alpha = failed ? 0.7 : 1 }
        if hasMediaView { mediaView.alpha = failed ? 0.7 : 1 }
        // A reveal shows the message through its opening cover (`holdShapeForMove`).
        if coverHeld, layout.cover == nil, !revealing { holdContent() }

        timeLabel.text = layout.time
        timeLabel.sizeToFit()
        let focus = layout.focus ?? layout.text ?? .zero
        timeLabel.center = CGPoint(x: rtl ? -timeLabel.bounds.width / 2 - 4 : width + timeLabel.bounds.width / 2 + 4, y: focus.midY)
        // Grows with the text, as every glyph beside messages does (ui-motion §2.2).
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
                (coverPending ? nil : layout.footerSpoken) ?? layout.footerText ?? "", MessagesWording.seenBy(message.seenBy) ?? "",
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
        // A countdown's 👍, ⏳ and 👎 are its answers, said by name below ("Ana Reyes: In"), never
        // as "thumbs up"; other reactions as ever.
        // Once it has ended they are plain reactions again (the record says who was in).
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
        // A countdown (§14 A1): where it stands and who answered; its actions are the
        // conversation's (`ConversationViewController.countdownActions`).
        spokenAround = nil
        if let c = message.countdown {
            let now = Date()
            var after: [String] = []
            // While it runs, who answered what, each once ("Ana Reyes: In"; the user's own as
            // "Your answer"): the 👍, ⏳ and 👎 chips say it on screen (answers-as-reactions).
            if c.isRunning(at: now) || c.isNow(at: now) {
                let answers = CountdownWording.answersByName(c)
                if !answers.isEmpty { after.append(answers) }
                if let mine = c.myAnswer { after.append(CountdownWording.yourAnswer(mine)) }
            }
            spokenAround = (spoken, after)
            // Settled: who was in, from the record ("Ended 9:20 PM · Ana, Leo in"), after "Countdown ended".
            if c.phase != .cancelled, c.phase != .replaced, let record = layout.countdownRecord, let dot = record.range(of: " · ") {
                after.append(String(record[dot.upperBound...]))
            }
            spoken += [CountdownWording.spoken(c, at: now)] + after
        }
        if let byline = layout.bylineText { spoken.append(byline) }
        accessibilityLabel = spoken.filter { !$0.isEmpty }.joined(separator: ", ")
        accessibilityIdentifier = own ? "chat.bubble.own" : "chat.bubble.theirs"
        // A message with Plain Team's cards: the message is read first, then each card's
        // controls, each its own element (VoiceOver can reach Open, Send to Abe, Continue).
        if !packageStrips.isEmpty {
            // The message, then each strip's Track and Save.
            spokenMessage.accessibilityLabel = accessibilityLabel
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
            // Someone else's running countdown not answered yet: the message, then its three
            // buttons as one group, "Answer to Ana's countdown" (with the one-time line first when
            // it shows), each said as "I'm in, button", the emoji silent.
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
            // No buttons now: the group lets go of them, or they would still be found.
            if hasAnswersGroup {
                answersGroup.accessibilityElements = nil
                answersGroup.isHidden = true
            }
        }
    }

    /// Plain Team's card controls in this cell, in reading order (none without a card).
    var teamControls: [UIView] { teamCardViewIfLoaded?.controls ?? [] }

    /// The width the row is drawn in: the one it was measured for. The cell's own may still be the
    /// last column's (rows that move are filled in before the layout pass that sizes the cells).
    private var columnWidth: CGFloat {
        if let width = layout?.width, width > 0 { width } else { bounds.width }
    }

    private func placed(_ rect: CGRect) -> CGRect {
        let width = columnWidth
        return effectiveUserInterfaceLayoutDirection == .rightToLeft
            ? CGRect(x: width - rect.maxX, y: rect.minY, width: rect.width, height: rect.height) : rect
    }

    // MARK: The cover (docs/ui-reference.md, "Hidden messages")

    /// Hide: the cover is over the whole message at once, opaque from this frame on; nothing of
    /// the content fades. `settleCover` then closes it to its own size with the row.
    func beginCover() {
        // Nothing of an answer's flight stays outside the cover, nor of a send's bar.
        cancelFlights()
        sendingBarMessage = nil
        sendingBar?.reset()
        guard let layout, let content = layout.contentFrame, case .bubble(_, let bubble) = layout.row else { return }
        let own = bubble.message.isOwn
        // A reveal still opening: the cover closes from its outline as drawn (Codex round 50); its
        // content goes unseen now (`holdContent` below), unclipped.
        // (Also when a reconfigure has already stopped it there: `configure`, a reveal cut short.)
        let fromDrawn = coverHeld && (revealing || coverView.frame != placed(content))
        endRevealClip()
        if fromDrawn { coverView.pinDrawn() }
        hasCoverView = true
        coverHeld = true
        holdChrome()
        // Covered in place already (`coveredInPlace`): nothing is pending.
        coverPending = layout.cover == nil
        // VoiceOver hears the cover from now on, never the message under it.
        accessibilityLabel = MessagesWording.hiddenMessage
        accessibilityValue = nil
        accessibilityHint = MessagesWording.showHint
        accessibilityIdentifier = "chat.cover"
        coverView.layer.removeAllAnimations()
        coverView.setStyle(own: own)
        coverView.isHidden = false
        coverView.alpha = 1
        // Hide: over the whole message at once. Cut short mid-reveal: from where it is drawn.
        if !fromDrawn { coverView.frame = placed(content) }
        coverView.setGlyphShown(false)
        liftView.bringSubviewToFront(coverView)
        // Nothing of the message shows around the cover either (its reactions, an edit's bubbles).
        holdContent()
    }

    /// Show: the cover opens from its own size to the message's with the row (`settleCover`),
    /// and the message shows through it as it opens: `liftView` is cut to the opening cover's
    /// outline (`holdShapeForMove`) while the cover's tint lifts off in a short crossfade
    /// (`Motion.suggestionFade`, the two contents of one place). One motion, nothing after it.
    func beginReveal() {
        guard hasCoverView, layout?.cover != nil else { return }
        coverHeld = true
        coverPending = false
        revealing = true
        holdChrome()
        // A cover still closing (Hide Again a moment ago) opens again from where it is drawn,
        // never from its closed size (independent Codex review, round 29).
        coverView.pinDrawn()
        coverView.layer.removeAllAnimations()
        coverView.alpha = 1
        UIView.animate(withDuration: Motion.suggestionFade, delay: 0, options: [.curveLinear, .allowUserInteraction, .beginFromCurrentState]) {
            self.coverView.alpha = 0
        }
    }

    /// After the row took its new layout, before the move: what moves starts from where it was.
    /// The parts around the message (its name, picture, footer, time, faces) go back to where
    /// they stood; a reveal's content shows only through the cover's outline, and what lies
    /// outside the message's outline (its reactions, earlier versions) waits for the end.
    /// - Parameter carried: the row's move was under way (`carryMove`): a caption already
    ///   coming in is left to finish.
    func holdShapeForMove(carried: Bool = false) {
        // What the message holds is laid out at its new size now, not grown from a corner in
        // the move (a photo's grid, a card): the opening outline shows it as it will stand.
        if revealing { UIView.performWithoutAnimation { liftView.layoutIfNeeded() } }
        heldChrome = chromeBefore.compactMap { view, from in
            let to = view.center
            return abs(from.x - to.x) < 0.5 && abs(from.y - to.y) < 0.5 ? nil : (view, from, to)
        }
        chromeBefore = []
        for (view, from, _) in heldChrome { view.center = from }
        guard revealing, coverHeld, layout?.cover == nil else { return }
        // `configure` held every part under the lifting cover: the message's own parts show
        // again, cut to the cover; the rest waits.
        releaseContent()
        var waiting: [UIView] = [reactions]
        for (bubble, label) in editBubbles { waiting += [bubble, label] }
        holdContent(waiting)
        clipLift(to: coverView.frame, radius: coverView.layer.cornerRadius)
        // Carried: a caption already coming in keeps its fade when its words still lie inside the
        // outline as drawn; one the change made longer waits for the outline again (Codex round 47).
        if captionView != nil, let target = layout?.contentFrame,
           !(carried && captionComingIn && coverView.frame.insetBy(dx: -1, dy: -1).contains(captionLines(in: textLabel.frame))) {
            holdCaptionWords(opening: coverView.frame, to: placed(target))
        }
        // It comes in where it stands once the outline has reached it (the spring's perceptual
        // duration), not at the end of the spring's long settling tail. A Hide meanwhile stops
        // this fade (`holdContent`).
        UIView.animate(withDuration: Motion.suggestionFade, delay: Motion.contentSpring.duration, options: [.curveLinear, .allowUserInteraction]) {
            self.releaseContent()
        }
    }

    /// Inside the row's animation: the cover takes its new size (its own, or the message's), the
    /// outline a reveal shows through opens with it, and the parts around the message move.
    func settleCover() {
        for (view, _, to) in heldChrome { view.center = to }
        heldChrome = []
        guard coverHeld, !coverPending, let layout, let target = layout.cover ?? layout.contentFrame else { return }
        coverView.frame = placed(target)
        coverView.setGlyphShown(layout.cover != nil)
        if revealing, liftClipped { clipLift(to: placed(target), radius: contentRadius) }
    }

    /// A photo's caption under an opening cover: its words come in once the outline holds their
    /// whole line, never as letters cut by the outline's moving edge (Codex design rounds 1 and 2).
    /// The outline goes from `from` to `to` on `Motion.contentSpring`; the caption's bubble opens
    /// with it. A Hide meanwhile stops this fade (`holdContent`).
    private func holdCaptionWords(opening from: CGRect, to: CGRect) {
        // The lines as drawn (the label centers them in its frame, whose spare height reaches the
        // outline's last points), with two points of room at the sides for the outline's rounded
        // corners; never more than the outline at rest holds.
        let drawn = captionLines(in: textLabel.frame).insetBy(dx: -2, dy: 0)
        let words = drawn.intersection(to).isNull ? drawn : drawn.intersection(to)
        let needed = Self.shareToHold(words, opening: from, to: to)
        let delay = Motion.time(of: Motion.contentSpring, toReach: needed)
        #if DEBUG
        debugCaptionHolds.append("from \(from) to \(to) words \(words) share \(needed) delay \(delay)")
        #endif
        // The wait is counted in the label's own layer time, the clock the outline's spring runs
        // on: a `UIView.animate` delay passes in wall time, so a window slowed for frame strips
        // (`-PlainAnimationSpeed`) showed the words long before the outline held them. And it
        // counts from the same moment as the spring: the group has no begin time of its own, so
        // Core Animation starts it when the transaction commits, as it starts the spring. Timed
        // from "now", the rest of the layout pass ran before the commit and the words came in
        // that much early, cut by the outline's edge (HiddenRevealCaptionTests, FLAKY under load).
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

    /// The caption's words are drawn, or their fade has begun.
    private var captionComingIn: Bool { (textLabel.layer.presentation()?.opacity ?? 0) > 0.01 }

    /// The caption's lines within the label's `frame`: the label centers them, and its spare
    /// height is empty.
    private func captionLines(in frame: CGRect) -> CGRect {
        let lines = min(frame.height, textLabel.textRect(forBounds: textLabel.bounds, limitedToNumberOfLines: textLabel.numberOfLines).height)
        return CGRect(x: frame.minX, y: frame.midY - lines / 2, width: frame.width, height: lines)
    }

    /// How far along its way (0 to 1) an outline opening from `from` to `to` must be before it
    /// holds all of `words`: the latest of its four edges. With no bounce an edge moves one way
    /// only: one that ends short of the words waits for the end (1); one past them from start to
    /// end never cuts them (0).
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

    /// After the row's animation: a covered row keeps its cover; a shown one is the message.
    func endCoverTransition() {
        // Covered early and still waiting for its covered layout: the cover stays.
        guard coverHeld, !coverPending else { return }
        coverHeld = false
        moveID = nil
        endRevealClip()
        if let frame = layout?.cover {
            // Covered at the end (a hide, or a reveal Hide Again turned back): whole and opaque.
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

    /// The move this row's cover is part of (`ConversationViewController.apply`): a move's end
    /// touches only its own rows, so a second tap mid-flight is never cut short by the first's.
    var moveID: Int?

    /// A reveal under way: `liftView` shows the message through the opening cover.
    private var revealing = false
    private var liftClipped = false
    /// The opening cover's outline, as `liftView`'s mask: `liftView` itself never moves for it,
    /// so a menu holding it (`LiftView`) keeps its own geometry and animations.
    private lazy var revealMask: UIView = {
        let mask = UIView()
        mask.backgroundColor = .black
        mask.layer.cornerCurve = .continuous
        return mask
    }()
    /// The parts around the message, where they stood before the move (`holdChrome`), and where
    /// they go (`holdShapeForMove`).
    private var chromeBefore: [(UIView, CGPoint)] = []
    private var heldChrome: [(UIView, CGPoint, CGPoint)] = []

    private func holdChrome() {
        var views: [UIView] = [nameLabel, avatar, footerLabel, footerGlyph, footerSpinner, timeLabel, replyGlyph]
        if let sendingBar, sendingBar.alpha > 0 { views.append(sendingBar) }
        if hasSeenView { views.append(seenView) }
        // Only what is drawn now: a part that comes in with the new shape appears where it goes.
        // A part still on its way from the last move starts from where it is drawn.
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

    /// The outline a reveal shows through, where it is drawn now, its move stopped.
    private func pinDrawnOutline() {
        guard liftClipped, let drawn = revealMask.layer.presentation(), Self.stopMoves(of: revealMask.layer) else { return }
        revealMask.frame = drawn.frame
        revealMask.layer.cornerRadius = drawn.cornerRadius
    }

    /// This row's cover is on its way (`beginCover`, `beginReveal`) and the move has not ended.
    var coverMoving: Bool { coverHeld && !coverPending && moveID != nil }

    /// The row changes again while its cover moves (an edit, a picture's size, another row's
    /// Show or Hide): the move goes on from where it is drawn to the new shape, as a moving row
    /// of the next move (`holdShapeForMove(carried:)`, `settleCover`), and that move ends it. Before
    /// the row takes its new layout.
    func carryMove() {
        guard coverMoving else { return }
        coverView.pinDrawn()
        pinDrawnOutline()
        holdChrome()
    }

    /// The message's outline as it shows at rest: its bubble's corner, which its photos and its
    /// card share (a grid's inner corners are smaller, inside it).
    private var contentRadius: CGFloat {
        guard let frame = layout?.contentFrame else { return 0 }
        return min(MessagesDesign.bubbleRadius, frame.height / 2)
    }

    /// `liftView` (the message's own parts) seen only inside `rect` of its own coordinates.
    private func clipLift(to rect: CGRect, radius: CGFloat) {
        if !liftClipped {
            liftClipped = true
            revealMask.layer.removeAllAnimations()
            liftView.mask = revealMask
        }
        revealMask.layer.cornerRadius = radius
        revealMask.frame = rect
    }

    /// `liftView` whole again, over the row.
    private func endRevealClip() {
        revealing = false
        guard liftClipped else { return }
        liftClipped = false
        revealMask.layer.removeAllAnimations()
        liftView.mask = nil
    }

    #if DEBUG
    /// The countdown's parts, when this row has made them (`ChatMessageLiftTests`): the ring and
    /// the time (or the record) in the bubble, and the answers row under it.
    var countdownPartsForTest: (ring: CountdownRingView, time: UILabel, answers: [UIView])? {
        guard hasCountdownViews else { return nil }
        return (countdownRing, countdownTime, countdownCapsules)
    }

    /// What a held countdown shows, for a UI test (`-PlainHoldProbe`): whether the time is a part
    /// of what lifts and inside its outline, its words and opacity, and where it is drawn on the
    /// screen (points, the scene's space).
    func countdownHoldProbe() -> String {
        guard hasCountdownViews, !countdownTime.isHidden, let window = countdownTime.window else { return "time none" }
        let inLift = countdownTime.isDescendant(of: liftView)
        let center = countdownTime.convert(CGPoint(x: countdownTime.bounds.midX, y: countdownTime.bounds.midY), to: liftView)
        let inPath = inLift && (liftPath()?.path.contains(center) ?? false)
        let space: UICoordinateSpace = window.windowScene?.coordinateSpace ?? window
        // Lifted, the system draws `liftView` through a mirror of it in its menu (a portal): the
        // time is seen there, so its place on the screen is read through that mirror. On the iPhone 17
        // simulator that place is off by tens of points (the mirror's container is offset), so it
        // tells only that the time stands still between readings, not where on the screen.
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

    /// The view in any window of this scene that mirrors `source` (a portal, whose `sourceView`
    /// it is), found by walking the windows: test builds only.
    private static func mirror(of source: UIView) -> UIView? {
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

    /// Each caption hold of this row, as set up (`HiddenRevealCaptionTests`).
    var debugCaptionHolds: [String] = []
    /// Runs right after a caption hold is set up, in the same layout pass (tests: the main
    /// thread's other work before the commit).
    static var afterCaptionHoldForTests: (() -> Void)?

    /// A photo's caption as drawn now: its lines (`captionLines`), their opacity, and the opening outline it shows
    /// through (nil once the outline is gone), all in `liftView`'s space (`HiddenRevealCaptionTests`).
    func debugCaptionClip() -> (words: CGRect, opacity: Float, outline: CGRect?)? {
        // Only what has been drawn: nil before the first frame of it.
        guard captionView != nil, !textLabel.isHidden, let words = textLabel.layer.presentation() else { return nil }
        if liftClipped {
            guard let outline = revealMask.layer.presentation() else { return nil }
            return (captionLines(in: words.frame), words.opacity, outline.frame)
        }
        return (captionLines(in: words.frame), words.opacity, nil)
    }

    /// The outline a reveal shows through, as drawn now (nil when the message is not cut to one),
    /// the cover as drawn, and where the message's content stands at rest, all in `liftView`'s
    /// space (`HiddenRevealCaptionTests`).
    func debugRevealOutline() -> (outline: CGRect?, cover: CGRect?, content: CGRect?) {
        let outline = liftClipped ? (revealMask.layer.presentation() ?? revealMask.layer).frame : nil
        let cover = hasCoverView && !coverView.isHidden ? (coverView.layer.presentation() ?? coverView.layer).frame : nil
        return (outline, cover, layout?.contentFrame.map(placed))
    }

    /// The cover and the message's parts as drawn now, in the row (`HiddenTrace`).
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

    /// What the message holds (not who sent it, when, or how its send stands) waits unseen, each
    /// part keeping the alpha it comes back to.
    private func holdContent(_ only: [UIView]? = nil) {
        var parts: [UIView] = [bubbleView, textLabel, quoteRule, quoteAuthor, quoteText, reactions]
        if hasCardView { parts.append(cardView) }
        if hasMediaView { parts.append(mediaView) }
        for (bubble, label) in editBubbles { parts += [bubble, label] }
        // The package strips are its codes: they wait unseen with it.
        parts += packageStripViews.filter { !$0.isHidden } as [UIView]
        if let only { parts = only }
        // A fade-in still running (`endCoverTransition`) stops here, not after the cover is up.
        for part in parts { part.layer.removeAnimation(forKey: "opacity") }
        // A part this configure set again (a failed send's dimming) keeps the new value.
        heldAlphas = parts.map { part in (part, part.alpha > 0 ? part.alpha : heldAlphas.first { $0.view === part }?.alpha ?? 1) }
        for part in parts { part.alpha = 0 }
    }

    private func releaseContent() {
        for (view, alpha) in heldAlphas { view.alpha = alpha }
        heldAlphas = []
    }

    /// The cover, at once and with no motion (Reduce Motion, or a cell that was not on screen).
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
            // "Edited" opens the earlier versions: the accent says it can be tapped, as in Messages.
            for word in [MessagesWording.edited, MessagesWording.hideEdits] {
                let range = (text as NSString).range(of: word)
                if range.location != NSNotFound { attributed.addAttribute(.foregroundColor, value: Palette.accentOnPaper, range: range) }
            }
        }
        if retries || warns {
            // The footer's action: Retry (Try Again after a second failure) on a failed send,
            // Review on one held for a key change.
            var range = (text as NSString).range(of: retries ? MessagesWording.retry : MessagesWording.review, options: .backwards)
            if retries, range.location == NSNotFound { range = (text as NSString).range(of: MessagesWording.tryAgain, options: .backwards) }
            if range.location != NSNotFound {
                attributed.addAttributes([.font: fonts.footerStrong, .foregroundColor: Palette.accentOnPaper], range: range)
            }
        }
        return attributed
    }

    /// The card's picture: at once when it is decoded, else the blurred stand-in now and the
    /// picture fading in when it is ready.
    private func showPicture(of message: ChatMessage, pictures: ChatPictures) {
        let id = message.id
        if let image = pictures.cached(id) {
            picturedMessage = id
            return cardView.setPicture(image, fades: false)
        }
        // The same message again (a reconfigure): what shows stays until the decode answers.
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

    // MARK: VoiceOver (review M31)

    /// The message's actions for VoiceOver: the conversation builds them from the same menu a
    /// long press shows, only when VoiceOver asks, so scrolling never pays for them.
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
            // "Seen by": every name with its handle, the list a tap on the faces opens.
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

    /// A cover's double tap shows its message (true: done).
    var onActivateCover: (() -> Bool)?

    override func accessibilityActivate() -> Bool {
        ActivationWithoutTouch.announce(self)
        if message?.isCovered == true, let onActivateCover, onActivateCover() { return true }
        return super.accessibilityActivate()
    }

    /// A double tap lands on the bubble or the card, not on the row's empty half, so it opens
    /// what a finger's tap would.
    override var accessibilityActivationPoint: CGPoint {
        get {
            guard let view = focusView, view.window != nil else { return super.accessibilityActivationPoint }
            let frame = UIAccessibility.convertToScreenCoordinates(view.bounds, in: view)
            return CGPoint(x: frame.midX, y: frame.midY)
        }
        set {}
    }

    /// The web links in the message's text, in order.
    var links: [URL] { coverPending ? [] : layout?.links.map(\.url) ?? [] }

    // MARK: Hit testing

    /// What a touch at `point` (in the cell) is on.
    enum Part {
        case card, bubble, quote, footer, link(URL), mention(ChatMention), media(ChatMediaView.Part), cover, countdownAnswer(CountdownAnswer), reactions, none
        /// A code in the text, or a strip's words: track it.
        case packageTrack(PackageCode)
        /// A strip's glyph: save it (or show it, saved).
        case packageSave(PackageCode)
    }

    /// Where the message itself is drawn in the cell (its card, photos or bubble), as placed:
    /// what a menu about the message points at.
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
            // Covered: only the cover and the send's footer answer.
            if !footerLabel.isHidden, footerLabel.frame.insetBy(dx: -12, dy: -14).contains(inBody) { return .footer }
            return coverView.frame.insetBy(dx: -8, dy: -8).contains(inBody) ? .cover : .none
        }
        // The reactions' pill opens who reacted (reaction-who); its target is 44 pt tall whatever
        // its drawn height.
        if !reactions.isHidden {
            let extra = max(0, (44 - reactions.frame.height) / 2)
            if reactions.frame.insetBy(dx: -4, dy: -extra).contains(inBody) { return .reactions }
        }
        // A strip's own bounds first, then its reach: 44 pt for the strip that is the whole
        // message, a few points for a chip (the lines above and below it keep their links).
        for reach in [false, true] {
            for strip in packageStrips {
                guard let code = strip.code else { continue }
                let local = liftView.convert(body.convert(inBody, to: liftView), to: strip)
                let grow = reach ? (layout.packageOnly ? max(0, (44 - strip.bounds.height) / 2) : 4) : 0
                guard strip.bounds.insetBy(dx: reach ? -2 : 0, dy: -grow).contains(local) else { continue }
                return strip.saveTarget.contains(local) ? .packageSave(code) : .packageTrack(code)
            }
        }
        // After the strips: the footer's wide target would take the line above it.
        if !footerLabel.isHidden, footerLabel.frame.insetBy(dx: -12, dy: -14).contains(inBody) { return .footer }
        if hasCardView, !cardView.isHidden, cardView.frame.contains(inBody) { return .card }
        if hasMediaView, !mediaView.isHidden, mediaView.frame.insetBy(dx: -4, dy: -4).contains(inBody) {
            let part = mediaView.part(at: body.convert(inBody, to: mediaView))
            if part != .none { return .media(part) }
        }
        if !quoteText.isHidden, quoteAuthor.frame.union(quoteText.frame).insetBy(dx: -10, dy: -6).contains(inBody) { return .quote }
        // A capsule answers; its target is 44 pt tall whatever its drawn height.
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
        // The countdown's ring, time and record are the bubble too (Neon review B #11).
        if !countdownTime.isHidden, countdownTime.frame.union(countdownRing.frame).insetBy(dx: -12, dy: -8).contains(inBody) { return .bubble }
        return .none
    }

    /// Whether `point` (in the cell) is on the message itself: its bubble, card, photos or quote,
    /// not the empty side of its row. A swipe toward the trailing edge there is a reply; anywhere
    /// else in the conversation it is Back (Messages' rule). Frames only: asked as a swipe begins.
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

    /// The link under a point in the text, found with TextKit at the tap (never while scrolling).
    private func link(at point: CGPoint) -> URL? {
        guard let layout, !layout.links.isEmpty, let character = character(at: point) else { return nil }
        return layout.links.first { NSLocationInRange(character, $0.range) }?.url
    }

    /// The tracking code under a point in the text.
    private func packageCode(at point: CGPoint) -> PackageCode? {
        guard let layout, !layout.packageCodes.isEmpty, let character = character(at: point) else { return nil }
        return layout.packageCodes.first { NSLocationInRange(character, $0.range) }
    }

    /// The saved state changed (a save here, or anywhere): each strip's glyph follows, filling with
    /// its motion when `animated`.
    func refreshPackages(animated: Bool) {
        for strip in packageStrips {
            guard let key = strip.code?.key else { continue }
            let state = packageState?(key) ?? (saved: false, name: nil)
            strip.setSaved(state.saved, name: state.name, animated: animated && window != nil)
        }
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
                // A chip sits where its code is in the words, which read left to right whatever the
                // interface: placed with the text, then at its offset in it (never mirrored alone).
                let words = placed(text)
                strip.frame = item.frame.offsetBy(dx: words.minX - text.minX, dy: words.minY - text.minY)
            } else {
                strip.frame = placed(item.frame)
            }
            let state = packageState?(item.code.key) ?? (saved: false, name: nil)
            strip.configure(item.code, saved: state.saved, savedName: state.name, fonts: fonts, isWholeMessage: layout.packageOnly)
        }
    }

    /// The words as VoiceOver says them: each chip's placeholder (an attachment character) is
    /// its code again, in order, so a message with chips reads as it was written.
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

    /// The mention under a point in the text (group mentions): only on the name's own glyphs.
    private func mention(at point: CGPoint) -> ChatMention? {
        guard let layout, !layout.mentions.isEmpty, let character = character(at: point) else { return nil }
        return layout.mentions.first { NSLocationInRange(character, $0.range) }?.mention
    }

    /// The character under a point in the text, when a glyph is there.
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

    /// The mentions to open from VoiceOver, one action each ("Open Ana Martín").
    var onOpenMention: ((ChatMention) -> Void)?

    /// The reactions' pill, where the message has one: it overlaps the bubble's foot, so a lifted
    /// message takes it whole (it was cut by the bubble's outline, design round 2026-12-06).
    var reactionsView: UIView? { reactions.isHidden ? nil : reactions }

    /// The view a menu lifts and a reply swipe is about: the card, else the bubble, else the text.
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
        // The user's bubbles make room for the times; the others stay where they are.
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

    /// The user's upload or a download moved: only the bar, or a file's ring, changes, nothing is measured again.
    func setTransfer(_ fraction: Double?) {
        if sendingBarMessage != nil, let message, sendingBarMessage == message.id, let fraction {
            sendingBar?.setProgress(message.isOwn ? fraction : ChatTimeline.received(message, transfer: fraction))
        }
        guard hasMediaView, !mediaView.isHidden else { return }
        mediaView.setTransfer(fraction)
    }

    /// `top`: the header's lower edge, in the cell.
    func keepCancelInSight(below top: CGFloat) {
        guard hasMediaView, !mediaView.isHidden else { return }
        mediaView.keepCancelInSight(below: top - mediaView.frame.minY)
    }

    /// The caption's bubble, when a message with photos has one (a lifted message shows both).
    var captionView: UIView? { layout?.media != nil && layout?.bubble != nil ? bubbleView : nil }

    // MARK: Countdowns (chat-timer-plan §4.1)

    private func showCountdown(_ message: ChatMessage, layout: ChatRowLayout, fonts: ChatFonts, own: Bool) {
        let c = coverShows ? nil : message.countdown
        // Covered (a Hide here or from another phone): nothing of an answer's flight stays outside
        // the cover, from this configure on (Codex r3).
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
            // Mid-flip (zero re-measures the row while the digits fade): the flip puts "Now" in
            // itself, after the digits are gone.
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
        // An answer turns the buttons into its reaction (answers-as-reactions): the chosen one's
        // emoji flies to the chip and fades as it lands, the chip answers with a small pop; the
        // buttons' faces and words, and the one-time line, fade where they are (`Motion.content`;
        // Reduce Motion: everything fades in place). countdown-answers-clear, agreed with
        // answers-as-reactions on 2026-12-16.
        let answered = capsulesShownFor == message.id && layout.answerCapsules.isEmpty && window != nil
        if answered {
            // One flight per answer, owned by this configuration: a reuse takes its snapshots
            // away and its completions do nothing (Codex on answers-as-reactions, 2026-12-16).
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
                // The chip counts the answer when the emoji lands, not before it leaves: until
                // then it reads as it did (or is not there yet, for a first reaction).
                let landed = reactions.text
                if let before = reactionsBefore { reactions.text = before } else { reactions.alpha = 0 }
                // It lands at the chip's own emoji size (the chip's font against the button's).
                let scale = min(1, fonts.reaction.pointSize / max(1, fonts.answer.pointSize))
                let landing = CGPoint(x: chip.minX + 8 + emoji.bounds.width * scale / 2, y: chip.midY)
                Motion.animate(spring: Motion.contentSpring) {
                    emoji.center = landing
                    emoji.transform = CGAffineTransform(scaleX: scale, y: scale)
                } completion: { [weak self] in
                    // A reuse mid-flight took the emoji away and reset the chip itself.
                    guard let self, self.flightToken == token, self.message?.id == message.id else { return }
                    self.emojiInFlight = false
                    UIView.animate(withDuration: Motion.crossfadeDuration, delay: 0, options: [.beginFromCurrentState]) {
                        emoji.alpha = 0
                    } completion: { [weak self] _ in self?.land(emoji) }
                    // The chip as the row has it now (a reaction that came in during the flight
                    // is never undone by the count this flight carried).
                    self.reactions.text = self.layout?.reactionText ?? landed
                    self.reactions.alpha = 1
                    self.reactions.transform = CGAffineTransform(scaleX: 1.15, y: 1.15)
                    Motion.animate(spring: Motion.quickSpring) { self.reactions.transform = .identity }
                }
            }
        }
        capsulesShownFor = layout.answerCapsules.isEmpty ? nil : message.id
        while countdownCapsules.count < layout.answerCapsules.count {
            // Drawn here, tapped through the conversation's tap (`part(at:)`): its recognizer
            // would cancel a button's own touch.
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
            // On screen with the line, however the row got it (a re-measure configures the
            // visible row in place): the conversation counts it as shown.
            if window != nil { onCountdownIntroShown?(self) }
        } else if hasCountdownIntro {
            countdownIntro.isHidden = true
        }
    }

    /// The answers while `answer` is being taken: it waits, the others step back; nil: all as
    /// they are (countdown-answer-pending).
    /// Whether the row still draws an answer waiting (its buttons up, one held, the others calm).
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

    /// An answer's snapshots leave the row at once and their completions do nothing (reuse, a cover
    /// over the message).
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

    /// A flying or fading snapshot is done: it leaves the row.
    private func land(_ view: UIView) {
        view.removeFromSuperview()
        flightViews.removeAll { $0 === view }
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil, showsCountdownIntro { onCountdownIntroShown?(self) }
    }

    /// The row shows the one-time line (the conversation plays its sweep once a visit).
    var showsCountdownIntro: Bool { hasCountdownIntro && !countdownIntro.isHidden }

    /// The first time: one sweep of light across the three buttons as the row comes on screen
    /// (the conversation calls it once a visit, `willDisplay`), a thin band of the accent; none
    /// under Reduce Motion, where the line alone says it.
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
            // White is lost on the paper face: the light is Plain's one accent (Lagoon at 30% by
            // day, 40% by night), seen without looking for it, gone in under a second.
            let lagoon = Palette.accentOnPaper.resolvedColor(with: traitCollection)
            let glow = lagoon.withAlphaComponent(traitCollection.userInterfaceStyle == .dark ? 0.4 : 0.3).cgColor
            // Its edges are the same Lagoon at no alpha (`clear` is black at no alpha, and the
            // band would fade through gray).
            let edge = lagoon.withAlphaComponent(0).cgColor
            light.colors = [edge, glow, edge]
            light.locations = [0, 0.5, 1]
            // One band of light the width of a button, crossing the row left to right: each
            // button sees it while it passes over that button.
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
            // In the pill's background: over its fill, under the emoji and the word, inside its
            // outline (the layer's border draws over every sublayer).
            capsule.layer.insertSublayer(light, at: 0)
            // In the layer's own time (a window that runs slower, the frame strips' quarter
            // speed, starts it as late as everything else).
            move.beginTime = light.convertTime(CACurrentMediaTime(), from: nil) + FixedChoices.messagesCountdownIntroSweepDelay
            // Gone when the sweep ends, at whatever speed the layer runs.
            CATransaction.begin()
            CATransaction.setCompletionBlock { light.removeFromSuperlayer() }
            light.add(move, forKey: "sweep")
            CATransaction.commit()
        }
    }

    /// Once a second while on screen (the conversation's ticker): the time moves on; at zero the
    /// digits cross-fade to "Now" and the bubble pulses once (Reduce Motion: the cross-fade alone).
    /// Returns true when the row reached a moment that needs a new layout (settle). `held`: the
    /// message is lifted in its menu, which shows it cut to its outline at rest, so zero there is
    /// the flip alone: a pulse would be cut at the outline's edge.
    @discardableResult
    func tickCountdown(now: Date, held: Bool = false) -> Bool {
        guard let c = countdown, !countdownTime.isHidden, layout?.countdownRing != nil else { return false }
        if Motion.prefersCrossfade, c.isRunning(at: now) { countdownRing.show(c, now: now, reduceMotion: true) }
        // VoiceOver hears the time as it is now when it reads the bubble, not as it was.
        if let around = spokenAround {
            accessibilityLabel = (around.before + [CountdownWording.spoken(c, at: now)] + around.after).filter { !$0.isEmpty }.joined(separator: ", ")
            // With the buttons as their own elements VoiceOver reads the message's element.
            if !isAccessibilityElement, accessibilityElements?.first as? CountdownSpokenElement === spokenCountdown {
                spokenCountdown.accessibilityLabel = accessibilityLabel
            }
        }
        if c.isNow(at: now) {
            // Shown already at "Now" but from a layout measured while it ran (configured after
            // zero, or a measure that crossed it): the answers row must still go.
            guard !countdownSaidNow else { return layout?.answerCapsules.isEmpty == false }
            countdownSaidNow = true
            Signposts.signposter.emitEvent(Signposts.messagesCountdownZero)
            // One announcement at zero, only for a chat on screen (§14 A1).
            if UIAccessibility.isVoiceOverRunning { UIAccessibility.post(notification: .announcement, argument: CountdownWording.endedAnnouncement) }
            // The digits go, then "Now" comes, in the same place: two words never share pixels
            // (ui-motion §4.2; design read, Codex #1).
            let half = Motion.crossfadeDuration / 2
            UIView.animate(withDuration: half, delay: 0, options: [.beginFromCurrentState, .curveEaseIn]) {
                self.countdownTime.alpha = 0
            } completion: { _ in
                self.countdownTime.text = CountdownWording.now
                UIView.animate(withDuration: half, delay: 0, options: [.beginFromCurrentState, .curveEaseOut]) { self.countdownTime.alpha = 1 }
            }
            countdownRing.show(c, now: now, reduceMotion: Motion.prefersCrossfade)
            if !held { flash() }
            // Zero changes what the row offers (the capsules go): measured again once.
            return true
        }
        if c.isRunning(at: now) {
            countdownTime.text = CountdownWording.clock(c.end.timeIntervalSince(now))
            return false
        }
        // Past settle: the record replaces the ring.
        return true
    }

    /// The outline a hold lifts, in `liftView`: the bubble (or the card, the photos, the cover)
    /// in its own corners, with a photo's caption and a link's card over its words (they are one
    /// message: outside the outline the card went blank for the length of the menu) and the
    /// reactions' pill (it overlaps the bubble's foot). `hasPlate`: false for text that has no
    /// bubble behind it.
    func liftPath() -> (path: UIBezierPath, hasPlate: Bool)? {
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
        if let pill = reactionsView {
            let pillFrame = pill.convert(pill.bounds, to: liftView)
            parts.append(UIBezierPath(roundedRect: pillFrame, cornerRadius: pillFrame.height / 2))
        }
        // One outline, the parts' union: appended shapes that overlap can wind against each other
        // and leave a hole where they meet (the time of a countdown with its reactions pill read
        // as outside the lifted outline, fix-hold-keyboard).
        let union = parts.dropFirst().reduce(parts[0].cgPath) { $0.union($1.cgPath) }
        return (UIBezierPath(cgPath: union), view !== textLabel)
    }

    /// The row's furniture a hold leaves in place, where the row shows it (tests read it).
    var furnitureViews: [UIView] {
        var views: [UIView] = [nameLabel, avatar, footerLabel, footerGlyph, footerSpinner]
        if hasSeenView { views.append(seenView) }
        if hasCountdownViews { views += countdownCapsules }
        if hasCountdownIntro, !countdownIntro.isHidden { views.append(countdownIntro) }
        for (bubble, label) in editBubbles { views += [bubble, label] }
        return views.filter { !$0.isHidden && $0.superview != nil }
    }

    /// The sender's face beside the last message of their run (a group), when the row shows it.
    var avatarView: UIView? { avatar.isHidden ? nil : avatar }

    /// A short pulse on the bubble a quote jumped to.
    func flash() {
        guard let view = focusView else { return }
        // Out on `quick`, back on `zoomReturn` (ui-motion §3, the pulse): once, never a loop.
        guard !Motion.prefersCrossfade else { return }
        Motion.animate(Motion.quick, changes: {
            view.transform = CGAffineTransform(scaleX: Motion.pulseScale, y: Motion.pulseScale)
        }, completion: Motion.ensured(Motion.quickSpring) {
            Motion.animate(Motion.zoomReturn) { view.transform = .identity }
        })
    }
}

/// The part of a row a hold lifts. The system may keep it for the length of a menu; back in its
/// row it fills the row again, whatever the row became meanwhile.
final class LiftView: UIView {
    weak var home: UIView?

    override func didMoveToSuperview() {
        super.didMoveToSuperview()
        if let home, superview === home, frame != home.bounds { frame = home.bounds }
    }
}

/// A hidden message's cover: a bubble in its sender's color with `eye.slash` in it, opaque, the
/// same for every covered message.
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

    /// A move of the cover's place or size is under way: where it is drawn now becomes where it
    /// is, and that move stops, so the next one starts from what is on screen (ui-motion §4.3).
    /// Its fades go on.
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

/// What a cell needs to show a message's photos beyond its row: the decoded pictures, which card
/// tops each stack, and how far each transfer has come. The conversation owns them.
struct ChatMediaContext {
    var pictures: ChatMediaPictures
    var stackTop: (UUID) -> Int
    var transfer: (UUID) -> Double?

    @MainActor static let empty = ChatMediaContext(pictures: ChatMediaPictures(), stackTop: { _ in 0 }, transfer: { _ in nil })
}

/// The conversation's layout: one column of rows whose heights came measured. Finding the rows
/// in a rectangle is a binary search, so a scroll over 1,000 rows costs the same as over 10.
final class ChatCollectionLayout: UICollectionViewLayout {
    private var tops: [CGFloat] = []
    private var heights: [CGFloat] = []
    private var total: CGFloat = 0
    private(set) var width: CGFloat = 0
    /// Room under the last row.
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

    /// The rows' heights and tops worked out already (`ChatRowsPlan`, off the main thread for a
    /// long history): nothing here walks the rows.
    func setLayout(heights: [CGFloat], tops: [CGFloat], rowsHeight: CGFloat, width: CGFloat) {
        if self.width == width { before = (self.tops, self.heights) } else { forgetBefore() }
        self.heights = heights
        self.tops = tops
        self.width = width
        self.rowsHeight = rowsHeight
        total = rowsHeight + footer + Self.bottomPadding
        invalidateLayout()
    }

    /// Replaces heights and tops from `start` to the end in place (a send's tail on the main
    /// thread): nothing before `start` is walked or copied.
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

    /// The first row whose bottom is past `y` (binary search), or nil past the last row.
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
    /// The rows' places before the last `setHeights`, until the move that follows it is laid out
    /// (`forgetBefore`): a row that comes on screen or leaves it in that move slides with the
    /// others instead of fading in or out where it stands.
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
    /// Room kept under the last row, above the padding: the typing bubble's. Changing it moves
    /// no row.
    var footer: CGFloat = 0 {
        didSet {
            guard footer != oldValue else { return }
            total = rowsHeight + footer + Self.bottomPadding
            invalidateLayout()
        }
    }

    /// Where the footer's room is, in the collection view's coordinates.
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
        // The first row whose bottom is past the rectangle's top.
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

    /// Only a new width moves the rows (the column is centered in it).
    override func shouldInvalidateLayout(forBoundsChange newBounds: CGRect) -> Bool {
        newBounds.width != collectionView?.bounds.width
    }
}
#endif
