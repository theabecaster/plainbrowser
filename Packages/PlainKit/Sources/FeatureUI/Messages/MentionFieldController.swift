#if os(iOS)
import BrowserCore
import DesignSystem
import MessagesCore
import PerfSignposts
import UIKit
import os

/// The mentions of one text field: the suggestions' strip and its query, the pick, the names as
/// tokens in the text storage, Backspace taking a name whole, the caret never resting inside one,
/// and the strip's keys and motion (docs/research/group-mentions-design.md §3.2, §3.3). The chat's
/// composer and Site Comments' field both run one (docs/research/comment-mentions-design.md §5,
/// "The field becomes UIKit"): one mention UI, not two.
@MainActor final class MentionFieldController {
    /// What happens to a name an edit does not keep whole.
    enum Binding {
        /// The chat's: a name whose words change loses its token and its words stay.
        case loose
        /// Site Comments' (comment-mentions design §1.6): a name never goes out as plain text. An
        /// edit over part of a name takes the whole name; Copy and Cut give `@handle`; a name that
        /// still loses its token, a second name for one person, and the name of someone no longer
        /// eligible become the words `@handle`.
        case bound
    }

    let textView: ComposerTextView
    let list: ComposerMentionList
    let binding: Binding
    /// The most names the field holds: `@` offers nobody more.
    let maxTokens: Int
    private let suggestSignpost: StaticString
    private let pickSignpost: StaticString

    /// The people `@` offers, in the order to offer them.
    var people: [ChatPerson] = [] {
        didSet { if people != oldValue { refreshSuggestions() } }
    }
    /// Whether `people` is the answer (the group's members are loaded), not an empty list that
    /// has not come yet.
    var peopleKnown = false
    /// The room the strip may take a share of (`FixedChoices.messagesMentionListShare`).
    var room: () -> CGFloat = { .greatestFiniteMagnitude }
    var isReadOnly: () -> Bool = { false }
    /// The words a pick puts in.
    var insertion: (ChatPerson) -> String = MentionSuggestions.insertion
    /// Bound: whether a name's person may still be named here (a friend, not blocked).
    var isEligible: (ChatPerson) -> Bool = { _ in true }
    /// Bound: the words a name that cannot stay becomes.
    var plainWords: (ChatPerson) -> String = { "@" + $0.handle }
    /// A change by code that the text system did not report: the host runs its own change.
    var onChangedByHand: () -> Void = {}
    /// The names' look can take more or less room: the host fits the field again.
    var onFit: () -> Void = {}
    /// A name picked, its token now on its characters. The text system reported the replace
    /// before the token existed, so a host that reads the tokens on a change hears again here.
    var onPicked: () -> Void = {}
    /// Shows or hides the strip where the host draws it. Nil: the strip is a view in the host's
    /// stack, and this controller animates it (`animationHost`).
    var onListShown: ((Bool) -> Void)?
    /// The view whose superview lays out as the strip opens and closes.
    weak var animationHost: UIView?
    /// What VoiceOver hears as the strip arrives: how many people it offers. A test listens here.
    var announce: (String) -> Void = { UIAccessibility.post(notification: .announcement, argument: $0) }

    /// Each pick's token (the `.plainMention` value on its characters) and its person and words.
    var tokens: [String: (person: ChatPerson, name: String)] = [:]
    /// Names taken out of the field since it was last filled, by token: Undo puts their
    /// characters back with their token, and they are names again (design §3.3, "One unit").
    var removedTokens: [String: (person: ChatPerson, name: String)] = [:]
    /// Bumped by every change of the text or its names: a send waiting for a card compares it.
    var revision = 0
    /// The caret before the latest move: an arrow into a name crosses it, a tap goes to its edge.
    var lastCaret = 0
    /// A Backspace taking a whole name, or a widened edit, is under way (its own replace calls
    /// the delegate again).
    var deleting = false
    /// Changes the text system reported, so a programmatic replace knows whether it was one.
    var changeCount = 0
    var suggestInterval: OSSignpostIntervalState?
    /// Where the `@` is whose suggestions Escape closed: they stay closed for it.
    var dismissedAt: Int?
    /// The strip shows (`onListShown` hosts only; the chat's strip says it by `isHidden`).
    private var listShownFlag = false
    /// Bound: names are being put back as `@handle` (each replace reports a change).
    private var replacingLost = false
    /// A `reconcile()` returned early for active IME marked text and still needs to run once
    /// composition ends (independent round 44, item 1).
    private(set) var reconcileOwed = false

