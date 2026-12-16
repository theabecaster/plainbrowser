import MessagesCore
import PlainShared

// Pure countdown effects decision core (docs/research/chat-timer-plan.md §13.3, §13.4, §13.6,
// §13.7; ported line-for-line from Packages/PlainKit/Tests/CountdownModelTests/Model/
// Derived.swift, Effects.swift, Reducer.swift, Rules.swift).
//
// Zero I/O, zero clocks read, zero UIKit/ActivityKit/UserNotifications imports, zero global state.
// Every function is a pure transformation of its input snapshots.

/// Pure decision core for countdown reminders, delivered rows, Live Activities, and App Group
/// records (plan §13.3, §13.4, §13.6, §13.7).
public enum CountdownEffects {
    // MARK: Reminder Identifiers (§13.3; lead ruling 2026-12-13 #6)

    /// Common prefix for all countdown reminder identifiers (`countdown.<accountTag>.<key>` and
    /// legacy `countdown.<key>`).
    public static let reminderIDPrefix = "countdown."

    /// Builds the account-scoped reminder identifier `countdown.<accountTag>.<key>` so two accounts
    /// on one phone never collide (§13.3, lead ruling 2026-12-13 #6).
    public static func reminderID(accountTag: String, key: String) -> String {
        "\(reminderIDPrefix)\(accountTag).\(key)"
    }

    /// Parses either `countdown.<accountTag>.<key>` or the legacy 2-part `countdown.<key>`
    /// identifier so launch and sign-out can recognise and clean up legacy reminders
    /// (§13.3, lead ruling 2026-12-13 #6). Returns `nil` for non-countdown or malformed IDs.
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

    /// Plain's server-to-wall offset in ms: server now as Plain uses it minus the wall clock, or
    /// `nil` before the first server sample this boot (ports `Derived.serverMinusWall`, §13.4, G2).
    static func serverMinusWallMs(_ ctx: CountdownPhoneContext) -> Int64? {
        guard let n = ctx.serverNowMs else { return nil }
        return Int64(clamping: n) &- Int64(clamping: ctx.wallNowMs)
    }

    /// The `staleDate` Plain writes for a server-time end: the end converted to this phone's wall
    /// clock in ms, or `nil` without a clock sample (ports `Derived.staleWallFor`, §13.4, §13.9).
    static func staleWallMs(_ ctx: CountdownPhoneContext, endServerMs: UInt64) -> UInt64? {
        guard let offset = serverMinusWallMs(ctx) else { return nil }
        let (wall, overflow) = Int64(clamping: endServerMs).subtractingReportingOverflow(offset)
        if overflow { return offset < 0 ? UInt64.max : 0 }
        return wall > 0 ? UInt64(wall) : 0
    }

    /// ActivityKit timestamp in Unix seconds for Plain's end of a card: `card.content.stamp` +
    /// 10 years, reading no clock (§13.4 Writers).
    static func endStampSeconds(for card: CountdownCardSnapshot, _ cfg: CountdownEffectsConfig = .default) -> Int64 {
        let (sum, overflow) = card.content.stamp.addingReportingOverflow(cfg.endStampOffsetSeconds)
        return overflow ? Int64.max : sum
    }

    /// The pending request's fire moment as Plain reads it in its own server time (ms), or `nil`
    /// without a clock sample (ports `Derived.fireView`, §13.3).
    static func fireViewServerMs(_ req: CountdownRequestSnapshot, _ ctx: CountdownPhoneContext) -> UInt64? {
        guard let offset = serverMinusWallMs(ctx) else { return nil }
        let (server, overflow) = Int64(clamping: req.fireWallMs).addingReportingOverflow(offset)
        if overflow { return offset > 0 ? UInt64.max : 0 }
        return server > 0 ? UInt64(server) : 0
    }

    /// True when the pending request's fire moment is at or past now, within the due window (2 s),
    /// or explicitly marked `dueOpen` (ports `Derived.due`, §13.3 step 1).
    static func isDue(_ req: CountdownRequestSnapshot, _ ctx: CountdownPhoneContext, _ cfg: CountdownEffectsConfig) -> Bool {
        guard let fv = fireViewServerMs(req, ctx), let n = ctx.serverNowMs else { return false }
        if req.dueOpen || fv <= n { return true }
        return fv - n <= cfg.dueWindowMs
    }

