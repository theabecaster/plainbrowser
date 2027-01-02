import Foundation

// Messages' engine: the values Plain decides. Protocol limits (edit and unsend windows, sizes) are
// `MessagesRules` in MessagesCore.
extension FixedChoices {
    /// Which Messages server a build talks to, decided by the build, never by a runtime switch:
    /// Plain Dev (a bundle id with the `.dev` suffix) and every Debug build use the dev server; the
    /// TestFlight and App Store app uses prod. The two keep separate Keychain items and stores on a
    /// device, so a dev account never touches prod.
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

    /// How long a new phone shows only a spinner before it offers Start Fresh, when the account key
    /// is not on it. A key still on its way through iCloud Keychain can take minutes and nothing
    /// says it is coming, so a longer spinner only hides the way forward. The phone goes on looking
    /// for the key while it asks.
    public static let messagesAccountKeyWait: TimeInterval = 10
    /// How long setup rests after the server could not be reached before it tries again by itself.
    public static let messagesEnrollRetryDelay: TimeInterval = 10
    /// How often the wait above looks for the key: a Keychain read is cheap and off the main
    /// thread, and two seconds is quicker than a person notices.
    public static let messagesAccountKeyPoll: TimeInterval = 2
    /// The background refresh asks iOS for a wake-up at most this often. A prekey window lasts 7
    /// days and 5 are kept ahead, so a daily wake keeps a phone reachable through months unopened.
    public static let messagesBackgroundRefresh: TimeInterval = 24 * 60 * 60
    /// How long after its start that wake still reads the queue and sends receipts. iOS gives about
    /// 30 seconds: the rest is for the page under way and the extensions' copy.
    public static let messagesAwayCollect: TimeInterval = 20
    /// How long the wake then waits for a row that is being stored. One that still hangs is stored
    /// whole later, or comes again.
    public static let messagesAwayCollectSettle: TimeInterval = 3
    /// A device whose session the server ended tells of messages that are gone only when it had no
    /// contact for longer than this. One in daily use lost nothing worth a line, or minutes.
    public static let messagesLossAway: TimeInterval = 24 * 60 * 60
    /// The list's line about messages that are gone counts as read after this long on screen, and
    /// goes once the list is left: time for one sentence, not a passing look.
    public static let messagesLossRead: TimeInterval = 3