    init(
        textView: ComposerTextView, list: ComposerMentionList, binding: Binding, maxTokens: Int,
        suggestSignpost: StaticString, pickSignpost: StaticString
    ) {
        self.textView = textView
        self.list = list
        self.binding = binding
        self.maxTokens = maxTokens
        self.suggestSignpost = suggestSignpost
        self.pickSignpost = pickSignpost
    }

    var isListShown: Bool { onListShown == nil ? !list.isHidden : listShownFlag }

    var baseAttributes: [NSAttributedString.Key: Any] {
        [.font: UIFont.preferredFont(forTextStyle: .body, compatibleWith: textView.traitCollection), .foregroundColor: Palette.ink]
    }

    private var mentionAttributes: [NSAttributedString.Key: Any] {
        [.font: ChatMetrics.font(.body, weight: .semibold, traits: textView.traitCollection), .foregroundColor: Palette.accentOnPaper]
    }

    private var text: String { textView.text ?? "" }

    /// The picked names in the field now, in its UTF-16 units.
    var mentions: [ChatComposerMention] {
        runs().compactMap { token, range in tokens[token].map { ChatComposerMention(person: $0.person.id, range: range) } }
    }

    /// The names in the field with their people, in order.
    var named: [(person: ChatPerson, range: NSRange)] {
        runs().compactMap { token, range in tokens[token].map { ($0.person, range) } }
    }

    /// The field was emptied or filled anew by its host: no names, none to put back.
    func forgetTokens() {
        tokens = [:]
        removedTokens = [:]
        reconcileOwed = false
    }

    /// Puts names on the words the field holds now (a draft, a message being edited, a post that
    /// failed). A name whose words are not at its range comes in as plain text; with `boundaries`
    /// (the chat), also one not at word boundaries.
    func adopt(_ names: [(person: ChatPerson?, id: UUID, range: NSRange)], boundaries: Bool) {
        let content = text
        let ns = content as NSString
        let storage = textView.textStorage
        storage.beginEditing()
        var lastEnd = 0
        for m in names.sorted(by: { $0.range.location < $1.range.location })
        where m.range.location >= lastEnd && m.range.length > 0 && m.range.location <= ns.length - m.range.length
            && (!boundaries || (MessageMentions.isBoundary(m.range.location, in: content) && MessageMentions.isBoundary(NSMaxRange(m.range), in: content))) {
            lastEnd = NSMaxRange(m.range)
            // The members may not be loaded yet (a draft at the open): the name stays a unit on
            // its words, and the service checks membership when it sends.
            let words = ns.substring(with: m.range)
            let person = m.person ?? ChatPerson(id: m.id, name: words, handle: "")
            let token = UUID().uuidString
            tokens[token] = (person, words)
            storage.addAttribute(.plainMention, value: token, range: m.range)
        }
        storage.endEditing()
        revision += 1
        reconcile(restyle: true)
    }

    /// The runs of `.plainMention` in the field, by token.
    func runs() -> [(token: String, range: NSRange)] {
        var runs: [(String, NSRange)] = []
        let storage = textView.textStorage
        storage.enumerateAttribute(.plainMention, in: NSRange(location: 0, length: storage.length)) { value, range, _ in
            if let token = value as? String { runs.append((token, range)) }
        }
        return runs
    }

