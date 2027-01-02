import BrowserCore
import Foundation
import MessagesCore

/// The fixed values of Messages' notifications on the device. The server's gates and counts are its
/// own (`server/internal/devices/push.go`).
public enum NotificationChoices {
    /// How long a notification's tap waits on a cold launch for the window, the account and the
    /// conversation (seconds); past this Messages opens on its list. Outside the iOS-only
    /// notifications code, as Notices (built on every platform) uses it too.
    public static let openWait = 10
    public static let category = "msg"
    public static let replyAction = "msg.reply"
    /// Shown for any push the extension cannot verify or open, and under hidden previews.
    public static let genericBody = String(localized: "NEW_MESSAGE", defaultValue: "New message")
    /// The row for an inline reply that could not be sent or queued. With nowhere to keep the
    /// reply, the body is the reply itself, so the words are not lost.
    public static let replyNotSentTitle = String(localized: "Reply not sent")
    public static let replyKeptAsDraft = String(localized: "It's saved as a draft in the chat.")
    /// Empty, so iOS shows the app's own name where the title would be.
    public static let genericTitle = ""
    /// `userInfo` member the extension adds (local only; never sent anywhere): the conversation id.
    public static let conversationKey = "plain.c"
    /// The account the notification was made for (local only), so an inline reply after an account
    /// switch is refused rather than sent as the new account.
    public static let originAccountKey = "plain.o"
    /// A friend request's row: its own category, with no actions, and one thread for every request.
    public static let requestCategory = "req"
    public static let requestThread = "requests"
    /// What a request row says when the extension cannot open it, and under hidden previews. The
    /// server sends the same words.
    public static let requestGenericBody = String(localized: "New friend request")
    /// Who asks, never what they wrote. A name when this device knows one, else the handle.
    public static func requestBody(name: String?, handle: String) -> String {
        if let name = ShownName.given(name) { return String(localized: "\(name) wants to add you") }
        return String(localized: "@\(handle) wants to add you")
    }
    /// The one moderation push (docs/messages-api.md §12b): a plain alert whose `loc-key` is these
    /// words, no category and no `p`, collapse id `plain.account`. The key is the English words
    /// themselves, so a build without the Localizable.strings entry still shows them.
    public static let accountUpdateKey = "An update about your account"
    public static let accountUpdateCollapseID = "plain.account"
    /// Only the server's key counts, never the shown words (they are in the phone's language):
    /// Plain's own local rows and the owner's report push have no category either, and no key.
    public static func isAccountUpdate(category: String, userInfo: [AnyHashable: Any]) -> Bool {
        guard category.isEmpty, userInfo["p"] == nil,
              let aps = userInfo["aps"] as? [AnyHashable: Any], let alert = aps["alert"] as? [AnyHashable: Any]
        else { return false }
        return alert["loc-key"] as? String == accountUpdateKey
    }
    /// The site a claim's push names: a push with no category and a `site` that is a thread's key.
    static func site(category: String, userInfo: [AnyHashable: Any]) -> String? {
        guard category.isEmpty, let site = userInfo["site"] as? String, CommentHost.isKey(site) else { return nil }
        return site
    }
    /// The asker's account id on a request row (local only), so the app removes the row once that
    /// request is answered.
    public static let requesterKey = "plain.a"
    /// Marks a row that should not show at all, which iOS makes the extension show (no filtering
    /// entitlement): the app gives it no in-app notice.
    public static let unwantedKey = "plain.x"
    /// The extension's one fetch, before the generic row shows. The extension has about 30 s in
    /// all.
    public static let fetchTimeout: TimeInterval = 8
    /// A lock-screen row shows a few lines, and the extension has 24 MB.
    public static let maxBodyScalars = 300
    /// A reaction row quotes the reacted-to message's first line up to here.
    public static let reactionQuoteScalars = 80
    /// The largest sealed photo fetched for its row. A photo as Plain sends it is about 0.3 to 1.5
    /// MB; a larger one costs data and the extension's 30 seconds for a small picture, and its row
    /// stays text.
    public static let pictureMaxBytes = 4 << 20
    /// The picture's fetch and download in all, after the envelope's own fetch: the row then shows
    /// as text, well inside the 30 seconds.
    public static let pictureTimeout: TimeInterval = 8
    /// Seconds into the extension's run. At 30 s `serviceExtensionTimeWillExpire` would deliver the
    /// generic row instead of the one already made, so 5 s stay free for the hand-off.
    public static let countdownRecordDeadlineSeconds: Int64 = 25
    /// A `delivered` receipt's requests in all. The notification is already handed over, but iOS
    /// keeps the extension running meanwhile.
    public static let receiptLimit: Duration = .seconds(5)
    /// Seconds without a byte that end one of its requests. Below the limit, so a connection that
    /// died while iOS had the extension suspended times out and the next receipt opens another
    /// (`RequestSessions`); a request cut off by the limit would keep it.
    public static let receiptSilence: TimeInterval = 4
    /// Bytes of one answer to the receipt's requests: five devices' prekeys are about 40 KB and a
    /// page of 100 device lists about 200 KB, and the extension has 24 MB.
    public static let receiptMaxAnswerBytes = 512 << 10
    /// The server takes 120 receipts, edits, unsends and reads a minute from an account, on all its
    /// phones together. Five phones at this rate leave the app 20 of them.
    public static let receiptsPerMinute = 20
    /// The picture handed to iOS, long side in pixels: about 3 MB decoded of the extension's 24 MB.
    public static let picturePixels = 1024
    /// The largest picture the extension reads, on its long side, from the picture's header: twice
    /// what Plain sends, and a picture made to decode huge from a few bytes never reaches the
    /// decoder.
    public static let pictureSourceMaxPixels = 4096