    /// How long a request may hear nothing, and a third of what it may take in all: short enough
    /// that the outbox's own retry takes over instead of a hung request.
    public static let messagesRequestTimeout: TimeInterval = 20
    /// After a request timed out on a dead connection the next ones use a new session, at most this
    /// often. At 5 kbit/s a large body that keeps the usual limit (history), or a bundle over 31 KB,
    /// times out on a link that lives, and a new connection costs about 11 s there: this way every
    /// second try pays that, not each.
    public static let messagesSessionRenewalInterval: Duration = .seconds(60)
    /// A request with a body up to this is done within its time limit at 5 kbit/s, a new connection
    /// included (about 11 s and 7 s of 20 s).
    public static let messagesSessionSmallRequestBytes = 4096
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
    /// The waits between looks for a friend with no device to take a message: the outbox's ladder for
    /// a prekey that is only minutes away, then fewer and fewer, four small requests a day at the
    /// end, and only while Plain is open. A connect, the chat opened or a word from them looks at
    /// once, so the last wait holds up only a phone left open on something else. The same rests stand
    /// between the tries a look at someone's devices makes of the copies kept for them.
    public static let messagesAwayLooks: [TimeInterval] = [0.5, 1, 2, 5, 15, 30, 60, 300, 900, 3600, 21600]
    /// Such a sign looks at most once in this long for the same friend: opening a chat again and
    /// again asks for nothing new.
    public static let messagesAwayLookGap: TimeInterval = 60
    /// A message that never left and is this old goes under a fresh client id: the server takes one
    /// of at most 30 days. Two days of margin, for tries on a bad link and a clock that is off.
    public static let messagesRenewIDAfter: TimeInterval = 28 * 86_400
    /// Once the server can be reached again, a send that waited only for want of an answer goes at a
    /// random moment within this long: the phones an outage held do not all come back at once, and
    /// a second is still at once to a person. A wait the server named ends the same way, this much
    /// later at most and never sooner.
    public static let messagesOutboxReturnSpread: TimeInterval = 1
    /// One send is brought forward that way at most once in this long, the ladder's longest wait: a
    /// link that comes and goes must not turn into a fast retry loop.
    public static let messagesOutboxReturnGap: TimeInterval = 30
    /// The waits before the account's settings are read and written again after no answer, a 5xx or a
    /// 429. No shorter than the gap above: a sign that the server is back is what makes it quick. The
    /// last wait repeats while Plain is in front, about 8 requests an hour.
    public static let messagesSettingsRetryBackoff: [TimeInterval] = [30, 60, 120, 240, 480]
    /// The waits before those after a read that got no answer, until a sign-in's first answer, which
    /// a new phone needs before its first use. One lost request costs a second. Once each: a server
    /// in trouble meets only the waits above.
    public static let messagesFirstSettingsRetryBackoff: [TimeInterval] = [0.5, 1, 2, 5, 15]
    /// After a write that had to commit failed (a full disk, an I/O error, a lock), the outbox or
    /// the transfers rest this long before they try again, instead of repeating the network call at
    /// once.
    public static let messagesWriteRetryDelay: TimeInterval = 15
    /// After a person's earlier device lists could not be fetched, sending and showing a DM that
    /// can do without them rest this long before they ask again: the outbox's longest wait, so a
    /// run of sends does not wait for the same failing request each time. A queue row always asks.
    public static let messagesListHistoryRetryDelay: TimeInterval = 30
    /// The waits before each new try of a history pass (`readHistory`, `flushHistory`) after one of
    /// its writes failed with an error that may pass. After the last, history waits until the app
    /// comes back to the foreground, to spare the battery on a disk that stays broken.
    public static let messagesHistoryRetryBackoff: [TimeInterval] = [15, 30, 60, 120, 240, 480]
    /// The waits before each new try of what Messages still owes the disk (`retryOwedWrites`): the
    /// history ladder, but its last wait repeats, since none of these may be given up.
    public static let messagesOwedWriteBackoff: [TimeInterval] = messagesHistoryRetryBackoff
    /// Checks, Accepts and holds of one friend's key kept in memory while the disk refuses them, in
    /// order. Past it a further act fails with the error a full disk gives, and the friend's key
    /// stays as strict as it was.
    public static let messagesKeptTrustEvents = 8
    /// The waits before each new try of a history read the server refused as too many (429), each
    /// at least the server's own `retry_after_s`. After the last, reads wait for one that gets
    /// through or for the foreground. Uploads are never held by it.
    public static let messagesHistoryReadLimitBackoff: [TimeInterval] = [30, 60, 120, 240, 480]
    /// Maximum encoded size of records sent in one history upload (`POST /v1/history/records`). The
    /// server takes at most 4 MiB (`historyBodyLimit`); 3 leaves room for the JSON around them.
    public static let messagesHistoryUploadBodyBytes = 3 << 20
    /// History records sent in one upload: the server's most (api §4C). On a slow link single ones go
    /// instead: the records of 100 short texts are 79 KB, which `messagesRequestTimeout` cuts off at
    /// 20 kbit/s, and a text waits behind whatever is on the link.
    public static let messagesHistoryUpload = 100
    /// After a cut-off, uploads grow a step (`messagesSmallerPages`) only when one arrived within
    /// this. One short record needs longer at 20 kbit/s, so there they stay single and hold a text up
    /// for a second at most; on a quick link three steps bring the whole size back.
    public static let messagesUploadQuick: Duration = .milliseconds(500)
    /// A POST since the last upload took longer than this: the next starts with single records, as
    /// after a cut-off. A text takes 1.4 s at 20 kbit/s; a good link never comes near it.
    public static let messagesSlowPost: Duration = .seconds(1)
    /// A quick POST says that the link is good only from this size: the smallest bundle of a text is
    /// just above it, while an acknowledgement has 15 bytes and is quick at 20 kbit/s too.
    public static let messagesQuickPostBytes = 2_000
    /// Single history records one phone sends in an hour, then batches of `messagesHistorySmallBatch`.
    /// The server takes 1,200 writes an hour for the whole account, its other phones and what it
    /// forgets included.
    public static let messagesHistorySingles = 300
    /// Two hold a text up for 1.6 s at most at 10 kbit/s, three for 2.2 s.
    public static let messagesHistorySmallBatch = 2
    /// Between two such batches: 300 an hour at most, so with the single records a slow phone takes
    /// half of what the server allows the account.
    public static let messagesHistoryBatchPause: TimeInterval = 12
    /// The longest wait after the server refused an upload as too many: its window is an hour.
    public static let messagesHistoryLimitWait: TimeInterval = 3_600
    /// After a cut-off upload none starts for this long: what was handed over goes on leaving the
    /// phone and holds up every text.
    public static let messagesHistoryCutPause: TimeInterval = 60
    /// Texts go before history, but after this long one record goes beside them, so a chat without a
    /// gap or a text that never gets through cannot hold it back for good.
    public static let messagesHistoryHoldLimit: TimeInterval = 10
    /// An item the outbox could not deliver for this long shows "Not Delivered" with Retry instead
    /// of "Sending" forever.
    public static let messagesOutboxGiveUpAfter: TimeInterval = 10 * 60
    /// Own messages with a try the server never answered and a later one it refused, remembered
    /// until their own copy comes. Such a pair is rare, so this many is months of bad links, while
    /// the list stays under 60 KB, read with each own message that arrives.
    public static let messagesUnansweredSends = 200
    /// Receipts go after what else is due, but one goes after this many sends in a row, so they
    /// always get through. At 5 kbit/s a receipt takes about 2 s: a text waits for that at most once
    /// in five.
    public static let messagesSendsBeforeReceipt = 5
    /// Records of sends past their 7 days that one write removes: a send of a large group has a row
    /// for each device, and a message someone sends waits for the write under way.
    public static let messagesSentRecordsAtOnce = 200
    /// Seconds from a connect, or from a message that did not open, to the request for it: what comes
    /// together goes in one, and the account's history, read at the same time, may bring it first.
    public static let messagesAskAgainDelay: TimeInterval = 5
    /// Messages asked for from one device in a day: what a phone misses at once is a handful, and the
    /// sender answers no more.
    public static let messagesAskAgainOpen: Int64 = 100
    /// Messages that did not open one look takes, newest first; the next connect takes more.
    public static let messagesAskAgainAtOnce = 200
    /// Answers to one device, and to all, in a day: what a device may ask for, and five such devices.
    public static let messagesAnswersPerDevice: Int64 = 100
    public static let messagesAnswersInAll: Int64 = 500
    /// Seconds from one answer to the next: 30 a minute leave receipts and edits most of the 120
    /// small bundles the server takes from an account.
    public static let messagesAnswerGap: TimeInterval = 2
    /// DMs still waiting for an accept that each connect asks the server about, in case this phone
    /// missed the accept's row. The window moves on at each connect (newest first), so an older one
    /// is reached in turn.
    public static let messagesRequestRecheckLimit = 20
    /// From this moment (Unix ms: 2027-03-15 00:00 UTC) an accept counts only with proof made by
    /// the accepting friend's phone (docs/messages-protocol.md §10A; decisions.md, "An accept is
    /// proved by the friend's phone"). Before it a bare accept still counts, because older builds
    /// sign nothing; by this day the last of them has expired (TestFlight builds stop running 90
    /// days after upload). It may move later, never earlier. A phone that has passed it once stays
    /// past it, whatever its clock says later.
    public static let messagesAcceptProofRequiredFromMs: UInt64 = 1_805_068_800_000
    /// "Not Delivered" for want of an answer is tried again by itself when the connection comes
    /// back, for messages sent within this long; an older one waits for the person's Retry (it may
    /// no longer fit).
    public static let messagesOutboxAutoRetryWithin: TimeInterval = 24 * 60 * 60
    /// A reply typed on a notification whose conversation this device could not find yet waits this
    /// long to become that conversation's draft: the queue row that would bring it is gone after 30
    /// days too (api §6 rule 4).
    public static let messagesWaitingReplyKeep: TimeInterval = 30 * 24 * 60 * 60
    /// Queue rows asked for per page (api §6: at most 500; 200 is the server's default and keeps
    /// one page's decrypt-and-store transaction short).
    public static let messagesQueuePage = 200
    /// History records asked for per page (api §4C: at most 500; 200 is the server's default).
    public static let messagesHistoryPage = 200
    /// The sizes after a page the link cut off. A request may last 60 s: 200 short texts (227 KB)
    /// do not come at 20 kbit/s, 25 do, and 7 come at 5 kbit/s. Big steps, because each try that
    /// fails can cost the whole 60 s; down to one, because one large row is about 22 KB.
    public static let messagesSmallerPages = [25, 7, 1]
    /// A page grows only to a size that would arrive within this at the speed just seen: half the
    /// 60 s, since rows differ in size.
    public static let messagesPageRoom: Duration = .seconds(30)
    /// The first page when the link's speed is not known: three short texts. It comes 6 s after its
    /// first byte at 5 kbit/s; 8 KB would come close to `messagesRequestTimeout` there when the server
    /// sends it as one TLS record. A good link then takes two requests for 200 texts, not one.
    public static let messagesFirstPageBytes = 4_096
    /// How long a small page waits, from its arrival, to show together with the next, so words edited or
    /// unsent meanwhile do not flash up. The next takes one round trip on a link that is not slow; one
    /// that fell away must not hide longer what is here.
    public static let messagesQueuePageHold: Duration = .seconds(2)
    /// The server's least (api §6 "Page size in bytes").
    public static let messagesPageBytesLeast = 1_024
    /// A page may hear nothing for this long once a row was cut off that is larger than a page: a full
    /// TLS record takes 28 s at 5 kbit/s, twice that while the rest of the page that was cut off still
    /// comes beside it, and it shows only when it is whole. Such a request has a session of its own with
    /// the time of a photo (`messagesTransferTimeout`): the largest row, 44 KB, needs about 80 s alone.
    public static let messagesLargeRowSilence: TimeInterval = 75
    /// 200 short texts. A link that brings this within `messagesSmallPageTime` (from about 150
    /// kbit/s) gets whole pages.
    public static let messagesWholePageBytes = 226_000
    /// On a slower link a page is as large as what comes in this time: texts show every few seconds,
    /// and the silence before one that comes in one piece stays under `messagesRequestTimeout`.
    public static let messagesSmallPageTime: Duration = .seconds(12)
    /// A page may be this much larger when it then brings all that waits: a small rest alone would cost
    /// a round trip more. 15 s at the least speed, still under `messagesRequestTimeout`.
    public static let messagesLastPageRoom = 1.25
    /// From the start of one small history page to the next: about half of the time stays free for
    /// texts, and a phone makes at most 300 of the 600 reads an hour its account has.
    public static let messagesHistoryPageGap: TimeInterval = 12
    /// A history page whose connection never came up goes again this often in a row, after the
    /// reconnect's waits: with 20 s a try that is longer than `messagesStreamSilence`, after which the
    /// stream's reconnect starts the read.
    public static let messagesHistoryUnreachedTries = 4
    /// A shorter answer says nothing of the speed.
    public static let messagesPageSpeedBytes = 2_000
    /// A longer wait for the first byte is no round trip: a satellite needs 0.6 s.
    public static let messagesUsualRoundTrip: Duration = .seconds(1)
    /// The speed of the last page counts this long: the path watch tells of another network, not of a
    /// weaker spot of the same one, and in a few minutes a person can be somewhere else. Kept too
    /// long, a whole page can cost 60 s; forgotten too early, a good link pays one short request.
    public static let messagesPageSpeedKept: Duration = .seconds(120)
    /// The "visible" signal's period while a conversation is on screen (api §7: a 15 s signal,
    /// repeated every 10 s).
    public static let messagesVisibleInterval: TimeInterval = 10
    /// The "visible" signal's next try when the stream is not up yet (a return from the
    /// background): soon enough that a push in the first seconds back is held.
    public static let messagesVisibleRetry: TimeInterval = 1
    /// A card picture's inline stand-in: the protocol allows 2,048 bytes of JPEG; 32 px on the
    /// long side at low quality fits with room to spare and blurs well.
    public static let messagesCardThumbPixels = 32

