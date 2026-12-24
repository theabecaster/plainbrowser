import Foundation

// Messages' engine: the values Plain decides (AGENTS.md, "Opinionated and simple"). Protocol
// limits (edit and unsend windows, sizes) are `MessagesRules` in MessagesCore; these are the
// engine's own.
extension FixedChoices {
    /// Which Messages server a build talks to. Decided by the build, never by a runtime switch
    /// (owner, 2026-12-05: TestFlight is production): Plain Dev (a bundle id with the `.dev`
    /// suffix, any configuration) and every Debug build use the dev server; the TestFlight and
    /// App Store app (Release, no suffix) uses prod. The two keep separate Keychain items and
    /// stores on a device, so a dev account never touches prod.
    public enum MessagesServer: String, Sendable, CaseIterable {
        case dev, prod

        public var apiBaseURL: URL {
            switch self {
            case .dev: URL(string: "https://api.dev.plainbrowser.com")!
            case .prod: URL(string: "https://api.plainbrowser.com")!
            }
        }

        /// The web host of links and codes (`/@handle`, `/join/<code>`).
        public var webHost: String {
            switch self {
            case .dev: "dev.plainbrowser.com"
            case .prod: "plainbrowser.com"
            }
        }

        /// The folder under Application Support, and the Keychain service suffix: one per
        /// server, because a Debug build of the release bundle id shares its container.
        public var storeName: String {
            switch self {
            case .dev: "Messages.dev"
            case .prod: "Messages"
            }
        }

        /// The server for a bundle id and build configuration. An extension's id
        /// (`….plainbrowser.dev.share`) follows its app's.
        public static func resolve(bundleID: String?, isDebugBuild: Bool) -> MessagesServer {
            if isDebugBuild { return .dev }
            let id = bundleID ?? ""
            return id.hasSuffix(".dev") || id.contains(".plainbrowser.dev.") ? .dev : .prod
        }
    }

    /// How long a new phone shows only a spinner before it offers Start Fresh, when the account
    /// key is not on it (docs/research/new-device-keys.md §3.1; was 60 s, review B3). A key that
    /// iCloud Keychain already brought is read at once, before anything shows. One still on its
    /// way can take minutes and nothing tells the phone it is coming, so a long spinner only
    /// hides the way forward: the owner read a minute of it as stuck. Ten seconds cover a key
    /// that lands just after sign-in (a new item usually syncs in that time), so a person on
    /// the same Apple ID is rarely offered Start Fresh at all; the phone goes on looking for the
    /// key while it asks, so the short wait costs nothing.
    public static let messagesAccountKeyWait: TimeInterval = 10
    /// How long setup rests after the server could not be reached before it tries again by
    /// itself. Short enough that a network that just came back is used within a breath of the
    /// person noticing the spinner; long enough not to hammer a server that is down.
    public static let messagesEnrollRetryDelay: TimeInterval = 10
    /// How often the wait above looks for the key: a Keychain read is cheap and off the main
    /// thread, and two seconds is quicker than a person notices.
    public static let messagesAccountKeyPoll: TimeInterval = 2
    /// The background refresh asks iOS for a wake-up at most this often (review: prekeys only
    /// refreshed while Plain is open). A prekey window lasts 7 days and 5 are kept ahead, so a
    /// daily wake keeps a phone reachable through months unopened; iOS decides the real times.
    public static let messagesBackgroundRefresh: TimeInterval = 24 * 60 * 60