    // Comment mentions.
    /// A mention card's row: its own category, with no inline Reply (under "Mentioned you on …" a
    /// Reply field reads as a public reply).
    public static let commentMentionCategory = "msg.cm"
    /// Only an unredacted mention row carries these (local only): `<host>/<comment id>`, the card's
    /// message id, and the account the row was made for. Never the page: Notification Center keeps
    /// `userInfo` outside Plain's encrypted store, and the tap reads the page from the stored card.
    public static let commentMentionKey = "plain.cm"
    public static let messageKey = "plain.m"
    public static let accountKey = "plain.u"

    /// Every row that shows a message: sweeps, unsends and taps treat them the same.
    public static func isMessageCategory(_ category: String) -> Bool {
        category == self.category || category == commentMentionCategory || category == CountdownNotifications.category
    }

    /// `Mentioned you on nytimes.com: “<first line>”`, or without a caption `Mentioned you on
    /// nytimes.com`.
    public static func commentMentionBody(host: String, caption: String?) -> String {
        let line = caption.flatMap { $0.split(separator: "\n", omittingEmptySubsequences: true).first }
            .map { MessageText.sanitized(String($0)).trimmingCharacters(in: .whitespaces) } ?? ""
        let head = String(localized: "Mentioned you on \(host)")
        guard !line.isEmpty else { return NotificationComposer.clipped(head) }
        return NotificationComposer.clipped(head + ": \u{201C}" + line + "\u{201D}")
    }
}

/// The server's choices, which the extension may lower and never raise.
public struct PushPresentation: Equatable, Sendable {
    public var sound: Bool
    public var passive: Bool

    public init(sound: Bool, passive: Bool) {
        self.sound = sound
        self.passive = passive
    }
}

public struct NotificationPlan: Equatable, Sendable {
    public struct Person: Equatable, Sendable {
        public var accountID: ID16
        public var handle: String
        public var name: String
        public var avatar: String?
    }

    public struct Group: Equatable, Sendable {
        public var name: String?
        public var avatar: String?
        /// The other members, for an unnamed group's title (made by iOS).
        public var members: [Person]
    }

