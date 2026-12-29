#if os(iOS)
import BrowserCore
import Foundation
import Intents
import MessagesCore
import PlainShared
import UniformTypeIdentifiers
import UserNotifications

/// Turns a decision into what iOS shows (notifications spec §5 to §8): the content, the
/// communication intent with the sender's name and avatar, and, with the filtering entitlement,
/// the removal of rows. Used by the `PlainNotifications` extension only.
public enum NotificationPresenter {
    private struct ProcessDependencies: Sendable {
        var environment: MessagesSharedEnvironment? = nil
        var secrets: (any SecretStore)? = nil
        var fetch: NotificationProcessor.Fetch? = nil
        var nowMs: (@Sendable () -> UInt64)? = nil
        /// The request's record gate: the extension closes it when it hands the notification
        /// back, on either path (its expiry included), so no record write runs after.
        var gate: CountdownWriteGate? = nil
        #if DEBUG
        var testCenter: TestCenter? = nil
        #endif
    }

    /// The whole of the extension's work for one push: read the shared Keychain and the snapshot,
    /// decide, and build what iOS shows.
    public static func process(
        _ original: UNNotificationContent,
        environment: MessagesSharedEnvironment? = nil,
        gate: CountdownWriteGate? = nil
    ) async -> UNNotificationContent {
        await runProcess(original, ProcessDependencies(environment: environment, gate: gate))
    }

    #if DEBUG
    static func process(
        _ original: UNNotificationContent,
        environment: MessagesSharedEnvironment?,
        secrets: (any SecretStore)? = nil,
        fetch: NotificationProcessor.Fetch? = nil,
        nowMs: (@Sendable () -> UInt64)? = nil,
        testCenter: TestCenter?
    ) async -> UNNotificationContent {
        await runProcess(
            original,
            ProcessDependencies(
                environment: environment,
                secrets: secrets,
                fetch: fetch,
                nowMs: nowMs,
                testCenter: testCenter
            )
        )
    }
    #endif