    /// One request's time limit. Long enough for a slow cellular link to finish a 4 MiB bundle,
    /// short enough that the outbox's own retry takes over instead of a hung request.
    public static let messagesRequestTimeout: TimeInterval = 20
    /// The stream is dead after this long without a byte (docs/messages-api.md §6, client rule
    /// 6: the server writes a heartbeat every 25 s).
    public static let messagesStreamSilence: TimeInterval = 60
    /// The server ends a stream at 14 minutes (`rollover`); this is the client's own stop in case
    /// the event never comes, inside Railway's 15-minute request limit.
    public static let messagesStreamMaxAge: TimeInterval = 14 * 60 + 30
    /// Reconnect waits (api §6 rule 6), each with ±20 % jitter; the last one repeats.
    public static let messagesReconnectBackoff: [TimeInterval] = [0.5, 1, 2, 5, 15, 30]
    public static let messagesReconnectJitter = 0.2
    /// A stream that stayed up this long resets the backoff (api §6 rule 6).
    public static let messagesStreamStableAfter: TimeInterval = 60
    /// Outbox waits after a failure with no answer (a timeout, no network, a 5xx): the same
    /// ladder as the stream, so one recovering server sees one retry rhythm.
    public static let messagesOutboxBackoff: [TimeInterval] = [0.5, 1, 2, 5, 15, 30]
    /// After a write that had to commit failed (a full disk, an I/O error, a lock held past the
    /// writer's wait), the outbox or the transfers rest this long before they try again, instead
    /// of repeating the network call at once. Long enough not to spin on a disk that stays full,
    /// short enough that a send whose answer is already known is stored soon after space frees.
    public static let messagesWriteRetryDelay: TimeInterval = 15
    /// The waits before each new try of a history pass (`readHistory`, `flushHistory`) after one of
    /// its writes failed with an error that may pass (a busy or locked database, a full disk). The
    /// first is `messagesWriteRetryDelay`; each doubles, so a disk that stays broken costs a few
    /// tries over about 15 minutes instead of one every 15 s for ever (battery). After the last,
    /// history waits until the app comes back to the foreground.
    public static let messagesHistoryRetryBackoff: [TimeInterval] = [15, 30, 60, 120, 240, 480]
    /// The waits before each new try of what Messages still owes the disk (`retryOwedWrites`: a
    /// draft, receipts, a new name's announcement): the history ladder, for the same reason, but
    /// its last wait repeats, since none of these may be given up.
    public static let messagesOwedWriteBackoff: [TimeInterval] = messagesHistoryRetryBackoff
    /// Checks, Accepts and holds of one friend's key kept in memory while the disk refuses them, in
    /// order. More than a person makes before the disk has room again; past it a further act fails
    /// with the error a full disk gives, and the friend's key stays as strict as it was.
    public static let messagesKeptTrustEvents = 8
    /// The waits before each new try of a history read the server refused as too many (429), each
    /// at least the server's own `retry_after_s`. A phone held at the limit costs a few reads over
    /// about 15 minutes instead of one per connect and stream event; after the last, reads wait
    /// for one that gets through or for the foreground. Uploads are never held by it.
    public static let messagesHistoryReadLimitBackoff: [TimeInterval] = [30, 60, 120, 240, 480]
    /// Maximum encoded size of records sent in one history upload (`POST /v1/history/records`).
    /// The server takes at most 4 MiB per history upload (`historyBodyLimit`), and records are
    /// base64 in JSON; 3 MiB of encoded records leaves room for the JSON around them.
    public static let messagesHistoryUploadBodyBytes = 3 << 20
    /// An item the outbox could not deliver for this long shows "Not Delivered" with Retry
    /// instead of "Sending" forever. The server refuses a bundle older than 30 days anyway; a
    /// person wants to know within minutes.
    public static let messagesOutboxGiveUpAfter: TimeInterval = 10 * 60
    /// DMs still waiting for an accept that each connect asks the server about: an accept whose
    /// row this phone missed ends the wait at a later connect. A bound, so an account with many
    /// unanswered requests asks a few small questions per connect, not one per request it ever
    /// sent; the window moves on at each connect (newest first), so an older one is reached in turn.
    public static let messagesRequestRecheckLimit = 20
    /// From this moment (Unix ms: 2027-03-15 00:00 UTC) an accept counts only with proof made by
    /// the accepting friend's phone (docs/messages-protocol.md §10A; decisions.md, "An accept is
    /// proved by the friend's phone"). Before it a bare accept, the server's word, still counts:
    /// builds from before 2026-12-08 sign nothing, and a friend on one could not be accepted
    /// otherwise. The date is the day the last such build has expired: TestFlight builds stop
    /// running 90 days after upload, and Plain is not on the App Store yet. It moves later if
    /// the first build with proofs is uploaded after 2026-12-15, never earlier. A phone that has
    /// passed it once stays past it, whatever its clock says later.
    public static let messagesAcceptProofRequiredFromMs: UInt64 = 1_805_068_800_000
    /// "Not Delivered" for want of an answer is tried again by itself when the connection comes
    /// back, for messages sent within this long: a message from this morning still goes once the
    /// phone is online; one from last week waits for the person's Retry (it may no longer fit).
    public static let messagesOutboxAutoRetryWithin: TimeInterval = 24 * 60 * 60
    /// A reply typed on a notification whose conversation this device could not find yet waits
    /// this long to become that conversation's draft: the queue row that would bring the
    /// conversation is gone after 30 days too (api §6 rule 4).
    public static let messagesWaitingReplyKeep: TimeInterval = 30 * 24 * 60 * 60
    /// Queue rows asked for per page (api §6: at most 500; 200 is the server's default and keeps
    /// one page's decrypt-and-store transaction short).
    public static let messagesQueuePage = 200
    /// The "visible" signal's period while a conversation is on screen (api §7: a 15 s signal,
    /// repeated every 10 s).
    public static let messagesVisibleInterval: TimeInterval = 10
    /// The "visible" signal's next try when the stream is not up yet (a return from the
    /// background): soon enough that a push in the first seconds back is held.
    public static let messagesVisibleRetry: TimeInterval = 1
    /// A card picture's inline stand-in: the protocol allows 2,048 bytes of JPEG; 32 px on the
    /// long side at low quality fits with room to spare and blurs well.
    public static let messagesCardThumbPixels = 32

