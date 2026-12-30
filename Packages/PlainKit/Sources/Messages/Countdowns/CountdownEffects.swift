import MessagesCore
import PlainShared

// Pure countdown effects decision core: no I/O, no clock read, no system framework, no global
// state. It is a line-for-line port of the executable model in Tests/CountdownModelTests/Model; the
// rule names ("13.4#7") are the model's.

/// Decides reminders, delivered rows, Live Activities, and App Group records.
public enum CountdownEffects {
    // MARK: Reminder Identifiers (§13.3; lead ruling 2026-12-13 #6)

    /// Also the prefix of the legacy form, `countdown.<key>`.
    public static let reminderIDPrefix = "countdown."

    /// Scoped by account, so two accounts on one phone never collide.
    public static func reminderID(accountTag: String, key: String) -> String {
        "\(reminderIDPrefix)\(accountTag).\(key)"
    }

    /// Also parses the legacy `countdown.<key>`, so launch and sign-out can clean it up. `nil` for
    /// anything else.
    public static func parseReminderID(_ id: String) -> ParsedCountdownReminderID? {
        guard id.hasPrefix(reminderIDPrefix) else { return nil }
        let rest = id.dropFirst(reminderIDPrefix.count)
        guard !rest.isEmpty else { return nil }
        let parts = rest.split(separator: ".", omittingEmptySubsequences: false)
        switch parts.count {
        case 1:
            let key = String(parts[0])
            guard !key.isEmpty else { return nil }
            return ParsedCountdownReminderID(accountTag: nil, key: key)
        case 2:
            let accountTag = String(parts[0])
            let key = String(parts[1])
            guard !accountTag.isEmpty, !key.isEmpty else { return nil }
            return ParsedCountdownReminderID(accountTag: accountTag, key: key)
        default:
            return nil
        }
    }

    // MARK: Clock & Rendering Helpers (`Derived.swift`, `Reducer.swift`, `Effects.swift`)

    /// `nil` before the first server sample this boot.
    static func serverMinusWallMs(_ ctx: CountdownPhoneContext) -> Int64? {
        guard let n = ctx.serverNowMs else { return nil }
        return Int64(clamping: n) &- Int64(clamping: ctx.wallNowMs)
    }

    /// The end on this phone's wall clock, or `nil` without a clock sample.
    static func staleWallMs(_ ctx: CountdownPhoneContext, endServerMs: UInt64) -> UInt64? {
        guard let offset = serverMinusWallMs(ctx) else { return nil }
        let (wall, overflow) = Int64(clamping: endServerMs).subtractingReportingOverflow(offset)
        if overflow { return offset < 0 ? UInt64.max : 0 }
        return wall > 0 ? UInt64(wall) : 0
    }

    /// The timestamp for Plain's end of a card: its stamp plus 10 years, reading no clock.
    static func endStampSeconds(for card: CountdownCardSnapshot, _ cfg: CountdownEffectsConfig = .default) -> Int64 {
        let (sum, overflow) = card.content.stamp.addingReportingOverflow(cfg.endStampOffsetSeconds)
        return overflow ? Int64.max : sum
    }

    /// The pending request's fire moment in server time (ms), or `nil` without a clock sample.
    static func fireViewServerMs(_ req: CountdownRequestSnapshot, _ ctx: CountdownPhoneContext) -> UInt64? {
        guard let offset = serverMinusWallMs(ctx) else { return nil }
        let (server, overflow) = Int64(clamping: req.fireWallMs).addingReportingOverflow(offset)
        if overflow { return offset > 0 ? UInt64.max : 0 }
        return server > 0 ? UInt64(server) : 0
    }

    /// The fire moment is past or within the due window (2 s), or the request is marked `dueOpen`.
    static func isDue(_ req: CountdownRequestSnapshot, _ ctx: CountdownPhoneContext, _ cfg: CountdownEffectsConfig) -> Bool {
        guard let fv = fireViewServerMs(req, ctx), let n = ctx.serverNowMs else { return false }
        if req.dueOpen || fv <= n { return true }
        return fv - n <= cfg.dueWindowMs
    }

    /// iOS holds a request, and no removal has been submitted for it.
    static func isPending(_ input: CountdownKeyInput) -> Bool {
        input.pendingRequest != nil && !input.inFlightNotifications.hasRemovalInFlight
    }

    /// Untagged legacy rows count as this account's.
    static func hasOwnDeliveredRow(_ input: CountdownKeyInput, _ ctx: CountdownPhoneContext) -> Bool {
        guard let row = input.deliveredRow else { return false }
        return !isForeignAccount(row.accountTag, ctx)
    }

    /// Evidence that the reminder rang: this account's delivered row, or a recorded fire moment
    /// already past.
    static func firedEvidence(_ input: CountdownKeyInput, _ ctx: CountdownPhoneContext) -> Bool {
        if hasOwnDeliveredRow(input, ctx) { return true }
        guard let n = ctx.serverNowMs, let fire = input.local.remFireServerMs else { return false }
        return fire <= n
    }

    /// The request was added for an earlier end than the fold's (a +5 since), and the countdown is
    /// not known to have ended.
    static func earlyFor(_ req: CountdownRequestSnapshot, _ fold: CountdownFoldSnapshot?, _ ctx: CountdownPhoneContext) -> Bool {
        guard let f = fold, f.held else { return false }
        return req.endServerMs < f.endServerMs && (ctx.serverNowMs.map { $0 < f.endServerMs } ?? true)
    }

    /// A removal submitted now would take a pending request, or an add in flight with no removal
    /// queued after it.
    static func removalWouldTake(_ input: CountdownKeyInput) -> Bool {
        guard input.pendingRequest != nil || input.inFlightNotifications.hasAddInFlight else { return false }
        if input.inFlightNotifications.lastCallIsRemoval { return false }
        return true
    }

    /// An add is on its way with no removal queued after it; `unredactedOnly`: one that carries
    /// message words.
    static func addComing(_ input: CountdownKeyInput, unredactedOnly: Bool = false) -> Bool {
        guard !input.inFlightNotifications.lastCallIsRemoval else { return false }
        return unredactedOnly
            ? input.inFlightNotifications.hasUnredactedAddInFlight
            : input.inFlightNotifications.hasAddInFlight
    }

    /// The sender's own reads "You: ", so it never reads as a message from themselves; a group's
    /// names the sender.
    static func reminderBody(_ fold: CountdownFoldSnapshot, redacted: Bool, neutral: Bool = false) -> String {
        // Show Previews Never: the neutral word only, no name of anyone.
        if neutral { return CountdownWords.countdown }
        let words = redacted ? CountdownWords.countdown : fold.label
        if fold.isMine { return CountdownWords.you + ": " + words }
        return fold.isGroup ? fold.senderName + ": " + words : words
    }

    /// The sender's names who is in, unless redacted; recipients read "Now".
    static func reminderSubtitle(_ fold: CountdownFoldSnapshot, redacted: Bool) -> String {
        if fold.isMine && !redacted {
            return CountdownWords.senderNow(names: fold.goingNames)
        }
        return CountdownWords.now
    }

    /// Show Previews is Never: nothing of the message goes anywhere iOS could show it.
    static func previewsNever(_ ctx: CountdownPhoneContext) -> Bool {
        !ctx.showPreviewsAlways && !ctx.showPreviewsWhenUnlocked
    }

    /// No words for a hidden message, and none under Show Previews Never.
    static func reminderRedacted(_ fold: CountdownFoldSnapshot, _ ctx: CountdownPhoneContext) -> Bool {
        fold.isHidden || previewsNever(ctx)
    }