    private static func runProcess(
        _ original: UNNotificationContent,
        _ deps: ProcessDependencies
    ) async -> UNNotificationContent {
        guard NotificationProcessor.info(userInfo: original.userInfo) != nil else {
            if NotificationChoices.isAccountUpdate(category: original.categoryIdentifier, userInfo: original.userInfo) {
                // Signed out on this device: Plain's quiet signed-out row, as for any push.
                if let environment = deps.environment ?? MessagesSharedEnvironment.current() {
                    let secrets = deps.secrets ?? KeychainSecretStore.make(configuration: environment.keychain, process: .appExtension)
                    let gate = NotificationProcessor(secrets: secrets, files: environment.files, fetch: { _ in nil })
                    return accountUpdate(original, processor: gate)
                }
                return accountUpdate(original)
            }
            return original
        }
        guard let environment = deps.environment ?? MessagesSharedEnvironment.current() else { return unopened(original) }
        let startedAt = ContinuousClock.now
        let secrets = deps.secrets ?? KeychainSecretStore.make(configuration: environment.keychain, process: .appExtension)
        // What a killed extension left behind goes first, whatever this push is.
        NotificationPictureLoad.sweep(NotificationPictureLoad.folder)
        // The session the push is judged under; the picture's wait is checked against it.
        let rawSession = MessagesSessionFile.read(environment.files.session)
        let session = rawSession?.isGenerationExhausted == true ? nil : rawSession
        // Per-push snapshot cache keyed by file `stat` + `session`, so `removeRevealing`, `decide`,
        // and `stillShows` rechecks don't re-read, re-HMAC, or re-parse `trust.snapshot` 4–5 times.
        let snapshotCache = SnapshotCache(reuseKeyWithinInstance: true)
        // Rows an earlier push left that show what their chat hides now (a Hide or Hide Media
        // from any device, here or synced): judged on every run, before this push's own work.
        #if DEBUG
        let usesTestCenter = deps.testCenter != nil
        #else
        let usesTestCenter = false
        #endif
        if !usesTestCenter {
            await removeRevealing(files: environment.files, secrets: secrets, session: session, cache: snapshotCache)
        }
        let processor = NotificationProcessor(
            secrets: secrets,
            files: environment.files,
            fetch: deps.fetch ?? QueueRowFetch.live(api: environment.api, secrets: secrets),
            nowMs: deps.nowMs ?? { UInt64(max(0, Date().timeIntervalSince1970 * 1000)) },
            snapshotCache: snapshotCache
        )
        let decision = await processor.decide(
            userInfo: original.userInfo,
            presentation: PushPresentation(sound: original.sound != nil, passive: original.interruptionLevel == .passive)
        )
        let accountTag: String? = if let session, session.signedIn, let accountID = session.accountID {
            CountdownAccountTag.make(account: accountID, readingFrom: secrets)
        } else {
            nil
        }
        let originAccount = session?.signedIn == true ? session?.accountID?.uuidString : nil
        #if DEBUG
        let shown = await content(
            for: decision, original: original, files: environment.files,
            picture: NotificationPictureLoad.live(api: environment.api, token: { processor.validatedSessionToken(for: session) }),
            originAccount: originAccount,
            recheck: { processor.stillShows($0, session: session) },
            isSignedOut: { processor.isSessionSignedOut },
            accountTag: accountTag,
            testCenter: deps.testCenter
        )
        #else
        let shown = await content(
            for: decision, original: original, files: environment.files,
            picture: NotificationPictureLoad.live(api: environment.api, token: { processor.validatedSessionToken(for: session) }),
            originAccount: originAccount,
            recheck: { processor.stillShows($0, session: session) },
            isSignedOut: { processor.isSessionSignedOut },
            accountTag: accountTag
        )
        #endif
        // Signed out while the push was opened (its fetch, its picture): badge 0 and nothing of
        // the account, as if it had come after.
        if decision != .untouched, processor.isSessionSignedOut {
            return signedOut(original)
        }
        // A cancel marks and removes the pending reminder it is about, and a newer countdown
        // those of its sender's own countdowns it replaces in that chat (chat-timer-plan §13.3
        // "The extension's removals"; owner, 2026-12-15); a `+5` extension never removes one:
        // mark first, remove outside the shared effect lock, then remove again under it (or
        // without it at the deadline).
        if case .show(let plan) = decision, let countdown = plan.countdown, CountdownNSERemoval.mayRemoveReminders(countdown) {
            let removal = environment.countdownRemoval ?? .live()
            // Keep fetch + picture + effect-lock wait within the extension's ~30 s budget
            // (`serviceExtensionTimeWillExpire`).
            let budget: Duration = .seconds(NotificationChoices.fetchTimeout + NotificationChoices.pictureTimeout)
                + .milliseconds(Int64(clamping: CountdownChoices.nseEffectLockDeadlineMs))
            await CountdownNSERemoval.remove(
                for: plan,
                accountTag: accountTag,
                nseFiles: removal.nseFiles,
                lock: removal.lock,
                remover: removal.remover,
                wallNowMs: removal.wallNowMs(),
                deadline: startedAt + budget
            )
            if processor.isSessionSignedOut {
                return signedOut(original)
            }
        }
        // Last, so it can never hold the notification up: the countdown card's record for a
        // closed Plain, the account's records that are over, cancelled or replaced deleted, and
        // under Show Previews Never the words off every record (bounded).
        if decision != .untouched {
            let plan: NotificationPlan? = if case .show(let p) = decision { p } else { nil }
            await writeCountdownCard(
                plan: plan, accountTag: accountTag, session: session, environment: environment, processor: processor,
                deadline: startedAt + .seconds(NotificationChoices.countdownRecordDeadlineSeconds),
                gate: deps.gate ?? CountdownWriteGate()
            )
        }
        return shown
    }

    /// Runs `CountdownNSERecord.apply` on its own task, waits for it at most
    /// `CountdownChoices.nseRecordBudgetMs`, and lets a running Plain know when it changed a
    /// record (it redraws the card; the extension cannot, it sees no Live Activities).
    private static func writeCountdownCard(
        plan: NotificationPlan?, accountTag: String?, session: MessagesSessionFile?, environment: MessagesSharedEnvironment,
        processor: NotificationProcessor, deadline: ContinuousClock.Instant, gate: CountdownWriteGate
    ) async {
        #if os(iOS)
        let deps = environment.countdownRemoval ?? .live()
        #else
        guard let deps = environment.countdownRemoval else { return }
        #endif
        guard let store = deps.recordStore, let accountTag, let session, session.signedIn, session.accountID != nil else { return }
        let files = environment.files
        let signal = environment.countdownRecordNotification
        let nseFiles = deps.nseFiles
        let previews = deps.previews
        let wallNowMs = deps.wallNowMs()
        // Checked again with the record lock held: the same session (account, device and
        // generation) is signed in, and for a write, the plan still shows (the chat, a sender
        // not blocked, nothing hidden or Hide Media since), with a fresh trust snapshot.
        let sameSession: @Sendable () -> Bool = { processor.activeSessionGate() == .active(session) }
        let stillShows: @Sendable () -> Bool = { plan.map { processor.stillShows($0, session: session) } ?? false }
        let marked: @Sendable () -> Set<String> = { nseFiles.markedKeys(accountTag: accountTag) }
        // The wait never passes the extension's own deadline (the notification is ready and
        // waits on nothing else).
        let budget = Duration.milliseconds(Int64(clamping: CountdownChoices.nseRecordBudgetMs))
        let bound = min(deadline, ContinuousClock.now + budget)
        let done = CountdownNSERecordDone()
        Task.detached(priority: .userInitiated) {
            let outcome = await CountdownNSERecord.apply(
                plan: plan, accountTag: accountTag, store: store, gate: gate, previews: previews,
                sameSession: sameSession, stillShows: stillShows, markedKeys: marked, avatars: files.avatars,
                wallNowMs: wallNowMs, lockWait: budget
            )
            if outcome != .nothing { DarwinNotification.post(signal) }
            done.finish()
        }
        while !done.isDone, ContinuousClock.now < bound {
            try? await Task.sleep(for: .milliseconds(25))
        }
        // Never hand the notification back while the record lock may be held (SharedFileLock):
        // closing the gate waits only for a write already inside it (milliseconds of file work);
        // after that the task writes nothing and takes the lock no more. A settings read it is
        // still waiting on holds nothing.
        gate.close()
    }

