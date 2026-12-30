import Foundation
@testable import Messages
import MessagesCore
import PlainShared
import Testing

/// The countdown Live Activity's words: plain truncation, the checks on the model's answer, and the
/// record carrying the short text under the same privacy rule as the message.
@Suite(.timeLimit(.minutes(1))) struct CountdownCardLabelTests {
    @Test func textThatFitsIsUntouched() {
        let exact = String(repeating: "a", count: 32)
        #expect(CountdownCardLabel.truncate(exact, max: 32) == exact)
        #expect(!CountdownCardLabel.needsShortening(exact, max: 32))
        #expect(CountdownCardLabel.truncate("  I'm on  ", max: 32) == "I'm on")
    }

    @Test func cutsAtAWordAndAddsAnEllipsis() {
        let long = "Rocket League at nine, bring snacks and the good controller"
        let cut = CountdownCardLabel.truncate(long, max: 32)
        #expect(cut == "Rocket League at nine, bring…")
        #expect(cut.count <= 32)
    }

    @Test func oneLongWordIsCutMidWord() {
        let long = String(repeating: "x", count: 50)
        let cut = CountdownCardLabel.truncate(long, max: 32)
        #expect(cut.count == 32)
        #expect(cut.hasSuffix("…"))
    }

    /// Characters, not UTF-16 units.
    @Test func neverSplitsAnEmoji() {
        let flags = String(repeating: "🇲🇽", count: 40)
        let cut = CountdownCardLabel.truncate(flags, max: 32)
        #expect(cut.count == 32)
        #expect(cut.dropLast().allSatisfy { $0 == "🇲🇽" })
        let family = "We're on 👨‍👩‍👧‍👦👨‍👩‍👧‍👦👨‍👩‍👧‍👦 " + String(repeating: "go ", count: 20)
        #expect(CountdownCardLabel.truncate(family, max: 32).unicodeScalars.count > 0)
        #expect(CountdownCardLabel.truncate(family, max: 32).count <= 32)
    }

    /// The model stops at its token cap without saying so. An answer longer than the card, empty,
    /// on two lines or the same as the long text is not used.
    @Test func modelAnswersAreChecked() {
        let label = "Rocket League at nine, bring snacks and the good controller"
        #expect(CountdownCardLabel.validated("Rocket League at 9, snacks", for: label, max: 32) == "Rocket League at 9, snacks")
        #expect(CountdownCardLabel.validated("“Rocket League at 9”", for: label, max: 32) == "Rocket League at 9")
        #expect(CountdownCardLabel.validated(String(repeating: "a", count: 33), for: label, max: 32) == nil)
        #expect(CountdownCardLabel.validated("   ", for: label, max: 32) == nil)
        #expect(CountdownCardLabel.validated("Rocket\nLeague", for: label, max: 32) == nil)
        #expect(CountdownCardLabel.validated(nil, for: label, max: 32) == nil)
    }

    /// Redacted (Show Previews not Always, or a hidden message) means no words at all.
    @Test func recordCarriesShortLabelOnlyWithTheWords() {
        var fold = CountdownEffectsCoreTests.fold(label: "Rocket League at nine, bring snacks and the good controller")
        fold.shortLabel = "Rocket League at 9, snacks"
        let shown = CountdownEffects.computeRecord(fold, CountdownEffectsCoreTests.context(), rev: 1)
        #expect(shown.shortLabel == "Rocket League at 9, snacks")
        let redacted = CountdownEffects.computeRecord(fold, CountdownEffectsCoreTests.context(showPreviewsAlways: false), rev: 1)
        #expect(redacted.shortLabel == nil)
        #expect(redacted.label == nil)
        var hidden = fold
        hidden.isHidden = true
        #expect(CountdownEffects.computeRecord(hidden, CountdownEffectsCoreTests.context(), rev: 1).shortLabel == nil)
    }

    @Test func newShortLabelChangesTheRecord() {
        var fold = CountdownEffectsCoreTests.fold(label: "Rocket League at nine, bring snacks and the good controller")
        fold.shortLabel = CountdownCardLabel.truncate(fold.label)
        let ctx = CountdownEffectsCoreTests.context()
        let cut = CountdownEffects.computeRecord(fold, ctx, rev: 1)
        fold.shortLabel = "Rocket League at 9, snacks"
        let made = CountdownEffects.computeRecord(fold, ctx, rev: 1)
        #expect(!cut.matchesIgnoringRev(made))
    }

    /// Files written before the field existed have none.
    @Test func activityRecordDecodesOldFilesAndKeepsShortLabel() throws {
        let old = #"{"key":"k","conversationID":"c","messageID":"m","label":"I'm on","start":1,"canAnswer":false}"#
        let decoded = try JSONDecoder().decode(CountdownActivityRecord.self, from: Data(old.utf8))
        #expect(decoded.shortLabel == nil)
        #expect(decoded.cardLabel == "I'm on")
        var record = decoded
        record.shortLabel = "On"
        let again = try JSONDecoder().decode(CountdownActivityRecord.self, from: JSONEncoder().encode(record))
        #expect(again.cardLabel == "On")
    }
}