    /// The App Group record for one held countdown. The words and the sender's face follow Show
    /// Previews: Always, shown; When Unlocked, written and marked to show only while unlocked
    /// (`CountdownCardFace.sensitive`); Never, none. A hidden message never has them.
    static func computeRecord(_ fold: CountdownFoldSnapshot, _ ctx: CountdownPhoneContext, rev: Int) -> CountdownRecordContent {
        let showWords = !fold.isHidden && (ctx.showPreviewsAlways || ctx.showPreviewsWhenUnlocked)
        let words: CountdownWordsVisibility = showWords ? .full : .redacted
        var record = CountdownRecordContent(
            rev: rev,
            accountTag: ctx.signedInAccountTag ?? "",
            key: fold.key,
            conversationID: fold.conversationID,
            messageID: fold.messageID,
            words: words,
            label: showWords ? fold.label : nil,
            senderName: (showWords && !fold.isMine) ? fold.senderName : nil,
            startServerMs: fold.startServerMs,
            selection: resolvedSelectionAnswer(fold, ctx),
            buttons: !fold.isMine && running(fold, ctx) && answerable(fold, ctx),
            serverMinusWallMs: serverMinusWallMs(ctx) ?? 0,
            goingNames: showWords ? fold.goingNames : [],
            isMine: fold.isMine,
            shortLabel: showWords ? fold.shortLabel : nil
        )
        if showWords {
            record.face = CountdownRecordFace(
                photo: fold.senderPhoto,
                initial: CountdownCardFace.initial(of: fold.senderName),
                wash: CountdownCardFace.wash(forAccount: fold.senderAccountID),
                // A group with no name of its own has the sender's as its title: none then.
                group: fold.isGroup && !fold.title.isEmpty && fold.title != fold.senderName ? fold.title : nil,
                sensitive: !ctx.showPreviewsAlways
            )
        }
        return record
    }

    /// For Show Previews Never, with no fold to compute from.
    static func redacted(_ record: CountdownRecordContent) -> CountdownRecordContent {
        var r = record
        r.words = .redacted
        r.label = nil
        r.senderName = nil
        r.shortLabel = nil
        r.goingNames = []
        r.face = nil
        return r
    }

    /// The record this key's card should read: its own fold's, or, while its pushed card waits for
    /// its server to move it, the replacing countdown's.
    static func recordContent(_ input: CountdownKeyInput, _ ctx: CountdownPhoneContext, rev: Int) -> CountdownRecordContent? {
        if let shown = input.recordFold {
            var r = withEnd(computeRecord(shown, ctx, rev: rev), shown)
            r.shownEndServerMs = shown.endServerMs
            return r
        }
        return input.fold.map { withEnd(computeRecord($0, ctx, rev: rev), $0) }
    }

    /// A record the notification extension wrote that Plain has not been able to read yet: no fold,
    /// no stop, not over, and no full read of the queue since Plain first saw it (`recordSeenLc`).
    /// Its push-to-start card can come before the message, so it is kept until then.
    static func keepsUnreadRecord(_ input: CountdownKeyInput, _ ctx: CountdownPhoneContext) -> Bool {
        guard let record = input.record, record.fromExtension, input.fold == nil, input.recordFold == nil,
              belongsToSignedInAccount(record.accountTag, ctx), ctx.signOutOpenForAccountTag == nil,
              !record.isOver(wallNowMs: ctx.wallNowMs),
              !CountdownOrder.stopActive(local: input.local), !conversationLeft(input),
              !input.conversationDeleted, !input.senderBlocked,
              let seen = input.recordSeenLc, ctx.fullReadLc < seen
        else { return false }
        return true
    }

    /// Adds the end and sender the later deletion needs; written with every record Plain writes.
    static func withEnd(_ record: CountdownRecordContent, _ fold: CountdownFoldSnapshot) -> CountdownRecordContent {
        var r = record
        r.overServerMs = CountdownRecordContent.overServerMs(endServerMs: fold.endServerMs)
        r.senderID = fold.senderAccountID.lowercased()
        r.extendSeqs = []
        return r
    }

    /// Ignores `rev`. `offsetToleranceMs`: 0 for exact equality; `cardStep` passes
    /// `cfg.dueWindowMs`.
    static func recordMatches(
        _ input: CountdownKeyInput, _ ctx: CountdownPhoneContext, offsetToleranceMs: Int64 = 0
    ) -> Bool {
        guard let r = input.record, let desired = recordContent(input, ctx, rev: r.rev) else { return false }
        // Not its end (`overServerMs`, not drawn): a change of end alone writes nothing.
        return r.matchesIgnoringRev(desired, offsetToleranceMs: offsetToleranceMs)
    }

    /// What a card's view draws now: `nil` (generic) when locked or without a record, else the
    /// record with `buttons` off once `wallNowMs >= staleWallMs`.
    public static func renderCard(
        record: CountdownRecordContent?, unlocked: Bool, wallNowMs: UInt64, staleWallMs: UInt64?
    ) -> CountdownRecordContent? {
        guard unlocked, var r = record else { return nil }
        if let stale = staleWallMs, wallNowMs >= stale { r.buttons = false }
        return r
    }

    static func cardDrawsCurrentRecord(
        _ card: CountdownCardSnapshot, _ input: CountdownKeyInput, _ ctx: CountdownPhoneContext
    ) -> Bool {
        let matched = input.record.flatMap {
            CountdownActivityRecord.matchesAccountTag($0.accountTag, cardAccountTag: card.accountTag) ? $0 : nil
        }
        let rendered = renderCard(
            record: matched, unlocked: ctx.unlocked, wallNowMs: ctx.wallNowMs, staleWallMs: card.staleWallMs
        )
        guard let rendered else {
            return card.drawn == nil || card.drawn?.words == .generic
        }
        return card.drawn == rendered
    }

    // MARK: Predicates (§13.6, `Derived.swift`, `Reducer.swift` sender rules)

    /// An account is signed in and no sign-out intent is open for it.
    static func signedIn(_ ctx: CountdownPhoneContext) -> Bool {
        guard let tag = ctx.signedInAccountTag, !tag.isEmpty,
              !CountdownAccountEffectsStore.isWildcardSignOutTag(tag)
        else { return false }
        return ctx.signOutOpenForAccountTag != tag
    }

    /// Whether an artifact goes with `signOutTag`. The wildcard `*`, recorded when the signing-out
    /// account's tag could not be computed, matches everything not `signedInAccountTag`'s.
    public static func matchesSignOutTarget(
        artifactAccountTag: String?,
        signOutTag: String,
        signedInAccountTag: String?
    ) -> Bool {
        let normalizedArtifact = artifactAccountTag.flatMap { $0.isEmpty ? nil : $0 }
        if CountdownAccountEffectsStore.isWildcardSignOutTag(signOutTag) {
            guard let signedIn = signedInAccountTag, !signedIn.isEmpty,
                  !CountdownAccountEffectsStore.isWildcardSignOutTag(signedIn)
            else { return true }
            return normalizedArtifact != signedIn
        }
        return normalizedArtifact == signOutTag || normalizedArtifact == nil
    }

    /// Held, `.running`, with a sampled clock and `serverNow < end`.
    static func running(_ fold: CountdownFoldSnapshot?, _ ctx: CountdownPhoneContext) -> Bool {
        guard let f = fold, f.held, f.state == .running, let n = ctx.serverNowMs else { return false }
        return n < f.endServerMs
    }

    /// As `running`, but an unsampled clock counts as not ended.
    static func notEnded(_ fold: CountdownFoldSnapshot?, _ ctx: CountdownPhoneContext) -> Bool {
        guard let f = fold, f.held, f.state == .running else { return false }
        guard let n = ctx.serverNowMs else { return true }
        return n < f.endServerMs
    }