    static func accountUpdate(_ original: UNNotificationContent, processor: NotificationProcessor) -> UNNotificationContent {
        if processor.isSessionSignedOut {
            return signedOut(original)
        }
        return accountUpdate(original)
    }

    /// The moderation push (api §12b) shows only Plain's generic words, whatever came with it:
    /// no title, subtitle, picture or other text reaches the lock screen. Its key's words, in the
    /// phone's language, never a body the payload carried beside the key.
    static func accountUpdate(_ original: UNNotificationContent) -> UNNotificationContent {
        guard let c = original.mutableCopy() as? UNMutableNotificationContent else { return original }
        c.title = ""
        c.subtitle = ""
        c.body = Bundle.main.localizedString(forKey: NotificationChoices.accountUpdateKey, value: nil, table: nil)
        c.attachments = []
        return c
    }

    /// What shows when the push cannot be opened in time or at all: "New message", passive and
    /// silent, in the server's row (§6 "Lower, never raise"). A push that is not Messages' is
    /// left as sent.
    public static func unopened(_ original: UNNotificationContent) -> UNNotificationContent {
        guard let info = NotificationProcessor.info(userInfo: original.userInfo),
              info.k == .messages || info.k == .mentions || info.k == .request,
              let c = original.mutableCopy() as? UNMutableNotificationContent
        else { return original }
        // A friend request the extension could not open keeps the server's row, its sound and level
        // too, with its words in the phone's language (the server sends them in English).
        if info.k == .request {
            c.body = NotificationChoices.requestGenericBody
            return c
        }
        c.title = ""
        c.subtitle = ""
        c.body = NotificationChoices.genericBody
        c.sound = nil
        c.interruptionLevel = .passive
        return c
    }

    #if DEBUG
    /// Pure Sendable snapshot of a rebuilt notification request handed to Notification Center
    /// in unit tests (since `UNNotificationRequest` is non-Sendable under Swift 6).
    struct TestDeliveredRequest: Equatable, Sendable {
        var identifier: String
        var categoryIdentifier: String
        var subtitle: String
        var accountTag: String?
        var key: String?
    }

    /// DEBUG-only seam replacing `UNUserNotificationCenter.current()` inside
    /// `NotificationPresenter.content(for:...)` so unit tests can cover `show`, `show-rebuild`,
    /// and `unsend-rebuild` deterministically without touching the system notification center.
    struct TestCenter: Sendable {
        var previewsShow: @Sendable () async -> Bool = { true }
        var deliveredRows: @Sendable () async -> [DeliveredRow] = { [] }
        var removeDelivered: @Sendable ([String]) -> Void = { _ in }
        var addRequest: @Sendable (TestDeliveredRequest) async -> Void = { _ in }
    }
    #endif

    /// The content for one push. `original` is what iOS would show if the extension failed: the
    /// generic row with the server's thread, badge and collapse id, all of which are kept.
    public static func content(
        for decision: NotificationDecision, original: UNNotificationContent, files: MessagesSharedFiles,
        picture: NotificationPictureLoad.Load? = nil, originAccount: String? = nil,
        recheck: (@Sendable (NotificationPlan) -> Bool)? = nil,
        isSignedOut: (@Sendable () -> Bool)? = nil,
        previewsShow: (@Sendable () async -> Bool)? = nil,
        accountTag: String? = nil
    ) async -> UNNotificationContent {
        #if DEBUG
        return await buildContent(
            for: decision, original: original, files: files,
            picture: picture, originAccount: originAccount, recheck: recheck,
            isSignedOut: isSignedOut, previewsShow: previewsShow,
            accountTag: accountTag, testCenter: nil
        )
        #else
        return await buildContent(
            for: decision, original: original, files: files,
            picture: picture, originAccount: originAccount, recheck: recheck,
            isSignedOut: isSignedOut, previewsShow: previewsShow,
            accountTag: accountTag
        )
        #endif
    }