    /// The title when iOS has no intent to take one from.
    public var title: String
    public var body: String
    public var subtitle: String?
    public var sound: Bool
    public var passive: Bool
    /// Set when the push was opened and verified.
    public var conversation: ID16?
    public var sender: Person?
    public var group: Group?
    public var mentionsMe = false
    public var replyToMe = false
    /// A row rebuilt after an unsend shows another message than its push named: that message's seq.
    public var shownSeq: UInt64?
    /// Videos and files stay text: a frame of a video needs the whole file.
    public var picture: NotificationPicture?
    /// The message is a photo, a video, a file or a link, and whether its row was made for a Hide
    /// Media chat: a row made before Hide Media went on never shows after
    /// (`NotificationProcessor.stillShows`).
    public var carriesMedia = false
    public var madeHidingMedia = false
    /// The message's client id, and whether its row was made as "Hidden message": a row made before
    /// its Hide never shows after.
    public var messageID: ID16?
    public var madeHidden = false
    /// The row shows a message of its own, not a reaction or a countdown's change: only then does a
    /// reply to it read up to it. An effect's id names no message, and its sender could give a
    /// later one the same id.
    public var isMessage = false
    public var countdown: CountdownPush?
    /// A countdown's own words, with no sender prefix; nil for a hidden message, Hide Media, and
    /// every other message.
    public var countdownWords: String?
    /// A mention card's row: `<host>/<comment id>`, and the account it was made for. Nil for a
    /// redacted or degraded one.
    public var commentRoute: String?
    public var madeFor: ID16?
    /// The ordinary card body, shown when hidden previews turn a mention row back into an ordinary
    /// `msg` row.
    public var plainBody: String?

    public var category: String { commentRoute == nil ? NotificationChoices.category : NotificationChoices.commentMentionCategory }

    public static let generic = NotificationPlan(
        title: NotificationChoices.genericTitle, body: NotificationChoices.genericBody, subtitle: nil, sound: false, passive: true
    )
}

/// What a push says about countdowns.
public enum CountdownPush: Equatable, Sendable {
    /// `senderTs` is the sender's clock at the send, only to show "10 min" and the buttons; the app
    /// decides everything else.
    case countdown(key: String, durationS: UInt64, senderTs: UInt64, sender: ID16, seq: UInt64)
    /// A +5 or cancel for the countdown `targetKey`, at the row's `seq`.
    case change(targetKey: String, sender: ID16, seq: UInt64, isCancel: Bool)
}