    /// Signed in, held, running, not blocked, deleted, void or history-incomplete, a current
    /// member, and the sender never left.
    static func answerable(_ fold: CountdownFoldSnapshot?, _ ctx: CountdownPhoneContext) -> Bool {
        guard signedIn(ctx), let f = fold else { return false }
        return f.held
            && f.state == .running
            && !f.senderBlocked
            && f.member
            && !f.deleted
            && !f.void
            && !f.historyIncomplete
            && !(f.isMine && f.senderLeft)
    }

    static func resolvedEffectiveAnswer(_ fold: CountdownFoldSnapshot) -> CountdownAnswer? {
        CountdownOrder.effective(actions: fold.orderState.actions, fold: fold.orderState.fold).answer.countdownAnswer
    }

    static func resolvedSelectionAnswer(
        _ fold: CountdownFoldSnapshot,
        _ ctx: CountdownPhoneContext
    ) -> CountdownAnswer? {
        CountdownOrder.selection(
            key: fold.key,
            journal: fold.orderState.journal,
            actions: fold.orderState.actions,
            cutLc: fold.orderState.cutLc,
            fold: fold.orderState.fold,
            serverNowMs: ctx.serverNowMs
        ).answer.countdownAnswer
    }

    static func resolvedLifted(_ fold: CountdownFoldSnapshot) -> Bool {
        CountdownOrder.lifted(
            cutLc: fold.orderState.cutLc,
            actions: fold.orderState.actions,
            fold: fold.orderState.fold
        )
    }

    /// `answerable`, and not suppressed by a leave or block cut without a lift.
    static func eligible(_ fold: CountdownFoldSnapshot?, _ ctx: CountdownPhoneContext) -> Bool {
        guard let f = fold else { return false }
        return answerable(f, ctx) && resolvedLifted(f)
    }

    /// The answer is In or Late, or it is the sender's own countdown, with no local stop.
    static func asked(_ fold: CountdownFoldSnapshot?, _ local: CountdownLocalState) -> Bool {
        guard let f = fold, !CountdownOrder.stopActive(local: local) else { return false }
        if f.isMine { return true }
        return resolvedEffectiveAnswer(f)?.asksForReminder ?? false
    }

    /// `eligible` and `asked`; a sender's unaccepted countdown never wants a reminder.
    static func wants(_ fold: CountdownFoldSnapshot?, _ local: CountdownLocalState, _ ctx: CountdownPhoneContext) -> Bool {
        guard let f = fold else { return false }
        if f.isMine && f.provisional { return false }
        return eligible(f, ctx) && asked(f, local)
    }

    /// `wants`, notifications authorized, clock sampled, reminder not consumed, and at least
    /// `minLeadReminderMs` left.
    static func armable(
        _ input: CountdownKeyInput, _ ctx: CountdownPhoneContext, _ cfg: CountdownEffectsConfig
    ) -> Bool {
        guard wants(input.fold, input.local, ctx),
              ctx.notifAuth,
              let n = ctx.serverNowMs,
              input.local.rem != .consumed,
              let f = input.fold
        else { return false }
        return n < f.endServerMs && f.endServerMs - n >= cfg.minLeadReminderMs
    }

    /// A seen card vanished without Plain's end, in the current boot session only.
    static func gone(_ local: CountdownLocalState, _ ctx: CountdownPhoneContext) -> Bool {
        local.goneBoot == ctx.bootSession
    }

    /// Before `end + settleAfterMs`, or unsampled.
    static func beforeSettle(
        _ fold: CountdownFoldSnapshot?, _ ctx: CountdownPhoneContext, _ cfg: CountdownEffectsConfig
    ) -> Bool {
        guard let f = fold else { return false }
        guard let n = ctx.serverNowMs else { return true }
        return n < saturatingAdd(f.endServerMs, cfg.settleAfterMs)
    }

    /// Whether a live card stays: `eligible`, not Can't, no stop, `asked` or pushed in an unmuted
    /// chat, not gone this boot, and before settle (an unaccepted sender card: before its
    /// provisional end).
    static func cardKept(
        _ input: CountdownKeyInput, pushed: Bool, _ ctx: CountdownPhoneContext, _ cfg: CountdownEffectsConfig
    ) -> Bool {
        guard let f = input.fold, !input.conversationDeleted, !input.senderBlocked else { return false }
        guard eligible(f, ctx),
              resolvedEffectiveAnswer(f) != .out,
              !CountdownOrder.stopActive(local: input.local),
              asked(f, input.local) || (pushed && !f.isMuted),
              !gone(input.local, ctx)
        else { return false }
        if f.isMine && f.provisional {
            guard let n = ctx.serverNowMs else { return true }
            return n < f.endServerMs
        }
        return beforeSettle(f, ctx, cfg)
    }

    static func cardsForSignedInAccount(_ input: CountdownKeyInput, _ ctx: CountdownPhoneContext) -> [CountdownCardSnapshot] {
        guard let tag = ctx.signedInAccountTag, !tag.isEmpty else { return [] }
        return input.liveCards.filter { $0.key == input.key && $0.accountTag == tag }
    }

    /// From the conversation-level `conversationLeft` (valid without a fold too) or the fold's own
    /// membership.
    static func conversationLeft(_ input: CountdownKeyInput) -> Bool {
        if input.conversationLeft { return true }
        guard let f = input.fold else { return false }
        return !f.member || (f.isMine && f.senderLeft)
    }

    /// Not held, yet durable facts already say its artifacts must end at once: the conversation was
    /// deleted or the sender is blocked. No wait for a queue read.
    static func isFoldGoneStop(_ input: CountdownKeyInput) -> Bool {
        guard input.fold?.held != true else { return false }
        return input.conversationDeleted || input.senderBlocked
    }

    /// Plain may start a local card: it would be kept, the clock is sampled, at least
    /// `minLeadCardMs` are left, Plain is in front, Live Activities are on and not refused since
    /// the last foreground, this countdown has no live card, and fewer than `maxActivities` are
    /// live.
    static func cardStartable(
        _ input: CountdownKeyInput, totalLiveCards: Int, _ ctx: CountdownPhoneContext, _ cfg: CountdownEffectsConfig
    ) -> Bool {
        guard !conversationLeft(input),
              cardKept(input, pushed: false, ctx, cfg),
              let n = ctx.serverNowMs,
              let f = input.fold
        else { return false }
        return n < f.endServerMs
            && f.endServerMs - n >= cfg.minLeadCardMs
            && ctx.isForeground
            && ctx.laAuth
            && !ctx.startRefused
            && cardsForSignedInAccount(input, ctx).isEmpty
            && input.inheritedCard == nil
            && totalLiveCards < cfg.maxActivities
    }

    /// The card a replaced countdown `a` hands to `b`, the sender's countdown that replaced it
    /// (directly or through others), so the same Live Activity changes in place; nil when the card
    /// ends as usual. Both held, `b` running with no card of its own, neither stopped, left,
    /// deleted or blocked. A pushed card goes first: the server moves it, or ends it where it
    /// cannot. Else a verified local card, which Plain moves (`cardRetarget`).
    static func handoff(
        from a: CountdownKeyInput, to b: CountdownKeyInput, _ ctx: CountdownPhoneContext, _ cfg: CountdownEffectsConfig
    ) -> CountdownCardSnapshot? {
        guard signedIn(ctx),
              let fa = a.fold, fa.held, fa.replacedByKey != nil, a.key != b.key, superseded(fa, ctx),
              let fb = b.fold, fb.held, running(fb, ctx), fb.startServerMs >= fa.startServerMs,
              fa.conversationID == fb.conversationID, fa.senderAccountID == fb.senderAccountID,
              !CountdownOrder.stopActive(local: a.local), !CountdownOrder.stopActive(local: b.local),
              !conversationLeft(a), !conversationLeft(b),
              !a.conversationDeleted, !b.conversationDeleted, !a.senderBlocked, !b.senderBlocked,
              cardsForSignedInAccount(b, ctx).isEmpty
        else { return nil }
        let mine = cardsForSignedInAccount(a, ctx)
        // A pushed card waits for its server only so long after the new countdown started.
        let waiting = ctx.serverNowMs.map { $0 < saturatingAdd(fb.startServerMs, CountdownChoices.handoffWaitMs) } ?? true
        let pushed = waiting ? mine.filter(\.isPushed).sorted { $0.id < $1.id } : []
        let local = mine.filter { !$0.isPushed && a.local.verifiedCardIDs.contains($0.id) }.sorted { $0.id < $1.id }
        guard let card = pushed.first ?? local.first, cardKept(b, pushed: card.isPushed, ctx, cfg) else { return nil }
        return card
    }

