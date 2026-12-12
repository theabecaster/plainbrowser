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
nonisolated struct HiddenIndex {
    /// What `update` hands back.
    struct Outcome: Equatable {
        /// The history as the conversation shows it (`HiddenVisit.apply`): a window on the index's
        /// rows, read before the next update.
        var shown: HiddenShown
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
    }

    /// The parts of the visit a row's judgement reads: any change of them between two histories
    /// judges the next one whole.
    private struct Key: Equatable {
        var shown: Set<UUID>
        var marks: [UUID: Bool]
        var markedElsewhere: Set<UUID>
        var mediaElsewhere: Set<UUID>
        var generation: Int
        var hidesMedia: Bool

        init(_ visit: HiddenVisit, hidesMedia: Bool) {
            shown = visit.shown
            marks = visit.marks
            markedElsewhere = visit.markedElsewhere
            mediaElsewhere = visit.mediaElsewhere
            generation = visit.generation
            self.hidesMedia = hidesMedia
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
    /// (The model's rows are kept in a store like `rows`, never the caller's array: freeing a
    /// history of thousands of rows would land in the next update.)
    private var kept = HiddenShown.Rows()
    private var place: [UUID: Int] = [:]
    private var base = 0
    /// What the conversation shows for `raw`, row for row: `rows.items[rows.lo...]`.
    private var rows = HiddenShown.Rows()
    /// Loaded messages that are hidden; hidden and shown; covered (the visit's judgement).
    private var hidden: Set<UUID> = []
    private var shownHidden: Set<UUID> = []
    private var covered: Set<UUID> = []
    /// Loaded messages that say something of hiding by themselves: marked, or quoting with the
    /// quote marked (`HiddenVisit.touches`).
    private var touching: Set<UUID> = []
    /// Who quotes whom among the loaded messages (the target may not be loaded).
    private var quoting: [UUID: Set<UUID>] = [:]
    private var quoteTarget: [UUID: UUID] = [:]

    /// - Parameters:
    ///   - raw: the model's history, oldest first.
    ///   - visit: the conversation's visit; it catches up as the conversation always made it
    ///     (settles marks, covers again what was hidden since, ends, closes).
    ///   - asking: an ask is under way: the chat does not close under it.
    ///   - storeHidden: the store's hidden messages of the chat (`ChatSummary.hiddenMessageIDs`).
    ///   - lastCovered: the screen's covered messages as they stand now.
    ///   - unchangedOverlap: the caller knows the rows both histories hold are the same values (the
    ///     model's arrival path); otherwise each is compared.
    mutating func update(
        _ raw: [ChatMessage], visit: inout HiddenVisit, hidesMedia: Bool, asking: Bool, storeHidden: Set<UUID>,
        lastCovered: Set<UUID>, unchangedOverlap: Bool = false
    ) -> Outcome {
        let step = key == Key(visit, hidesMedia: hidesMedia) ? self.step(to: raw, unchangedOverlap: unchangedOverlap) : nil
        if let step { move(step, to: raw) } else { start(raw) }
        let changedIDs = step.map { $0.changed.map { raw[$0].id } }
        // What the rows say by themselves, whatever the visit.
        if let changedIDs {
            for (id, at) in zip(changedIDs, step!.changed) { noteContent(raw[at], id: id) }
        } else {
            for message in raw { noteContent(message, id: message.id) }
        }
        // Nothing hidden here, nothing shown or covered before (most chats): as it is.
        if lastCovered.isEmpty, !visit.mayShow, !visit.showsAny,
           !(hidesMedia || !visit.marks.isEmpty || !visit.markedElsewhere.isEmpty || !touching.isEmpty) {
            if let changedIDs {
                for id in changedIDs { judgeHiding(raw[place[id]! - base], visit: visit, hidesMedia: hidesMedia) }
            } else {
                for message in raw { judgeHiding(message, visit: visit, hidesMedia: hidesMedia) }
            }
            // Shown as it is: the rows that changed in place take the model's values.
            if let step { for at in step.changed where at < step.overlap { rows.items[rows.lo + at] = raw[at] } }
            key = Key(visit, hidesMedia: hidesMedia)
            return Outcome(shown: HiddenShown(rows: rows, count: raw.count), untouched: true, header: header(visit), newlyCovered: [], uncovered: [])
        }
        // The visit catches up: with the rows that changed, or with every row.
        let changed = changedIDs.map { ids in ids.map { raw[place[$0]! - base] } } ?? raw
        let generation = visit.generation
        visit.settle(changed)
        let again = visit.coverRehidden(changed, hidesMedia: hidesMedia)
        for message in changed { judgeHiding(message, visit: visit, hidesMedia: hidesMedia) }
        let place = self.place
        let elsewhere = hidesMedia || storeHidden.contains { place[$0] == nil }
        visit.endIfNothingHidden(anyHidden: !hidden.isEmpty, hiddenElsewhere: elsewhere)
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
        let newly: Set<UUID>, uncovered: Set<UUID>
        if whole {
            newly = covered.subtracting(lastCovered)
            uncovered = lastCovered.subtracting(covered)
        } else {
            let covered = self.covered
            newly = Set(judged.filter { covered.contains($0) && !lastCovered.contains($0) })
            uncovered = Set((judged + (step?.removed ?? [])).filter { lastCovered.contains($0) && !covered.contains($0) })
        }
        return Outcome(shown: HiddenShown(rows: rows, count: raw.count), untouched: false, header: header(visit), newlyCovered: newly, uncovered: uncovered)
    }

    private func header(_ visit: HiddenVisit) -> HiddenVisit.HeaderAction {
        let place = self.place
        return visit.headerAction(anyHidden: !hidden.isEmpty, showsHiddenHere: !shownHidden.isEmpty) { place[$0] != nil }
    }

    // MARK: How the history moved

    /// The history moved from `kept` to `raw` by dropping rows at either end, adding rows at
    /// the bottom and changing rows in place; nil for anything else.
    private func step(to raw: [ChatMessage], unchangedOverlap: Bool) -> Step? {
        let old = kept.items[kept.lo...]
        guard !old.isEmpty, let first = raw.first, let at = place[first.id] else { return nil }
        let start = at - base, from = old.startIndex
        let overlap = min(old.count - start, raw.count)
        guard old[from + start + overlap - 1].id == raw[overlap - 1].id else { return nil }
        var step = Step(dropped: start, overlap: overlap)
        step.removed = old[from..<(from + start)].map(\.id) + old[(from + start + overlap)...].map(\.id)
        if !unchangedOverlap {
            for index in 0..<overlap {
                let was = old[from + start + index], now = raw[index]
                guard was.id == now.id else { return nil }
                if was != now { step.changed.append(index) }
            }
        }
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

    /// The kept parts follow `step`: the rows that went leave every set, new ones get a place.
    private mutating func move(_ step: Step, to raw: [ChatMessage]) {
        for id in step.removed { forget(id) }
        base += step.dropped
        rows.slide(dropping: step.dropped, keeping: step.overlap)
        kept.slide(dropping: step.dropped, keeping: step.overlap)
        for at in step.changed where at < step.overlap { kept.items[kept.lo + at] = raw[at] }
        for index in step.overlap..<raw.count {
            place[raw[index].id] = base + index
            rows.items.append(raw[index])
            kept.items.append(raw[index])
        }
    }

    /// Starts over from `raw`.
    private mutating func start(_ raw: [ChatMessage]) {
        kept = HiddenShown.Rows(raw)
        base = 0
        place = Dictionary(raw.enumerated().map { ($1.id, $0) }, uniquingKeysWith: { _, last in last })
        rows = HiddenShown.Rows(raw)
        hidden = []
        shownHidden = []
        covered = []
        touching = []
        quoting = [:]
        quoteTarget = [:]
    }

    private mutating func forget(_ id: UUID) {
        place[id] = nil
        hidden.remove(id)
        shownHidden.remove(id)
        covered.remove(id)
        touching.remove(id)
        unquote(id)
    }

    private mutating func unquote(_ id: UUID) {
        guard let target = quoteTarget.removeValue(forKey: id) else { return }
        quoting[target]?.remove(id)
        if quoting[target]?.isEmpty == true { quoting[target] = nil }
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
        if visit.isCovered(message, hidesMedia: hidesMedia) {
            covered.insert(id)
            shownHidden.remove(id)
        } else {
            shownHidden.insert(id)
            covered.remove(id)
        }
    }

    /// Every row as `HiddenVisit.apply` shows it.
    private mutating func judgeAll(_ raw: [ChatMessage], visit: HiddenVisit, hidesMedia: Bool) {
        guard visit.touches(raw, hidesMedia: hidesMedia) else {
            rows = HiddenShown.Rows(raw)
            return
        }
        let covered = self.covered, place = self.place
        rows = HiddenShown.Rows(raw.map {
            visit.shows($0, hidesMedia: hidesMedia, covered: covered.contains($0.id), coveredHere: { covered.contains($0) }, loaded: { place[$0] != nil })
        })
    }

    /// The rows that changed, and the replies quoting a row that came, went, changed or covered
    /// again, shown as `HiddenVisit.apply` shows them. Returns their ids.
    private mutating func judge(_ raw: [ChatMessage], _ changed: [UUID], removed: [UUID], again: Set<UUID>, visit: HiddenVisit, hidesMedia: Bool) -> [UUID] {
        var ids = changed
        var seen = Set(changed)
        for target in changed + removed + Array(again) {
            for quoter in quoting[target] ?? [] where place[quoter] != nil && seen.insert(quoter).inserted { ids.append(quoter) }
        }
        let covered = self.covered, place = self.place
        for id in ids {
            let at = place[id]! - base
            rows.items[rows.lo + at] = visit.shows(raw[at], hidesMedia: hidesMedia, covered: covered.contains(id), coveredHere: { covered.contains($0) }, loaded: { place[$0] != nil })
        }
        return ids
    }
}

/// The history as the conversation shows it, as `HiddenIndex` hands it: a window on rows the index
/// keeps, so a message coming in touches only what it changes (no copy of the history, no slide
/// of it). Read it before the index's next update: the rows are the index's own, and the next one
/// moves them.
nonisolated struct HiddenShown: RandomAccessCollection, Equatable {
    /// The rows: `items[lo...]` is the history. Rows that leave at the top move `lo`; they go for
    /// good only once they are most of the array, so each costs once, however long the chat.
    nonisolated final class Rows {
        var items: [ChatMessage]
        var lo = 0

        init(_ items: [ChatMessage] = []) {
            self.items = items
        }

        /// `dropping` rows leave at the top, and of the rest the first `keeping` stay.
        func slide(dropping: Int, keeping: Int) {
            lo += dropping
            items.removeLast(items.count - lo - keeping)
            if lo >= 1024, lo * 2 >= items.count {
                items.removeFirst(lo)
                lo = 0
            }
        }
    }

    private let rows: Rows
    private let lo: Int
    let count: Int

    init(rows: Rows, count: Int) {
        self.rows = rows
        lo = rows.lo
        self.count = count
    }

    var startIndex: Int { 0 }
    var endIndex: Int { count }
    subscript(position: Int) -> ChatMessage { rows.items[lo + position] }

    static func == (a: HiddenShown, b: HiddenShown) -> Bool {
        a.count == b.count && a.elementsEqual(b)
    }
}