public enum NotificationComposer {
    public static func plan(
        info: Wire.PushPayload.Info, presentation: PushPresentation, outcome: NSEOutcome, snapshot: TrustSnapshot?, nowMs: UInt64
    ) -> NotificationPlan {
        guard case .show(let opened) = outcome, let snapshot, let conversation = snapshot.conversation(opened.header.conversationID)
        else { return .generic }
        // A group's mentions read as the bubble shows them, from the same accepted ranges the
        // `ping` rule used.
        var ranges = [MentionRange]()
        var mentioned: String?
        if conversation.kind == .group, let words = opened.body.messageText {
            var listed = [ID16]()
            if case .text(_, let mentions) = opened.body { listed = mentions }
            ranges = MessageMentions.ofMembers(
                MessageMentions.readerRanges(
                    supplied: opened.mentionRanges, text: words, listed: listed,
                    handles: { account in account == snapshot.accountID ? snapshot.selfHandle : snapshot.contact(account)?.handle }
                ),
                members: Set(conversation.members.map(\.account)), sender: opened.header.senderAccount
            )
            if !ranges.isEmpty {
                // Named only when its words named that person; otherwise its words show as sent.
                mentioned = MentionDisplay.make(text: words, ranges: ranges) { range, sent in
                    let person: (name: String?, handle: String?) = range.account == snapshot.accountID
                        ? (snapshot.selfName, snapshot.selfHandle)
                        : (snapshot.contact(range.account).map { ShownName.of(name: $0.name, handle: $0.handle) }, snapshot.contact(range.account)?.handle)
                    return MessageMentions.wordsName(sent, name: person.name, handle: person.handle)
                        ? MentionDisplay.mentionName(name: person.name, handle: person.handle) : nil
                }.text
            }
        }
        guard let shown = conversation.hidesMedia ? (hiddenText(opened.body) ?? bodyText(opened.body, me: snapshot.accountID, words: mentioned))
            : bodyText(opened.body, me: snapshot.accountID, words: mentioned)
        else { return .generic }
        let marked = conversation.hiddenMessages.contains(opened.header.clientID)
        // Without the line old builds read.
        let countdownMember = CountdownBody.countdown(inBody: opened.plaintext.body)
        let words = countdownMember?.line != nil ? CountdownBody.display(shown, line: countdownMember?.line) : shown
        let text = marked ? HiddenLines.message : words
        let h = opened.header
        let contact = snapshot.contact(h.senderAccount)
        // A push for this account's own message is never sent; fail closed.
        guard let contact else { return .generic }
        let sender = person(contact)
        let isGroup = conversation.kind == .group
        let muted = (conversation.mutedUntil ?? 0) > nowMs

        // Lower, never raise. A Mentions row whose `ping` does not stand is shown quietly; a muted
        // conversation interrupts only for a standing ping in a group; a reaction never interrupts.
        let pingStands = info.k == .mentions && opened.notify == .ping
        var lowered = false
        // In a DM no mention stands, but a DM's message is to the reader anyway: the server's level
        // stays.
        if info.k == .mentions, !pingStands, isGroup { lowered = true }
        if muted, !(isGroup && pingStands) { lowered = true }
        if case .reaction = opened.body { lowered = true }
        let change = CountdownBody.change(inBody: opened.plaintext.body)
        if change != nil { lowered = true }

        var plan = NotificationPlan(
            title: isGroup ? (conversation.name ?? sender.name) : sender.name,
            body: isGroup ? sender.name + ": " + text : text,
            subtitle: subtitle(info: info, sender: sender, isGroup: isGroup),
            sound: presentation.sound && !lowered,
            passive: presentation.passive || lowered
        )
        plan.conversation = h.conversationID
        plan.sender = sender
        plan.picture = conversation.hidesMedia || marked ? nil : NotificationPicture(opened.body)
        plan.carriesMedia = hiddenText(opened.body) != nil
        plan.madeHidingMedia = conversation.hidesMedia || marked
        plan.messageID = opened.header.clientID
        plan.madeHidden = marked
        plan.isMessage = switch opened.body {
        case .text, .card, .media, .file: change == nil
        default: false
        }
        // Countdowns only in an accepted chat: a request's is text.
        if conversation.state == .accepted {
            if let c = countdownMember {
                plan.countdown = .countdown(
                    key: CountdownBody.key(conversation: h.conversationID, sender: h.senderAccount, clientID: h.clientID), durationS: c.durationS,
                    senderTs: h.senderTs, sender: h.senderAccount, seq: info.s
                )
                if !marked, !conversation.hidesMedia { plan.countdownWords = words }
            } else if let change, let reply = h.reply, reply.clientID == change.target, reply.senderAccount == h.senderAccount {
                plan.countdown = .change(
                    targetKey: CountdownBody.key(conversation: h.conversationID, sender: h.senderAccount, clientID: change.target),
                    sender: h.senderAccount, seq: info.s, isCancel: { if case .cancel = change { true } else { false } }()
                )
            }
        }
        if case .card(let card, _) = opened.body, let target = CommentMentionRules.target(of: card),
           CommentMentionRules.isMentionCard(
               isDM: conversation.kind == .dm, isAccepted: conversation.state == .accepted, isRequest: conversation.state == .request,
               senderBlocked: contact.blocked
           ) {
            // A card for a comment over 24 hours old must not wake anyone, redacted or not.
            if CommentMentionRules.isLate(comment: target.comment, nowMs: nowMs) {
                plan.sound = false
                plan.passive = true
            }
            // Its own words, category and route only when nothing redacts the row.
            if !conversation.hidesMedia, !marked {
                plan.plainBody = plan.body
                plan.body = NotificationChoices.commentMentionBody(host: target.host, caption: card.caption)
                plan.commentRoute = target.routeKey
                plan.madeFor = snapshot.accountID
            }
        }
        if isGroup {
            plan.group = NotificationPlan.Group(
                name: conversation.name, avatar: conversation.avatar,
                members: conversation.members.compactMap { m in
                    m.account == snapshot.accountID || m.account == h.senderAccount ? nil : snapshot.contact(m.account).map(person)
                }
            )
        }
        if pingStands {
            if let reply = h.reply, reply.senderAccount == snapshot.accountID { plan.replyToMe = true }
            // Only from the one accepted set, never a raw scan.
            if let words = opened.body.messageText,
               MessageMentions.mentionsReader(ranges, text: words, account: snapshot.accountID, name: snapshot.selfName, handle: snapshot.selfHandle) {
                plan.mentionsMe = true
            }
        }
        return plan
    }

