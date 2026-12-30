#if os(iOS)
import BrowserCore
import DesignSystem
import MessagesCore
import PerfSignposts
import SwiftUI
import UIKit

/// Site Comments' field: a text view whose friends' names are tokens in its text storage, run by the
/// chat composer's `MentionFieldController`. A name never goes out as plain text. The sheet's model
/// owns it.
@MainActor final class SiteCommentsField: NSObject, UITextViewDelegate {
    let textView = ComposerTextView()
    let strip = ComposerMentionList()
    /// The strip in a view of its own, so SwiftUI sizes the container and the strip keeps its
    /// own height inside it.
    let stripContainer = MentionStripContainer()
    /// Counts the strip's opens and closes, so only the latest close takes the strip out.
    private var stripCloses = 0
    private(set) lazy var mentions: MentionFieldController = makeController()

    /// The friends a name may still stand for (eligible: an active DM, not blocked), by the
    /// person id the tokens carry.
    private(set) var friends: [UUID: CommentFriend] = [:]
    /// Each friend's latest handle, kept after they leave `friends`: a name that becomes plain words shows
    /// the handle they have now, not the one they had when picked.
    private var latestHandles: [UUID: String] = [:]
    /// Each named person's tokens as picked, by the words each shows: the name a post sends with them (nil
    /// when it shows `@handle` or fails the name rules). A profile change while composing never changes
    /// what a token sends. Every pick is kept, so an Undo back to an earlier token still sends its name.
    private var picked: [UUID: [String: (name: String?, sent: String?)]] = [:]
    /// The sheet's height: the strip takes a share of it (`FixedChoices.messagesMentionListShare`).
    var room: CGFloat = 600 {
        didSet { if room != oldValue { mentions.roomChanged() } }
    }
    private var reportedStripHeight: CGFloat = 0

    /// The text changed (typed, pasted, a pick, a name turned into `@handle`).
    var onChange: (String) -> Void = { _ in }
    var onFocus: (Bool) -> Void = { _ in }
    var onReturn: () -> Void = {}
    var onStrip: (_ shown: Bool, _ height: CGFloat) -> Void = { _, _ in }
    var onSize: () -> Void = {}

    override init() {
        super.init()
        textView.backgroundColor = .clear
        textView.font = .preferredFont(forTextStyle: .body)
        textView.adjustsFontForContentSizeCategory = true
        textView.textColor = Palette.ink
        textView.tintColor = Palette.accentOnPaper
        textView.textContainerInset = .zero
        textView.textContainer.lineFragmentPadding = 0
        textView.isScrollEnabled = false
        textView.delegate = self
        textView.accessibilityIdentifier = "siteComments.field"
        textView.accessibilityLabel = SiteCommentsWording.field
        textView.typingAttributes = mentions.baseAttributes
        // A drag would hand the names on screen to another app: the field's words go out by Copy
        // only, as `@handle`.
        textView.textDragInteraction?.isEnabled = false
        textView.onHardwareReturn = { [weak self] in
            guard let self else { return }
            if self.mentions.isListShown, let person = self.strip.highlightedPerson { return self.mentions.pick(person, how: "key") }
            self.onReturn()
        }
        textView.onMentionKey = { [weak self] key in self?.mentions.key(key) ?? false }
        textView.hasMentionList = { [weak self] in self?.mentions.isListShown ?? false }
        textView.editRevision = { [weak self] in self?.mentions.revision ?? 0 }
        textView.plainTypingAttributes = { [weak self] in self?.mentions.baseAttributes ?? [:] }
        textView.plainCopy = { [weak self] range in self?.mentions.plainCopy(of: range) ?? (range, "") }
        textView.plainCut = { [weak self] range in self?.mentions.cut(range) }

        strip.accessibilityIdentifier = "siteComments.mention.list"
        strip.onPick = { [weak self] person in self?.mentions.pick(person, how: "tap") }
        // A new text size or share of the sheet: the container follows.
        strip.onHeight = { [weak self] in
            guard let self, self.mentions.isListShown else { return }
            self.reportStrip(shown: true)
        }
        strip.translatesAutoresizingMaskIntoConstraints = false
        stripContainer.clipsToBounds = true
        stripContainer.accessibilityElementsHidden = true
        strip.isHidden = true
    }

    private func attachStrip() {
        guard strip.superview !== stripContainer else { return }
        stripContainer.addSubview(strip)
        NSLayoutConstraint.activate([
            strip.topAnchor.constraint(equalTo: stripContainer.topAnchor),
            strip.leadingAnchor.constraint(equalTo: stripContainer.leadingAnchor),
            strip.trailingAnchor.constraint(equalTo: stripContainer.trailingAnchor),
        ])
        // Its width at once: the strip measures its rows at its own width, and the open measures right after.
        stripContainer.layoutIfNeeded()
    }