    /// A code's `n` is live this long from issue (share-profile §5.1): long enough to hold a
    /// phone out and be scanned, short enough that a photo of the code is useless later.
    public static let messagesCodeLife: TimeInterval = 600
    /// Live codes kept at once; a fifth drops the oldest (share-profile §5.1).
    public static let messagesCodesMax = 4
}

extension FixedChoices {
    /// How long a card waits for its picture's upload before it goes without it (the app quit
    /// or lost the network mid-upload): a card picture is a few hundred KB, a minute covers a
    /// slow link, and a person never waits longer to see their own message leave.
    public static let messagesCardUploadWait: TimeInterval = 60
    /// How long a share the extension already had accepted waits in the outbox before it may
    /// be posted again: the import settles the row with the server's answer in the next
    /// moment, and only if the app dies in between does the post happen (the server answers
    /// it as a duplicate). Seconds, not a minute: the bubble must never look stuck.
    public static let messagesHandoffSettleWait: TimeInterval = 10
}

extension FixedChoices {
    /// Commit rows one conversation may hold while they wait for their actor's key (review M2).
    /// A real group changes a few times between an identity change and its Accept; more than this
    /// is a server filling the device, and the conversation then says it can't be verified.
    public static let messagesHeldCommitsPerConversation = 64
    /// How long a commit row waits for its actor's key: the 30 days a removal learned out of
    /// band takes to become final (protocol §5). Past it the conversation can't be verified.
    public static let messagesHeldCommitMaxAge: TimeInterval = 30 * 86_400
}

extension FixedChoices {
    /// Envelopes one conversation may hold behind a commit that waits for its actor's key. A busy
    /// group writes a few hundred messages in the days an Accept may take; past this the server is
    /// filling the device, and the rest show as messages that couldn't be opened.
    public static let messagesHeldEnvelopesPerConversation = 1000
}