    /// The row an unsend rebuilds from the unsender's own previous message, passive and silent.
    public static func rebuilt(previous: Body.UnsendPrevious, conversation id: ID16, snapshot: TrustSnapshot) -> NotificationPlan? {
        guard let contact = snapshot.contact(previous.sender), let conversation = snapshot.conversation(id) else { return nil }
        // The previous message may be a hidden one: the row is removed, never rebuilt.
        if conversation.hidesMedia || conversation.hasHidden { return nil }
        let sender = person(contact)
        var plan = NotificationPlan(
            title: conversation.kind == .group ? (conversation.name ?? sender.name) : sender.name,
            body: sender.name + ": " + clipped(previous.text), subtitle: nil, sound: false, passive: true
        )
        plan.conversation = id
        plan.sender = sender
        plan.shownSeq = previous.seq
        return plan
    }

    /// Only an unredacted mention row, with previews shown, carries its route; any other is `msg`
    /// with none of it, so it can only open the chat. Never the page.
    public static func route(for plan: NotificationPlan, previewsShown: Bool) -> (category: String, userInfo: [String: String]) {
        guard previewsShown, let route = plan.commentRoute, let conversation = plan.conversation, let message = plan.messageID,
              let account = plan.madeFor
        else { return (NotificationChoices.category, [:]) }
        return (NotificationChoices.commentMentionCategory, [
            NotificationChoices.commentMentionKey: route, NotificationChoices.messageKey: message.uuidString,
            NotificationChoices.accountKey: account.uuidString, NotificationChoices.conversationKey: conversation.uuidString,
        ])
    }

    /// A mention row's words only when `route(for:previewsShown:)` keeps its category; else the
    /// ordinary card body.
    public static func shownBody(for plan: NotificationPlan, previewsShown: Bool) -> String {
        guard route(for: plan, previewsShown: previewsShown).category == NotificationChoices.commentMentionCategory else {
            return plan.plainBody ?? plan.body
        }
        return plan.body
    }

    /// Nil for any other row, or one Plain did not write.
    public static func commentMentionTap(category: String, userInfo: [AnyHashable: Any]) -> CommentMentionTap? {
        guard category == NotificationChoices.commentMentionCategory,
              let route = userInfo[NotificationChoices.commentMentionKey] as? String, let target = CommentMentionTarget.parse(routeKey: route),
              let conversation = userInfo[NotificationChoices.conversationKey] as? String, ID16(uuidString: conversation.lowercased()) != nil,
              let message = userInfo[NotificationChoices.messageKey] as? String, ID16(uuidString: message.lowercased()) != nil,
              let account = userInfo[NotificationChoices.accountKey] as? String, ID16(uuidString: account.lowercased()) != nil
        else { return nil }
        return CommentMentionTap(
            accountID: account.lowercased(), conversationID: conversation.lowercased(), messageID: message.lowercased(), host: target.host,
            comment: target.comment
        )
    }

