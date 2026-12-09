#if os(iOS)
import BrowserCore
import DesignSystem
import MessagesCore
import PerfSignposts
import UIKit

/// What Send hands over: the text trimmed, with the names picked in it moved by what the trim
/// took (design §3.3, "Send is one snapshot"); and the field as it was, to put back.
struct ComposerMessage: Equatable {
    /// The field's text and names, untouched.
    var raw: String
    var rawMentions: [ChatComposerMention]
    /// The text that goes, and its names in it.
    var text: String
    var mentions: [ChatComposerMention]

    init(raw: String, mentions: [ChatComposerMention]) {
        self.raw = raw
        rawMentions = mentions
        let ns = raw as NSString
        let space = CharacterSet.whitespacesAndNewlines
        let lead = String(String.UnicodeScalarView(raw.unicodeScalars.prefix { space.contains($0) })).utf16.count
        let trail = String(String.UnicodeScalarView(raw.unicodeScalars.reversed().prefix { space.contains($0) })).utf16.count
        let length = max(0, ns.length - lead - trail)
        text = ns.substring(with: NSRange(location: min(lead, ns.length), length: length))
        self.mentions = mentions.compactMap { m in
            let moved = NSRange(location: m.range.location - lead, length: m.range.length)
            return moved.location >= 0 && NSMaxRange(moved) <= length ? ChatComposerMention(person: m.person, range: moved) : nil
        }
    }

    var trimmed: String { text }
}

/// The suggestions' hardware keys.
enum ComposerMentionKey { case up, down, pick, close }

extension NSAttributedString.Key {
    /// A picked name's token on its characters in the composer (design §3.3, "Model"): unique to
    /// the pick, so two names side by side never merge into one run.
    static let plainMention = NSAttributedString.Key("PlainMention")
}

// Group mentions in the composer (docs/research/group-mentions-design.md §3.2, §3.3).
extension ChatComposerView {
    var mentionBaseAttributes: [NSAttributedString.Key: Any] {
        [.font: UIFont.preferredFont(forTextStyle: .body), .foregroundColor: Palette.ink]
    }

    private var mentionAttributes: [NSAttributedString.Key: Any] {
        [.font: MessagesDesign.font(.body, weight: .semibold), .foregroundColor: Palette.accentOnPaper]
    }

    /// The picked names in the field now, in its UTF-16 units.
    var mentions: [ChatComposerMention] {
        mentionRuns().compactMap { token, range in mentionTokens[token].map { ChatComposerMention(person: $0.person.id, range: range) } }
    }

    /// Fills the field with `text` and its names (a draft, a message being edited). A name whose
    /// words are not at its range, or whose person is not offered here, comes in as plain text.
    func setText(_ text: String, mentions: [ChatComposerMention], people: [ChatPerson]) {
        self.text = text
        guard !mentions.isEmpty, !isReadOnly else { return }
        let ns = text as NSString
        let storage = textView.textStorage
        storage.beginEditing()
        var lastEnd = 0
        for m in mentions.sorted(by: { $0.range.location < $1.range.location })
        where m.range.location >= lastEnd && m.range.length > 0 && m.range.location <= ns.length - m.range.length
            && MessageMentions.isBoundary(m.range.location, in: text) && MessageMentions.isBoundary(NSMaxRange(m.range), in: text) {
            lastEnd = NSMaxRange(m.range)
            // The members may not be loaded yet (a draft at the open): the name stays a unit on
            // its words, and the service checks membership when it sends.
            let words = ns.substring(with: m.range)
            let person = people.first(where: { $0.id == m.person }) ?? ChatPerson(id: m.person, name: words, handle: "")
            let token = UUID().uuidString
            mentionTokens[token] = (person, words)
            storage.addAttribute(.plainMention, value: token, range: m.range)
        }
        storage.endEditing()
        revision += 1
        reconcileMentions(restyle: true)
        refresh(animated: false)
    }

    /// The runs of `.plainMention` in the field, by token.
    private func mentionRuns() -> [(token: String, range: NSRange)] {
        var runs: [(String, NSRange)] = []
        let storage = textView.textStorage
        storage.enumerateAttribute(.plainMention, in: NSRange(location: 0, length: storage.length)) { value, range, _ in
            if let token = value as? String { runs.append((token, range)) }
        }
        return runs
    }