    /// A code's `n` is live this long from issue: long enough to hold a phone
    /// out and be scanned, short enough that a photo of the code is useless later.
    public static let messagesCodeLife: TimeInterval = 600
    /// Live codes kept at once; a fifth drops the oldest.
    public static let messagesCodesMax = 4
}

extension FixedChoices {
    /// How long a card waits for its picture's upload before it goes without it (the app quit or
    /// lost the network mid-upload).
    public static let messagesCardUploadWait: TimeInterval = 60
    /// How long a share the extension already had accepted waits in the outbox before it may be
    /// posted again: normally the import settles the row first, and only if the app dies in between
    /// does the post happen (the server answers it as a duplicate).
    public static let messagesHandoffSettleWait: TimeInterval = 10
}

extension FixedChoices {
    /// Commit rows one conversation may hold while they wait for their actor's key. More than this
    /// is a server filling the device, and the conversation then says it can't be verified.
    public static let messagesHeldCommitsPerConversation = 64
    /// The same for a phone whose queue keeps rows for 182 days: as many a month.
    public static let messagesHeldCommitsPerConversationKeptLong = 400
    /// How long a commit row waits for its actor's key: the 30 days a removal learned out of
    /// band takes to become final (protocol §5). Past it the conversation can't be verified.
    public static let messagesHeldCommitMaxAge: TimeInterval = 30 * 86_400
}