    /// A countdown whose card its sender's next one in the chat may take: replaced while it ran, or
    /// past zero. Never one still running, unsent, or cancelled: a cancel ends the card, on the
    /// phone and by the server's push.
    static func superseded(_ f: CountdownFoldSnapshot, _ ctx: CountdownPhoneContext) -> Bool {
        switch f.state {
        case .replaced: return true
        case .unsent, .cancelled: return false
        case .running:
            guard let n = ctx.serverNowMs else { return false }
            return n >= f.endServerMs
        }
    }

    // MARK: Single-Key Decision Site (`Effects.swift`)

    /// What this countdown's effects should be right now, from durable facts and the clock only.
    /// Never ends a pushed card because its time differs from the fold's.
    static func desired(
        _ input: CountdownKeyInput,
        _ ctx: CountdownPhoneContext,
        totalLiveCards: Int,
        _ cfg: CountdownEffectsConfig,
        cards: Bool = true,
        inReminderBudget: Bool = true
    ) -> CountdownDesired {
        let f = input.fold
        let held = f?.held == true
        let n = ctx.serverNowMs
        let w = !input.conversationDeleted && !input.senderBlocked && wants(f, input.local, ctx)
        var d = CountdownDesired()

        // The reminder. The order is the priority.
        let signOutOpenHere = ctx.signedInAccountTag != nil && ctx.signOutOpenForAccountTag == ctx.signedInAccountTag
        let pendingWrongAccount = input.pendingRequest.map { !belongsToSignedInAccount($0.accountTag, ctx) } ?? false
        let ownDeliveredRow = input.deliveredRow.map { belongsToSignedInAccount($0.accountTag, ctx) } ?? false

        var why: CountdownRemoval?
        if ctx.signedInAccountTag == nil || pendingWrongAccount {
            why = .notSignedIn
        } else if input.local.nseMark {
            why = .nseMark
        } else if CountdownOrder.stopActive(local: input.local) {
            why = .stopMark
        } else if !w && held {
            why = signOutOpenHere ? .signOut : .wantsEnded
        } else if input.local.rem == .consumed {
            why = .consumed
        } else if ownDeliveredRow {
            why = .rang
        } else if let n, let f, n >= saturatingAdd(f.endServerMs, cfg.lateReminderGraceMs) {
            why = .pastGrace
        } else if !w {
            why = .notHeld
        }

        if let why {
            let atOnce: Bool = switch why {
            case .notSignedIn, .notHeld, .pastGrace: false
            default: true
            }
            d.request = .none(why, atOnce: atOnce)
        } else if let n, let f {
            d.request = .ring(redacted: reminderRedacted(f, ctx), late: n >= f.endServerMs)
        } else {
            d.request = .unknown(redacted: f.map { reminderRedacted($0, ctx) } ?? false)
        }
        d.add = why == nil && inReminderBudget && input.local.rem == .none && armable(input, ctx, cfg)

        if let row = input.deliveredRow {
            let deliveredEnd: UInt64? = row.endServerMs > 0 ? row.endServerMs : input.local.deliveredEndServerMs
            let extendedPastDelivered = deliveredEnd.flatMap { end in f.map { $0.endServerMs > end } } ?? false
            let chatOpenNow = input.local.chatOpened || (f.map { ctx.openConversationID == $0.conversationID } ?? false)
            if !belongsToSignedInAccount(row.accountTag, ctx) {
                d.rowGoesRule = CountdownEffectsRule.signOutRowRemoved
            } else if input.local.rowAnsweredNothing
                        || (f?.isHidden == true && row.words == .full)
                        || chatOpenNow
                        || !w
                        || !beforeSettle(f, ctx, cfg)
                        || extendedPastDelivered {
                d.rowGoesRule = CountdownEffectsRule.rowRemoved
            } else if let f, row.words == .full, !row.body.isEmpty, row.body != reminderBody(f, redacted: false) {
                // Not in the model: a delivered row goes when the message's words were edited.
                d.rowGoesRule = CountdownEffectsRule.editDeliveredRowGoes
            }
        }

        guard cards else { return d }

        // Cards, in priority order.
        var endedIDs = Set<String>()
        func appendEnd(_ id: String, _ rule: String) {
            if endedIDs.insert(id).inserted {
                d.ends.append(CountdownDesired.CardEnd(id: id, rule: rule))
            }
        }

        // Row 8a: missing or wrong account, signed out, or a stop on this countdown.
        for c in input.liveCards where !belongsToSignedInAccount(c.accountTag, ctx) || (c.key == input.key && CountdownOrder.stopActive(local: input.local)) {
            appendEnd(c.id, CountdownEffectsRule.cardWrongAccountOrStop)
        }

        // Row 8left: a card of a chat this account left ends at once, before row 8's
        // keep-until-read and row 7.
        if conversationLeft(input) {
            for c in input.liveCards where belongsToSignedInAccount(c.accountTag, ctx) {
                appendEnd(c.id, CountdownEffectsRule.cardConversationLeft)
            }
        }

        let foldGoneStop = isFoldGoneStop(input)

        // Row 8: an unmatched pushed card stays until a queue read that began after Plain first saw
        // it has reached the head. Deleted conversations and blocked senders are row 7 and never
        // wait.
        for c in input.liveCards where c.isPushed && !held && !foldGoneStop {
            if ctx.fullReadLc >= (input.local.seenLcByCardID[c.id] ?? Int64.max) {
                appendEnd(c.id, CountdownEffectsRule.cardUnmatchedEnded)
            }
        }

        let mine = cardsForSignedInAccount(input, ctx)
        // A card started for this countdown goes before one moved to it in place.
        let pushed = mine.filter(\.isPushed).sorted {
            ($0.startKey == input.key) != ($1.startKey == input.key) ? $0.startKey == input.key : $0.id < $1.id
        }
        let local = mine.filter { !$0.isPushed }.sorted { $0.id < $1.id }

        // Row 3: a local card under a pushed one. Row 14: a duplicate pushed card.
        if !pushed.isEmpty, let l = local.first {
            appendEnd(l.id, CountdownEffectsRule.cardLocalUnderPushed)
        }
        if pushed.count > 1 {
            appendEnd(pushed[1].id, CountdownEffectsRule.cardSecondPushed)
        }
        // One local card per countdown.
        if pushed.isEmpty, local.count > 1 {
            for extra in local.dropFirst() {
                appendEnd(extra.id, CountdownEffectsRule.cardSecondLocal)
            }
        }

        // Row 7: the card is not kept. Unmatched pushed cards belong to row 8.
        if !mine.isEmpty {
            let keptPushed = (held || foldGoneStop) ? cardKept(input, pushed: true, ctx, cfg) : true
            let keptLocal = cardKept(input, pushed: false, ctx, cfg)
            for c in mine where !(c.isPushed ? keptPushed : keptLocal) && c.id != input.handoffCardID {
                appendEnd(c.id, CountdownEffectsRule.cardNotKept)
            }
        }

        // Past zero, and the sender's next countdown here has its own card now: this one ends at
        // once, not at settle. Only once that card is there, so a next countdown that cannot have
        // one leaves this card as it was.
        if input.successorHasCard, let f, f.replacedByKey != nil, superseded(f, ctx) {
            for c in mine where c.id != input.handoffCardID {
                appendEnd(c.id, CountdownEffectsRule.cardSuperseded)
            }
        }

        for c in local where !input.local.verifiedCardIDs.contains(c.id) {
            appendEnd(c.id, CountdownEffectsRule.cardUnverifiedEnded)
        }

        // A replaced countdown's local card moves here; a pushed one waits for its server's update.
        if mine.isEmpty, let inherited = input.inheritedCard, !inherited.isPushed {
            d.retarget = inherited
        }
        d.start = cardStartable(input, totalLiveCards: totalLiveCards, ctx, cfg)
        d.needRecord = held && (!mine.isEmpty || d.start || input.inheritedCard != nil)
        return d
    }