    /// True when iOS holds a pending request and no removal has been submitted for it
    /// (ports `Reducer.pending`, §13.3).
    static func isPending(_ input: CountdownKeyInput) -> Bool {
        input.pendingRequest != nil && !input.inFlightNotifications.hasRemovalInFlight
    }

    /// True when a delivered reminder row belongs to the current account (or legacy untagged) and
    /// not to another signed-in account.
    static func hasOwnDeliveredRow(_ input: CountdownKeyInput, _ ctx: CountdownPhoneContext) -> Bool {
        guard let row = input.deliveredRow else { return false }
        return !isForeignAccount(row.accountTag, ctx)
    }

    /// Read-back evidence that the reminder fired: a delivered row belonging to this account (or
    /// legacy), or a recorded fire moment already at or past server now (ports `Reducer.firedEvidence`,
    /// §13.3 step 1).
    static func firedEvidence(_ input: CountdownKeyInput, _ ctx: CountdownPhoneContext) -> Bool {
        if hasOwnDeliveredRow(input, ctx) { return true }
        guard let n = ctx.serverNowMs, let fire = input.local.remFireServerMs else { return false }
        return fire <= n
    }

    /// True when the pending request was added for an end earlier than the stored fold's end (a +5
    /// stored since) and the countdown is not known to have ended yet (ports `Reducer.earlyFor`,
    /// §13.3 step 4).
    static func earlyFor(_ req: CountdownRequestSnapshot, _ fold: CountdownFoldSnapshot?, _ ctx: CountdownPhoneContext) -> Bool {
        guard let f = fold, f.held else { return false }
        return req.endServerMs < f.endServerMs && (ctx.serverNowMs.map { $0 < f.endServerMs } ?? true)
    }

    /// True when a removal submitted now would take a pending request or an in-flight add with no
    /// removal already queued after them (ports `Effects.removalWouldTake`, §13.9).
    static func removalWouldTake(_ input: CountdownKeyInput) -> Bool {
        guard input.pendingRequest != nil || input.inFlightNotifications.hasAddInFlight else { return false }
        if input.inFlightNotifications.lastCallIsRemoval { return false }
        return true
    }

    /// True when an add is on its way to iOS with no removal queued after it; `unredactedOnly`
    /// restricts to an add carrying message words (ports `Effects.addComing`, §13.9).
    static func addComing(_ input: CountdownKeyInput, unredactedOnly: Bool = false) -> Bool {
        guard !input.inFlightNotifications.lastCallIsRemoval else { return false }
        return unredactedOnly
            ? input.inFlightNotifications.hasUnredactedAddInFlight
            : input.inFlightNotifications.hasAddInFlight
    }

    /// Reminder body text for a countdown: the sender's own reads "You: " so it never reads as a
    /// message from themselves, group recipients see the sender's name, and redacted replaces the
    /// message words with "Countdown" (§4.2, §13.3, §14.8 R17).
    static func reminderBody(_ fold: CountdownFoldSnapshot, redacted: Bool, neutral: Bool = false) -> String {
        // Show Previews Never: the neutral word only, no name of anyone.
        if neutral { return CountdownWords.countdown }
        let words = redacted ? CountdownWords.countdown : fold.label
        if fold.isMine { return CountdownWords.you + ": " + words }
        return fold.isGroup ? fold.senderName + ": " + words : words
    }

    /// Reminder subtitle text: the sender's names who is in unless redacted; recipients read "Now"
    /// (§4.2, §13.3, `SenderPhone`).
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

    /// A reminder carries no words for a hidden message, and none under Show Previews Never
    /// (owner's rule, 2026-12-15: under Never nothing of the message is written).
    static func reminderRedacted(_ fold: CountdownFoldSnapshot, _ ctx: CountdownPhoneContext) -> Bool {
        fold.isHidden || previewsNever(ctx)
    }

    /// Computes the App Group record for one held countdown (ports `Derived.computeRecord`, §13.4,
    /// §14.8 R17, G9). The words and the sender's face follow Show Previews, as a notification's
    /// preview does: Always, shown; When Unlocked, written and marked to show only while the phone
    /// is unlocked (`CountdownCardFace.sensitive`); Never, none. A hidden message never has them.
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