extension FixedChoices {
    /// Envelopes one conversation may hold behind a commit that waits for its actor's key. Past
    /// this the server is filling the device, and the rest show as messages that couldn't be
    /// opened.
    public static let messagesHeldEnvelopesPerConversation = 1000
    /// The same for a phone whose queue keeps rows for 182 days: as many a month, about 6 MB of
    /// text.
    public static let messagesHeldEnvelopesPerConversationKeptLong = 6000
}

extension FixedChoices {
    /// Envelopes of one sender that may wait for conversations this phone does not hold: as many as
    /// one conversation may hold, so one account never takes the others' room.
    public static let messagesHeldEnvelopesPerSender = 1000
    /// Envelopes that may wait for all conversations this phone does not hold: five full ones, about
    /// 5 MB of text. Accounts this person accepted have a room of this size, with the same limits
    /// inside, and all others one of theirs. Past it a row is refused as one of a conversation the
    /// account is not in.
    public static let messagesHeldEnvelopesOfAbsentGroups = 5000
    /// Messages of accepted accounts that came with their room full: the header alone waits, and the
    /// chat shows that a message is missing once it is here. One more full conversation, about 0.5 MB.
    public static let messagesHeldMarksOfFriends = 1000
    /// Commit rows that may wait for all conversations this phone does not hold: more than an
    /// account's groups begin at once.
    public static let messagesHeldCommitsOfAbsentGroups = 1000
    /// Of them by one account, so no one takes the others' room: as many as one conversation may
    /// hold on a phone with long keeping.
    public static let messagesHeldCommitsPerActor = 400
}