    /// Compares `desired` with what the system holds and returns the next unit of work, for every
    /// trigger.
    static func effectWork(
        _ input: CountdownKeyInput,
        _ ctx: CountdownPhoneContext,
        totalLiveCards: Int,
        _ cfg: CountdownEffectsConfig,
        scope: CountdownScope = .pass,
        reach: CountdownReach = .pending,
        inReminderBudget: Bool = true
    ) -> CountdownWork? {
        switch scope {
        case .atOnce:
            return owedAtOnce(input, ctx, cfg, reach: reach).map(CountdownWork.now)
        case .redraw:
            guard let c = cardsForSignedInAccount(input, ctx).first(where: {
                !cardDrawsCurrentRecord($0, input, ctx) && !input.redrawPendingCardIDs.contains($0.id)
            }) else { return nil }
            let stamp = c.isPushed ? c.appliedStamp : c.content.stamp
            let stale = c.staleWallMs ?? staleWallMs(ctx, endServerMs: c.content.endServerMs) ?? ctx.wallNowMs
            return .begin(
                .cardRedraw(key: input.key, cardID: c.id, content: c.content, stamp: stamp, staleWallMs: stale),
                rule: CountdownEffectsRule.tapRedraw
            )
        case .stop:
            return stopStep(input, reach: reach)
        case .first, .pass:
            if let a = owedAtOnce(input, ctx, cfg, reach: .pending) { return .now(a) }
            // Sign-out's open intent: removals (legacy ids included) first, then cards.
            if let signOutTag = ctx.signOutOpenForAccountTag, !signOutTag.isEmpty,
               CountdownAccountEffectsStore.isWildcardSignOutTag(signOutTag)
                || ctx.signedInAccountTag == nil
                || ctx.signedInAccountTag == signOutTag {
                let signOutPending = isPending(input)
                    && matchesSignOutTarget(
                        artifactAccountTag: input.pendingRequest?.accountTag,
                        signOutTag: signOutTag,
                        signedInAccountTag: ctx.signedInAccountTag
                    )
                let signOutRow = input.deliveredRow.map {
                    matchesSignOutTarget(
                        artifactAccountTag: $0.accountTag,
                        signOutTag: signOutTag,
                        signedInAccountTag: ctx.signedInAccountTag
                    )
                } ?? false
                if signOutPending || signOutRow {
                    let id = (signOutPending ? input.pendingRequest?.id : nil)
                        ?? (signOutRow ? input.deliveredRow?.id : nil)
                        ?? reminderID(accountTag: signOutTag, key: input.key)
                    return .begin(
                        .remRemove(key: input.key, id: id, readback: CountdownRemoval.signOut.readback, stop: false, delivered: true, andThen: nil),
                        rule: CountdownRemoval.signOut.rule
                    )
                }
                if let c = input.liveCards.first(where: {
                    matchesSignOutTarget(
                        artifactAccountTag: $0.accountTag,
                        signOutTag: signOutTag,
                        signedInAccountTag: ctx.signedInAccountTag
                    )
                }) {
                    return .begin(.cardEnd(key: c.key, cardID: c.id, stop: false), rule: CountdownEffectsRule.signOutEnd)
                }
            }
            if let w = stopStep(input, reach: .pending) { return w }
            if scope == .first { return nil }
            let d = desired(input, ctx, totalLiveCards: totalLiveCards, cfg, inReminderBudget: inReminderBudget)
            return reminderStep(input, d, ctx, cfg, inReminderBudget: inReminderBudget) ?? cardStep(input, d, ctx, cfg)
        }
    }

    /// Removals owed at once, without the effect lock.
    static func owedAtOnce(
        _ input: CountdownKeyInput,
        _ ctx: CountdownPhoneContext,
        _ cfg: CountdownEffectsConfig,
        reach: CountdownReach
    ) -> CountdownAtOnce? {
        let held = isPending(input)
        if reach == .pending && !held { return nil }
        let d = desired(input, ctx, totalLiveCards: 0, cfg, cards: false)
        if case .none(let why, let atOnce) = d.request {
            if reach == .owned {
                let req = removalWouldTake(input)
                let row = input.deliveredRow != nil && (why.removesRow || d.rowGoesRule != nil)
                if req || row { return CountdownAtOnce(key: input.key, why: why, request: req, row: row) }
            } else if atOnce, held, why != .consumed || !input.addCallbackPending {
                // A request pending under consumed while an add awaits its second check is left to
                // that check.
                return CountdownAtOnce(key: input.key, why: why, request: true, row: why.removesRow && input.deliveredRow != nil)
            }
        }
        guard ctx.signedInAccountTag != nil else { return nil }
        if held, input.local.rem == .armed, let r = input.pendingRequest,
           belongsToSignedInAccount(r.accountTag, ctx), earlyFor(r, input.fold, ctx) {
            return CountdownAtOnce(key: input.key, why: .early, request: true, row: false)
        }
        // Words while the message is hidden: Hide acts at once; afterwards the pass handles it.
        if input.fold?.isHidden == true, reach != .pending {
            let words = (held && input.pendingRequest?.redacted == false) || addComing(input, unredactedOnly: true)
            let row = input.deliveredRow?.words == .full
            if words || row { return CountdownAtOnce(key: input.key, why: .words, request: words, row: row) }
        }
        return nil
    }

    /// A local stop's open intents: its removal, then its card ends. `.owned` (lock deadline) also
    /// removes an add in flight.
    static func stopStep(_ input: CountdownKeyInput, reach: CountdownReach = .pending) -> CountdownWork? {
        if input.local.stopRemoveOpen {
            if reach == .owned {
                let req = removalWouldTake(input)
                if req || input.deliveredRow != nil {
                    return .now(CountdownAtOnce(key: input.key, why: .stopMark, request: req, row: input.deliveredRow != nil))
                }
            } else if isPending(input) || input.deliveredRow != nil {
                let id = input.pendingRequest?.id ?? input.deliveredRow?.id ?? ""
                return .begin(
                    .remRemove(key: input.key, id: id, readback: CountdownRemoval.stopMark.readback, stop: true, delivered: true, andThen: nil),
                    rule: CountdownEffectsRule.queueClosesStop
                )
            }
        }
        if let cardID = input.local.stopEndOpen.first(where: { id in input.liveCards.contains { $0.id == id } }) {
            return .begin(.cardEnd(key: input.key, cardID: cardID, stop: true), rule: CountdownEffectsRule.queueClosesStop)
        }
        return nil
    }

