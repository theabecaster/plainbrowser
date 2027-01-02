import Foundation
import MessagesCore

/// The bodies this device sends (docs/messages-protocol.md §9), as UTF-8 JSON. `Body.parse` in
/// MessagesCore is the reader.
enum BodyEncoder {
    /// NFC, with the controls the protocol strips (§9 "JSON rules").
    static func clean(_ s: String) -> String { MessageText.sanitized(s.precomposedStringWithCanonicalMapping) }

    static func json(_ object: [String: Any]) -> Data {
        // Sorted, so the same content gives the same bytes: the signature covers them.
        (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes])) ?? Data("{}".utf8)
    }

    /// `typing` (§9): class `ephemeral` only, never stored.
    static func typing(on: Bool) -> Data { json(["t": "typing", "on": on]) }

    /// `mentions`: the ids an old build pings by `@handle`. `ranges` count in `text` as given, so
    /// pass text already cleaned (`MentionedText`).
    static func text(_ text: String, mentions: [ID16] = [], ranges: [MentionRange] = [], countdown: CountdownBody.Countdown? = nil, change: CountdownBody.Change? = nil) -> Data {
        var o: [String: Any] = ["t": "text", "text": clean(text)]
        // A change carries no mentions.
        if !mentions.isEmpty, change == nil { o["mentions"] = mentions.map(\.uuidString) }
        if change == nil { put(ranges, into: &o) }
        if let countdown { o[CountdownBody.member] = countdownMember(countdown) }
        if let change {
            switch change {
            case .extend(let target):
                o[CountdownBody.changeMember] = ["target": target.uuidString.lowercased(), "add_s": NSNumber(value: MessagesRules.countdownExtendSeconds)]
            case .cancel(let target):
                o[CountdownBody.changeMember] = ["target": target.uuidString.lowercased(), "cancel": true]
            }
        }
        return json(o)
    }

    /// The `countdown` member (protocol §9).
    static func countdownMember(_ c: CountdownBody.Countdown) -> [String: Any] {
        var o: [String: Any] = ["duration_s": NSNumber(value: c.durationS)]
        if let line = c.line { o["line"] = NSNumber(value: line) }
        return o
    }

    /// Only beside the text they count.
    private static func put(_ ranges: [MentionRange], into o: inout [String: Any]) {
        guard !ranges.isEmpty, o["text"] != nil else { return }
        o[MessageMentions.member] = MessageMentions.json(ranges)
    }

    /// Who gets `ping`: unique, in order of first range.
    static func ids(_ ranges: [MentionRange]) -> [ID16] {
        var seen = Set<ID16>()
        return ranges.compactMap { seen.insert($0.account).inserted ? $0.account : nil }
    }

    /// A 2,048-byte thumbnail as base64 (2,732) and the ref's other members, rounded up.
    static let cardPictureReserve = 3_200

    /// Only the accounts whose `@handle` the text spells under a range: the only ones a build
    /// without mention ranges can ping.
    static func handleIDs(_ ranges: [MentionRange], in text: String) -> [ID16] {
        let ns = text as NSString
        return ids(ranges.filter { ns.substring(with: $0.nsRange).hasPrefix("@") })
    }

    /// A body within the protocol's 15,000 bytes: typed `@handle`s go first, then picked names from
    /// the end, until it fits. One over the limit with no mentions is returned as it is.
    ///
    /// - Parameter reserve: bytes to keep free for what is added after (a card's picture ref).
    static func fitting(
        _ ranges: [MentionRange], text: String, reserve: Int = 0, _ make: ([MentionRange]) -> Data
    ) -> (body: Data, ranges: [MentionRange]) {
        let ns = text as NSString
        let typed = ranges.filter { ns.substring(with: $0.nsRange).hasPrefix("@") }
        var kept = ranges.filter { !typed.contains($0) } + typed
        var body = make(kept.sorted { $0.start < $1.start })
        while body.count + reserve > MessagesRules.maxBodyBytes, !kept.isEmpty {
            kept.removeLast()
            body = make(kept.sorted { $0.start < $1.start })
        }
        return (body, kept.sorted { $0.start < $1.start })
    }

    struct Card: Equatable, Sendable {
        var url: String
        var title: String?
        var caption: String?
        var author: String?
        var handle: String?
        var video: Bool?
        var durationMs: UInt64?
        var imageRef: Data?
        /// A mention card: `mention` with its `page`, when kept.
        var mention: CardMention?
    }

    private static func cardMembers(_ card: Card) -> [String: Any] {
        var o: [String: Any] = ["url": card.url]
        func put(_ key: String, _ value: String?, _ max: Int) {
            guard let value else { return }
            let cleaned = clean(value)
            o[key] = String(String.UnicodeScalarView(cleaned.unicodeScalars.prefix(max)))
        }
        put("title", card.title, 300)
        put("caption", card.caption, 1000)
        put("author", card.author, 100)
        put("handle", card.handle, 100)
        if let video = card.video { o["video"] = video }
        if let d = card.durationMs { o["duration_ms"] = NSNumber(value: d) }
        if let ref = card.imageRef, let image = try? JSONSerialization.jsonObject(with: ref) { o["image"] = image }
        if let mention = card.mention {
            var m: [String: Any] = [:]
            if let page = mention.page { m["page"] = page }
            o[CardMention.member] = m
        }
        return o
    }

    static func card(_ card: Card, text: String?, ranges: [MentionRange] = [], countdown: CountdownBody.Countdown? = nil) -> Data {
        var o = cardMembers(card)
        o["t"] = "card"
        if let text, !text.isEmpty { o["text"] = clean(text) }
        if let countdown { o[CountdownBody.member] = countdownMember(countdown) }
        put(ranges, into: &o)
        return json(o)
    }

    /// A `media` body over the protocol's 15,000 bytes gets smaller previews, the largest first; one
    /// that cannot be made small enough is left out. Every item and the caption stay. Any other
    /// body, and one that fits, comes back as it is.
    static func fittingPreviews(_ body: Data) -> Data {
        guard body.count > MessagesRules.maxBodyBytes,
              var o = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any], o["t"] as? String == "media",
              var items = o["items"] as? [[String: Any]]
        else { return body }
        var previews: [(item: Int, jpeg: Data)] = []
        for i in items.indices {
            if let jpeg = (items[i].removeValue(forKey: "thumb") as? String).flatMap({ Data(base64Encoded: $0) }) { previews.append((i, jpeg)) }
        }
        o["items"] = items
        var room = MessagesRules.maxBodyBytes - json(o).count
        // `"thumb":"",` around the base64.
        let around = 11
        previews.sort { $0.jpeg.count < $1.jpeg.count }
        for (n, preview) in previews.enumerated() {
            // What the smaller ones leave goes to the larger ones.
            let share = (room / (previews.count - n) - around) / 4 * 3
            guard share > 0, let jpeg = preview.jpeg.count <= share ? preview.jpeg : MediaPreparer.smallerThumb(preview.jpeg, maxBytes: share) else { continue }
            let text = jpeg.base64EncodedString()
            items[preview.item]["thumb"] = text
            room -= text.utf8.count + around
        }
        o["items"] = items
        return json(o)
    }

    /// 1 to 10 attachment refs (their JSON members) and an optional caption.
    static func media(_ items: [[String: Any]], text: String?, ranges: [MentionRange] = []) -> Data {
        var o: [String: Any] = ["t": "media", "items": items]
        if let text, !text.isEmpty { o["text"] = clean(text) }
        put(ranges, into: &o)
        return fittingPreviews(json(o))
    }

    /// One file ref (its JSON members, `name` included) and an optional caption.
    static func file(_ file: [String: Any], text: String?, ranges: [MentionRange] = []) -> Data {
        var o: [String: Any] = ["t": "file", "file": file]
        if let text, !text.isEmpty { o["text"] = clean(text) }
        put(ranges, into: &o)
        return json(o)
    }

    /// For an edit that reaches a copy still on its way: a `media` or `file` body keeps its items
    /// and takes the new caption. The ranges are replaced with it, since they count in the text.
    static func replacingText(in body: Data, with text: String, mentions: [ID16], ranges: [MentionRange] = []) -> Data {
        guard var o = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any], let t = o["t"] as? String, t == "media" || t == "file"
        else { return Self.text(text, mentions: mentions, ranges: ranges) }
        o["text"] = clean(text)
        o.removeValue(forKey: MessageMentions.member)
        put(ranges, into: &o)
        return fittingPreviews(json(o))
    }

    /// For an edit of a message that never left, or that goes to someone again under its own id: its
    /// words, with everything else it carries, a countdown too.
    static func foldingEdit(in body: Data, text: String, mentions: [ID16] = [], ranges: [MentionRange] = []) -> Data {
        let edited = replacingText(in: body, with: text, mentions: mentions, ranges: ranges)
        guard let old = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any],
              var o = (try? JSONSerialization.jsonObject(with: edited)) as? [String: Any]
        else { return edited }
        for member in [CountdownBody.member, CountdownBody.changeMember] { o[member] = old[member] }
        return json(o)
    }

    static func reaction(target: ID16, targetAuthor: ID16, emoji: String, remove: Bool, answer: CountdownAnswer? = nil) -> Data {
        var o: [String: Any] = ["t": "reaction", "target": target.uuidString, "target_author": targetAuthor.uuidString, "emoji": emoji, "remove": remove]
        if let answer, !remove { o[CountdownBody.answerMember] = answer.rawValue }
        return json(o)
    }

    /// No ranges means the new text has none.
    static func editText(target: ID16, text: String, ranges: [MentionRange] = []) -> Data {
        var o: [String: Any] = ["t": "edit", "target": target.uuidString, "mode": "text", "text": clean(text)]
        put(ranges, into: &o)
        return json(o)
    }

    static func unsend(target: ID16, targetSeq: UInt64) -> Data {
        json(["t": "unsend", "target": target.uuidString, "target_seq": NSNumber(value: targetSeq)])
    }

    /// `seq`: a group's `read`, the reader's position (protocol §9 `receipt`).
    static func receipt(_ state: Body.ReceiptState, targets: [ID16], seq: UInt64? = nil) -> Data {
        var o: [String: Any] = ["t": "receipt", "state": state.rawValue, "targets": targets.map(\.uuidString), "can": abilities]
        if let seq { o["seq"] = NSNumber(value: seq) }
        return json(o)
    }

    static func resendRequest(targets: [ID16]) -> Data {
        json(["t": "resend_request", "targets": targets.map(\.uuidString)])
    }

    /// The answer to one. `header` is the original's for this recipient, `sig` its signature.
    static func resend(_ body: Data, header: EnvelopeHeader, sig: Data) -> Data {
        var original: [String: Any] = [
            "client_id": header.clientID.uuidString, "sender_ts": NSNumber(value: header.senderTs),
            "membership_version": NSNumber(value: header.membershipVersion), "class": header.envelopeClass.wireName, "notify": header.notify.wireName,
            "body_b64": Base64URL.encode(body), "sig": Base64URL.encode(sig),
        ]
        if let reply = header.reply {
            original["reply"] = ["client_id": reply.clientID.uuidString, "sender_account": reply.senderAccount.uuidString]
        }
        return json(["t": "resend", "original": original])
    }

    enum ProfilePhoto: Equatable, Sendable {
        case photo(Data)
        /// Friends drop the one they show (`no_avatar`).
        case none
        /// A photo that could not go yet stays as friends have it.
        case unchanged
    }

    static func profile(name: String, photo: ProfilePhoto = .unchanged) -> Data {
        var o: [String: Any] = ["t": "profile", "name": String(String.UnicodeScalarView(clean(name).unicodeScalars.prefix(64)))]
        switch photo {
        case .photo(let ref): if let avatar = try? JSONSerialization.jsonObject(with: ref) { o["avatar"] = avatar }
        case .none: o["no_avatar"] = true
        case .unchanged: break
        }
        return json(o)
    }

    /// `commit` is the envelope's own membership hash. `of`: the `seq` of the name this only
    /// repeats; nil for a new name.
    static func groupMeta(commit: Bytes32, name: String, of: UInt64? = nil) -> Data {
        var o: [String: Any] = [
            "t": "group_meta", "commit": Base64URL.encode(commit.raw), "name": String(String.UnicodeScalarView(clean(name).unicodeScalars.prefix(64))),
        ]
        if let of { o["of"] = of }
        return json(o)
    }

    /// `ref`: an attachment ref's JSON, nil for no photo; `hash`: the SHA-256 of the picture's
    /// bytes. No `name`, so the name stays (protocol §9 `group_meta`). `of`: the `seq` of the
    /// change this only repeats; nil for a change.
    static func groupPhoto(commit: Bytes32, ref: Data?, hash: Bytes32?, of: UInt64? = nil) -> Data {
        var o: [String: Any] = ["t": "group_meta", "commit": Base64URL.encode(commit.raw)]
        if let of { o["of"] = of }
        if let ref, let hash, let photo = try? JSONSerialization.jsonObject(with: ref) {
            o["photo"] = photo
            o["photo_hash"] = Base64URL.encode(hash.raw)
        } else {
            o["no_photo"] = true
        }
        return json(o)
    }

    /// An old build's ask for the group's photo. Only for the tests that prove it is ignored.
    static func groupPhotoWanted(commit: Bytes32) -> Data {
        json(["t": "group_meta", "commit": Base64URL.encode(commit.raw), "want_photo": true])
    }

    /// What this build takes, in every `receipt` and `sync`: one without it says that the device
    /// went back to a build that does not (protocol §9 `receipt`).
    static let abilities = [MessagesRules.canLater]

    static func syncCan() -> Data { json(["t": "sync", "op": "can", "can": abilities]) }

    static func syncPrefs(readReceipts: Bool) -> Data {
        json(["t": "sync", "op": "prefs", "read_receipts": readReceipts, "can": abilities])
    }

    static func syncDeleteConversation(_ conversation: ID16, throughSeq: UInt64, deleteID: ID16) -> Data {
        json([
            "t": "sync", "op": "delete_conversation", "conversation_id": conversation.uuidString, "through_seq": NSNumber(value: throughSeq),
            "delete_id": deleteID.uuidString, "can": abilities,
        ])
    }

    /// "@ana scanned your code." Class `message`, `notify` `none`, shown as nothing.
    static func met(n: String) -> Data { json(["t": "met", "n": n]) }

    static func metNonce(_ body: Data) -> String? {
        guard let o = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any], o["t"] as? String == "met",
              let n = o["n"] as? String, n.utf8.count == 22
        else { return nil }
        return n
    }
}