    #if DEBUG
    static func content(
        for decision: NotificationDecision, original: UNNotificationContent, files: MessagesSharedFiles,
        picture: NotificationPictureLoad.Load? = nil, originAccount: String? = nil,
        recheck: (@Sendable (NotificationPlan) -> Bool)? = nil,
        isSignedOut: (@Sendable () -> Bool)? = nil,
        previewsShow: (@Sendable () async -> Bool)? = nil,
        accountTag: String? = nil, testCenter: TestCenter?
    ) async -> UNNotificationContent {
        await buildContent(
            for: decision, original: original, files: files,
            picture: picture, originAccount: originAccount, recheck: recheck,
            isSignedOut: isSignedOut, previewsShow: previewsShow,
            accountTag: accountTag, testCenter: testCenter
        )
    }

    private static func buildContent(
        for decision: NotificationDecision, original: UNNotificationContent, files: MessagesSharedFiles,
        picture: NotificationPictureLoad.Load?, originAccount: String?,
        recheck: (@Sendable (NotificationPlan) -> Bool)?,
        isSignedOut: (@Sendable () -> Bool)?,
        previewsShow: (@Sendable () async -> Bool)?,
        accountTag: String?, testCenter: TestCenter?
    ) async -> UNNotificationContent {
        switch decision {
        case .untouched:
            return unopened(original)
        case .show(let plan):
            func fallbackContent() async -> UNNotificationContent {
                if isSignedOut?() == true { return signedOut(original) }
                return await content(for: .generic, original: original, files: files, originAccount: originAccount, previewsShow: previewsShow)
            }
            let wantsPicture = plan.picture != nil && picture != nil
            let showPreviews: Bool
            if wantsPicture {
                if let testCenter {
                    showPreviews = await testCenter.previewsShow()
                } else if let previewsShow {
                    showPreviews = await previewsShow()
                } else {
                    showPreviews = await Self.previewsShow()
                }
            } else {
                showPreviews = false
            }
            if isSignedOut?() == true { return signedOut(original) }
            guard let photo = plan.picture, let picture, showPreviews else {
                // Judged again before anything of it is donated, and just before it shows
                // (hidden messages, review rounds 1 and 2).
                guard recheck?(plan) ?? true else { return await fallbackContent() }
                let shown = await content(
                    for: plan, original: original, files: files, originAccount: originAccount,
                    previewsShow: previewsShow, accountTag: accountTag, applyCommunicationIntent: testCenter == nil
                )
                if isSignedOut?() == true { return signedOut(original) }
                guard recheck?(plan) ?? true else { return await fallbackContent() }
                return shown
            }
            // Revalidate the original session and sign-out mark after `await previewsShow()` and
            // before starting the picture fetch (round 17, item 3).
            guard recheck?(plan) ?? true else { return await fallbackContent() }
            // The photo as the row's picture; on any failure the row is the same, as text.
            let file = await picture(photo)
            // The fetch took time: a sign-out, a block or a chat that went meanwhile is judged
            // again before anything of the message shows (security round 3, 2026-12-07).
            if isSignedOut?() == true {
                if let file { try? FileManager.default.removeItem(at: file) }
                return signedOut(original)
            }
            guard recheck?(plan) ?? true else {
                if let file { try? FileManager.default.removeItem(at: file) }
                return await fallbackContent()
            }
            let shown = await content(
                for: plan, original: original, files: files, originAccount: originAccount,
                previewsShow: previewsShow, accountTag: accountTag, applyCommunicationIntent: testCenter == nil
            )
            if isSignedOut?() == true {
                if let file { try? FileManager.default.removeItem(at: file) }
                return signedOut(original)
            }
            guard recheck?(plan) ?? true else {
                if let file { try? FileManager.default.removeItem(at: file) }
                return await fallbackContent()
            }
            guard let file else { return shown }
            guard let attachment = try? UNNotificationAttachment(
                identifier: "picture", url: file, options: [UNNotificationAttachmentOptionsTypeHintKey: UTType.jpeg.identifier]
            ), let c = shown.mutableCopy() as? UNMutableNotificationContent
            else {
                try? FileManager.default.removeItem(at: file)
                return shown
            }
            c.attachments = [attachment]
            return c
        case .clear(let thread, let through):
            if let testCenter {
                testCenter.removeDelivered(NotificationRows.read(await testCenter.deliveredRows(), thread: thread, through: through))
                return empty(badge: original.badge)
            }
            let center = UNUserNotificationCenter.current()
            center.removeDeliveredNotifications(withIdentifiers: NotificationRows.read(await rows(center), thread: thread, through: through))
            return empty(badge: original.badge)
        case .unsend(let thread, let seq, let rebuild):
            if let testCenter {
                let ids = NotificationRows.showing(await testCenter.deliveredRows(), thread: thread, seq: seq)
                if let rebuild, let id = ids.first, recheck?(rebuild) ?? true {
                    let rebuilt = await content(
                        for: rebuild, original: original, files: files, originAccount: originAccount,
                        previewsShow: previewsShow, accountTag: accountTag, applyCommunicationIntent: false
                    )
                    if recheck?(rebuild) ?? true {
                        testCenter.removeDelivered(ids.filter { $0 != id })
                        await testCenter.addRequest(TestDeliveredRequest(
                            identifier: id,
                            categoryIdentifier: rebuilt.categoryIdentifier,
                            subtitle: rebuilt.subtitle,
                            accountTag: rebuilt.userInfo[CountdownNotifications.accountTagKey] as? String,
                            key: rebuilt.userInfo[CountdownNotifications.keyKey] as? String
                        ))
                    } else {
                        testCenter.removeDelivered(ids)
                    }
                } else {
                    testCenter.removeDelivered(ids)
                }
                return empty(badge: original.badge)
            }
            let center = UNUserNotificationCenter.current()
            let ids = NotificationRows.showing(await rows(center), thread: thread, seq: seq)
            if let rebuild, let id = ids.first, recheck?(rebuild) ?? true {
                // The same identifier replaces the row in place, passive and silent, unless the
                // message it would show may be hidden by now (judged before and just before).
                let rebuilt = await content(for: rebuild, original: original, files: files, originAccount: originAccount, previewsShow: previewsShow, accountTag: accountTag)
                if recheck?(rebuild) ?? true {
                    center.removeDeliveredNotifications(withIdentifiers: ids.filter { $0 != id })
                    try? await center.add(UNNotificationRequest(identifier: id, content: rebuilt, trigger: nil))
                } else {
                    center.removeDeliveredNotifications(withIdentifiers: ids)
                }
            } else {
                center.removeDeliveredNotifications(withIdentifiers: ids)
            }
            return empty(badge: original.badge)
        case .nothing:
            return nothing(original)
        case .request(let row):
            if isSignedOut?() == true { return signedOut(original) }
            return request(row, original: original, originAccount: originAccount)
        case .signedOut:
            return signedOut(original)
        }
    }
    #else
    private static func buildContent(
        for decision: NotificationDecision, original: UNNotificationContent, files: MessagesSharedFiles,
        picture: NotificationPictureLoad.Load?, originAccount: String?,
        recheck: (@Sendable (NotificationPlan) -> Bool)?,
        isSignedOut: (@Sendable () -> Bool)?,
        previewsShow: (@Sendable () async -> Bool)?,
        accountTag: String?
    ) async -> UNNotificationContent {
        switch decision {
        case .untouched:
            return unopened(original)
        case .show(let plan):
            func fallbackContent() async -> UNNotificationContent {
                if isSignedOut?() == true { return signedOut(original) }
                return await content(for: .generic, original: original, files: files, originAccount: originAccount, previewsShow: previewsShow)
            }
            let wantsPicture = plan.picture != nil && picture != nil
            let showPreviews: Bool
            if wantsPicture {
                if let previewsShow {
                    showPreviews = await previewsShow()
                } else {
                    showPreviews = await Self.previewsShow()
                }
            } else {
                showPreviews = false
            }
            if isSignedOut?() == true { return signedOut(original) }
            guard let photo = plan.picture, let picture, showPreviews else {
                // Judged again before anything of it is donated, and just before it shows
                // (hidden messages, review rounds 1 and 2).
                guard recheck?(plan) ?? true else { return await fallbackContent() }
                let shown = await content(for: plan, original: original, files: files, originAccount: originAccount, previewsShow: previewsShow, accountTag: accountTag)
                if isSignedOut?() == true { return signedOut(original) }
                guard recheck?(plan) ?? true else { return await fallbackContent() }
                return shown
            }
            // Revalidate the original session and sign-out mark after `await previewsShow()` and
            // before starting the picture fetch (round 17, item 3).
            guard recheck?(plan) ?? true else { return await fallbackContent() }
            // The photo as the row's picture; on any failure the row is the same, as text.
            let file = await picture(photo)
            // The fetch took time: a sign-out, a block or a chat that went meanwhile is judged
            // again before anything of the message shows (security round 3, 2026-12-07).
            if isSignedOut?() == true {
                if let file { try? FileManager.default.removeItem(at: file) }
                return signedOut(original)
            }
            guard recheck?(plan) ?? true else {
                if let file { try? FileManager.default.removeItem(at: file) }
                return await fallbackContent()
            }
            let shown = await content(for: plan, original: original, files: files, originAccount: originAccount, previewsShow: previewsShow, accountTag: accountTag)
            if isSignedOut?() == true {
                if let file { try? FileManager.default.removeItem(at: file) }
                return signedOut(original)
            }
            guard recheck?(plan) ?? true else {
                if let file { try? FileManager.default.removeItem(at: file) }
                return await fallbackContent()
            }
            guard let file else { return shown }
            guard let attachment = try? UNNotificationAttachment(
                identifier: "picture", url: file, options: [UNNotificationAttachmentOptionsTypeHintKey: UTType.jpeg.identifier]
            ), let c = shown.mutableCopy() as? UNMutableNotificationContent
            else {
                try? FileManager.default.removeItem(at: file)
                return shown
            }
            c.attachments = [attachment]
            return c
        case .clear(let thread, let through):
            let center = UNUserNotificationCenter.current()
            center.removeDeliveredNotifications(withIdentifiers: NotificationRows.read(await rows(center), thread: thread, through: through))
            return empty(badge: original.badge)
        case .unsend(let thread, let seq, let rebuild):
            let center = UNUserNotificationCenter.current()
            let ids = NotificationRows.showing(await rows(center), thread: thread, seq: seq)
            if let rebuild, let id = ids.first, recheck?(rebuild) ?? true {
                // The same identifier replaces the row in place, passive and silent, unless the
                // message it would show may be hidden by now (judged before and just before).
                let rebuilt = await content(for: rebuild, original: original, files: files, originAccount: originAccount, previewsShow: previewsShow, accountTag: accountTag)
                if recheck?(rebuild) ?? true {
                    center.removeDeliveredNotifications(withIdentifiers: ids.filter { $0 != id })
                    try? await center.add(UNNotificationRequest(identifier: id, content: rebuilt, trigger: nil))
                } else {
                    center.removeDeliveredNotifications(withIdentifiers: ids)
                }
            } else {
                center.removeDeliveredNotifications(withIdentifiers: ids)
            }
            return empty(badge: original.badge)
        case .nothing:
            return nothing(original)
        case .request(let row):
            if isSignedOut?() == true { return signedOut(original) }
            return request(row, original: original, originAccount: originAccount)
        case .signedOut:
            return signedOut(original)
        }
    }
    #endif

