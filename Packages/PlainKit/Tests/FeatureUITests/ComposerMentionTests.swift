#if os(iOS)
import Foundation
import Testing
import UIKit
import BrowserCore
import DesignSystem
@testable import FeatureUI

/// Group mentions in the chat's composer beside paste, Undo and a hardware keyboard
/// (docs/research/group-mentions-design.md §3.3): a picked name stays one unit through them;
/// pasted words are words; a photo pasted while the suggestions show closes them.
@MainActor
@Suite(.serialized) struct ComposerMentionTests {
    private static let sam = ChatPerson(id: UUID(), name: "Sam Okafor", handle: "sam")
    private static let noor = ChatPerson(id: UUID(), name: "Noor Haddad", handle: "noor")

    private static func png() -> Data {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        return UIGraphicsImageRenderer(size: CGSize(width: 20, height: 20), format: format).pngData { context in
            UIColor.systemTeal.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 20, height: 20))
        }
    }

    private static func photo() -> NSItemProvider {
        let provider = NSItemProvider()
        let data = png()
        provider.registerDataRepresentation(forTypeIdentifier: "public.png", visibility: .all) { done in
            done(data, nil)
            return nil
        }
        return provider
    }

    /// A group's composer in a window, the field focused, as the person types in it.
    private func composer() -> (ChatComposerView, UIWindow) {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 600))
        let composer = ChatComposerView(frame: CGRect(x: 0, y: 400, width: 390, height: 60))
        window.addSubview(composer)
        window.makeKeyAndVisible()
        composer.mentionPeople = [Self.sam, Self.noor]
        composer.mentionPeopleKnown = true
        _ = composer.textView.becomeFirstResponder()
        return (composer, window)
    }

    private func type(_ text: String, in composer: ChatComposerView) {
        composer.textView.insertText(text)
    }

    private func command(_ view: ComposerTextView, _ input: String) -> UIKeyCommand? {
        view.keyCommands?.first { $0.input == input && $0.modifierFlags == [] }
    }

    /// Backspace as the keyboard sends it: the delegate is asked first (a name goes whole there).
    private func backspace(_ composer: ChatComposerView) {
        let view = composer.textView
        let caret = view.selectedRange.location
        guard caret > 0 else { return }
        let range = (view.text as NSString).rangeOfComposedCharacterSequence(at: caret - 1)
        if composer.textView(view, shouldChangeTextIn: range, replacementText: "") { view.deleteBackward() }
    }

    /// Ends the run loop's turn, so each step is an Undo step of its own, as a keystroke is.
    private func nextTurn() async {
        try? await Task.sleep(for: .milliseconds(60))
    }

    @Test func undoBringsADeletedNameBackAsAName() async throws {
        let (composer, window) = composer()
        defer { window.isHidden = true }
        type("hi @sa", in: composer)
        #expect(!composer.mentionList.isHidden, "@sa offers Sam")
        await nextTurn()
        composer.pickMention(Self.sam, how: "test")
        #expect(composer.text == "hi Sam Okafor ")
        #expect(composer.mentions.count == 1)
        await nextTurn()

        backspace(composer)
        await nextTurn()
        backspace(composer)
        await nextTurn()
        // A text view's smart delete may take the space before it too (the keyboard keeps it).
        #expect(composer.text.trimmingCharacters(in: .whitespaces) == "hi", "Backspace at the name's end takes it whole")
        #expect(composer.mentions.isEmpty)

        let undo = try #require(composer.textView.undoManager)
        #expect(undo.canUndo)
        undo.undo()
        await nextTurn()
        #expect(composer.text == "hi Sam Okafor", "Undo puts the words back")
        let back = try #require(composer.mentions.first, "and they are Sam's name again, not plain words")
        #expect(back.person == Self.sam.id && back.range == NSRange(location: 3, length: 10))
        #expect(composer.messageSnapshot().mentions.count == 1, "it goes as a mention")

        // Someone no longer offered (left, blocked) comes back as words.
        backspace(composer)
        await nextTurn()
        #expect(composer.text.trimmingCharacters(in: .whitespaces) == "hi")
        composer.mentionPeople = []
        undo.undo()
        await nextTurn()
        #expect(composer.text == "hi Sam Okafor")
        #expect(composer.mentions.isEmpty, "Sam left: his name is words")
    }

    /// Codex round 6, item 5, in the chat (the same controller): the members change while the
    /// suggestions show and the text does not. They follow at once: someone who left or was
    /// blocked leaves them, nobody left closes them, someone back opens them, as the strip
    /// arrives it says how many it offers.
    @Test func theSuggestionsFollowTheMembersWithTheTextUnchanged() {
        let (composer, window) = composer()
        defer { window.isHidden = true }
        var said: [String] = []
        composer.mentionField.announce = { said.append($0) }
        type("hi @", in: composer)
        #expect(!composer.mentionList.isHidden)
        #expect(composer.mentionList.people == [Self.sam, Self.noor])
        #expect(said == [MessagesWording.mentionPeople(2)])

        composer.mentionPeople = [Self.noor]
        #expect(composer.text == "hi @")
        #expect(!composer.mentionList.isHidden)
        #expect(composer.mentionList.people == [Self.noor], "Sam left the open suggestions without a keystroke")
        composer.mentionPeople = []
        #expect(composer.mentionList.isHidden, "nobody left: they close")
        composer.mentionPeople = [Self.sam]
        #expect(!composer.mentionList.isHidden, "Sam is back: they open for the same @")
        #expect(composer.mentionList.people == [Self.sam])
        #expect(said == [MessagesWording.mentionPeople(2), MessagesWording.mentionPeople(1)])
    }

    @Test func pastedWordsBesideANameArePlainWords() async throws {
        let (composer, window) = composer()
        defer { window.isHidden = true }
        composer.onMedia = { _, _ in }
        type("@no", in: composer)
        composer.pickMention(Self.noor, how: "test")
        // The caret right after the name, its space gone: what is pasted there is not the name.
        composer.textView.deleteBackward()
        #expect(composer.text == "Noor Haddad")
        composer.textView.selectedRange = NSRange(location: 11, length: 0)
        composer.textView.take([NSItemProvider(object: " Sam Okafor" as NSString), Self.photo()])
        for _ in 0 ..< 400 where composer.text == "Noor Haddad" { try? await Task.sleep(for: .milliseconds(25)) }
        #expect(composer.text == "Noor Haddad Sam Okafor")
        let look = composer.textView.textStorage.attributes(at: 15, effectiveRange: nil)
        #expect((look[.foregroundColor] as? UIColor) == Palette.ink, "the pasted words wear the plain look")
        #expect(composer.mentions == [ChatComposerMention(person: Self.noor.id, range: NSRange(location: 0, length: 11))],
                "Noor stays one name; a pasted name is words")

        // Words typed straight after a name are words too, and the name stays whole.
        composer.text = ""
        type("@sa", in: composer)
        composer.pickMention(Self.sam, how: "test")
        composer.textView.deleteBackward()
        type("!", in: composer)
        #expect(composer.text == "Sam Okafor!")
        #expect(composer.mentions.count == 1 && composer.mentions.first?.range.length == 10)
    }

    /// Words still being read when the same words became a name: they are for a field that is
    /// gone, and are not added (they would land inside the name and break it).
    @Test func lateWordsAreDroppedWhenANameChangedUnderThem() async throws {
        let (composer, window) = composer()
        defer { window.isHidden = true }
        composer.onMedia = { _, _ in }
        type("hi Sam Okafor ", in: composer)
        composer.textView.selectedRange = NSRange(location: 5, length: 0)
        let late = NSItemProvider()
        late.registerDataRepresentation(forTypeIdentifier: "public.utf8-plain-text", visibility: .all) { done in
            DispatchQueue.global().asyncAfter(deadline: .now() + 0.4) { done(Data("late".utf8), nil) }
            return nil
        }
        composer.textView.take([late, Self.photo()])
        // The same words, now Sam's name (a draft restored, a pick that ends in the same text).
        composer.setText("hi Sam Okafor ", mentions: [ChatComposerMention(person: Self.sam.id, range: NSRange(location: 3, length: 10))], people: [Self.sam])
        try? await Task.sleep(for: .milliseconds(1200))
        #expect(composer.text == "hi Sam Okafor ", "the late words are not added")
        #expect(composer.mentions.count == 1, "and Sam stays a name")
    }

    @Test func aPhotoPastedWhileTheSuggestionsShowClosesThem() throws {
        let (composer, window) = composer()
        defer { window.isHidden = true }
        var media = 0
        composer.onMedia = { providers, source in
            media += providers.count
            #expect(source == "paste")
        }
        type("see @n", in: composer)
        #expect(!composer.mentionList.isHidden, "@n offers Noor")
        composer.textView.take([Self.photo()])
        #expect(media == 1, "the photo goes to the tray")
        #expect(composer.mentionList.isHidden, "the suggestions close")
        #expect(command(composer.textView, UIKeyCommand.inputDownArrow) == nil, "their keys go with them")
        // They stay closed for that `@` (as after Escape); a new `@` opens them again.
        composer.textView.selectedRange = NSRange(location: 5, length: 0)
        composer.textView.selectedRange = NSRange(location: 6, length: 0)
        #expect(composer.mentionList.isHidden)
        type("o @", in: composer)
        #expect(!composer.mentionList.isHidden)
        #expect(composer.mentions.isEmpty, "nothing was picked")
    }

    @Test func hardwareKeysMoveAndPickBesidePaste() throws {
        let (composer, window) = composer()
        defer { window.isHidden = true }
        composer.onMedia = { _, _ in }
        let view = composer.textView
        #expect(command(view, UIKeyCommand.inputDownArrow) == nil, "no arrows while nothing shows")
        type("@", in: composer)
        #expect(!composer.mentionList.isHidden)
        let down = try #require(command(view, UIKeyCommand.inputDownArrow))
        let tab = try #require(command(view, "\t"))
        #expect(view.canPerformAction(try #require(down.action), withSender: down))
        view.perform(down.action, with: down)
        let highlighted = try #require(composer.mentionList.highlightedPerson)
        view.perform(tab.action, with: tab)
        #expect(composer.mentions.first?.person == highlighted.id, "Tab picks the highlighted person")
        #expect(composer.mentionList.isHidden)
        #expect(command(view, UIKeyCommand.inputDownArrow) == nil, "the list's keys go with it")
    }

    /// Independent round 45, item 4: reopening `ComposerMentionList` from hidden resets its
    /// highlight to row 0 and scrolls to the top even when the candidate rows did not change.
    /// `@` with hundreds of friends builds a batch of rows, not one per friend; the rest come
    /// as the list scrolls near its end or the arrows reach them, and narrowing keeps the rows
    /// that stay.
    @Test func manyPeopleBuildRowsABatchAtATime() {
        let people = (0 ..< 500).map { ChatPerson(id: UUID(), name: "Friend \($0)", handle: "f\($0)") }
        let batch = FixedChoices.messagesMentionRowsBuilt
        let list = ComposerMentionList()
        list.maxHeight = 200
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 320, height: 400))
        window.addSubview(list)
        list.frame = CGRect(x: 0, y: 0, width: 320, height: 200)
        window.makeKeyAndVisible()
        defer { window.isHidden = true }

        #expect(list.show(people))
        list.layoutIfNeeded()
        #expect(list.builtRowCountForTest == batch)

        // The arrows reach past the rows built: the next batch is built, the highlight holds.
        for _ in 0 ... batch + 1 { list.move(by: 1) }
        #expect(list.highlighted == batch + 1)
        #expect(list.highlightedPerson == people[batch + 1])
        #expect(list.builtRowCountForTest == 2 * batch)

        // Up from the first row wraps to the last person, who is built and reachable.
        let wrapped = ComposerMentionList()
        window.addSubview(wrapped)
        wrapped.frame = list.frame
        #expect(wrapped.show(people))
        wrapped.move(by: -1)
        wrapped.move(by: -1)
        #expect(wrapped.highlightedPerson == people[499])
        #expect(wrapped.builtRowCountForTest == people.count)

        // Narrowing to people already built keeps their rows; showing a new list starts a batch.
        let narrowed = Array(people.prefix(3))
        #expect(list.show(narrowed))
        #expect(list.builtRowCountForTest == 3)
        #expect(list.show(people))
        #expect(list.builtRowCountForTest == batch)
    }

    /// Scrolling near the end of the rows built builds the next batch, so a finger reaches
    /// everyone.
    @Test func scrollingNearTheEndBuildsTheNextRows() throws {
        let people = (0 ..< 200).map { ChatPerson(id: UUID(), name: "Friend \($0)", handle: "f\($0)") }
        let list = ComposerMentionList()
        list.maxHeight = 200
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 320, height: 400))
        window.addSubview(list)
        list.frame = CGRect(x: 0, y: 0, width: 320, height: 200)
        window.makeKeyAndVisible()
        defer { window.isHidden = true }

        #expect(list.show(people))
        list.layoutIfNeeded()
        let scroll = try #require(list.subviews.compactMap { $0 as? UIScrollView }.first)
        scroll.layoutIfNeeded()
        let bottom = scroll.contentSize.height - scroll.bounds.height
        #expect(bottom > 0)
        scroll.contentOffset = CGPoint(x: 0, y: bottom)
        #expect(list.builtRowCountForTest == 2 * FixedChoices.messagesMentionRowsBuilt)
    }

    @Test func reopeningWithUnchangedCandidatesResetsHighlightAndScroll() {
        let people = [
            ChatPerson(id: UUID(), name: "Ada One", handle: "ada"),
            ChatPerson(id: UUID(), name: "Ben Two", handle: "ben"),
            ChatPerson(id: UUID(), name: "Cam Three", handle: "cam"),
            ChatPerson(id: UUID(), name: "Dev Four", handle: "dev"),
            ChatPerson(id: UUID(), name: "Eli Five", handle: "eli"),
        ]
        let list = ComposerMentionList()
        list.maxHeight = 120
        let directWindow = UIWindow(frame: CGRect(x: 0, y: 0, width: 320, height: 400))
        directWindow.addSubview(list)
        list.frame = CGRect(x: 0, y: 0, width: 320, height: 120)
        directWindow.makeKeyAndVisible()
        defer { directWindow.isHidden = true }

        #expect(list.show(people))
        list.layoutIfNeeded()
        // First arrow enables keyboard highlight at row 0; three more move to row 3.
        for _ in 0 ..< 4 { list.move(by: 1) }
        #expect(list.highlighted == 3)
        #expect(list.highlightedPerson == people[3])
        #expect(list.arrowsUsed)

        list.isHidden = true
        #expect(!list.show(people), "unchanged rows need no rebuild")
        list.isHidden = false
        #expect(list.highlighted == 0, "reopening resets highlight to row 0")
        #expect(list.highlightedPerson == people[0])
        #expect(!list.arrowsUsed)
        #expect(list.scrollOffset == .zero, "scroll resets to the top")

        // Reopening through the composer's mention controller with the same candidates.
        let (composer, window) = composer()
        defer { window.isHidden = true }
        composer.mentionPeople = people
        type("@", in: composer)
        #expect(!composer.mentionList.isHidden)
        for _ in 0 ..< 4 { composer.mentionList.move(by: 1) }
        #expect(composer.mentionList.highlighted == 3)
        type(" ", in: composer)
        #expect(composer.mentionList.isHidden)
        type("@", in: composer)
        #expect(!composer.mentionList.isHidden)
        #expect(composer.mentionList.highlighted == 0, "reopening via the field resets highlight to row 0")
        #expect(composer.mentionList.highlightedPerson == people[0])
        #expect(!composer.mentionList.arrowsUsed)
        #expect(composer.mentionList.scrollOffset == .zero)
    }
}
#endif