    /// The record without its words and face (Show Previews Never, with no fold to compute from).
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
    /// its server to move it to the replacing countdown, that countdown's (with its end).
    static func recordContent(_ input: CountdownKeyInput, _ ctx: CountdownPhoneContext, rev: Int) -> CountdownRecordContent? {
        if let shown = input.recordFold {
            var r = withEnd(computeRecord(shown, ctx, rev: rev), shown)
            r.shownEndServerMs = shown.endServerMs
            return r
        }
        return input.fold.map { withEnd(computeRecord($0, ctx, rev: rev), $0) }
    }

    /// A record the notification extension wrote that Plain has not been able to read yet: no
    /// fold for it, no stop (chat left or deleted, sender blocked, a stop of the key), not over,
    /// and no full read of the queue since Plain first saw it (`recordSeenLc`). Its
    /// push-to-start card can come before the message, so it is kept, not deleted; once a full
    /// read passes it with no fold, or any stop, it goes at once (lead, 2026-12-16).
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

    /// The record with its end and sender (for the deletion at the next run once it is over, and
    /// the extension's replace), from the fold it shows; written with every record Plain writes.
    static func withEnd(_ record: CountdownRecordContent, _ fold: CountdownFoldSnapshot) -> CountdownRecordContent {
        var r = record
        r.overServerMs = CountdownRecordContent.overServerMs(endServerMs: fold.endServerMs)
        r.senderID = fold.senderAccountID.lowercased()
        r.extendSeqs = []
        return r
    }

    /// True when the stored App Group record matches the newly computed record ignoring `rev`
    /// (ports `Derived.recordMatches`, §13.4). Default `offsetToleranceMs` is 0 (exact model
    /// equality); `cardStep` passes `cfg.dueWindowMs` per §13.4's 2 s redraw rule.
    static func recordMatches(
        _ input: CountdownKeyInput, _ ctx: CountdownPhoneContext, offsetToleranceMs: Int64 = 0
    ) -> Bool {
        guard let r = input.record, let desired = recordContent(input, ctx, rev: r.rev) else { return false }
        // Not its end (`overServerMs`, not drawn): a change of end alone writes nothing; the
        // extension moves it at each +5, and any write for another reason carries the fold's.
        return r.matchesIgnoringRev(desired, offsetToleranceMs: offsetToleranceMs)
    }

    /// What a card's view draws right now: `nil` (generic) when locked or without a record, else
    /// the stored record with `buttons` forced off once `wallNowMs >= staleWallMs` (ports
    /// `Derived.render` and `Derived.renderCard`, §13.4, §13.9).
    public static func renderCard(
        record: CountdownRecordContent?, unlocked: Bool, wallNowMs: UInt64, staleWallMs: UInt64?
    ) -> CountdownRecordContent? {
        guard unlocked, var r = record else { return nil }
        if let stale = staleWallMs, wallNowMs >= stale { r.buttons = false }
        return r
    }

    /// True when `card` already draws what `renderCard` produces now (ports the draw comparison
    /// in `Effects.effectWork(.redraw)` and `Effects.cardStep` against `Derived.renderCard`, §13.4).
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

    /// True when an account is signed in and no sign-out intent is open for it (ports
    /// `Derived.signedInR`, §13.6).
    static func signedIn(_ ctx: CountdownPhoneContext) -> Bool {
        guard let tag = ctx.signedInAccountTag, !tag.isEmpty,
              !CountdownAccountEffectsStore.isWildcardSignOutTag(tag)
        else { return false }
        return ctx.signOutOpenForAccountTag != tag
    }

    /// True when an artifact tagged with `artifactAccountTag` (card, pending reminder, delivered
    /// row, or App Group record) is targeted for removal by `signOutTag`. For the fail-closed
    /// wildcard `*` (recorded when the signing-out account's tag could not be computed), every
    /// artifact that does not belong to `signedInAccountTag` matches (L2 r2 F4a / #5).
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