extension FixedChoices {
    /// How long an accepted batch waits before it goes up to the history log, so a burst of
    /// stream rows (each its own batch) is one upload. The log only matters to the account's
    /// other devices when their queue missed a row, and to a new phone, so seconds cost nothing;
    /// what waits is in the store and goes at the next start if the app is closed first.
    public static let messagesHistoryUploadDelay: TimeInterval = 3
    /// A parked effect (an edit, reaction or receipt whose message is not here) is dropped this
    /// long after it was parked: past it its target can no longer arrive from the queue (30 days
    /// of accepted age, 30 in the queue, 1 of margin; storage S13.3), and a log read would have
    /// brought it long before.
    public static let messagesParkedEffectLife: TimeInterval = 61 * 86_400
    /// A phone that signs in again under a new device id (after a server restore, operations
    /// 7.4, or a removal) sends its messages from this long back to the history log once more as
    /// snapshots: a restore goes back at most 34 days (`restore_too_old`), so these cover every
    /// record the restore can have lost. Older ones are in the restored log already.
    public static let messagesHistoryReseedWindow: TimeInterval = 35 * 86_400
    /// The account's profile is read again at every connect (an activation, a reconnect), at
    /// most this often: a rename on another phone also arrives as a stream event, so this only
    /// covers an event the phone missed while away, and it keeps quick app switching far inside
    /// the server's 120 reads an hour (review N9).
    public static let messagesProfileRecheck: TimeInterval = 30
    /// A profile photo already sent to a conversation is sent again under the same attachment
    /// (to a new member, a friend's new phone) while the server keeps it at least this long; past
    /// it a fresh copy goes up, so whoever reads the ref later still finds the file (the server
    /// deletes it 30 days after upload, docs/messages-api.md §9).
    public static let messagesProfilePhotoMargin: TimeInterval = 7 * 86_400
    /// How often a connect looks for photos to send again (one that expires within the margin,
    /// one a refusal held back) and friends' photos still to fetch: often enough that a photo
    /// is never a day late, rare enough to cost nothing on quick app switches.
    public static let messagesProfilePhotoCheck: TimeInterval = 6 * 3_600
    /// A card's picture that failed for a passing reason (no network, a timeout, a 429, a 5xx) is
    /// tried again within the run after about 2 s, 15 s and 60 s: a person on a train sees the
    /// picture once the train is out of the tunnel, not at the next launch (owner, 2026-12-16).
    /// Three waits: the first catches a blip, the last a longer outage, and after it the next try
    /// comes when the network or Plain comes back. A 429's Retry-After is waited out if longer.
    public static let messagesCardPictureRetryDelays: [TimeInterval] = [2, 15, 60]
    /// Each wait is moved by up to this share either way, so cards that failed together do not
    /// all ask again in the same instant.
    public static let messagesCardPictureRetryJitter: Double = 0.2
    /// A group's photo is any member's to set, like its name (owner, 2026-12-09: "any member
    /// should be able to change it, along with the name"); members and admins stay the admins'.
    /// It is stored, sent again and checked with the profile photo's own values
    /// (`profilePhotoSide`, `messagesProfilePhotoMargin`, `messagesProfilePhotoCheck`): one
    /// picture pipeline, one set of numbers. While a picked photo goes up, Info shows it under
    /// this much black, so it reads as not there yet without hiding what was picked.
    public static let messagesGroupPhotoSendingDim = 0.35
    /// How long Info waits for a change to a group's photo to come back from the server before
    /// it says the photo changes once it is sent: longer than a slow post on a weak signal,
    /// shorter than a person waits at a spinner.
    public static let messagesGroupPhotoWait: TimeInterval = 20
    /// The days after an upload on which a phone uploads the group's photo again, each phone
    /// its own day for each picture: the server deletes a file after
    /// `messagesGroupPhotoServerDays`, the first phone to reach its day uploads, and the others
    /// hear of the new copy and wait. A week is left at the latest day.
    public static let messagesGroupPhotoRefreshDays = 16...23
    /// The server's life for an attachment, in days (docs/messages-api.md §9).
    public static let messagesGroupPhotoServerDays = 30
    /// No ref to a group's photo is believed to last longer than this from now (the server's
    /// 30 days and a day of clock difference): a ref that says "never expires" would otherwise
    /// be tried for good and keep a working one out.
    public static let messagesGroupPhotoRefLife: TimeInterval = 31 * 86_400
    /// Sign Out first sends what the account does not have yet (settings, history, a saved
    /// name), waiting at most this long: the erase never hangs on a slow network, and what did
    /// not go is kept with the pending sign-out and sent later. A few round trips fit.
    public static let messagesSignOutFlushWait: TimeInterval = 3
    /// A server's "try again after" is believed up to a day: no limit of Plain's is longer, and a
    /// value past it (or below zero, or not a number) is not a wait anyone meant.
    public static let messagesRetryAfterRange: ClosedRange<TimeInterval> = 0...86_400
}

// Photos, videos and files in Messages (media-send, owner 2026-12-07).
extension FixedChoices {
    /// The edit and unsend windows as the interface offers them (protocol §9; `MessagesRules`,
    /// which the engine enforces: a test keeps the two equal). As in iMessage: Undo Send for 2
    /// minutes, Edit for 15 minutes, up to 5 times.
    public static let messagesUnsendWindow: TimeInterval = 120
    public static let messagesEditWindow: TimeInterval = 900
    public static let messagesMaxEdits = 5
    /// Photos and videos one message carries (protocol §9 `media`: 1 to 10).
    public static let messagesMaxMediaItems = 10
    /// A photo's long side once sent: 2,048 px is sharp on every iPhone screen full width and in
    /// the viewer at 2x zoom, and keeps a photo near 0.5 MB (iMessage sends about the same).
    public static let messagesPhotoMaxPixels = 2048
    /// JPEG quality of a sent photo: the visible-loss threshold for photos on a phone.
    public static let messagesPhotoQuality = 0.82
    /// The largest object the server takes (wire §9): photos 25 MiB, videos and files 100 MiB,
    /// encrypted. A file larger than this is refused at the pick with one line.
    public static let messagesPhotoMaxBytes = 25 << 20
    public static let messagesVideoMaxBytes = 100 << 20
    /// The largest video a pick from Files takes: it is made smaller before it goes, read as a
    /// stream, so its size costs time and the disk its copy takes, not memory.
    public static let messagesVideoSourceMaxBytes: Int64 = 4 << 30
    /// Videos up to this size load by themselves on arrival; larger ones on a tap, with their
    /// size shown (plan §8, storage S12.3). Photos always load by themselves.
    public static let messagesAutoLoadVideoBytes = 25 << 20
    /// How often the app looks whether what was being sent when it left the screen has gone, to
    /// give iOS its background time back: the look is one small read, and half a second of
    /// background time is nothing against the 30 s iOS gives.
    public static let messagesSendsEndLook: Duration = .milliseconds(500)
    /// The larger videos that load by themselves while their chat is open on a free network (no
    /// cellular, no hotspot, no Low Data Mode): the newest ones only. They are what someone opening
    /// a chat came to see, and at most 100 MB each; a chat with years of videos must not fill the
    /// phone because it was opened once. Older ones load on a tap.
    public static let messagesOpenChatVideos = 3
    /// Downloads at once (storage S12.3).
    public static let messagesMaxDownloads = 3
    /// An upload or download that fails for the network tries again on this ladder (seconds)
    /// and on each reconnect; an upload past its last step marks the message Not Delivered.
    public static let messagesTransferRetries: [TimeInterval] = [2, 10, 30, 120, 600]
}