    static func person(_ c: TrustSnapshot.Contact) -> NotificationPlan.Person {
        .init(accountID: c.accountID, handle: c.handle, name: ShownName.of(name: c.name, handle: c.handle), avatar: c.avatar)
    }

    /// What a Hide Media chat's row says: the kind, never a caption, a count, a file's name or a
    /// card's title. Nil for any other body.
    static func hiddenText(_ body: Body) -> String? {
        switch body {
        case .card: HiddenLines.link
        case .file: HiddenLines.file
        case .media(let items, _): !items.isEmpty && items.allSatisfy { $0.type == .mp4 } ? HiddenLines.video : HiddenLines.photo
        default: nil
        }
    }

    /// Nil: a kind that is never shown. `me`: this account, for a reaction's target.
    /// - Parameter words: the message's text as shown (its mentions named), when it has any.
    static func bodyText(_ body: Body, me: ID16?, words: String? = nil) -> String? {
        switch body {
        case .text(let text, _): clipped(words ?? text)
        case .card(_, let text): firstLine(words ?? text) ?? String(localized: "Sent a link")
        case .media(let items, let text): firstLine(words ?? text) ?? Self.mediaLine(items)
        case .file(let file, let text): firstLine(words ?? text) ?? clipped(file.name)
        // The extension holds no history, so it cannot read the target: the row says "your
        // message".
        case .reaction: reactionText(body, me: me, target: nil)
        default: nil
        }
    }

    /// The reaction and what it was to. A reaction whose signed `target_author` is not `me` never
    /// says "your": the server's `quiet` is only the sender's claim. `target`: only from a source
    /// that holds this account's own messages and drops unsent and deleted ones; nil says "your
    /// message". Nil result: a removal, which never shows.
    static func reactionText(_ body: Body, me: ID16?, target: ReactionTarget?) -> String? {
        guard case .reaction(_, let author, let emoji, let remove) = body, !remove else { return nil }
        if let me, author != me { return String(localized: "Reacted \(emoji) to a message") }
        guard let target else { return String(localized: "Reacted \(emoji) to your message") }
        switch target {
        case .quote(let text):
            guard let quote = quoted(text) else { return String(localized: "Reacted \(emoji) to your message") }
            return String(localized: "Reacted \(emoji) to \u{201C}\(quote)\u{201D}")
        case .photo: return String(localized: "Reacted \(emoji) to your photo")
        case .photos: return String(localized: "Reacted \(emoji) to your photos")
        case .video: return String(localized: "Reacted \(emoji) to your video")
        case .videos: return String(localized: "Reacted \(emoji) to your videos")
        case .photosAndVideos: return String(localized: "Reacted \(emoji) to your photos and videos")
        case .link: return String(localized: "Reacted \(emoji) to your link")
        }
    }

    /// The message's first line, sanitized and cut at `NotificationChoices.reactionQuoteScalars`.
    /// Nil when nothing readable is left.
    static func quoted(_ text: String) -> String? {
        guard let line = MessageText.sanitized(text).split(separator: "\n", omittingEmptySubsequences: true).first else { return nil }
        let s = line.trimmingCharacters(in: .whitespaces)
        guard !s.isEmpty else { return nil }
        guard s.unicodeScalars.count > NotificationChoices.reactionQuoteScalars else { return s }
        let cut = String(String.UnicodeScalarView(s.unicodeScalars.prefix(NotificationChoices.reactionQuoteScalars)))
        return cut.trimmingCharacters(in: .whitespaces) + "…"
    }