    private func makeController() -> MentionFieldController {
        let controller = MentionFieldController(
            textView: textView, list: strip, binding: .bound, maxTokens: FixedChoices.commentMentionsPerComment,
            suggestSignpost: Signposts.commentsMentionSuggest, pickSignpost: Signposts.commentsMentionPick
        )
        controller.isReadOnly = { [weak self] in !(self?.textView.isEditable ?? false) }
        controller.room = { [weak self] in self?.room ?? 0 }
        controller.isEligible = { [weak self] person in self?.friends[person.id] != nil }
        controller.insertion = { [weak self] person in
            let friend = self?.friends[person.id]
            let shown = friend?.insertion ?? "@" + person.handle
            self?.picked[person.id, default: [:]][shown] = (friend?.name, friend?.name == nil ? nil : friend?.sentName)
            return shown
        }
        controller.plainWords = { [weak self] person in
            "@" + (self?.friends[person.id]?.handle ?? self?.latestHandles[person.id] ?? person.handle)
        }
        controller.onChangedByHand = { [weak self] in self?.changed() }
        // The model counts and checks the draft by its tokens.
        controller.onPicked = { [weak self] in
            guard let self else { return }
            onChange(text)
        }
        controller.onFit = { [weak self] in self?.onSize() }
        controller.onListShown = { [weak self] shown in
            guard let self else { return }
            // A closed strip keeps its rows at no height, and SwiftUI's host still gives VoiceOver the rows of a
            // hidden strip in its container. So the strip leaves the container once the close has played, and an
            // open puts it back first.
            self.stripCloses += 1
            if shown { self.attachStrip() }
            self.stripContainer.isOpen = shown
            self.stripContainer.accessibilityElementsHidden = !shown
            self.strip.isHidden = !shown
            self.reportStrip(shown: shown)
            if !shown {
                let close = self.stripCloses
                DispatchQueue.main.asyncAfter(deadline: .now() + Motion.contentSpring.settlingDuration) { [weak self] in
                    guard let self, self.stripCloses == close, !self.mentions.isListShown else { return }
                    self.strip.removeFromSuperview()
                }
            }
        }
        return controller
    }

    private func reportStrip(shown: Bool) {
        let height = shown ? stripHeight() : 0
        guard height != reportedStripHeight else { return }
        reportedStripHeight = height
        onStrip(shown, height)
    }

    func stripHeight() -> CGFloat {
        let width = stripContainer.bounds.width > 0 ? stripContainer.bounds.width : textView.bounds.width
        return strip.fittedHeight(width: width)
    }

    // MARK: Who can be named

    /// The friends a name may stand for, and the ones `@` offers now (below the daily limit). A name whose
    /// person is no longer eligible becomes `@handle` at once.
    func setFriends(eligible: [CommentFriend], offered: [CommentFriend]) {
        var byID: [UUID: CommentFriend] = [:]
        for friend in eligible { if let id = UUID(uuidString: friend.accountID) { byID[id] = friend } }
        friends = byID
        for (id, friend) in byID { latestHandles[id] = friend.handle }
        mentions.peopleKnown = true
        mentions.people = offered.compactMap(Self.person)
        mentions.reconcile()
    }

    static func person(_ friend: CommentFriend) -> ChatPerson? {
        guard let id = UUID(uuidString: friend.accountID) else { return nil }
        return ChatPerson(id: id, name: ShownName.of(name: friend.name, handle: friend.handle), handle: friend.handle)
    }

    // MARK: The text

    var text: String { textView.text ?? "" }

    func setText(_ text: String, tokens: [CommentToken] = []) {
        guard text != self.text || !tokens.isEmpty || !mentions.tokens.isEmpty else { return }
        mentions.forgetTokens()
        picked = [:]
        textView.text = text
        textView.typingAttributes = mentions.baseAttributes
        let ns = text as NSString
        for token in tokens where NSMaxRange(token.range) <= ns.length {
            guard let id = UUID(uuidString: token.friend.accountID) else { continue }
            picked[id, default: [:]][ns.substring(with: token.range)] = (token.friend.name, token.friend.sentName)
        }
        if !tokens.isEmpty {
            mentions.adopt(tokens.compactMap { token in
                Self.person(token.friend).map { (person: Optional($0), id: $0.id, range: token.range) }
            }, boundaries: false)
        } else {
            mentions.restyleMentions()
        }
        mentions.revision += 1
        mentions.refreshSuggestions()
        onSize()
    }