extension FixedChoices {
    /// One upload or download may run this long: a 100 MB video over a slow cellular link
    /// (about 2 Mbit/s) takes about 7 minutes; past an hour it is stuck, and its retry starts over.
    public static let messagesTransferTimeout: TimeInterval = 3600
    /// Minimum time between consecutive download progress callbacks when progress moved by at
    /// least `messagesDownloadProgressMinDelta` (~8 Hz max): smooth for a progress ring without
    /// spawning an actor hop per TCP chunk.
    public static let messagesDownloadProgressMinInterval: Duration = .milliseconds(125)
    /// Maximum silence between download progress callbacks while bytes are still arriving (4 Hz,
    /// matching upload polling): keeps a slow cellular transfer visibly moving.
    public static let messagesDownloadProgressMaxSilence: Duration = .milliseconds(250)
    /// Minimum fraction change (1%) required to emit a download progress callback before
    /// `messagesDownloadProgressMaxSilence` elapses; initial and completion updates always emit.
    public static let messagesDownloadProgressMinDelta: Double = 0.01
    /// Maximum unread SSE framed lines buffered in memory between `URLSession` and the engine's
    /// stream loop before failing the connection so the engine reconnects cleanly (never silently
    /// dropping event lines).
    public static let messagesStreamMaxBufferedLines = 4096
}

// Typing indicators (docs/decisions.md, "Messages: typing indicators").
extension FixedChoices {
    /// While the person keeps typing, "typing" is sent again at most this often: the first
    /// keystroke sends one, and a keystroke this long after the last one sent sends the next.
    /// Half the receiver's wait, so one lost signal never drops the bubble mid-sentence, and 12
    /// small requests a minute at most.
    public static let messagesTypingRefresh: TimeInterval = 5
    /// The bubble leaves this long after the last "typing" when nothing else ends it (a "stopped"
    /// that never came: the app was closed, the network dropped). Two refreshes: a pause to think
    /// keeps the bubble no longer than a person would believe it.
    public static let messagesTypingTimeout: TimeInterval = 10
    /// Two typing signals of one conversation are never closer than this. The server takes one
    /// per 3 s per device per conversation (api §10); half a second more covers two requests
    /// that arrive closer together than they left. A "stopped" inside the gap waits for its end.
    public static let messagesTypingMinGap: TimeInterval = 3.5
}

// Batching, caching and cleanup bounds (Messages performance).
extension FixedChoices {
    /// Simultaneous `/v1/accounts/{id}/devices` fetches allowed when sealing to a group in the
    /// app or Share extension: 6 matches URLSession's per-host comfort zone, cutting a 30-member
    /// group from 30 sequential round trips to about 5 without spiking rate limits or memory in
    /// an extension.
    public static let messagesDeviceFetchConcurrency = 6
    /// Maximum verified `TrustSnapshot` entries kept in `SnapshotCache` keyed by path and POSIX
    /// `stat`: normal operation holds one App Group snapshot file, and 4 leaves room for tests or
    /// container transitions without unbounded memory growth.
    public static let messagesSnapshotCacheCapacity = 4
    /// Maximum attachment file removals performed inside a single SQLite write transaction during
    /// `sweepAttachmentFiles`: small cleanups finish in one transaction, while clearing a large
    /// media conversation yields the writer lock between chunks so incoming messages and sends
    /// never stall behind thousands of unlinks.
    public static let messagesAttachmentSweepChunkSize = 64
}
