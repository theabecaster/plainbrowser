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

// Group mentions in the composer (docs/research/group-mentions-design.md §3.2, §3.3): the shared
// `MentionFieldController`, with the chat's binding (a name whose words change keeps its words).
extension ChatComposerView {
    /// The controller, made on first use: a group's limit, the chat's signposts and motion.
    func makeMentionField() -> MentionFieldController {
        let controller = MentionFieldController(
            textView: textView, list: mentionList, binding: .loose, maxTokens: MessageMentions.maxRanges,
            suggestSignpost: Signposts.messagesMentionSuggest, pickSignpost: Signposts.messagesMentionPick
        )
        controller.animationHost = self
        controller.isReadOnly = { [weak self] in self?.isReadOnly ?? true }
        controller.onChangedByHand = { [weak self] in self?.textChanged(byHand: true) }
        controller.onFit = { [weak self] in self?.fitText() }
        return controller
    }

    var mentionBaseAttributes: [NSAttributedString.Key: Any] { mentionField.baseAttributes }

    /// The picked names in the field now, in its UTF-16 units.
    var mentions: [ChatComposerMention] { mentionField.mentions }

    /// Fills the field with `text` and its names (a draft, a message being edited). A name whose
    /// words are not at its range, or whose person is not offered here, comes in as plain text.
    func setText(_ text: String, mentions: [ChatComposerMention], people: [ChatPerson]) {
        self.text = text
        guard !mentions.isEmpty, !isReadOnly else { return }
        mentionField.adopt(mentions.map { m in (people.first { $0.id == m.person }, m.person, m.range) }, boundaries: true)
        refresh(animated: false)
    }

    func reconcileMentions(restyle: Bool = false) { mentionField.reconcile(restyle: restyle) }

    func shouldChangeMentions(in range: NSRange, replacementText text: String) -> Bool {
        mentionField.shouldChange(in: range, replacementText: text)
    }

    func mentionSelectionChanged() { mentionField.selectionChanged() }

    func refreshMentionSuggestions() { mentionField.refreshSuggestions() }

    func hideMentionSuggestions() { mentionField.hideSuggestions() }

    /// The `@query` becomes the person's name and a space, one Undo step; the caret after it.
    func pickMention(_ person: ChatPerson, how: String) { mentionField.pick(person, how: how) }

    func mentionKey(_ key: ComposerMentionKey) -> Bool { mentionField.key(key) }

    func dismissMentionSuggestions() { mentionField.dismissSuggestions() }
}

#endif