    /// After a change, outside marked text: a token whose words are no longer exactly its name,
    /// or that now covers two runs, becomes plain text (bound: the words `@handle`); the look
    /// follows (design §3.3, "Model"). Attributes are written in place, never by setting
    /// `attributedText`, so Undo, the selection and marked text survive.
    /// - Parameter restyle: draw the look even when no name changed (a pick, a draft, a text
    ///   size change). Otherwise a keystroke that leaves every name whole costs no restyle.
    func reconcile(restyle: Bool = false) {
        if textView.markedTextRange != nil {
            // Defer until marked text ends so a friend lost mid-composition becomes `@handle` as
            // soon as composition finishes (independent round 44, item 1).
            reconcileOwed = true
            return
        }
        guard !replacingLost else { return }
        reconcileOwed = false
        let runs = runs()
        guard !runs.isEmpty || !tokens.isEmpty else { return }
        let storage = textView.textStorage
        let ns = storage.string as NSString
        var keep = Set<String>()
        var keptPeople = Set<UUID>()
        var broken = false
        var lost: [(range: NSRange, person: ChatPerson)] = []
        for run in runs {
            // A token's first run whose words are its name stays; a copy of it (a paste) and a
            // run whose words changed become plain words. A name taken out and put back whole
            // (Undo) is a name again while its person is still offered here and the field has room.
            let info = tokens[run.token] ?? restorable(run.token)
            if !keep.contains(run.token), let info, ns.substring(with: run.range) == info.name,
               binding == .loose || (!keptPeople.contains(info.person.id) && isEligible(info.person)) {
                keep.insert(run.token)
                keptPeople.insert(info.person.id)
                if tokens[run.token] == nil {
                    tokens[run.token] = info
                    removedTokens[run.token] = nil
                    broken = true
                }
            } else {
                storage.removeAttribute(.plainMention, range: run.range)
                if binding == .bound, let person = (tokens[run.token] ?? removedTokens[run.token])?.person {
                    lost.append((run.range, person))
                }
                broken = true
            }
        }
        broken = broken || tokens.keys.contains { !keep.contains($0) }
        for token in tokens.keys where !keep.contains(token) {
            removedTokens[token] = tokens[token]
            tokens[token] = nil
        }
        if !lost.isEmpty { replaceLost(lost) }
        if broken || restyle { restyleMentions() }
    }

    /// Bound: each name that could not stay becomes `@handle`, in the field's plain look, last
    /// first so the earlier ranges hold. The caret stays where the person was typing: a replace
    /// leaves it after the words it put in, so it goes back, moved by each change before it.
    private func replaceLost(_ lost: [(range: NSRange, person: ChatPerson)]) {
        replacingLost = true
        let before = changeCount
        var start = textView.selectedRange.location
        var end = NSMaxRange(textView.selectedRange)
        for (range, person) in lost.sorted(by: { $0.range.location > $1.range.location }) {
            guard NSMaxRange(range) <= textView.textStorage.length, let whole = textRange(range) else { continue }
            let words = plainWords(person)
            textView.typingAttributes = baseAttributes
            // Plain's change, not the person's (a friend change can bring it).
            OwnTextEdit.run { textView.replace(whole, withText: words) }
            let length = (words as NSString).length
            // After the name: moved by the change. Inside it: at the end of its words.
            func moved(_ point: Int) -> Int {
                if point >= NSMaxRange(range) { return point + length - range.length }
                return point > range.location ? range.location + length : point
            }
            start = moved(start)
            end = moved(end)
        }
        // A name that may no longer show must never come back through Undo as plain words
        // (Codex round 45, item 1).
        textView.undoManager?.removeAllActions()
        let length = textView.textStorage.length
        let caret = NSRange(location: min(start, length), length: max(0, min(end, length) - min(start, length)))
        if textView.selectedRange != caret { textView.selectedRange = caret }
        lastCaret = caret.location
        replacingLost = false
        revision += 1
        if changeCount == before { onChangedByHand() }
    }