    /// After a change, outside marked text: a token whose words are no longer exactly its name,
    /// or that now covers two runs, becomes plain text; the look follows (design §3.3, "Model").
    /// Attributes are written in place, never by setting `attributedText`, so Undo, the
    /// selection and marked text survive.
    /// - Parameter restyle: draw the look even when no name changed (a pick, a draft, a text
    ///   size change). Otherwise a keystroke that leaves every name whole costs no restyle.
    func reconcileMentions(restyle: Bool = false) {
        guard textView.markedTextRange == nil else { return }
        let runs = mentionRuns()
        guard !runs.isEmpty || !mentionTokens.isEmpty else { return }
        let storage = textView.textStorage
        let ns = storage.string as NSString
        var keep = Set<String>()
        var broken = false
        for run in runs {
            // A token's first run whose words are its name stays; a copy of it (a paste) and a
            // run whose words changed become plain words. A name taken out and put back whole
            // (Undo) is a name again while its person is still offered here and the field has room.
            if !keep.contains(run.token), let info = mentionTokens[run.token] ?? restorable(run.token),
               ns.substring(with: run.range) == info.name {
                keep.insert(run.token)
                if mentionTokens[run.token] == nil {
                    mentionTokens[run.token] = info
                    removedMentionTokens[run.token] = nil
                    broken = true
                }
            } else {
                storage.removeAttribute(.plainMention, range: run.range)
                broken = true
            }
        }
        broken = broken || mentionTokens.keys.contains { !keep.contains($0) }
        for token in mentionTokens.keys where !keep.contains(token) {
            removedMentionTokens[token] = mentionTokens[token]
            mentionTokens[token] = nil
        }
        if broken || restyle { restyleMentions() }
    }

    /// A name taken out earlier that may be a name again: its person is still offered (a member,
    /// not blocked) and the field holds fewer than the most names a message carries. While the
    /// members are not loaded yet (a draft at the open) it stays a name, as `setText` keeps it, and
    /// the service checks membership when it sends.
    private func restorable(_ token: String) -> (person: ChatPerson, name: String)? {
        guard let info = removedMentionTokens[token], mentionTokens.count < MessageMentions.maxRanges,
              mentionPeople.isEmpty || mentionPeople.contains(where: { $0.id == info.person.id })
        else { return nil }
        return info
    }