    /// "Photo", "Video", "3 Photos", "2 Photos, 1 Video".
    static func mediaLine(_ items: [AttachmentRef]) -> String {
        let videos = items.filter { $0.type == .mp4 }.count
        let photos = items.count - videos
        switch (photos, videos) {
        case (0, 1): return String(localized: "Video")
        case (1, 0): return String(localized: "Photo")
        case (0, _): return String(localized: "\(videos) Videos")
        case (_, 0): return String(localized: "\(photos) Photos")
        default: return String(localized: "\(photos) Photos, \(videos) Videos")
        }
    }

    /// "4 new", "2 mentions", "Ana and 3 more · 9 new". Nothing for a single message.
    static func subtitle(info: Wire.PushPayload.Info, sender: NotificationPlan.Person, isGroup: Bool) -> String? {
        let n = info.n ?? 1, w = info.w ?? 0
        guard n > 1 else { return nil }
        if info.k == .mentions { return String(localized: "\(Int(clamping: n)) mentions") }
        if isGroup, w > 0 { return String(localized: "\(sender.name) and \(Int(clamping: w)) more · \(Int(clamping: n)) new") }
        return String(localized: "\(Int(clamping: n)) new")
    }

    private static func firstLine(_ text: String?) -> String? {
        guard let line = text?.split(separator: "\n", omittingEmptySubsequences: true).first else { return nil }
        let s = clipped(String(line))
        return s.isEmpty ? nil : s
    }

    static func clipped(_ text: String) -> String {
        let s = MessageText.sanitized(text).trimmingCharacters(in: .whitespacesAndNewlines)
        guard s.unicodeScalars.count > NotificationChoices.maxBodyScalars else { return s }
        return String(String.UnicodeScalarView(s.unicodeScalars.prefix(NotificationChoices.maxBodyScalars))) + "…"
    }
}


/// What a reaction row says the reaction was to. No source exists in the extension yet, so rows say
/// "your message".
enum ReactionTarget: Equatable, Sendable {
    /// A text, a caption, a link's text, a file's name.
    case quote(String)
    case photo, photos, video, videos, photosAndVideos
    /// A link with no text of its own.
    case link

    /// Nil for a kind that is not a message.
    init?(_ body: Body) {
        switch body {
        case .text(let text, _): self = .quote(text)
        case .card(_, let text): self = text.flatMap { NotificationComposer.quoted($0) }.map(Self.quote) ?? .link
        case .media(let items, let text):
            if let caption = text.flatMap({ NotificationComposer.quoted($0) }) { self = .quote(caption); return }
            let videos = items.filter { $0.type == .mp4 }.count, photos = items.count - videos
            switch (photos, videos) {
            case (0, 0): return nil
            case (1, 0): self = .photo
            case (_, 0): self = .photos
            case (0, 1): self = .video
            case (0, _): self = .videos
            default: self = .photosAndVideos
            }
        case .file(let file, let text): self = .quote(text.flatMap { NotificationComposer.quoted($0) } ?? file.name)
        default: return nil
        }
    }
}

/// The photo a notification shows: the first item of a `media` message, when it is a picture whose
/// sealed object is at most `NotificationChoices.pictureMaxBytes`. None for a `later` one: its object may
/// not be up yet.
public struct NotificationPicture: Equatable, Sendable {
    public let id: ID16
    public let key: Data
    public let sha256: Bytes32
    public let size: UInt64

    init(id: ID16, key: Data, sha256: Bytes32, size: UInt64) {
        self.id = id
        self.key = key
        self.sha256 = sha256
        self.size = size
    }

    init?(_ body: Body) {
        guard case .media(let items, _) = body, let first = items.first, first.type != .mp4, !first.later,
              first.size > 0, first.size <= UInt64(NotificationChoices.pictureMaxBytes)
        else { return nil }
        id = first.id
        key = first.key
        sha256 = first.sha256
        size = first.size
    }
}
