import BrowserCore
import Foundation

/// What the visit judges of the loaded history, kept per message, so a change of the history costs
/// what it changed and not what is loaded (hidden-visit-index; design in the lane's proof folder).
/// Pure, no UIKit. The conversation keeps one and hands it each history the model gives; its
/// answers equal the visit's own passes over the whole history (`HiddenIndexTests` checks every
/// step of random sequences against them).
///
/// A history that slid (rows dropped at either end, new ones at the bottom: a message coming in) or
/// changed rows in place (an edit, a reaction, a mark from another device) is judged row by row:
/// the rows that changed, and the replies quoting a row that came, went or changed. Anything else
/// (an older page, a deletion inside, a show, a Hide, Hide Media turned on or off, the visit ending)
/// is judged whole, as before: a person's action or a page, not every message.
///
/// The history shown is the model's own, with how each row that shows otherwise shows (its cover,
/// a quote that reads "Hidden message", this visit's own Hide or Unhide: `HiddenPatch`): a row is
/// judged again only when what hiding reads of it changed, never for a reaction, a delivery or an
/// edit, and the history is never copied here (the conversation applies the patches where it makes
/// its rows).
nonisolated struct HiddenIndex {
    /// What `update` hands back.
    struct Outcome: Equatable {
        /// How the rows that show otherwise show, by message: the model's history with these is
        /// the history as the conversation shows it (`HiddenVisit.apply`; `shown(_:)`).
        var patches: [UUID: HiddenPatch]
        /// Nothing of hiding applies (most chats): `shown` is the model's history as it is, and
        /// the visit was not asked anything.
        var untouched: Bool
        var header: HiddenVisit.HeaderAction
        /// Covered now, and not in `lastCovered`: they cover now.
        var newlyCovered: Set<UUID>
        /// In `lastCovered`, and not covered (or not loaded) now. The screen's covered messages
        /// become `lastCovered` minus these plus `newlyCovered`: the loaded covers, kept by change
        /// and never copied whole.
        var uncovered: Set<UUID>
        /// Messages a shown row quotes as "Hidden message" now, and not in `lastCoveredQuotes`:
        /// their quotes cover now (`revoke`'s `quoting`).
        var newlyCoveredQuotes: Set<UUID> = []
        /// In `lastCoveredQuotes`, and no shown row quotes them as "Hidden message" now. Kept by
        /// change the same way as the covers.
        var uncoveredQuotes: Set<UUID> = []

        /// The history as the conversation shows it, for the model's history `raw` this outcome
        /// was for.
        func shown(_ raw: [ChatMessage]) -> [ChatMessage] { HiddenPatch.apply(patches, to: raw) }
    }

    /// The parts of the visit a row's judgement reads: any change of them between two histories
    /// judges the next one whole.
    private struct Key: Equatable {
        var shown: Set<UUID>
        /// Own sends of this visit: never covered, so a quote of one never covers either.
        var sentHere: Set<UUID>
        var marks: [UUID: Bool]
        var markedElsewhere: Set<UUID>
        var mediaElsewhere: Set<UUID>
        var generation: Int
        var hidesMedia: Bool

        init(_ visit: HiddenVisit, hidesMedia: Bool) {
            shown = visit.shown
            sentHere = visit.sentHere
            marks = visit.marks
            markedElsewhere = visit.markedElsewhere
            mediaElsewhere = visit.mediaElsewhere
            generation = visit.generation
            self.hidesMedia = hidesMedia
        }

        /// The own sends added since `old`, when that is all that changed (a send in a visit):
        /// only those rows are judged again. Nil for any other change.
        func sendsAdded(since old: Key) -> Set<UUID>? {
            guard sentHere.count > old.sentHere.count, old.sentHere.isSubset(of: sentHere) else { return nil }
            var same = self
            same.sentHere = old.sentHere
            return same == old ? sentHere.subtracting(old.sentHere) : nil
        }
    }

    /// How the history moved from the last one to the new one.
    private struct Step {
        /// Rows dropped at the top.
        var dropped = 0
        /// Rows both histories hold, in the same order.
        var overlap = 0
        /// Rows that went (at the top or the bottom), by id.
        var removed: [UUID] = []
        /// Indexes in the new history of rows new or changed in place.
        var changed: [Int] = []
    }

    private var key: Key?
    /// The history last handed in, and each message's place in it as `base + index`: dropping rows
    /// at the top moves `base`, not every entry.
    private var kept: [ChatMessage] = []
    private var place: [UUID: Int] = [:]
    private var base = 0
    /// The model's revision of `kept` (`MessagesUIModel.messageChanges`), when it keeps one: the
    /// next update asks what changed since it.
    private(set) var revision: Int?
    #if DEBUG
    /// Tests: every step told its changed rows is checked against the full comparison.
    var checksToldChanges = false
    /// How many steps took their changed rows from the model, and how many compared every row.
    private(set) var stepsToldForTest = 0
    private(set) var stepsComparedForTest = 0
    #endif
    /// How the rows that show otherwise than the model has them show (`HiddenVisit.patch`).
    private var patches: [UUID: HiddenPatch] = [:]
    /// Loaded messages that are hidden; hidden and shown in this visit; covered (the visit's
    /// judgement).
    private var hidden: Set<UUID> = []
    private var shownHidden: Set<UUID> = []
    private var covered: Set<UUID> = []
    /// Loaded messages that say something of hiding by themselves: marked, or quoting with the
    /// quote marked (`HiddenVisit.touches`).
    private var touching: Set<UUID> = []
    /// Who quotes whom among the loaded messages (the target may not be loaded).
    private var quoting: [UUID: Set<UUID>] = [:]
    private var quoteTarget: [UUID: UUID] = [:]
    /// Of the shown rows, those whose quote reads only "Hidden message", by the quoted message;
    /// and how many shown rows quote each message so: the conversation's `lastCoveredQuotes`.
    private var coveredQuote: [UUID: UUID] = [:]
    private var coveredQuoteCount: [UUID: Int] = [:]
    /// Quoted messages whose count moved in this update (row by row only).
    private var quotesTouched: Set<UUID> = []

    /// - Parameters:
    ///   - raw: the model's history, oldest first.
    ///   - visit: the conversation's visit; it catches up as the conversation always made it
    ///     (settles marks, covers again what was hidden since, ends, closes).
    ///   - asking: an ask is under way: the chat does not close under it.
    ///   - storeHidden: the store's hidden messages of the chat (`ChatSummary.hiddenMessageIDs`).
    ///   - lastCovered: the screen's covered messages as they stand now.
    ///   - lastCoveredQuotes: the messages the screen's rows quote as "Hidden message" now.
    ///   - whole: judge the history whole whatever changed (the conversation changed its covered
    ///     sets itself since the last update, so the index's own changes no longer add up to them).
    ///   - changes: what the model says changed since `revision` (`messageChanges(in:since:)`
    ///     asked with this index's `revision`): its rows alone are compared; nil, or not known,
    ///     every row is.
    mutating func update(
        _ raw: [ChatMessage], visit: inout HiddenVisit, hidesMedia: Bool, asking: Bool, storeHidden: Set<UUID>,
        lastCovered: Set<UUID>, lastCoveredQuotes: Set<UUID> = [], whole forced: Bool = false, changes: MessageChanges? = nil
    ) -> Outcome {
        quotesTouched = []
        // Told only when this index saw a revision the model still names.
        let told = revision != nil ? changes?.changed : nil
        defer { revision = changes?.revision }
        let now = Key(visit, hidesMedia: hidesMedia)
        // An own send in a visit changes only how that message is judged: its row and its quoters.
        let sends: Set<UUID>? = if forced { nil } else if key == now { [] } else { key.flatMap { now.sendsAdded(since: $0) } }
        let step = sends != nil ? self.step(to: raw, told: told) : nil
        if let step { move(step, to: raw) } else { start(raw) }
        var changedIDs = step.map { $0.changed.map { raw[$0].id } }
        if let sends, !sends.isEmpty, var ids = changedIDs {
            var seen = Set(ids)
            for id in sends where place[id] != nil && seen.insert(id).inserted { ids.append(id) }
            changedIDs = ids
        }
        // What the rows say by themselves, whatever the visit.
        if let step {
            for at in step.changed { noteContent(raw[at], id: raw[at].id) }
        } else {
            for message in raw { noteContent(message, id: message.id) }
        }
        // Nothing hidden here, nothing shown or covered before (most chats): as it is.
        if lastCovered.isEmpty, lastCoveredQuotes.isEmpty, !visit.mayShow, !visit.showsAny,
           !(hidesMedia || !visit.marks.isEmpty || !visit.markedElsewhere.isEmpty || !touching.isEmpty) {
            if let changedIDs {
                for id in changedIDs { judgeHiding(raw[place[id]! - base], visit: visit, hidesMedia: hidesMedia) }
            } else {
                for message in raw { judgeHiding(message, visit: visit, hidesMedia: hidesMedia) }
            }
            // Nothing is hidden or quoted hidden: every row shows as the model has it.
            if !patches.isEmpty { patches = [:] }
            if !coveredQuote.isEmpty { coveredQuote = [:] }
            if !coveredQuoteCount.isEmpty { coveredQuoteCount = [:] }
            key = Key(visit, hidesMedia: hidesMedia)
            return Outcome(patches: [:], untouched: true, header: header(visit), newlyCovered: [], uncovered: [])
        }
        // The visit catches up: with the rows that changed, or with every row.
        let changed = changedIDs.map { ids in ids.map { raw[place[$0]! - base] } } ?? raw
        let generation = visit.generation
        visit.settle(changed)
        let again = visit.coverRehidden(changed, hidesMedia: hidesMedia)
        for message in changed { judgeHiding(message, visit: visit, hidesMedia: hidesMedia) }
        let place = self.place
        // Looked at only when nothing hidden is loaded: the store's marks are not walked per change.
        if hidden.isEmpty {
            let elsewhere = hidesMedia || storeHidden.contains { place[$0] == nil }
            visit.endIfNothingHidden(anyHidden: false, hiddenElsewhere: elsewhere)
        }
        let whole = step == nil || visit.generation != generation
        var judged: [UUID] = []
        if whole {
            for message in raw { judgeHiding(message, visit: visit, hidesMedia: hidesMedia) }
            judgeAll(raw, visit: visit, hidesMedia: hidesMedia)
        } else if let step, let changedIDs {
            judged = judge(raw, changedIDs, removed: step.removed, again: again, visit: visit, hidesMedia: hidesMedia)
        }
        if !asking { visit.closeIfNothingShows(showsHiddenHere: !shownHidden.isEmpty) { place[$0] != nil } }
        key = Key(visit, hidesMedia: hidesMedia)
        let newly: Set<UUID>, uncovered: Set<UUID>, newlyQuotes: Set<UUID>, uncoveredQuotes: Set<UUID>
        if whole {
            newly = covered.subtracting(lastCovered)
            uncovered = lastCovered.subtracting(covered)
            let quoted = Set(coveredQuoteCount.keys)
            newlyQuotes = quoted.subtracting(lastCoveredQuotes)
            uncoveredQuotes = lastCoveredQuotes.subtracting(quoted)
        } else {
            let covered = self.covered, counts = coveredQuoteCount
            newly = Set(judged.filter { covered.contains($0) && !lastCovered.contains($0) })
            uncovered = Set((judged + (step?.removed ?? [])).filter { lastCovered.contains($0) && !covered.contains($0) })
            newlyQuotes = quotesTouched.filter { counts[$0] != nil && !lastCoveredQuotes.contains($0) }
            uncoveredQuotes = quotesTouched.filter { counts[$0] == nil && lastCoveredQuotes.contains($0) }
        }
        return Outcome(
            patches: patches, untouched: false, header: header(visit), newlyCovered: newly, uncovered: uncovered,
            newlyCoveredQuotes: newlyQuotes, uncoveredQuotes: uncoveredQuotes
        )
    }

    private func header(_ visit: HiddenVisit) -> HiddenVisit.HeaderAction {
        let place = self.place
        return visit.headerAction(anyHidden: !hidden.isEmpty, showsHiddenHere: !shownHidden.isEmpty) { place[$0] != nil }
    }

    // MARK: How the history moved

    /// The history moved from `kept` to `raw` by dropping rows at either end, adding rows at
    /// the bottom and changing rows in place; nil for anything else.
    private mutating func step(to raw: [ChatMessage], told: Set<UUID>? = nil) -> Step? {
        let old = kept
        guard !old.isEmpty, let first = raw.first, let at = place[first.id] else { return nil }
        let start = at - base
        guard start >= 0, start < old.count else { return nil }
        let overlap = min(old.count - start, raw.count)
        guard old[start + overlap - 1].id == raw[overlap - 1].id else { return nil }
        var step = Step(dropped: start, overlap: overlap)
        step.removed = old[..<start].map(\.id) + old[(start + overlap)...].map(\.id)
        let changed: [Int]
        if let told, let fromTold = Self.toldRows(told, place: place, base: base, start: start, raw, overlap: overlap) {
            changed = fromTold
            #if DEBUG
            stepsToldForTest += 1
            if checksToldChanges {
                // The full comparison must agree that the rows stand where they stood, and find
                // nothing the model did not name.
                let compared = Self.changedRows(old, from: start, raw, overlap: overlap)
                assert(compared != nil, "the told rows passed where the full comparison finds the rows moved")
                if let compared {
                    assert(Set(compared).isSubset(of: Set(fromTold)), "the model's changed rows miss \(Set(compared).subtracting(fromTold))")
                }
            }
            #endif
        } else {
            guard let compared = Self.changedRows(old, from: start, raw, overlap: overlap) else { return nil }
            changed = compared
            #if DEBUG
            stepsComparedForTest += 1
            #endif
        }
        step.changed = changed
        let removed = Set(step.removed)
        var added = Set<UUID>()
        for index in overlap..<raw.count {
            let id = raw[index].id
            // A row still here, or twice: the history was reordered; judged whole.
            guard place[id] == nil || removed.contains(id), added.insert(id).inserted else { return nil }
            step.changed.append(index)
        }
        return step
    }

    /// The rows of `raw[..<overlap]` the model says may have changed (`told`), each checked to
    /// stand where it stood (the same id at its place, shifted by `start`). Nil, so every row is
    /// compared instead, when one does not, when a known message is told outside the overlap (it
    /// moved), or when a new one is not among the rows added at the bottom (a message replaced
    /// another in place). Every row not told is the model's same message in the same place
    /// (`convertNoting` reuses by place), so this costs what changed, not what is loaded.
    private static func toldRows(
        _ told: Set<UUID>, place: [UUID: Int], base: Int, start: Int, _ raw: [ChatMessage], overlap: Int
    ) -> [Int]? {
        var rows: [Int] = []
        rows.reserveCapacity(told.count)
        var added: Set<UUID>?
        for id in told {
            if let at = place[id] {
                let index = at - base - start
                guard index >= 0, index < overlap, raw[index].id == id else { return nil }
                rows.append(index)
            } else {
                if added == nil { added = Set(raw[overlap...].map(\.id)) }
                guard added?.contains(id) == true else { return nil }
            }
        }
        return rows.sorted()
    }

    /// The rows of `raw[..<overlap]` that changed from `old[start...]`, the same messages in the
    /// same order (nil when they are not), in what hiding reads of them alone: its mark, kind and
    /// media, and its quote's target, mark and words (`HiddenVisit.isHidden`, `HiddenVisit.patch`,
    /// `HiddenMessages.isCoveredQuote`). Any other change (a reaction, a delivery, an edit's words)
    /// leaves how the row shows as it was, and its patch applies to the new message the same way.
    /// Read in place, never copied: a message is a large value, and copying thousands of them per
    /// change would cost what the history holds.
    private static func changedRows(_ old: [ChatMessage], from start: Int, _ raw: [ChatMessage], overlap: Int) -> [Int]? {
        old.withUnsafeBufferPointer { old in
            raw.withUnsafeBufferPointer { raw in
                guard let was = old.baseAddress.map({ $0 + start }), let now = raw.baseAddress else { return overlap == 0 ? [] : nil }
                var changed: [Int] = []
                for index in 0..<overlap {
                    let a = was + index, b = now + index
                    guard a.pointee.id == b.pointee.id else { return nil }
                    if a.pointee.isHidden != b.pointee.isHidden || a.pointee.kind != b.pointee.kind
                        || a.pointee.media.isEmpty != b.pointee.media.isEmpty
                        || (a.pointee.file == nil) != (b.pointee.file == nil) || (a.pointee.card == nil) != (b.pointee.card == nil)
                        || a.pointee.quote?.messageID != b.pointee.quote?.messageID || a.pointee.quote?.isHidden != b.pointee.quote?.isHidden
                        || a.pointee.quote?.text != b.pointee.quote?.text {
                        changed.append(index)
                    }
                }
                return changed
            }
        }
    }

    /// The kept parts follow `step`: the rows that went leave every set, new ones get a place.
    private mutating func move(_ step: Step, to raw: [ChatMessage]) {
        for id in step.removed { forget(id) }
        base += step.dropped
        for index in step.overlap..<raw.count { place[raw[index].id] = base + index }
        keep(raw)
    }

    /// The last history goes off the main thread: whoever let it go last, freeing thousands of
    /// rows must not land in this update.
    private mutating func keep(_ raw: [ChatMessage]) {
        let old = kept
        kept = raw
        if old.count > 1 { releaseOffMain(old) }
    }

    /// Starts over from `raw`.
    private mutating func start(_ raw: [ChatMessage]) {
        keep(raw)
        base = 0
        place = Dictionary(raw.enumerated().map { ($1.id, $0) }, uniquingKeysWith: { _, last in last })
        patches = [:]
        hidden = []
        shownHidden = []
        covered = []
        touching = []
        quoting = [:]
        quoteTarget = [:]
        coveredQuote = [:]
        coveredQuoteCount = [:]
    }

    private mutating func forget(_ id: UUID) {
        place[id] = nil
        patches[id] = nil
        hidden.remove(id)
        shownHidden.remove(id)
        covered.remove(id)
        touching.remove(id)
        unquote(id)
        noteShownQuote(of: id, nil)
    }

    private mutating func unquote(_ id: UUID) {
        guard let target = quoteTarget.removeValue(forKey: id) else { return }
        quoting[target]?.remove(id)
        if quoting[target]?.isEmpty == true { quoting[target] = nil }
    }

    /// The shown row `id` quotes `target` as "Hidden message" now, or nothing so (nil).
    private mutating func noteShownQuote(of id: UUID, _ target: UUID?) {
        let was = coveredQuote[id]
        guard was != target else { return }
        if let was {
            quotesTouched.insert(was)
            let left = (coveredQuoteCount[was] ?? 1) - 1
            coveredQuoteCount[was] = left > 0 ? left : nil
        }
        coveredQuote[id] = target
        if let target {
            quotesTouched.insert(target)
            coveredQuoteCount[target, default: 0] += 1
        }
    }

    /// The message `message`'s row quotes as "Hidden message" when it shows with `patch`.
    private static func coveredQuoteTarget(_ message: ChatMessage, _ patch: HiddenPatch?) -> UUID? {
        guard patch?.covered != true, let quote = message.quote else { return nil }
        return patch?.coversQuote == true || HiddenMessages.isCoveredQuote(quote) ? quote.messageID : nil
    }

    // MARK: Judging

    /// What `message` says by itself: whom it quotes, and whether it is marked or quotes a marked one.
    private mutating func noteContent(_ message: ChatMessage, id: UUID) {
        unquote(id)
        if let target = message.quote?.messageID {
            quoteTarget[id] = target
            quoting[target, default: []].insert(id)
        }
        if message.isHidden || message.quote?.isHidden == true { touching.insert(id) } else { touching.remove(id) }
    }

    /// Whether the visit has `message` hidden, and shown or covered. Covered is the visit's own
    /// answer (`HiddenVisit.isCovered`, the one cover rule the chat and its gallery share), never
    /// worked out here.
    private mutating func judgeHiding(_ message: ChatMessage, visit: HiddenVisit, hidesMedia: Bool) {
        let id = message.id
        guard visit.isHidden(message, hidesMedia: hidesMedia) else {
            hidden.remove(id)
            shownHidden.remove(id)
            covered.remove(id)
            return
        }
        hidden.insert(id)
        if visit.isCovered(message, hidesMedia: hidesMedia) { covered.insert(id) } else { covered.remove(id) }
        // Shown hidden is what this visit showed (`HiddenVisit.showsHidden`): an own send of the
        // visit is not covered, and not shown hidden either.
        if visit.shown.contains(id) { shownHidden.insert(id) } else { shownHidden.remove(id) }
    }

    /// Row `id`, at `at` in `raw`, as `HiddenVisit.apply` shows it.
    private mutating func render(_ raw: [ChatMessage], at: Int, id: UUID, visit: HiddenVisit, hidesMedia: Bool) {
        let covered = self.covered, place = self.place
        let patch = visit.patch(raw[at], hidesMedia: hidesMedia, covered: covered.contains(id), coveredHere: { covered.contains($0) }, loaded: { place[$0] != nil })
        patches[id] = patch
        noteShownQuote(of: id, Self.coveredQuoteTarget(raw[at], patch))
    }

    /// Every row as `HiddenVisit.apply` shows it.
    private mutating func judgeAll(_ raw: [ChatMessage], visit: HiddenVisit, hidesMedia: Bool) {
        patches = [:]
        coveredQuote = [:]
        coveredQuoteCount = [:]
        // Nothing of hiding applies: every row shows as it is.
        guard visit.touches(raw, hidesMedia: hidesMedia) else { return }
        for (at, message) in raw.enumerated() { render(raw, at: at, id: message.id, visit: visit, hidesMedia: hidesMedia) }
    }

    /// The rows that changed, and the replies quoting a row that came, went, changed or covered
    /// again, shown as `HiddenVisit.apply` shows them. Returns their ids.
    private mutating func judge(_ raw: [ChatMessage], _ changed: [UUID], removed: [UUID], again: Set<UUID>, visit: HiddenVisit, hidesMedia: Bool) -> [UUID] {
        var ids = changed
        var seen = Set(changed)
        for target in changed + removed + Array(again) {
            for quoter in quoting[target] ?? [] where place[quoter] != nil && seen.insert(quoter).inserted { ids.append(quoter) }
        }
        for id in ids { render(raw, at: place[id]! - base, id: id, visit: visit, hidesMedia: hidesMedia) }
        return ids
    }
}