    /// A push to a device that signed out: badge 0, passive and silent, and only Plain's own
    /// generic words. Without the filtering entitlement the row cannot be dropped; the app removes
    /// it at its next return (`MessagesNotifications.clearIfSignedOut`).
    static func signedOut(_ original: UNNotificationContent) -> UNNotificationContent {
        guard let c = original.mutableCopy() as? UNMutableNotificationContent else { return original }
        let request = original.categoryIdentifier == NotificationChoices.requestCategory
            || NotificationProcessor.info(userInfo: original.userInfo)?.k == .request
        c.title = ""
        c.subtitle = ""
        c.body = request ? NotificationChoices.requestGenericBody : NotificationChoices.genericBody
        c.sound = nil
        c.interruptionLevel = .passive
        c.badge = 0
        return c
    }

    /// A push that must show nothing. iOS drops none without the filtering entitlement, and may show
    /// an emptied one as it was sent: a friend request from someone blocked here, whose block the
    /// server has not heard of yet, would sound. Its row is lowered instead, with the generic words,
    /// as a blocked sender's message is.
    static func nothing(_ original: UNNotificationContent) -> UNNotificationContent {
        guard NotificationProcessor.info(userInfo: original.userInfo)?.k == .request,
              let c = original.mutableCopy() as? UNMutableNotificationContent
        else { return empty(badge: original.badge) }
        c.title = ""
        c.subtitle = ""
        c.body = NotificationChoices.requestGenericBody
        c.sound = nil
        c.interruptionLevel = .passive
        c.userInfo[NotificationChoices.unwantedKey] = true
        return c
    }