    static func reminderStep(
        _ input: CountdownKeyInput,
        _ desired: CountdownDesired,
        _ ctx: CountdownPhoneContext,
        _ cfg: CountdownEffectsConfig,
        inReminderBudget: Bool = true
    ) -> CountdownWork? {
        if let row = input.deliveredRow, let rule = desired.rowGoesRule {
            return .begin(.rowRemove(key: input.key, id: row.id), rule: rule)
        }
        func remove(_ why: CountdownRemoval, id: String) -> CountdownWork {
            .begin(
                .remRemove(key: input.key, id: id, readback: why.readback, stop: false, delivered: why.removesRow, andThen: nil),
                rule: why.rule
            )
        }
        guard let req = input.pendingRequest, isPending(input) else {
            if desired.add, inReminderBudget, let n = ctx.serverNowMs, let f = input.fold, let accountTag = ctx.signedInAccountTag {
                let payload = makeReminderPayload(
                    fold: f, accountTag: accountTag, fireServerMs: f.endServerMs, serverNowMs: n,
                    redacted: reminderRedacted(f, ctx), neutral: previewsNever(ctx), minIntervalMs: 0
                )
                return .begin(.remAdd(payload), rule: CountdownEffectsRule.add)
            }
            return nil
        }
        switch desired.request {
        case .none(let why, _):
            return remove(why, id: req.id)
        case .unknown(let redacted):
            // No clock sample: no replace and no budget eviction; unredacted hidden words still go.
            return redacted && !req.redacted ? remove(.hiddenDue, id: req.id) : nil
        case .ring(let redacted, let late):
            let dueNow = isDue(req, ctx, cfg)
            if redacted && !req.redacted && dueNow { return remove(.hiddenDue, id: req.id) }
            guard let n = ctx.serverNowMs, let fv = fireViewServerMs(req, ctx),
                  let f = input.fold, let accountTag = ctx.signedInAccountTag
            else { return nil }
            let graceEnd = saturatingAdd(f.endServerMs, cfg.lateReminderGraceMs)
            let nextStepMs: UInt64 = max(1, cfg.lateGraceStepMs)
            if late {
                // Late: ring once at the next moment within the grace, else remove as consumed.
                // Checked before budget eviction, so it is consumed properly.
                if fv > n {
                    if saturatingAdd(n, nextStepMs) >= graceEnd {
                        return remove(.pastGrace, id: req.id)
                    }
                    if !inReminderBudget && !dueNow {
                        return .begin(
                            .remRemove(key: input.key, id: req.id, readback: .fired, stop: false, delivered: false, andThen: nil),
                            rule: CountdownEffectsRule.budgetEvicted
                        )
                    }
                    if fv > saturatingAdd(n, nextStepMs) {
                        let targetFire = saturatingAdd(n, nextStepMs)
                        let payload = makeReminderPayload(
                            fold: f, accountTag: accountTag, fireServerMs: targetFire, serverNowMs: n,
                            redacted: redacted, neutral: previewsNever(ctx), minIntervalMs: nextStepMs
                        )
                        return .begin(
                            .remRemove(key: input.key, id: req.id, readback: CountdownRemoval.replace.readback, stop: false, delivered: false, andThen: payload),
                            rule: CountdownEffectsRule.graceReplace
                        )
                    }
                }
                return nil
            }
            if !inReminderBudget && !dueNow {
                return .begin(
                    .remRemove(key: input.key, id: req.id, readback: .fired, stop: false, delivered: false, andThen: nil),
                    rule: CountdownEffectsRule.budgetEvicted
                )
            }
            // Before the end: a due request is left untouched unless it would ring early.
            let payload = makeReminderPayload(
                fold: f, accountTag: accountTag, fireServerMs: f.endServerMs, serverNowMs: n,
                redacted: redacted, neutral: previewsNever(ctx), minIntervalMs: cfg.dueWindowMs
            )
            let fireDiffMs = fv >= f.endServerMs ? fv - f.endServerMs : f.endServerMs - fv
            let timeMoved = fireDiffMs > cfg.dueWindowMs
            let isEarly = fv < f.endServerMs && timeMoved
            let wordsChanged = req.redacted != redacted
                || (!req.body.isEmpty && req.body != payload.body)
                || (!req.subtitle.isEmpty && req.subtitle != payload.subtitle)
                || (!req.title.isEmpty && req.title != payload.title)
            if (!dueNow || isEarly), (timeMoved || wordsChanged) {
                return .begin(
                    .remRemove(key: input.key, id: req.id, readback: CountdownRemoval.replace.readback, stop: false, delivered: false, andThen: payload),
                    rule: CountdownRemoval.replace.rule
                )
            }
            return nil
        }
    }

    static func cardStep(
        _ input: CountdownKeyInput,
        _ desired: CountdownDesired,
        _ ctx: CountdownPhoneContext,
        _ cfg: CountdownEffectsConfig
    ) -> CountdownWork? {
        if let e = desired.ends.first {
            return .begin(.cardEnd(key: input.key, cardID: e.id, stop: false), rule: e.rule)
        }
        let mine = cardsForSignedInAccount(input, ctx)
        if desired.needRecord, input.fold != nil, !recordMatches(input, ctx, offsetToleranceMs: Int64(cfg.dueWindowMs)),
           let content = recordContent(input, ctx, rev: (input.record?.rev ?? 0) + 1) {
            return .writeRecord(key: input.key, content: content)
        }
        // Delete the record once no card is live, and another account's leftover at once, even
        // while an unmatched pushed card of this account waits.
        if !desired.needRecord, let existing = input.record,
           mine.isEmpty || !belongsToSignedInAccount(existing.accountTag, ctx),
           !keepsUnreadRecord(input, ctx) {
            return .deleteRecord(key: input.key)
        }
        // This countdown's record is written first, so the moved card shows it at once.
        if let c = desired.retarget, input.fold != nil {
            return .begin(.cardRetarget(key: input.key, fromKey: c.key, cardID: c.id), rule: CountdownEffectsRule.cardRetarget)
        }
        // A record kept with no fold to compute from loses its words and face once Show Previews is
        // Never.
        if !desired.needRecord, let existing = input.record, existing.words == .full,
           !ctx.showPreviewsAlways, !ctx.showPreviewsWhenUnlocked {
            var redacted = Self.redacted(existing)
            redacted.rev += 1
            return .writeRecord(key: input.key, content: redacted)
        }
        if desired.start, let f = input.fold {
            let staleWall = staleWallMs(ctx, endServerMs: f.endServerMs) ?? f.endServerMs
            let wallSecCeil = Int64(clamping: saturatingAdd(ctx.wallNowMs, 999) / 1_000)
            let (verificationStamp, overflow) = wallSecCeil.addingReportingOverflow(cfg.stampMarginSeconds)
            return .begin(
                .cardStart(
                    key: input.key,
                    endServerMs: f.endServerMs,
                    staleWallMs: staleWall,
                    verificationStamp: overflow ? Int64.max : verificationStamp
                ),
                rule: CountdownEffectsRule.cardStart
            )
        }
        // Row 5: retime local cards only; never rewrite a pushed card's `e` or `z`.
        if let f = input.fold {
            let n = ctx.serverNowMs
            for c in mine where !c.isPushed {
                let z = n.map { $0 >= f.endServerMs } ?? c.content.zero
                if c.content.endServerMs != f.endServerMs || c.content.zero != z {
                    var content = c.content
                    content.endServerMs = f.endServerMs
                    content.zero = z
                    let stale = staleWallMs(ctx, endServerMs: content.endServerMs) ?? c.staleWallMs ?? content.endServerMs
                    return .begin(
                        .cardRedraw(key: input.key, cardID: c.id, content: content, stamp: c.content.stamp, staleWallMs: stale),
                        rule: CountdownEffectsRule.cardLocalRetimed
                    )
                }
            }
        }
        for c in mine where !cardDrawsCurrentRecord(c, input, ctx) || input.redrawPendingCardIDs.contains(c.id) {
            let stale = staleWallMs(ctx, endServerMs: c.content.endServerMs) ?? c.staleWallMs ?? c.content.endServerMs
            let stamp = c.isPushed ? c.appliedStamp : c.content.stamp
            return .begin(
                .cardRedraw(key: input.key, cardID: c.id, content: c.content, stamp: stamp, staleWallMs: stale),
                rule: CountdownEffectsRule.cardRedraw
            )
        }
        // The stale date follows Plain's server-to-wall offset (a clock jump or a new sample).
        for c in mine where !c.content.zero {
            if let s = staleWallMs(ctx, endServerMs: c.content.endServerMs) {
                let diff = c.staleWallMs.map { s >= $0 ? s - $0 : $0 - s } ?? UInt64.max
                if diff > cfg.dueWindowMs {
                    let stamp = c.isPushed ? c.appliedStamp : c.content.stamp
                    return .begin(
                        .cardRedraw(key: input.key, cardID: c.id, content: c.content, stamp: stamp, staleWallMs: s),
                        rule: CountdownEffectsRule.cardRedraw
                    )
                }
            }
        }
        return nil
    }