    /// Running on this phone: held, state `.running`, sampled clock, and `serverNow < end` (ports
    /// `Derived.running`, §13.6, G2).
    static func running(_ fold: CountdownFoldSnapshot?, _ ctx: CountdownPhoneContext) -> Bool {
        guard let f = fold, f.held, f.state == .running, let n = ctx.serverNowMs else { return false }
        return n < f.endServerMs
    }

    /// Not known to have ended: held, state `.running`, and either unsampled or `serverNow < end`
    /// (ports `Derived.notEnded`, §13.6, G2).
    static func notEnded(_ fold: CountdownFoldSnapshot?, _ ctx: CountdownPhoneContext) -> Bool {
        guard let f = fold, f.held, f.state == .running else { return false }
        guard let n = ctx.serverNowMs else { return true }
        return n < f.endServerMs
    }

    /// Signed in, held, running state, not blocked/deleted/void/history-incomplete, current member,
    /// and (for sender's own countdown) sender never left (ports `Derived.answerable` &
    /// `Reducer.senderWants`, §13.6, P16, R40).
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

    /// Effective answer derived exclusively via `CountdownOrder` (§13.2).
    static func resolvedEffectiveAnswer(_ fold: CountdownFoldSnapshot) -> CountdownAnswer? {
        CountdownOrder.effective(actions: fold.orderState.actions, fold: fold.orderState.fold).answer.countdownAnswer
    }

    /// Selection derived exclusively via `CountdownOrder` (§13.7).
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

    /// Lift predicate derived exclusively via `CountdownOrder.lifted` (G11).
    static func resolvedLifted(_ fold: CountdownFoldSnapshot) -> Bool {
        CountdownOrder.lifted(
            cutLc: fold.orderState.cutLc,
            actions: fold.orderState.actions,
            fold: fold.orderState.fold
        )
    }

    /// `Answerable` and not suppressed by a leave/block cut without a lift (ports
    /// `Derived.eligible`, §13.6, G11).
    static func eligible(_ fold: CountdownFoldSnapshot?, _ ctx: CountdownPhoneContext) -> Bool {
        guard let f = fold else { return false }
        return answerable(f, ctx) && resolvedLifted(f)
    }

    /// Effective answer is In or Late, or sender's own countdown, with no local stop holding
    /// (ports `Derived.asked`, §13.6).
    static func asked(_ fold: CountdownFoldSnapshot?, _ local: CountdownLocalState) -> Bool {
        guard let f = fold, !CountdownOrder.stopActive(local: local) else { return false }
        if f.isMine { return true }
        return resolvedEffectiveAnswer(f)?.asksForReminder ?? false
    }

    /// `Eligible` and `Asked`; a sender's provisional (unaccepted) countdown never wants a reminder
    /// (ports `Derived.wants` & `Reducer.senderWants`, §13.6).
    static func wants(_ fold: CountdownFoldSnapshot?, _ local: CountdownLocalState, _ ctx: CountdownPhoneContext) -> Bool {
        guard let f = fold else { return false }
        if f.isMine && f.provisional { return false }
        return eligible(f, ctx) && asked(f, local)
    }

    /// `Wants`, notifications authorized, clock sampled (G2), reminder not consumed, running with
    /// at least `minLeadReminderMs` left (ports `Derived.armable`, §13.6).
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

    /// True when a seen card of this countdown vanished without Plain's end in the current boot
    /// session only (ports `Derived.gone`, §13.4 rows 11–12, lead ruling 2026-12-13 #3).
    static func gone(_ local: CountdownLocalState, _ ctx: CountdownPhoneContext) -> Bool {
        local.goneBoot == ctx.bootSession
    }

    /// True before `end + settleAfterMs`, or while unsampled (ports `Derived.beforeSettle`, §13.6).
    static func beforeSettle(
        _ fold: CountdownFoldSnapshot?, _ ctx: CountdownPhoneContext, _ cfg: CountdownEffectsConfig
    ) -> Bool {
        guard let f = fold else { return false }
        guard let n = ctx.serverNowMs else { return true }
        return n < saturatingAdd(f.endServerMs, cfg.settleAfterMs)
    }

    /// Keeps a live card (local or pushed): `Eligible`, effective answer not Can't, no stop mark,
    /// `Asked` or pushed in an unmuted chat, not gone this boot, and before settle (or before
    /// provisional end for an unaccepted sender card) (ports `Derived.cardKept` &
    /// `Reducer.senderCardWork`, §13.6).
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