    /// A friend request's row, in the requests thread, with the ids the app needs to open it and to
    /// remove it once answered. It alerts as a message's does (owner, 2026-12-28): the push's own
    /// sound and level, lowered never raised, and never past a Focus.
    static func request(_ row: RequestRow, original: UNNotificationContent, originAccount: String? = nil) -> UNNotificationContent {
        guard let c = original.mutableCopy() as? UNMutableNotificationContent else { return original }
        c.title = ""
        c.subtitle = ""
        c.body = row.body
        c.interruptionLevel = original.interruptionLevel == .passive ? .passive : .active
        c.categoryIdentifier = NotificationChoices.requestCategory
        c.threadIdentifier = NotificationChoices.requestThread
        c.userInfo[NotificationChoices.conversationKey] = row.conversation.uuidString
        c.userInfo[NotificationChoices.requesterKey] = row.requester.uuidString
        if let originAccount { c.userInfo[NotificationChoices.originAccountKey] = originAccount }
        return c
    }

    /// Previews hidden (Settings, Notifications, Show Previews: Never): iOS shows no picture, so
    /// none is fetched. "When Unlocked" fetches: the row shows it once the phone is unlocked.
    static func previewsShow() async -> Bool {
        await UNUserNotificationCenter.current().notificationSettings().showPreviewsSetting != .never
    }