extension FixedChoices {
    /// Envelopes of one account that may wait, in conversations that are here, for its device to be
    /// known or for its identity change to be accepted: as many as for conversations that are not
    /// here. Past it the header alone waits, and the chat shows in its place that a message is
    /// missing.
    public static let messagesHeldForSenderPerAccount = 1000
    /// The same for a phone whose queue keeps rows for 182 days: one Accept may stand before six
    /// months of a friend's messages.
    public static let messagesHeldForSenderPerAccountKeptLong = 6000
    /// Of all accounts: five full ones. Accounts this person accepted have a room of this size, and
    /// all others one of theirs.
    public static let messagesHeldForSender = 5000
    /// With rows of 182 days: two full ones, about 12 MB of text. Only a checked friend's new key
    /// waits for an Accept, so more at once is not a person's use.
    public static let messagesHeldForSenderKeptLong = 12_000
    /// Messages whose header alone waits once that room is full, in each of the two: one more full
    /// account.
    public static let messagesHeldForSenderMarks = 1000
    /// How often in a row a full room may get no answer before the next row is refused for it: about
    /// three minutes of connects, so one account the server cannot answer for does not hold the
    /// queue for good.
    public static let messagesFullRoomTries = 10
}

extension FixedChoices {
    /// When the store's log is wiped after a chat was deleted: at once, then again while a read
    /// still needs it, within the 5 s of storage S10.4.
    public static let messagesLogWipeWaits: [TimeInterval] = [0, 0.05, 0.25, 1, 3]
}

extension FixedChoices {
    /// How long an accepted batch waits before it goes up to the history log, so a burst of stream
    /// rows is one upload. What waits is in the store and goes at the next start if the app is
    /// closed first.
    public static let messagesHistoryUploadDelay: TimeInterval = 3
    /// A parked effect (an edit, reaction or receipt whose message is not here) is dropped this
    /// long after it was parked: no message is opened later than that, from the queue or after an
    /// Accept it waited for (30 days of accepted age, 182 in the queue, 1 of margin).
    public static let messagesParkedEffectLife: TimeInterval = 213 * 86_400
    /// A phone that signs in again under a new device id sends its messages from this long back to
    /// the history log once more as snapshots: a server restore goes back at most 34 days
    /// (`restore_too_old`), so these cover every record it can have lost.
    public static let messagesHistoryReseedWindow: TimeInterval = 35 * 86_400
    /// The account's profile is read again at every connect, at most this often: a rename also
    /// arrives as a stream event, so this only covers one the phone missed, and it stays far inside
    /// the server's 120 reads an hour.
    public static let messagesProfileRecheck: TimeInterval = 30
    /// A profile photo already sent to a conversation is sent again under the same attachment while
    /// the server keeps it at least this long; past it a fresh copy goes up, so whoever reads the
    /// ref later still finds the file (deleted 30 days after upload, docs/messages-api.md §9).
    public static let messagesProfilePhotoMargin: TimeInterval = 7 * 86_400
    /// How often a connect looks for photos to send again and friends' photos still to fetch: rare
    /// enough to cost nothing on quick app switches.
    public static let messagesProfilePhotoCheck: TimeInterval = 6 * 3_600
    /// A card's picture that failed for a passing reason (no network, a timeout, a 429, a 5xx) is
    /// tried again within the run after these waits, then when the network or Plain comes back. A
    /// 429's Retry-After is waited out if longer.
    public static let messagesCardPictureRetryDelays: [TimeInterval] = [2, 15, 60]
    /// Each wait is moved by up to this share either way, so cards that failed together do not
    /// all ask again in the same instant.
    public static let messagesCardPictureRetryJitter: Double = 0.2
    /// While a picked group photo goes up, Info shows it under this much black, so it reads as not
    /// there yet. Everything else about it uses the profile photo's values (`profilePhotoSide`,
    /// `messagesProfilePhotoMargin`, `messagesProfilePhotoCheck`).
    public static let messagesGroupPhotoSendingDim = 0.35
    /// How long Info waits for a change to a group's photo to come back from the server before it
    /// says the photo changes once it is sent.
    public static let messagesGroupPhotoWait: TimeInterval = 20
    /// The days after an upload on which a phone uploads the group's photo again, before the server
    /// deletes it (`messagesGroupPhotoServerDays`). Each phone has its own day for each picture:
    /// the first uploads, and the others hear of the new copy and wait.
    public static let messagesGroupPhotoRefreshDays = 16...23
    /// The server's life for an attachment, in days (docs/messages-api.md §9).
    public static let messagesGroupPhotoServerDays = 30
    /// No ref to a group's photo is believed to last longer than this from now (the server's 30
    /// days and a day of clock difference): one that says "never expires" would be tried for good
    /// and keep a working one out.
    public static let messagesGroupPhotoRefLife: TimeInterval = 31 * 86_400
    /// Sign Out first sends what the account does not have yet, waiting at most this long: the
    /// erase never hangs on a slow network, and what did not go is kept with the pending sign-out
    /// and sent later.
    public static let messagesSignOutFlushWait: TimeInterval = 3
    /// A wait named by a 5xx holds every send of every chat, or every photo and file, and what stands
    /// before the server (a proxy, a maintenance page) may name an hour: it is believed for twice the
    /// outbox ladder's longest wait, then Plain asks again.
    public static let messagesServerWaitLimit: TimeInterval = 60
    /// A wait cut to that limit ends up to this much later, at random: the server wanted more time, so
    /// the phones refused together come back over more than `messagesOutboxReturnSpread`. Beside a
    /// minute a person does not notice it.
    public static let messagesServerWaitLimitSpread: TimeInterval = 10
    /// A server's "try again after" is believed up to a day: no limit of Plain's is longer.
    public static let messagesRetryAfterRange: ClosedRange<TimeInterval> = 0...86_400
}