    // MARK: Multi-Countdown Ranking (§13.3 step 3, §13.4 row 9, §13.6)

    /// The keys allowed a pending reminder within `cfg.reminderBudget`: due requests first, then
    /// the soonest `endServerMs`, ties by smaller `key`. Without a clock sample every pending
    /// request keeps its place and nothing is added.
    static func reminderBudgetAllowedKeys(
        _ inputs: [CountdownKeyInput], _ ctx: CountdownPhoneContext, _ cfg: CountdownEffectsConfig
    ) -> Set<String> {
        struct Candidate {
            var key: String
            var isDue: Bool
            var endServerMs: UInt64
        }
        var candidates: [Candidate] = []
        let nextStepMs: UInt64 = max(1, cfg.lateGraceStepMs)

        for input in inputs {
            guard let f = input.fold else { continue }
            let d = desired(input, ctx, totalLiveCards: 0, cfg, cards: false)
            if let req = input.pendingRequest, isPending(input) {
                switch d.request {
                case .none:
                    continue
                case .unknown(let redacted):
                    if redacted && !req.redacted { continue }
                    candidates.append(Candidate(key: input.key, isDue: false, endServerMs: f.endServerMs))
                case .ring(let redacted, let late):
                    let dueNow = isDue(req, ctx, cfg)
                    if redacted && !req.redacted && dueNow { continue }
                    if late, let n = ctx.serverNowMs, let fv = fireViewServerMs(req, ctx), fv > n {
                        let graceEnd = saturatingAdd(f.endServerMs, cfg.lateReminderGraceMs)
                        if saturatingAdd(n, nextStepMs) >= graceEnd { continue }
                    }
                    candidates.append(Candidate(key: input.key, isDue: dueNow, endServerMs: f.endServerMs))
                }
            } else if d.add {
                candidates.append(Candidate(key: input.key, isDue: false, endServerMs: f.endServerMs))
            }
        }

        if ctx.serverNowMs == nil {
            return Set(candidates.map(\.key))
        }

        candidates.sort {
            if $0.isDue != $1.isDue { return $0.isDue }
            if $0.endServerMs != $1.endServerMs { return $0.endServerMs < $1.endServerMs }
            return $0.key < $1.key
        }
        let dueCount = candidates.prefix(while: \.isDue).count
        let limit = max(max(0, cfg.reminderBudget), dueCount)
        return Set(candidates.prefix(limit).map(\.key))
    }

    /// The next local card to end when more than `cfg.maxActivities` are live: latest `endServerMs`
    /// first, ties by greater `key`, then greater `cardID`. Never a pushed card.
    static func cardRoomEviction(
        _ inputs: [CountdownKeyInput], _ ctx: CountdownPhoneContext, _ cfg: CountdownEffectsConfig
    ) -> (key: String, cardID: String, rule: String)? {
        struct LocalCandidate {
            var key: String
            var cardID: String
            var endServerMs: UInt64
        }
        var seenCardIDs = Set<String>()
        var localCandidates: [LocalCandidate] = []
        let foldsByKey = Dictionary(inputs.compactMap { i in i.fold.map { (i.key, $0) } }, uniquingKeysWith: { first, _ in first })

        for input in inputs {
            for card in input.liveCards where seenCardIDs.insert(card.id).inserted {
                if !card.isPushed && belongsToSignedInAccount(card.accountTag, ctx) {
                    let end = foldsByKey[card.key]?.endServerMs ?? card.content.endServerMs
                    localCandidates.append(LocalCandidate(key: card.key, cardID: card.id, endServerMs: end))
                }
            }
        }
        guard seenCardIDs.count > cfg.maxActivities, !localCandidates.isEmpty else { return nil }
        localCandidates.sort {
            if $0.endServerMs != $1.endServerMs { return $0.endServerMs > $1.endServerMs }
            if $0.key != $1.key { return $0.key > $1.key }
            return $0.cardID > $1.cardID
        }
        let victim = localCandidates[0]
        return (key: victim.key, cardID: victim.cardID, rule: CountdownEffectsRule.cardRoomEvicted)
    }

    /// Soonest `endServerMs` first (ties by smaller `key`), capped to the free Live Activity slots.
    static func cardStartOrder(
        _ inputs: [CountdownKeyInput], _ ctx: CountdownPhoneContext, _ cfg: CountdownEffectsConfig
    ) -> [String] {
        var seenCardIDs = Set<String>()
        for input in inputs {
            for card in input.liveCards { seenCardIDs.insert(card.id) }
        }
        let totalLive = seenCardIDs.count
        guard totalLive < cfg.maxActivities else { return [] }
        let room = cfg.maxActivities - totalLive
        var startable: [(key: String, endServerMs: UInt64)] = []
        for input in inputs {
            guard let f = input.fold, cardStartable(input, totalLiveCards: totalLive, ctx, cfg) else { continue }
            startable.append((key: input.key, endServerMs: f.endServerMs))
        }
        startable.sort {
            if $0.endServerMs != $1.endServerMs { return $0.endServerMs < $1.endServerMs }
            return $0.key < $1.key
        }
        return startable.prefix(room).map(\.key)
    }

    /// The earliest server time (ms) ahead at which some countdown's effects change; `nil` without
    /// a clock sample or with none ahead.
    static func nextBoundaryMs(
        _ inputs: [CountdownKeyInput], _ ctx: CountdownPhoneContext, _ cfg: CountdownEffectsConfig
    ) -> UInt64? {
        guard let n = ctx.serverNowMs else { return nil }
        var earliest: UInt64?
        func consider(_ moment: UInt64) {
            guard moment > n else { return }
            if let current = earliest {
                if moment < current { earliest = moment }
            } else {
                earliest = moment
            }
        }
        for input in inputs {
            // A pushed card waiting for its server's move: the pass at the end of the wait.
            if let card = input.inheritedCard, card.isPushed, let f = input.fold {
                consider(saturatingAdd(f.startServerMs, CountdownChoices.handoffWaitMs))
            }
            guard let f = input.fold, f.held, f.state == .running else { continue }
            consider(f.endServerMs)
            consider(saturatingAdd(f.endServerMs, cfg.lateReminderGraceMs))
            consider(saturatingAdd(f.endServerMs, cfg.settleAfterMs))
            if f.endServerMs > cfg.minLeadReminderMs { consider(f.endServerMs - cfg.minLeadReminderMs) }
            if f.endServerMs > cfg.minLeadCardMs { consider(f.endServerMs - cfg.minLeadCardMs) }
            if f.endServerMs > cfg.dueWindowMs { consider(f.endServerMs - cfg.dueWindowMs) }
        }
        return earliest
    }

    // MARK: The Three Writers of `rem` + Read-Back Reconcile (`Reducer.swift`, `Effects.swift`, G13)