    /// The field's look from its names: plain everywhere, a name's look on each kept run.
    func restyleMentions() {
        let storage = textView.textStorage
        guard textView.markedTextRange == nil, storage.length > 0 else { return }
        let runs = mentionRuns()
        guard !runs.isEmpty || hadMentionLook() else { return }
        let selection = textView.selectedRange
        storage.beginEditing()
        storage.setAttributes(mentionBaseAttributes, range: NSRange(location: 0, length: storage.length))
        for run in runs where mentionTokens[run.token] != nil {
            storage.addAttributes(mentionAttributes.merging([.plainMention: run.token]) { $1 }, range: run.range)
        }
        storage.endEditing()
        if textView.selectedRange != selection { textView.selectedRange = selection }
        textView.typingAttributes = mentionBaseAttributes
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
    func shouldChangeMentions(in range: NSRange, replacementText text: String) -> Bool {
        // The last character of a name, whatever its length in UTF-16 (an emoji is two or more).
        let ns = textView.textStorage.string as NSString
        guard !deletingMention, text.isEmpty, range.length >= 1, textView.selectedRange.length == 0, textView.markedTextRange == nil,
              let run = mentionRuns().first(where: { NSMaxRange($0.range) == NSMaxRange(range) && $0.range.location < range.location }),
              ns.rangeOfComposedCharacterSequence(at: NSMaxRange(range) - 1) == range,
              let start = textView.position(from: textView.beginningOfDocument, offset: run.range.location),
              let end = textView.position(from: start, offset: run.range.length),
              let whole = textView.textRange(from: start, to: end)
        else { return true }
        deletingMention = true
        let before = changeCount
        textView.replace(whole, withText: "")
        deletingMention = false
        if changeCount == before { textChanged(byHand: true) }
        return false
    }

    /// A caret never rests inside a name: an arrow crosses it in one step, a tap goes to its
    /// nearer edge. Typing after a name is plain text.
    func mentionSelectionChanged() {
        guard textView.markedTextRange == nil else { return }
        let selection = textView.selectedRange
        if selection.length == 0,
           let run = mentionRuns().first(where: { $0.range.location < selection.location && selection.location < NSMaxRange($0.range) }) {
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
        textView.typingAttributes = mentionBaseAttributes
        refreshMentionSuggestions()
    }

    // MARK: Suggestions

    /// Shows, narrows or hides the suggestions for the `@` the caret sits after (design §3.1).
    func refreshMentionSuggestions() {
        guard !mentionPeople.isEmpty, !isReadOnly, textView.isFirstResponder || !mentionList.isHidden,
              textView.selectedRange.length == 0, mentionTokens.count < MessageMentions.maxRanges,
              let query = MentionSuggestions.query(in: text, caret: textView.selectedRange.location, taken: mentionRuns().map(\.range))
        else {
            dismissedMention = nil
            return hideMentionSuggestions()
        }
        guard query.range.location != dismissedMention else { return hideMentionSuggestions() }
        let found = MentionSuggestions.filter(mentionPeople, query: query.text)
        guard !found.isEmpty else { return hideMentionSuggestions() }
        mentionList.maxHeight = (mentionRoom() * CGFloat(FixedChoices.messagesMentionListShare)).rounded(.down)
        let arriving = mentionList.isHidden
        if arriving, suggestInterval == nil {
            suggestInterval = Signposts.signposter.beginInterval(Signposts.messagesMentionSuggest, "\(found.count)")
        }
        let changed = mentionList.show(found)
        if arriving {
            setMentionList(shown: true)
            UIAccessibility.post(notification: .announcement, argument: MessagesWording.mentionPeople(found.count))
        } else if changed {
            // Fewer or more people: the card's height follows on the same spring.
            animateMentionList { self.superview?.layoutIfNeeded() }
        }
    }

    func hideMentionSuggestions() {
        guard !mentionList.isHidden else { return }
        setMentionList(shown: false)
    }

    /// Height and opacity on `Motion.content` (a part opening in place); a crossfade under
    /// Reduce Motion. Interruptible: a show during a hide starts from what is drawn.
    private func setMentionList(shown: Bool) {
        if shown, mentionList.isHidden {
            mentionList.isHidden = false
            mentionList.alpha = 0
        }
        animateMentionList(changes: {
            self.mentionList.alpha = shown ? 1 : 0
            if !shown { self.mentionList.isHidden = true }
            self.superview?.layoutIfNeeded()
        }, completion: { [weak self] in
            guard let self else { return }
            if shown, let interval = self.suggestInterval {
                Signposts.signposter.endInterval(Signposts.messagesMentionSuggest, interval)
                self.suggestInterval = nil
            }
        })
        if !shown, let interval = suggestInterval {
            Signposts.signposter.endInterval(Signposts.messagesMentionSuggest, interval, "closed")
            suggestInterval = nil
        }
    }

    /// `Motion.content`'s spring, taking touches while it runs (a quick tap on a row that is still
    /// arriving picks it: nothing waits for motion), from what is drawn; a crossfade under Reduce
    /// Motion.
    private func animateMentionList(changes: @escaping () -> Void, completion: (() -> Void)? = nil) {
        if Motion.prefersCrossfade {
            return Motion.crossfade(self, changes: changes, completion: completion)
        }
        let spring = Motion.contentSpring
        UIView.animate(
            springDuration: spring.duration, bounce: spring.bounce, options: [.beginFromCurrentState, .allowUserInteraction],
            animations: changes, completion: { _ in completion?() }
        )
    }

    /// The `@query` becomes the person's name and a space, one Undo step; the caret after it.
    func pickMention(_ person: ChatPerson, how: String) {
        if textView.markedTextRange != nil { textView.unmarkText() }
        guard let query = MentionSuggestions.query(in: text, caret: textView.selectedRange.location, taken: mentionRuns().map(\.range)),
              let start = textView.position(from: textView.beginningOfDocument, offset: query.range.location),
              let end = textView.position(from: start, offset: query.range.length),
              let range = textView.textRange(from: start, to: end)
        else { return hideMentionSuggestions() }
        Signposts.signposter.emitEvent(Signposts.messagesMentionPick, "\(how)")
        let name = MentionSuggestions.insertion(for: person)
        let token = UUID().uuidString
        let before = changeCount
        textView.replace(range, withText: name + " ")
        // The token is known only once its characters carry it: a reconcile during the replace
        // must not see a token with no run.
        let at = NSRange(location: query.range.location, length: (name as NSString).length)
        guard NSMaxRange(at) <= textView.textStorage.length else { return hideMentionSuggestions() }
        mentionTokens[token] = (person, name)
        textView.textStorage.beginEditing()
        textView.textStorage.addAttribute(.plainMention, value: token, range: at)
        textView.textStorage.endEditing()
        textView.selectedRange = NSRange(location: NSMaxRange(at) + 1, length: 0)
        lastCaret = textView.selectedRange.location
        if changeCount == before { textChanged(byHand: true) }
        reconcileMentions(restyle: true)
        revision += 1
        // The name's semibold can take more room than the plain words did.
        fitText()
        hideMentionSuggestions()
    }

    func mentionKey(_ key: ComposerMentionKey) -> Bool {
        guard !mentionList.isHidden else { return false }
        switch key {
        case .up: mentionList.move(by: -1)
        case .down: mentionList.move(by: 1)
        case .pick: if let person = mentionList.highlightedPerson { pickMention(person, how: "key") }
        case .close: dismissMentionSuggestions()
        }
        return true
    }

    /// Closes the suggestions for the `@` they show for, and they stay closed for it (Escape, a
    /// photo pasted or dropped meanwhile).
    func dismissMentionSuggestions() {
        guard !mentionList.isHidden else { return }
        dismissedMention = MentionSuggestions.query(in: text, caret: textView.selectedRange.location, taken: mentionRuns().map(\.range))?.range.location
        hideMentionSuggestions()
    }
}

#endif