    /// A name taken out earlier that may be a name again: its person is still offered (a member,
    /// not blocked; bound: an eligible friend) and the field holds fewer than the most names it
    /// carries. While the members are not loaded yet (a draft at the open) it stays a name, as
    /// `adopt` keeps it, and the service checks membership when it sends.
    private func restorable(_ token: String) -> (person: ChatPerson, name: String)? {
        guard let info = removedTokens[token], tokens.count < maxTokens else { return nil }
        switch binding {
        case .loose:
            guard !peopleKnown || people.contains(where: { $0.id == info.person.id }) else { return nil }
        case .bound:
            guard isEligible(info.person) else { return nil }
        }
        return info
    }

    /// The field's look from its names: plain everywhere, a name's look on each kept run.
    func restyleMentions() {
        let storage = textView.textStorage
        guard textView.markedTextRange == nil, storage.length > 0 else { return }
        let runs = runs()
        guard !runs.isEmpty || hadMentionLook() else { return }
        let selection = textView.selectedRange
        storage.beginEditing()
        storage.setAttributes(baseAttributes, range: NSRange(location: 0, length: storage.length))
        for run in runs where tokens[run.token] != nil {
            storage.addAttributes(mentionAttributes.merging([.plainMention: run.token]) { $1 }, range: run.range)
        }
        storage.endEditing()
        if textView.selectedRange != selection { textView.selectedRange = selection }
        textView.typingAttributes = baseAttributes
    }

    /// Whether any character still wears a name's look (a name just broken).
    private func hadMentionLook() -> Bool {
        var found = false
        let storage = textView.textStorage
        storage.enumerateAttribute(.foregroundColor, in: NSRange(location: 0, length: storage.length)) { value, _, stop in
            if let color = value as? UIColor, color == Palette.accentOnPaper { found = true; stop.pointee = true }
        }
        return found
    }

    /// Backspace at a name's end takes the whole name, one Undo step (design §3.3, "One unit").
    /// Bound: any other edit over part of a name takes the whole name.
    func shouldChange(in range: NSRange, replacementText text: String) -> Bool {
        guard !deleting, textView.markedTextRange == nil else { return true }
        // The last character of a name, whatever its length in UTF-16 (an emoji is two or more).
        let ns = textView.textStorage.string as NSString
        if text.isEmpty, range.length >= 1, textView.selectedRange.length == 0,
           let run = runs().first(where: { NSMaxRange($0.range) == NSMaxRange(range) && $0.range.location < range.location }),
           ns.rangeOfComposedCharacterSequence(at: NSMaxRange(range) - 1) == range, let whole = textRange(run.range) {
            replaceByHand(whole, with: "")
            return false
        }
        guard binding == .bound else { return true }
        let widened = widen(range)
        guard widened != range, let whole = textRange(widened) else { return true }
        replaceByHand(whole, with: text)
        return false
    }

    /// `range` and every name it touches part of (bound): an edit never cuts a name.
    func widen(_ range: NSRange) -> NSRange {
        var widened = range
        for run in runs() where tokens[run.token] != nil {
            let overlaps = NSIntersectionRange(run.range, range).length > 0
                || (range.length == 0 && run.range.location < range.location && range.location < NSMaxRange(run.range))
            if overlaps { widened = NSUnionRange(widened, run.range) }
        }
        return widened
    }

    private func replaceByHand(_ range: UITextRange, with text: String) {
        deleting = true
        let before = changeCount
        // What is typed over a name is plain words.
        textView.typingAttributes = baseAttributes
        textView.replace(range, withText: text)
        deleting = false
        if changeCount == before { onChangedByHand() }
    }

    /// Bound: what Copy and Cut put on the pasteboard for `range` (widened over every name it
    /// touches part of), each name as `@handle`, so the field never hands a name out.
    func plainCopy(of range: NSRange) -> (range: NSRange, text: String) {
        let widened = widen(range)
        let ns = textView.textStorage.string as NSString
        var out = ""
        var cursor = widened.location
        for run in runs() where NSLocationInRange(run.range.location, widened) {
            guard let info = tokens[run.token] else { continue }
            out += ns.substring(with: NSRange(location: cursor, length: run.range.location - cursor))
            out += plainWords(info.person)
            cursor = NSMaxRange(run.range)
        }
        out += ns.substring(with: NSRange(location: cursor, length: NSMaxRange(widened) - cursor))
        return (widened, out)
    }