    /// The names in the field now: each friend's current handle, and the name the token was picked with.
    var tokens: [CommentToken] {
        let ns = text as NSString
        return mentions.named.compactMap { named -> CommentToken? in
            let range = named.range
            guard var friend = friends[named.person.id], NSMaxRange(range) <= ns.length else { return nil }
            let shown = ns.substring(with: range)
            if let pick = picked[named.person.id]?[shown] {
                friend.name = pick.name
                friend.sentName = pick.sent
            } else if shown != friend.insertion {
                // No record of these words (never expected): no name rather than one not shown.
                friend.name = nil
                friend.sentName = nil
            }
            return CommentToken(range: range, friend: friend)
        }
    }

    /// The text as typed (marked text confirmed first) and its names: one snapshot, at Post.
    func snapshot() -> (text: String, tokens: [CommentToken]) {
        if textView.markedTextRange != nil {
            textView.unmarkText()
        }
        // Reconcile first: a friend lost during IME composition, whose marked range cleared without a
        // text-change callback, must become `@handle`.
        mentions.reconcile()
        return (text, tokens)
    }

    /// The text with every name as `@handle`: what a kept draft holds once the sheet closes, so a
    /// name never outlives its token as plain words.
    func textWithHandles() -> String {
        let length = (text as NSString).length
        guard length > 0, !mentions.tokens.isEmpty else { return text }
        return mentions.plainCopy(of: NSRange(location: 0, length: length)).text
    }

    /// Names whose people can no longer be told (the daily limit, read again at Post) become `@handle`.
    func unname(_ accounts: Set<String>) {
        guard !accounts.isEmpty else { return }
        friends = friends.filter { !accounts.contains($0.value.accountID) }
        mentions.reconcile()
    }

    func setEditable(_ editable: Bool) {
        guard textView.isEditable != editable else { return }
        textView.isEditable = editable
        if !editable {
            mentions.hideSuggestions()
            textView.resignFirstResponder()
        }
    }

    private func changed() {
        mentions.revision += 1
        mentions.reconcile()
        onChange(text)
        onSize()
        mentions.refreshSuggestions()
    }

    // MARK: UITextViewDelegate

    func textViewDidChange(_ textView: UITextView) {
        mentions.changeCount += 1
        changed()
    }

    func textView(_ textView: UITextView, shouldChangeTextIn range: NSRange, replacementText text: String) -> Bool {
        mentions.shouldChange(in: range, replacementText: text)
    }

    func textViewDidChangeSelection(_ textView: UITextView) {
        mentions.selectionChanged()
    }

    func textViewDidBeginEditing(_ textView: UITextView) {
        onFocus(true)
        mentions.refreshSuggestions()
    }

    func textViewDidEndEditing(_ textView: UITextView) {
        if mentions.reconcileOwed { mentions.reconcile() }
        onFocus(false)
        mentions.hideSuggestions()
    }
}

struct SiteCommentsFieldView: UIViewRepresentable {
    let field: SiteCommentsField
    let maxHeight: CGFloat
    let focusRequests: Int
    let isEditable: Bool
    /// True once per request to put the caret in the field.
    let takeFocus: () -> Bool

    func makeUIView(context: Context) -> ComposerTextView {
        field.textView.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        field.textView.setContentHuggingPriority(.defaultLow, for: .horizontal)
        return field.textView
    }

    func updateUIView(_ view: ComposerTextView, context: Context) {
        field.setEditable(isEditable)
        _ = focusRequests
        // A request made while the field was not on screen yet counts once it is.
        if isEditable, takeFocus() {
            DispatchQueue.main.async { _ = view.becomeFirstResponder() }
        }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: ComposerTextView, context: Context) -> CGSize? {
        let width = proposal.width ?? uiView.bounds.width
        guard width > 0, width.isFinite else { return nil }
        let line = ceil((uiView.font ?? .preferredFont(forTextStyle: .body)).lineHeight)
        let fitted = ceil(uiView.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude)).height)
        let height = min(max(fitted, line), max(line, maxHeight))
        let scrolls = fitted > height
        if uiView.isScrollEnabled != scrolls { uiView.isScrollEnabled = scrolls }
        return CGSize(width: width, height: height)
    }
}

/// The strip's container: no accessibility element while the strip is closed.
final class MentionStripContainer: UIView {
    var isOpen = false

    override var accessibilityElements: [Any]? {
        get { isOpen ? super.accessibilityElements : [] }
        set { super.accessibilityElements = newValue }
    }
}

struct SiteCommentsMentionStrip: UIViewRepresentable {
    let field: SiteCommentsField
    let height: CGFloat

    func makeUIView(context: Context) -> UIView { field.stripContainer }

    func updateUIView(_ view: UIView, context: Context) {}

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: UIView, context: Context) -> CGSize? {
        CGSize(width: proposal.width ?? uiView.bounds.width, height: height)
    }
}
#endif