// Photos, videos and files in Messages.
extension FixedChoices {
    /// The edit and unsend windows as the interface offers them (protocol §9); the engine enforces
    /// `MessagesRules`, and a test keeps the two equal.
    public static let messagesUnsendWindow: TimeInterval = 120
    public static let messagesEditWindow: TimeInterval = 900
    public static let messagesMaxEdits = 5
    /// Photos and videos one message carries (protocol §9 `media`: 1 to 10).
    public static let messagesMaxMediaItems = 10
    /// A photo's long side once sent: sharp on every iPhone screen full width and in the viewer at
    /// 2x zoom, and near 0.5 MB.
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
    /// Videos up to this size load by themselves on arrival; larger ones on a tap, with their size
    /// shown. Photos always load by themselves.
    public static let messagesAutoLoadVideoBytes = 25 << 20
    /// How often the app looks whether what was being sent when it left the screen has gone, to
    /// give iOS its background time back.
    public static let messagesSendsEndLook: Duration = .milliseconds(500)
    /// After Plain left the screen, a failed send whose next try comes within this long still holds
    /// iOS's background time: the ladder's first steps. The later ones outlast what iOS gives.
    public static let messagesSendsEndNextTry: TimeInterval = 5
    /// The longest a send without a photo or file holds that time: about what iOS gives, so the
    /// wait ends by itself where iOS does not end it.
    public static let messagesSendsEndLimit: TimeInterval = 30
    /// The larger videos that load by themselves while their chat is open on a free network (no
    /// cellular, no hotspot, no Low Data Mode): the newest ones only, so a chat with years of
    /// videos never fills the phone because it was opened once. Older ones load on a tap.
    public static let messagesOpenChatVideos = 3
    /// Downloads at once.
    public static let messagesMaxDownloads = 3
    /// An upload or download that fails for the network tries again on this ladder (seconds)
    /// and on each reconnect; an upload past its last step marks the message Not Delivered.
    public static let messagesTransferRetries: [TimeInterval] = [2, 10, 30, 120, 600]
    /// Each of those waits is moved by up to this share either way, as a reconnect's: the phones an
    /// outage held do not all ask in the same second.
    public static let messagesTransferJitter = 0.2
    /// A time the server named is never cut short: up to the same share comes on top, and at most this
    /// much, so a wait of hours stays what the server said.
    public static let messagesTransferServerSpread: TimeInterval = 30
    /// A download that got this much further than ever before starts that ladder over, so on a link
    /// that keeps breaking it goes on as long as it gets anywhere: 4 KB is 7 s at 5 kbit/s.
    public static let messagesDownloadStep = 4096
    /// A download may hear nothing for this long. Its bytes come in sealed records of up to 16 KB, of
    /// which nothing shows before the last byte: 27 s at 5 kbit/s, and 14 s for a new connection.
    public static let messagesDownloadSilence: TimeInterval = 45
    /// A download that was cut uses its address again for this long, which saves a round trip and at
    /// 5 kbit/s about 10 s. The server signs it for 5 minutes; the rest is for the connection.
    public static let messagesDownloadAddressKeep: Duration = .seconds(240)
    /// Parts of downloads that nobody went on with are kept this long, and this much and this many of
    /// them in all, the newest first: three videos of the largest size, as many as load at once. The
    /// number keeps the folder quick to read.
    public static let messagesIncomingKeep: TimeInterval = 7 * 86_400
    public static let messagesIncomingMaxBytes = 300 << 20
    public static let messagesIncomingMaxFiles = 100
    /// Earlier devices of this phone kept to leave out of its next list: more than the 5 an account's
    /// list can hold, so only tries that never landed are ever dropped for the limit.
    public static let messagesRetiringDevices = 8
}