    /// Bound: Cut, after `plainCopy` wrote the pasteboard: the widened range goes.
    func cut(_ range: NSRange) {
        guard let whole = textRange(range) else { return }
        replaceByHand(whole, with: "")
    }

    /// A caret never rests inside a name: an arrow crosses it in one step, a tap goes to its
    /// nearer edge. Typing after a name is plain text.
    func selectionChanged() {
        guard textView.markedTextRange == nil else { return }
        // Composition can end without a text-change callback: finish any reconcile skipped while
        // marked text was active (independent round 44, item 1).
        if reconcileOwed { reconcile() }
        let selection = textView.selectedRange
        if selection.length == 0,
           let run = runs().first(where: { $0.range.location < selection.location && selection.location < NSMaxRange($0.range) }) {
            let caret = selection.location
            // From an edge (an arrow, whatever the character's length): on to the other edge.
            // From anywhere else (a tap): the nearer edge.
            let target: Int = if lastCaret == run.range.location {
                NSMaxRange(run.range)
            } else if lastCaret == NSMaxRange(run.range) {
                run.range.location
            } else {
                caret - run.range.location < NSMaxRange(run.range) - caret ? run.range.location : NSMaxRange(run.range)
            }
            lastCaret = target
            textView.selectedRange = NSRange(location: target, length: 0)
            return
        }
        lastCaret = selection.location
        textView.typingAttributes = baseAttributes
        refreshSuggestions()
    }

    private func textRange(_ range: NSRange) -> UITextRange? {
        guard let start = textView.position(from: textView.beginningOfDocument, offset: range.location),
              let end = textView.position(from: start, offset: range.length) else { return nil }
        return textView.textRange(from: start, to: end)
    }

    // MARK: Suggestions

    /// The people the strip may show for `query`: bound, nobody already named here.
    private func candidates() -> [ChatPerson] {
        guard binding == .bound else { return people }
        let named = Set(tokens.values.map(\.person.id))
        return people.filter { !named.contains($0.id) }
    }

    /// Shows, narrows or hides the suggestions for the `@` the caret sits after (design §3.1).
    func refreshSuggestions() {
        guard !people.isEmpty, !isReadOnly(), textView.isFirstResponder || isListShown,
              textView.selectedRange.length == 0, tokens.count < maxTokens,
              let query = MentionSuggestions.query(in: text, caret: textView.selectedRange.location, taken: runs().map(\.range))
        else {
            dismissedAt = nil
            return hideSuggestions()
        }
        guard query.range.location != dismissedAt else { return hideSuggestions() }
        let found = MentionSuggestions.filter(candidates(), query: query.text)
        guard !found.isEmpty else { return hideSuggestions() }
        list.maxHeight = listMaxHeight()
        let arriving = !isListShown
        if arriving, suggestInterval == nil {
            suggestInterval = Signposts.signposter.beginInterval(suggestSignpost, "\(found.count)")
        }
        let changed = list.show(found, reset: arriving)
        if arriving {
            setList(shown: true)
            announce(MessagesWording.mentionPeople(found.count))
        } else if changed, onListShown == nil {
            // Fewer or more people: the card's height follows on the same spring.
            animateList { self.animationHost?.superview?.layoutIfNeeded() }
        } else if changed {
            onListShown?(true)
        }
    }

    func hideSuggestions() {
        guard isListShown else { return }
        setList(shown: false)
    }

    /// The room changed (the sheet's or the conversation's height): a strip on screen takes its
    /// share of the new room.
    func roomChanged() {
        guard isListShown else { return }
        list.maxHeight = listMaxHeight()
    }

    private func listMaxHeight() -> CGFloat {
        (room() * CGFloat(FixedChoices.messagesMentionListShare)).rounded(.down)
    }