    /// What a filtered push returns: nothing to show, only the badge (needs
    /// `com.apple.developer.usernotifications.filtering`; the server sends these pushes only to a
    /// device that registered `filtering: true`).
    static func empty(badge: NSNumber?) -> UNNotificationContent {
        let c = UNMutableNotificationContent()
        c.badge = badge
        return c
    }

    /// Removes the delivered rows that show what their chat hides now, by the snapshot as it
    /// reads at this moment (`NotificationRows.revealing`), and those of a chat the snapshot
    /// leaves out. Signed in with no snapshot to read (the app took it away when it could not
    /// write one, or it was never written): every row that shows a message goes, as nothing says
    /// what may be hidden now; this push then shows "New message" (`decide` fails closed).
    static func removeRevealing(
        files: MessagesSharedFiles, secrets: any SecretStore, session: MessagesSessionFile?, cache: SnapshotCache? = nil
    ) async {
        guard let session, session.signedIn else { return }
        let chats = NotificationRows.chats(in: files.snapshot(secrets: secrets, session: session, cache: cache))
        let center = UNUserNotificationCenter.current()
        let gone = NotificationRows.revealing(await center.deliveredNotifications().compactMap(shown), chats: chats, complete: true)
        if !gone.isEmpty { center.removeDeliveredNotifications(withIdentifiers: gone) }
    }

    /// A delivered message row as a sweep reads it; nil for any other row (a friend request's).
    public static func shown(_ n: UNNotification) -> NotificationRows.Shown? {
        let content = n.request.content
        guard NotificationChoices.isMessageCategory(content.categoryIdentifier) else { return nil }
        return NotificationRows.Shown(
            identifier: n.request.identifier,
            conversation: (content.userInfo[NotificationChoices.conversationKey] as? String).flatMap { ID16(uuidString: $0.lowercased()) },
            made: NotificationRows.Made(userInfo: content.userInfo)
        )
    }

    static func rows(_ center: UNUserNotificationCenter) async -> [DeliveredRow] {
        await center.deliveredNotifications().map(row)
    }

    static func row(_ n: UNNotification) -> DeliveredRow {
        let content = n.request.content
        return DeliveredRow(
            identifier: n.request.identifier, thread: content.threadIdentifier,
            seq: NotificationProcessor.info(userInfo: content.userInfo)?.s
        )
    }