extension FixedChoices {
    /// One upload or download may run this long: a 100 MB video over a slow cellular link
    /// (about 2 Mbit/s) takes about 7 minutes; past an hour it is stuck, and its retry starts over.
    public static let messagesTransferTimeout: TimeInterval = 3600
    /// A photo or file on the server that ends within this time goes up again before its message is
    /// written: a message without an answer is sent by itself for this long, and names the object.
    public static let messagesUploadedObjectMargin = messagesOutboxAutoRetryWithin
    /// Sealed files kept between two tries, for a request the server may have taken, are this large in
    /// all: one of the largest size. Past it the oldest goes, and its item is sealed and reserved anew.
    public static let messagesOpenReservesMaxBytes = messagesVideoMaxBytes
    /// An upload starts in parts when the last thing sent took over `messagesSlowPost` and came with
    /// fewer bytes a second than this, 28 kbit/s. At 20 kbit/s a whole PUT ends without its answer even
    /// on a steady link; at 50 it gets through, and parts take a tenth longer.
    public static let messagesUploadSlowBytes = 3_500.0
    /// That speed counts this long: the path watch tells of another network, not of a better spot of
    /// the same one. Forgotten too early, a photo starts whole and a cut costs one try.
    public static let messagesUploadSpeedKept: Duration = .seconds(120)
    /// A part of an upload is as large as the link carries in this time: a text waits no longer for its
    /// turn, and a cut costs no more.
    public static let messagesPartAim: TimeInterval = 5
    /// The next part is at most this many times the last, and on a new network this many until so many
    /// were answered: the first ones say little of the link.
    public static let messagesPartGrowth = 4
    public static let messagesPartFirstGrowth = 2
    public static let messagesPartsUntilKnown = 4
    /// After the server had no room for a part, the next few are at most this large: it keeps a share
    /// of its room for these.
    public static let messagesPartCrowdedBytes = 64 << 10
    /// The server puts an upload together within seconds, 100 MB in under 10. Each pause is time the bar
    /// stands full for nothing, so they are as short as the server allows (it names 1 s) for longer than
    /// that, then grow; after half a minute the ladder takes over.
    public static let messagesPartsFinalWaits: [TimeInterval] = Array(repeating: 1, count: 15) + [2, 3, 5, 5]
    /// An open upload the server does not know is asked for once more after this long: while the
    /// server is replaced by a new one, some requests meet the old one.
    public static let messagesPartsUnknownWait: TimeInterval = 120
    /// So many uploads of one photo or file may end without an object; then it is Not Delivered.
    public static let messagesUploadReplacements = 3
    /// How long the server keeps an upload after a part (api §9): briefly, then for a day once the
    /// lesser of this share and these bytes is stored. A photo that is Not Delivered keeps its sealed
    /// file no longer.
    public static let messagesPartsKeepFew: TimeInterval = 3600
    public static let messagesPartsKeep: TimeInterval = 24 * 3600
    public static let messagesPartsKeepShare = 8
    public static let messagesPartsKeepBytes = 1 << 20
    /// So many photos and files go up in parts at once, each with a sealed copy on the phone, and one of
    /// them at most is larger than this: a long video leaves room for a photo, and the server's limit on
    /// open uploads is never near.
    public static let messagesUploadPlaces = 2
    public static let messagesUploadSmallBytes = 8 << 20
    /// The smallest upload goes first, and every so many times the one that waited longest: a stream of
    /// photos never stops a video.
    public static let messagesUploadFairTurn = 4
    /// A part waits for texts that would go now, at most `messagesHistoryHoldLimit`, and looks this often.
    public static let messagesPartTextLook: Duration = .milliseconds(100)
    /// An upload of `bytes` may hear nothing for this long. URLSession takes a whole photo at once
    /// and hears nothing while it drains, so the limit is the time it needs at 20 kbit/s. No less
    /// than any request's; no more than 2 minutes, since a dead link holds the chat's later messages
    /// that long at each try (its address lives 5).
    public static func messagesUploadTimeout(bytes: Int) -> TimeInterval {
        min(max(messagesRequestTimeout, TimeInterval(bytes) / 2_500), 120)
    }
    /// A bundle, profile or report of `bytes` may hear nothing for this long, for the same reason:
    /// the time it needs at 5 kbit/s (600 bytes a second beside the packet headers), and 8 s for the
    /// round trip and the answer. Up to 7,200 bytes, as every usual text, it is any request's limit,
    /// so a dead link shows as early. No more than the 60 s the whole request has, after which the
    /// server gives up too: on a dead link a larger bundle holds the later messages of every chat
    /// that long, not 20 s.
    public static func messagesRequestTimeout(bytes: Int) -> TimeInterval {
        min(max(messagesRequestTimeout, 8 + TimeInterval(bytes) / 600), messagesRequestTimeout * 3)
    }
    /// A card, profile or group picture of `bytes` may hear nothing for this long: a bundle's time
    /// (above) within `messagesUploadTimeout`'s bounds. 64 KB, the largest profile or group
    /// picture, take 79 s at 8 kbit/s and 124 s at 5, silent for less of it. On a connection that
    /// was used before, iOS ends the one at 5 after 39 s, whatever the limit.
    public static func messagesPictureUploadTimeout(bytes: Int) -> TimeInterval {
        min(max(messagesUploadTimeout(bytes: bytes), 8 + TimeInterval(bytes) / 600), 120)
    }
    /// How long a profile or group picture goes up beside the texts, as long as any request may take.
    /// After it the picture goes on only until a text is sent.
    public static let messagesPictureUploadShare: Duration = .seconds(60)
    /// How far a photo on its way has come is told at each such step of it, and while bytes come at least
    /// this often: 2% of a large photo can take a minute on one bar, and the chat takes 15 s without a
    /// word for no signal (`messagesComingSilence`). A report costs one look at the rows in view.
    public static let messagesLoadStep = 0.02
    public static let messagesLoadReportEvery: Duration = .seconds(5)
    /// Minimum time between download progress callbacks when progress moved by at least
    /// `messagesDownloadProgressMinDelta`: smooth for a progress ring without an actor hop per TCP
    /// chunk.
    public static let messagesDownloadProgressMinInterval: Duration = .milliseconds(125)
    /// Maximum silence between download progress callbacks while bytes are still arriving (4 Hz,
    /// matching upload polling): keeps a slow cellular transfer visibly moving.
    public static let messagesDownloadProgressMaxSilence: Duration = .milliseconds(250)
    /// Minimum fraction change (1%) required to emit a download progress callback before
    /// `messagesDownloadProgressMaxSilence` elapses; initial and completion updates always emit.
    public static let messagesDownloadProgressMinDelta: Double = 0.01
    /// Maximum unread SSE lines buffered between `URLSession` and the engine's stream loop. Past it
    /// the connection fails and the engine reconnects: event lines are never silently dropped.
    public static let messagesStreamMaxBufferedLines = 4096
}