    /// Live cards of this countdown belonging to the signed-in account (ports `Derived.cardsOfR`,
    /// §13.4).
    static func cardsForSignedInAccount(_ input: CountdownKeyInput, _ ctx: CountdownPhoneContext) -> [CountdownCardSnapshot] {
        guard let tag = ctx.signedInAccountTag, !tag.isEmpty else { return [] }
        return input.liveCards.filter { $0.key == input.key && $0.accountTag == tag }
    }

    /// True when the signed-in account has left this countdown's conversation, known from either
    /// the conversation-level `conversationLeft` input (valid for unheld keys too) or the fold's
    /// membership / `senderLeft` flags (§13.4 row 8left, lead ruling 2026-12-13).
    static func conversationLeft(_ input: CountdownKeyInput) -> Bool {
        if input.conversationLeft { return true }
        guard let f = input.fold else { return false }
        return !f.member || (f.isMine && f.senderLeft)
    }

    /// True when `!held` yet durable facts already prove this countdown's artifacts must end at
    /// once via Row 7 (`13.4#7`, model `Derived.answerable` `!f.deleted && !blocked`) without
    /// waiting for a queue drain under Row 8: the conversation was deleted or the sender is
    /// blocked.
    static func isFoldGoneStop(_ input: CountdownKeyInput) -> Bool {
        guard input.fold?.held != true else { return false }
        return input.conversationDeleted || input.senderBlocked
    }

    /// Plain may start a local card: `CardKept(pushed: false)`, sampled clock (G2), running with at
    /// least `minLeadCardMs` left, foreground, Live Activities enabled, not refused since last
    /// foreground, no card of this countdown live, and fewer than `maxActivities` cards live on the
    /// phone (ports `Derived.cardStartable`, §13.6).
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
    /// (directly, or through others replaced in turn), so the same Live Activity changes in place
    /// to `b` (owner, 2026-12-15: "it's not a new activity at that point just update the one we
    /// had running with the new values"), or nil when the card ends as before. Both held, `b`
    /// running with no card of its own, neither stopped, left, deleted or blocked, and `b` keeping
    /// a card of that origin. A pushed card goes first: Plain keeps it and the server moves it
    /// (its channel goes to `b` and one update names `b`), or ends it where it cannot (then `b`'s
    /// own pushed card comes, and this one is no longer handed). Else a verified local card, which
    /// Plain moves itself (`cardRetarget`).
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

    /// A countdown that its sender's next one in the chat may take the card of: replaced while it
    /// ran, or past zero (its card shows Now until settle; TestFlight b84: the owner saw a second
    /// card when the next one came 76 s after zero). Never one still running, one unsent, nor one
    /// cancelled: its card ends at the cancel (on the phone and by the server's end push), so the
    /// server never hands it on and neither does Plain.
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

    /// What this countdown's effects should be right now, from durable facts and the clock only
    /// (ports `Effects.desired`, §13.3, §13.4, §13.6, plus lead rulings #1–#4).
    ///
    /// Never ends a pushed card for a time mismatch against the fold (model L8, lead ruling #1).
    /// Includes the explicit outside-the-model rule `edit.deliveredRowGoes` for edited message
    /// words on a delivered reminder row (lead ruling #2).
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

        // The reminder (§13.3): priority order matches `Effects.desired` line-for-line.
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