    /// Height and opacity on `Motion.content` (a part opening in place); a crossfade under
    /// Reduce Motion. Interruptible: a show during a hide starts from what is drawn. A host that
    /// draws the strip itself (`onListShown`) moves it on the same values.
    private func setList(shown: Bool) {
        if let onListShown {
            listShownFlag = shown
            onListShown(shown)
            endSuggestInterval(shown: shown)
            return
        }
        if shown, list.isHidden {
            list.isHidden = false
            list.alpha = 0
        }
        animateList(changes: {
            self.list.alpha = shown ? 1 : 0
            if !shown { self.list.isHidden = true }
            self.animationHost?.superview?.layoutIfNeeded()
        }, completion: { [weak self] in
            guard let self else { return }
            if shown { self.endSuggestInterval(shown: true) }
        })
        if !shown { endSuggestInterval(shown: false) }
    }

    /// The strip is at rest (shown), or it closed before it was.
    func endSuggestInterval(shown: Bool) {
        guard let interval = suggestInterval else { return }
        suggestInterval = nil
        if shown {
            Signposts.signposter.endInterval(suggestSignpost, interval)
        } else {
            Signposts.signposter.endInterval(suggestSignpost, interval, "closed")
        }
    }

    /// `Motion.content`'s spring, taking touches while it runs (a quick tap on a row that is still
    /// arriving picks it: nothing waits for motion), from what is drawn; a crossfade under Reduce
    /// Motion.
    private func animateList(changes: @escaping () -> Void, completion: (() -> Void)? = nil) {
        if Motion.prefersCrossfade, let host = animationHost {
            return Motion.crossfade(host, changes: changes, completion: completion)
        }
        let spring = Motion.contentSpring
        UIView.animate(
            springDuration: spring.duration, bounce: spring.bounce, options: [.beginFromCurrentState, .allowUserInteraction],
            animations: changes, completion: { _ in completion?() }
        )
    }

    /// The `@query` becomes the person's name and a space, one Undo step; the caret after it.
    func pick(_ person: ChatPerson, how: String) {
        if textView.markedTextRange != nil { textView.unmarkText() }
        guard let query = MentionSuggestions.query(in: text, caret: textView.selectedRange.location, taken: runs().map(\.range)),
              let range = textRange(query.range)
        else { return hideSuggestions() }
        Signposts.signposter.emitEvent(pickSignpost, "\(how)")
        let name = insertion(person)
        let token = UUID().uuidString
        let before = changeCount
        textView.replace(range, withText: name + " ")
        // The token is known only once its characters carry it: a reconcile during the replace
        // must not see a token with no run.
        let at = NSRange(location: query.range.location, length: (name as NSString).length)
        guard NSMaxRange(at) <= textView.textStorage.length else { return hideSuggestions() }
        tokens[token] = (person, name)
        textView.textStorage.beginEditing()
        textView.textStorage.addAttribute(.plainMention, value: token, range: at)
        textView.textStorage.endEditing()
        textView.selectedRange = NSRange(location: NSMaxRange(at) + 1, length: 0)
        lastCaret = textView.selectedRange.location
        if changeCount == before { onChangedByHand() }
        reconcile(restyle: true)
        revision += 1
        // The name's semibold can take more room than the plain words did.
        onFit()
        hideSuggestions()
        onPicked()
    }

    func key(_ key: ComposerMentionKey) -> Bool {
        guard isListShown else { return false }
        switch key {
        case .up: list.move(by: -1)
        case .down: list.move(by: 1)
        case .pick: if let person = list.highlightedPerson { pick(person, how: "key") }
        case .close: dismissSuggestions()
        }
        return true
    }

    /// Closes the suggestions for the `@` they show for, and they stay closed for it (Escape, a
    /// photo pasted or dropped meanwhile).
    func dismissSuggestions() {
        guard isListShown else { return }
        dismissedAt = MentionSuggestions.query(in: text, caret: textView.selectedRange.location, taken: runs().map(\.range))?.range.location
        hideSuggestions()
    }
}
#endif