    static func content(
        for plan: NotificationPlan, original: UNNotificationContent, files: MessagesSharedFiles, originAccount: String? = nil,
        previewsShow: (@Sendable () async -> Bool)? = nil, accountTag: String? = nil,
        applyCommunicationIntent: Bool = true
    ) async -> UNNotificationContent {
        guard let c = original.mutableCopy() as? UNMutableNotificationContent else { return original }
        // A mention row's own category, route and words (comment mentions, design §3); under
        // hidden previews it is an ordinary `msg` row with its ordinary card body (Codex round
        // 45, item 3).
        var previews = false
        if plan.commentRoute != nil {
            if let previewsShow {
                previews = await previewsShow()
            } else {
                previews = await Self.previewsShow()
            }
        }
        let route = NotificationComposer.route(for: plan, previewsShown: previews)
        let body = NotificationComposer.shownBody(for: plan, previewsShown: previews)
        c.title = plan.title
        c.body = body
        c.subtitle = plan.subtitle ?? ""
        // Lower, never raise: the plan's sound and level are already at most the server's.
        c.sound = plan.sound ? (original.sound ?? .default) : nil
        c.interruptionLevel = plan.passive ? .passive : .active
        c.categoryIdentifier = route.category
        // A countdown's row gets In, Late, Can't and the time left (chat-timer-plan §5.2).
        if plan.commentRoute == nil {
            CountdownNotifications.decorate(
                c, plan: plan, nowMs: UInt64(max(0, Date().timeIntervalSince1970 * 1000)), accountTag: accountTag
            )
        }
        if let conversation = plan.conversation {
            c.userInfo[NotificationChoices.conversationKey] = conversation.uuidString
            // What the row was made with: every later sweep judges it against the chat's hiding.
            c.userInfo[NotificationRows.Made.key] = NotificationRows.Made(plan).userInfo
        }
        for (key, value) in route.userInfo { c.userInfo[key] = value }
        if let originAccount {
            c.userInfo[NotificationChoices.originAccountKey] = originAccount
        }
        // A rebuilt row says which message it now shows, so a later read or unsend finds it.
        if let seq = plan.shownSeq, var p = c.userInfo["p"] as? [String: Any] {
            p["s"] = seq
            p["k"] = Wire.PushPayload.Kind.messages.rawValue
            p["n"] = 1
            p["w"] = 0
            c.userInfo["p"] = p
        }
        guard let sender = plan.sender, applyCommunicationIntent else { return c }

        // A communication notification (§7): the sender's name and avatar, a group's name and
        // image. Plain has no contacts access, so a person is an app handle, `plain:@ana`.
        let from = person(sender, files: files)
        let group = plan.group
        let intent = INSendMessageIntent(
            recipients: group.map { $0.members.map { person($0, files: nil) } + [me] } ?? [me],
            outgoingMessageType: .outgoingMessageText,
            content: body,
            speakableGroupName: group?.name.map { INSpeakableString(spokenPhrase: $0) },
            // The opaque per-device ref (wire §13): the conversation's name to nobody else.
            conversationIdentifier: original.threadIdentifier,
            serviceName: nil,
            sender: from,
            attachments: nil
        )
        if let image = files.avatar(named: group?.avatar).map(INImage.init(imageData:)) {
            intent.setImage(image, forParameterNamed: \.speakableGroupName)
        }
        if plan.mentionsMe || plan.replyToMe || group != nil {
            let metadata = INSendMessageIntentDonationMetadata()
            metadata.mentionsCurrentUser = plan.mentionsMe
            metadata.isReplyToCurrentUser = plan.replyToMe
            metadata.recipientCount = (group?.members.count ?? 0) + 1
            intent.donationMetadata = metadata
        }
        let interaction = INInteraction(intent: intent, response: nil)
        interaction.direction = .incoming
        // Never from a test run: a donation reaches the owner's Siri suggestions and share sheet.
        if !TestIsolation.isActive { try? await interaction.donate() }
        // Without the communication capability `updating` throws: the row then shows the plan's
        // own title and text, which say the same without the avatar.
        return (try? c.updating(from: intent)) ?? c
    }

    private static var me: INPerson {
        INPerson(
            personHandle: INPersonHandle(value: nil, type: .unknown), nameComponents: nil, displayName: nil, image: nil,
            contactIdentifier: nil, customIdentifier: nil, isMe: true, suggestionType: .none
        )
    }

    private static func person(_ p: NotificationPlan.Person, files: MessagesSharedFiles?) -> INPerson {
        INPerson(
            personHandle: INPersonHandle(value: "plain:@" + p.handle, type: .unknown), nameComponents: nil, displayName: p.name,
            image: files?.avatar(named: p.avatar).map(INImage.init(imageData:)), contactIdentifier: nil,
            customIdentifier: p.accountID.uuidString, isMe: false, suggestionType: .none
        )
    }
}

/// Production pending-reminder remover backed by `UNUserNotificationCenter.current()`.
public struct SystemCountdownPendingReminderRemover: CountdownPendingReminderRemoving, Sendable {
    public init() {}

    public func removePending(identifiers: [String]) {
        guard !identifiers.isEmpty else { return }
        UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: identifiers)
    }
}
#endif

#if os(iOS)
extension CountdownNSERecord.Previews {
    /// Show Previews as iOS has it now for Plain (the extension's own read; the presenter is the
    /// extension's one place that touches the notification center).
    public static func system() async -> Self {
        let setting = await UNUserNotificationCenter.current().notificationSettings().showPreviewsSetting
        return Self(always: setting == .always, whenUnlocked: setting == .whenAuthenticated)
    }
}
#endif