    /// Resolves open intents and card sightings against the system's current lists: the final fact
    /// wins over an unfinished intent.
    static func reconciled(_ input: CountdownKeyInput, _ ctx: CountdownPhoneContext) -> CountdownReconcileOutput {
        var local = input.local
        var rulesHit: [String] = []

        // Another account's leftovers never count here.
        let ownRequest = input.pendingRequest.flatMap { isForeignAccount($0.accountTag, ctx) ? nil : $0 }
        let ownRow = input.deliveredRow.flatMap { isForeignAccount($0.accountTag, ctx) ? nil : $0 }
        let ownPending = ownRequest != nil && !input.inFlightNotifications.hasRemovalInFlight

        // A stop's removal that is no longer needed or already ran: Plain's own removal.
        if local.stopRemoveOpen && !ownPending && ownRow == nil {
            local.stopRemoveOpen = false
        }

        // A card Plain was ending that is no longer live is Plain's own end, never "gone". Another
        // account's cards on the same key never count.
        let liveIDs = input.liveCards
            .filter { $0.key == input.key && !isForeignAccount($0.accountTag, ctx) }
            .map(\.id)
        let liveSet = Set(liveIDs)
        let ownEnded = Set((local.endingCardIDs + local.stopEndOpen).filter { !liveSet.contains($0) })
        local.seenCardIDs.removeAll { ownEnded.contains($0) }
        local.endingCardIDs.removeAll { !liveSet.contains($0) }
        local.stopEndOpen.removeAll { !liveSet.contains($0) }

        let oldRem = local.rem
        var rem = local.rem
        let fired = firedEvidence(input, ctx)
        switch rem {
        case .arming:
            rem = ownPending ? .armed : fired ? .consumed : .none
        case .removing(let decided):
            // A pending request means the removal never ran: the pass decides again.
            rem = ownPending ? .armed : (decided || fired || local.nseMark) ? .consumed : .none
        case .armed:
            if ownRequest == nil { rem = .consumed }
        case .none:
            if ownPending, let r = ownRequest {
                rem = .armed
                local.remFireServerMs = fireViewServerMs(r, ctx) ?? r.endServerMs
                local.remRedacted = r.redacted
            } else if ownRow != nil {
                // Delivered row read back after Plain recorded its own removal.
                rem = .consumed
            }
        case .consumed:
            break
        }
        if local.nseMark && ownRequest == nil { rem = .consumed }
        if rem != oldRem {
            local.rem = rem
            if oldRem == .armed && rem == .consumed {
                rulesHit.append(CountdownEffectsRule.consumedReadback)
            }
        }

        if let v = local.verificationEndServerMs, let f = input.fold, f.held, f.endServerMs > v {
            local.verificationEndServerMs = f.endServerMs
        }

        if ownRow == nil {
            local.rowAnsweredNothing = false
            local.chatOpened = false
        }

        // What was seen is kept per boot.
        if local.seenBoot != ctx.bootSession {
            local.seenCardIDs = []
            local.seenBoot = ctx.bootSession
        }
        if local.seenCardIDs.contains(where: { id in !liveSet.contains(id) && !local.endingCardIDs.contains(id) }) {
            let oldGone = local.goneBoot
            local.goneBoot = ctx.bootSession
            if oldGone != local.goneBoot {
                rulesHit.append(CountdownEffectsRule.cardGoneForBoot)
            }
            local.seenCardIDs.removeAll { !liveSet.contains($0) }
        }
        for id in liveIDs {
            if !local.seenCardIDs.contains(id) {
                local.seenCardIDs.append(id)
            }
            if local.seenLcByCardID[id] == nil {
                local.seenLcByCardID[id] = ctx.nextLc
            }
        }
        local.seenLcByCardID = local.seenLcByCardID.filter { liveSet.contains($0.key) }

        if local.startIntentCardID != nil { local.startIntentCardID = nil }
        return CountdownReconcileOutput(local: local, changed: local != input.local, rulesHit: rulesHit)
    }

    /// The durable intent, written before a notification call.
    static func recordIntent(
        _ local: inout CountdownLocalState, op: CountdownOpKind, fold: CountdownFoldSnapshot?
    ) {
        switch op {
        case .remAdd(let payload):
            local.rem = .arming(fireServerMs: payload.fireServerMs)
            local.remFireServerMs = payload.fireServerMs
            local.remRedacted = payload.redacted
            if let f = fold { local.verificationEndServerMs = f.endServerMs }
        case .remRemove(_, _, let rb, _, _, _):
            guard local.rem != .consumed else { return }
            local.rem = .removing(decidedConsumed: rb == .consumed)
        case .rowRemove, .cardEnd, .cardStart, .cardRedraw, .cardRetarget:
            return
        }
    }

    /// Records a call's read-back result. An at-once removal (`byOp == false`) records only over
    /// `.armed` (and consumed over `.none`), leaving any open intent to its own op.
    static func recordResult(
        _ local: inout CountdownLocalState, result: CountdownCallResult, byOp: Bool
    ) {
        let old = local.rem
        var new = old
        switch result {
        case .added(let pending, let failed, let fired):
            new = pending ? .armed : failed ? .none : fired ? .consumed : .none
        case .removed(let rb, let fired, let rang):
            let consumed = rb == .consumed || (rb == .fired && fired) || (rb == .rang && rang)
            switch old {
            case .consumed, .arming:
                break
            case .armed:
                new = consumed ? .consumed : .none
            case .removing:
                if byOp { new = consumed ? .consumed : .none }
            case .none:
                // Over `.none`: consumed when decided so, or when it rang.
                if rb == .consumed || rang { new = .consumed }
            }
        }
        guard new != old else { return }
        local.rem = new
    }

    /// True only when both tags are present and differ: an untagged legacy artifact counts as the
    /// current account's, so upgrades clean it up.
    static func isForeignAccount(_ tag: String?, _ ctx: CountdownPhoneContext) -> Bool {
        guard let signedIn = ctx.signedInAccountTag, !signedIn.isEmpty, let tag else { return false }
        return tag != signedIn
    }

    // MARK: Private Helpers

    private static func belongsToSignedInAccount(_ tag: String?, _ ctx: CountdownPhoneContext) -> Bool {
        guard let signedIn = ctx.signedInAccountTag, !signedIn.isEmpty else { return false }
        return tag == signedIn
    }

    private static func saturatingAdd(_ a: UInt64, _ b: UInt64) -> UInt64 {
        let (sum, overflow) = a.addingReportingOverflow(b)
        return overflow ? UInt64.max : sum
    }

    static func makeReminderPayload(
        fold: CountdownFoldSnapshot,
        accountTag: String,
        fireServerMs: UInt64,
        serverNowMs: UInt64,
        redacted: Bool,
        neutral: Bool = false,
        minIntervalMs: UInt64
    ) -> CountdownReminderPayload {
        let rawIntervalMs = fireServerMs > serverNowMs ? fireServerMs - serverNowMs : 0
        let intervalMs = max(rawIntervalMs, minIntervalMs)
        return CountdownReminderPayload(
            id: reminderID(accountTag: accountTag, key: fold.key),
            key: fold.key,
            accountTag: accountTag,
            fireServerMs: fireServerMs,
            intervalSeconds: Double(intervalMs) / 1_000.0,
            redacted: redacted,
            endServerMs: fold.endServerMs,
            // Under Show Previews Never the title is the neutral word too.
            title: neutral ? CountdownWords.countdown : fold.title,
            subtitle: reminderSubtitle(fold, redacted: redacted || neutral),
            body: reminderBody(fold, redacted: redacted || neutral, neutral: neutral),
            isMine: fold.isMine,
            conversationID: fold.conversationID,
            thread: fold.thread,
            senderAccountID: fold.senderAccountID,
            seq: fold.seq
        )
    }
}