        // The delivered row (§13.3 "Delivered rows", `Effects.desired`).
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
                // Outside the executable model (lead ruling 2026-12-13 #2): remove a delivered
                // reminder row when the countdown message's words were edited.
                d.rowGoesRule = CountdownEffectsRule.editDeliveredRowGoes
            }
        }

        guard cards else { return d }

        // Cards (§13.4 step 3, in its exact priority order; L8: never ends a pushed card for its time).
        var endedIDs = Set<String>()
        func appendEnd(_ id: String, _ rule: String) {
            if endedIDs.insert(id).inserted {
                d.ends.append(CountdownDesired.CardEnd(id: id, rule: rule))
            }
        }

        // Row 8a: missing/wrong account, signed out, or stop active on this countdown.
        for c in input.liveCards where !belongsToSignedInAccount(c.accountTag, ctx) || (c.key == input.key && CountdownOrder.stopActive(local: input.local)) {
            appendEnd(c.id, CountdownEffectsRule.cardWrongAccountOrStop)
        }

        // Row 8left (lead ruling 2026-12-13): a card (pushed or local, stray or not) for a
        // conversation the signed-in account has left ends at the first pass with no wait for a
        // read or check, winning over row 8's keep-until-read and over row 7.
        if conversationLeft(input) {
            for c in input.liveCards where belongsToSignedInAccount(c.accountTag, ctx) {
                appendEnd(c.id, CountdownEffectsRule.cardConversationLeft)
            }
        }

        let foldGoneStop = isFoldGoneStop(input)

        // Row 8: an unmatched pushed card is kept until a queue read that began after Plain first
        // saw it has reached the head (`fullReadLc >= seenLc`; model `Effects.swift:208`).
        // Deleted conversations and blocked senders belong to Row 7 (`13.4#7`) and never wait for
        // a drain.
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

        // Row 3: local card under a pushed one. Row 14: duplicate pushed card (model order by id).
        if !pushed.isEmpty, let l = local.first {
            appendEnd(l.id, CountdownEffectsRule.cardLocalUnderPushed)
        }
        if pushed.count > 1 {
            appendEnd(pushed[1].id, CountdownEffectsRule.cardSecondPushed)
        }
        // One local card per countdown: end any extra a start storm left behind.
        if pushed.isEmpty, local.count > 1 {
            for extra in local.dropFirst() {
                appendEnd(extra.id, CountdownEffectsRule.cardSecondLocal)
            }
        }

        // Row 7: CardKept fails (unmatched pushed cards belong to row 8; held cards, deleted or
        // blocked unheld pushed cards, and all local cards need CardKept, matching
        // `Derived.answerable` and `Properties.swift`).
        if !mine.isEmpty {
            let keptPushed = (held || foldGoneStop) ? cardKept(input, pushed: true, ctx, cfg) : true
            let keptLocal = cardKept(input, pushed: false, ctx, cfg)
            for c in mine where !(c.isPushed ? keptPushed : keptLocal) && c.id != input.handoffCardID {
                appendEnd(c.id, CountdownEffectsRule.cardNotKept)
            }
        }

        // Past zero, and the sender's next countdown in this chat has its own card now: this
        // one's card ends at once, not at settle (TestFlight b84). Only once that card
        // is there, so a next countdown that cannot have one leaves this card as it was.
        if input.successorHasCard, let f, f.replacedByKey != nil, superseded(f, ctx) {
            for c in mine where c.id != input.handoffCardID {
                appendEnd(c.id, CountdownEffectsRule.cardSuperseded)
            }
        }

        // Unverified local cards (§13.4 Stamps).
        for c in local where !input.local.verifiedCardIDs.contains(c.id) {
            appendEnd(c.id, CountdownEffectsRule.cardUnverifiedEnded)
        }

        // A replaced countdown's local card moves here; a pushed one waits for its server's update
        // (this countdown's record is written first, so the moved card shows it at once).
        if mine.isEmpty, let inherited = input.inheritedCard, !inherited.isPushed {
            d.retarget = inherited
        }
        d.start = cardStartable(input, totalLiveCards: totalLiveCards, ctx, cfg)
        d.needRecord = held && (!mine.isEmpty || d.start || input.inheritedCard != nil)
        return d
    }

    /// One diff for every trigger: compares `desired` with what the system holds and returns the
    /// next unit of work (ports `Effects.effectWork`, §13.3, §13.4, §13.7, §13.9).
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
            // Sign-out's open intent (§13.3 Sign-out; L2 r2 F4a): removals (including legacy 2-part
            // IDs and fail-closed wildcard cleanups), then cards.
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

    /// Removals owed at once without acquiring the effect lock (ports `Effects.owedAtOnce`, §13.9).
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
                // A request pending under consumed while an add's callback awaits its second check
                // is left to that post-add check.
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

    /// A local stop's open intents: its removal, then its card ends (ports `Effects.stopStep`,
    /// §13.7). With `.owned` (lock deadline), removes without the lock including an in-flight add.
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

    /// Reminder work for the serial pass: delivered row removal, add, removal, budget eviction, and
    /// replace / late-grace replace (ports `Effects.reminderStep`, §13.3 steps 2–4).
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
            // Nothing pending: arm for the end with the words as they are now (§13.3 step 3).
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
            // No sample (G2): no replace and no budget eviction; unredacted hidden words still go.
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
                // Late grace (§13.3 step 4): ring once at the next moment within grace, else remove
                // as consumed. Checked before budget eviction so past-grace consumes properly.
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
            // Before the end: replace when fire time moved beyond tolerance or words/names changed;
            // a due request is left untouched unless it would ring early.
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

    /// Live Activity work for the serial pass: ends, record write/delete, local start, local
    /// retime, redraw, and staleDate drift update (ports `Effects.cardStep` and
    /// `Reducer.appStep(.update)`, §13.4 steps 3–7, L8).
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
        // Delete own record once no card is live (`Effects.swift:362`), and always delete a
        // leftover foreign-account record immediately even while an own unmatched pushed card
        // waits for a drain (`Properties.swift:245-250` `signedOutClean`, G12).
        if !desired.needRecord, let existing = input.record,
           mine.isEmpty || !belongsToSignedInAccount(existing.accountTag, ctx),
           !keepsUnreadRecord(input, ctx) {
            return .deleteRecord(key: input.key)
        }
        // The replaced countdown's card changes in place to this one (its record is written first).
        if let c = desired.retarget, input.fold != nil {
            return .begin(.cardRetarget(key: input.key, fromKey: c.key, cardID: c.id), rule: CountdownEffectsRule.cardRetarget)
        }
        // A record kept with no fold to compute from (an unmatched pushed card waiting for a
        // drain, a store read that failed) loses its words and face once Show Previews is Never,
        // and its card is redrawn without them.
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
        // Row 5: retime local cards only — never rewrite a pushed card's `e` or `z` (model L8).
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
        // Row 4: redraw cards whose drawn state differs from the current record or that await launch redraw.
        for c in mine where !cardDrawsCurrentRecord(c, input, ctx) || input.redrawPendingCardIDs.contains(c.id) {
            let stale = staleWallMs(ctx, endServerMs: c.content.endServerMs) ?? c.staleWallMs ?? c.content.endServerMs
            let stamp = c.isPushed ? c.appliedStamp : c.content.stamp
            return .begin(
                .cardRedraw(key: input.key, cardID: c.id, content: c.content, stamp: stamp, staleWallMs: stale),
                rule: CountdownEffectsRule.cardRedraw
            )
        }
        // Stale date follows Plain's server-to-wall offset (clock jump or new sample, §13.9).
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

    /// Selects the keys allowed to hold a pending reminder within `cfg.reminderBudget` (20):
    /// due requests always rank first and keep their place, then remaining pending and armable
    /// countdowns ranked by soonest `endServerMs` with ties broken by smaller `key`
    /// (§13.3 step 3, `Rules.reminder` row 4). Without a clock sample (G2), all surviving pending
    /// requests keep their place and nothing new is added.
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

        // G2: without a clock sample, no new reminder is added and pending requests are never
        // evicted for budget.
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

    /// Picks the next local card to end when more than `cfg.maxActivities` (2) cards are live on
    /// this phone: ends **local** cards only (latest `endServerMs` first, ties by greater `key`,
    /// then greater `cardID`), and **never** ends a pushed card for room (§13.4 row 9, `Rules.card`
    /// row 9). Returns `nil` if at or below room, or if no local card exists.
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

    /// Ranks `cardStartable` keys by soonest `endServerMs` (ties by smaller `key`), capped to the
    /// free Live Activity slots remaining below `cfg.maxActivities` (§13.6 `CardStartable`).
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

    /// Earliest future server-time boundary in ms (strictly greater than `ctx.serverNowMs`) across
    /// `inputs`: `end`, `end + grace`, `end + settle`, `end - minLeadReminder`, `end - minLeadCard`,
    /// `end - dueWindow`. Returns `nil` without a clock sample (G2) or if no boundary lies ahead.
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

    /// Resolves open intents (`stopRemoveOpen`, `endingCardIDs`, `stopEndOpen`, `rem`,
    /// `startIntentCardID`) and card sightings (`seenBoot`, `seenCardIDs`, `goneBoot`,
    /// `seenLcByCardID`) against the system's current lists, final fact first (ports
    /// `Reducer.reconciled` and `Reducer.appStep(.reconcile)`, §13.3, §13.4 steps 1–2, G13).
    static func reconciled(_ input: CountdownKeyInput, _ ctx: CountdownPhoneContext) -> CountdownReconcileOutput {
        var local = input.local
        var rulesHit: [String] = []

        // Ignore another signed-in account's leftover notifications when reconciling this account's `rem`.
        let ownRequest = input.pendingRequest.flatMap { isForeignAccount($0.accountTag, ctx) ? nil : $0 }
        let ownRow = input.deliveredRow.flatMap { isForeignAccount($0.accountTag, ctx) ? nil : $0 }
        let ownPending = ownRequest != nil && !input.inFlightNotifications.hasRemovalInFlight

        // A stop's removal that is no longer needed or already ran: Plain's own removal.
        if local.stopRemoveOpen && !ownPending && ownRow == nil {
            local.stopRemoveOpen = false
        }

        // A card Plain was ending (its own end or a stop's) that is no longer live is Plain's own
        // end, never gone (G13: final fact wins over the unfinished intent). Ignore foreign-account
        // cards on the same key so another account's leftover card never pollutes `seenCardIDs`,
        // `seenLcByCardID`, or `goneBoot` (G12, L2 r1 F2).
        let liveIDs = input.liveCards
            .filter { $0.key == input.key && !isForeignAccount($0.accountTag, ctx) }
            .map(\.id)
        let liveSet = Set(liveIDs)
        let ownEnded = Set((local.endingCardIDs + local.stopEndOpen).filter { !liveSet.contains($0) })
        local.seenCardIDs.removeAll { ownEnded.contains($0) }
        local.endingCardIDs.removeAll { !liveSet.contains($0) }
        local.stopEndOpen.removeAll { !liveSet.contains($0) }

        // Reminder read-back (the third writer of `rem`, §13.3).
        let oldRem = local.rem
        var rem = local.rem
        let fired = firedEvidence(input, ctx)
        switch rem {
        case .arming:
            rem = ownPending ? .armed : fired ? .consumed : .none
        case .removing(let decided):
            // Final fact first (G13): pending request means the removal never ran; pass decides again.
            rem = ownPending ? .armed : (decided || fired || local.nseMark) ? .consumed : .none
        case .armed:
            if ownRequest == nil { rem = .consumed }
        case .none:
            if ownPending, let r = ownRequest {
                rem = .armed
                local.remFireServerMs = fireViewServerMs(r, ctx) ?? r.endServerMs
                local.remRedacted = r.redacted
            } else if ownRow != nil {
                // Delivered row read back after Plain recorded its own removal (R1(1)); consumed (G8).
                rem = .consumed
            }
        case .consumed:
            break
        }
        // An NSE mark consumes the reminder (§13.3, the extension's removals).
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

        // Delivered row gone clears row-scoped flags (`Reducer.swift` + plan §1.4).
        if ownRow == nil {
            local.rowAnsweredNothing = false
            local.chatOpened = false
        }

        // Cards (§13.4 steps 1 and 2: per-boot seen list, rows 11–12).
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

    /// Writer (a) of `rem`: durable intent written before issuing a notification call
    /// (ports `Effects.recordIntent`, §13.3, G13).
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

    /// Writer (b) of `rem`: records a call's read-back result. An at-once removal (`byOp == false`)
    /// records over `.armed` only (and consumed over `.none`), leaving any open intent to its own
    /// op (ports `Effects.recordResult`, §13.3, G13).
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
                // A removal over `.none` consumes when decided consumed or it rang (G8).
                if rb == .consumed || rang { new = .consumed }
            }
        }
        guard new != old else { return }
        local.rem = new
    }

    /// True only when both tags are present and name different accounts (legacy `nil` tags are
    /// reconciled with the current session so upgrades clean them up safely).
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
            // Under Show Previews Never the title is the neutral word too: no group or name.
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