// Typing indicators (docs/decisions.md, "Messages: typing indicators").
extension FixedChoices {
    /// While the person keeps typing, "typing" is sent again at most this often: half the
    /// receiver's wait, so one lost signal never drops the bubble mid-sentence.
    public static let messagesTypingRefresh: TimeInterval = 5
    /// The bubble leaves this long after the last "typing" when no "stopped" came (the app was
    /// closed, the network dropped). Two refreshes.
    public static let messagesTypingTimeout: TimeInterval = 10
    /// Two typing signals of one conversation are never closer than this: the server takes one per
    /// 3 s per device per conversation (api §10), and requests can arrive closer together than they
    /// left. A "stopped" inside the gap waits for its end.
    public static let messagesTypingMinGap: TimeInterval = 3.5
    /// The next "typing" waits this many times as long as the last signal's request took, so typing
    /// has a quarter of a slow link at most. Up to 1.25 s a request, `messagesTypingRefresh` is longer
    /// and nothing changes. One without an answer counts as `messagesRequestTimeout`.
    public static let messagesTypingSlowRest: Double = 4
    /// But never longer than this: one lost signal must not keep typing silent for over a minute on a
    /// link that is good again. One signal in 30 s is little even at 5 kbit/s.
    public static let messagesTypingLongestRest: TimeInterval = 30
}

// Batching, caching and cleanup bounds (Messages performance).
extension FixedChoices {
    /// Simultaneous `/v1/accounts/{id}/devices` fetches when sealing to a group: six turn a
    /// 30-member group into about 5 round trips without spiking rate limits or memory in the Share
    /// extension.
    public static let messagesDeviceFetchConcurrency = 6
    /// Verified `TrustSnapshot` entries kept in `SnapshotCache`, by path and POSIX `stat`: normal
    /// operation holds one App Group snapshot file.
    public static let messagesSnapshotCacheCapacity = 4
    /// Attachment files removed per SQLite write transaction in `sweepAttachmentFiles`: clearing a
    /// large conversation yields the writer lock between chunks, so messages and sends never stall
    /// behind it.
    public static let messagesAttachmentSweepChunkSize = 64
}

// A photo whose message came before its object (protocol §9, `later`).
extension FixedChoices {
    /// A chat that opens asks for such a photo itself, for the edit that says "it is up" can be lost: at
    /// once, then after these gaps (seconds), the last of them again and again. Close together while an
    /// upload usually ends, and rare after, since each tells the server that somebody waits.
    public static let messagesAwaitedAskGaps: [TimeInterval] = [3600, 3600, 7200, 14_400, 28_800, 57_600, 86_400]
    /// For this long after its message: an upload may take 7 days, and the server keeps an object for 30.
    public static let messagesAwaitedAskFor: TimeInterval = 37 * 86_400
    /// One album's worth: a chat full of them never floods the server at its opening.
    public static let messagesAwaitedAskAtOnce = 10
    /// A device's word that it takes such a message holds this long: people who write each other weekly
    /// stay known, and one that went back to an older build in silence is not trusted for long.
    public static let messagesAbilityLife: TimeInterval = 14 * 86_400
    /// The account's own devices hear it again after half of that, so one lost word changes nothing.
    public static let messagesAbilityRepeat: TimeInterval = 7 * 86_400
    /// One try in this long until the server takes it, whatever became of the last: the word holds for
    /// weeks, so nobody waits for it.
    public static let messagesAbilityRetry: TimeInterval = 3_600
}
