import Foundation
import MessagesCore

/// The bodies this device sends (docs/messages-protocol.md §9), as UTF-8 JSON. `Body.parse` in
/// MessagesCore is the reader; a test round-trips every kind through both.
enum BodyEncoder {
    /// NFC, with the controls the protocol strips (§9 "JSON rules").
    static func clean(_ s: String) -> String { MessageText.sanitized(s.precomposedStringWithCanonicalMapping) }

    static func json(_ object: [String: Any]) -> Data {
        // Keys sorted so the same content gives the same bytes; the signature covers the bytes.
        (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes])) ?? Data("{}".utf8)
    }

    /// `typing` (§9): class `ephemeral` only, never stored.
    static func typing(on: Bool) -> Data { json(["t": "typing", "on": on]) }

    static func text(_ text: String, mentions: [ID16] = [], countdown: CountdownBody.Countdown? = nil, change: CountdownBody.Change? = nil) -> Data {
        var o: [String: Any] = ["t": "text", "text": clean(text)]
        // A change carries no mentions (chat-timer-plan §13.1).
        if !mentions.isEmpty, change == nil { o["mentions"] = mentions.map(\.uuidString) }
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

    /// The `countdown` member (chat-timer-plan §5.1, §14 T25).
    static func countdownMember(_ c: CountdownBody.Countdown) -> [String: Any] {
        var o: [String: Any] = ["duration_s": NSNumber(value: c.durationS)]
        if let line = c.line { o["line"] = NSNumber(value: line) }
        return o
    }

    struct Card: Equatable, Sendable {
        var url: String
        var title: String?
        var caption: String?
        var author: String?
        var handle: String?
        var video: Bool?
        var durationMs: UInt64?
        /// The picture's attachment ref, as the JSON object of protocol §9 ("Attachment ref").
        var imageRef: Data?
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
        return o
    }

    static func card(_ card: Card, text: String?, countdown: CountdownBody.Countdown? = nil) -> Data {
        var o = cardMembers(card)
        o["t"] = "card"
        if let text, !text.isEmpty { o["text"] = clean(text) }
        if let countdown { o[CountdownBody.member] = countdownMember(countdown) }
        return json(o)
    }

    /// `media`: 1 to 10 attachment refs (their JSON members) and an optional caption.
    static func media(_ items: [[String: Any]], text: String?) -> Data {
        var o: [String: Any] = ["t": "media", "items": items]
        if let text, !text.isEmpty { o["text"] = clean(text) }
        return json(o)
    }

    /// `file`: one file ref (its JSON members, `name` included) and an optional caption.
    static func file(_ file: [String: Any], text: String?) -> Data {
        var o: [String: Any] = ["t": "file", "file": file]
        if let text, !text.isEmpty { o["text"] = clean(text) }
        return json(o)
    }

    /// A copy of a message's body with its text replaced (an edit that reaches a copy still on its
    /// way): a `media` or `file` body keeps its items and takes the new caption; anything else
    /// becomes the text.
    static func replacingText(in body: Data, with text: String, mentions: [ID16]) -> Data {
        guard var o = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any], let t = o["t"] as? String, t == "media" || t == "file"
        else { return Self.text(text, mentions: mentions) }
        o["text"] = clean(text)
        return json(o)
    }

    static func reaction(target: ID16, targetAuthor: ID16, emoji: String, remove: Bool, answer: CountdownAnswer? = nil) -> Data {
        var o: [String: Any] = ["t": "reaction", "target": target.uuidString, "target_author": targetAuthor.uuidString, "emoji": emoji, "remove": remove]
        if let answer, !remove { o[CountdownBody.answerMember] = answer.rawValue }
        return json(o)
    }

    static func editText(target: ID16, text: String) -> Data {
        json(["t": "edit", "target": target.uuidString, "mode": "text", "text": clean(text)])
    }

    static func unsend(target: ID16, targetSeq: UInt64) -> Data {
        json(["t": "unsend", "target": target.uuidString, "target_seq": NSNumber(value: targetSeq)])
    }

    /// `seq`: a group's `read`, the reader's position (protocol §9 `receipt`, group-seen).
    static func receipt(_ state: Body.ReceiptState, targets: [ID16], seq: UInt64? = nil) -> Data {
        var o: [String: Any] = ["t": "receipt", "state": state.rawValue, "targets": targets.map(\.uuidString)]
        if let seq { o["seq"] = NSNumber(value: seq) }
        return json(o)
    }

    /// What a `profile` says about the photo (protocol §9 `profile`).
    enum ProfilePhoto: Equatable, Sendable {
        /// The photo's attachment ref, as the JSON object of protocol §9 ("Attachment ref").
        case photo(Data)
        /// No photo: friends drop the one they show (`no_avatar`).
        case none
        /// Nothing about it: a photo that could not go yet stays as friends have it.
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

    /// `commit` is the hash of the commit the name describes: the envelope's own membership hash.
    /// `of`: the `seq` of the name this only says again (a repeat); nil for a new name.
    static func groupMeta(commit: Bytes32, name: String, of: UInt64? = nil) -> Data {
        var o: [String: Any] = [
            "t": "group_meta", "commit": Base64URL.encode(commit.raw), "name": String(String.UnicodeScalarView(clean(name).unicodeScalars.prefix(64))),
        ]
        if let of { o["of"] = of }
        return json(o)
    }

    /// The group's photo (`ref`: an attachment ref's JSON; `hash`: the SHA-256 of the picture's
    /// bytes), or with `ref` nil that it has none. No `name`: the name stays, and a build before
    /// group photos refuses the body and changes nothing (protocol §9 `group_meta`).
    /// `of`: the `seq` of the change this only says again (a repeat); nil for a change.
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

    /// An ask for the group's photo (protocol §9 `group_meta`, `want_photo`), as a build of
    /// 2026-12-09 sent it. Nothing sends it now and nobody answers; kept for the tests that
    /// prove it is ignored.
    static func groupPhotoWanted(commit: Bytes32) -> Data {
        json(["t": "group_meta", "commit": Base64URL.encode(commit.raw), "want_photo": true])
    }

    static func syncPrefs(readReceipts: Bool) -> Data {
        json(["t": "sync", "op": "prefs", "read_receipts": readReceipts])
    }

    static func syncDeleteConversation(_ conversation: ID16, throughSeq: UInt64) -> Data {
        json(["t": "sync", "op": "delete_conversation", "conversation_id": conversation.uuidString, "through_seq": NSNumber(value: throughSeq)])
    }

    /// "@ana scanned your code." (docs/research/messages-share-profile.md §5.4). A kind
    /// MessagesCore does not parse: class `message`, `notify` `none`, shown as nothing.
    static func met(n: String) -> Data { json(["t": "met", "n": n]) }

    /// The `n` of a `met` body, read from the raw bytes; nil for anything else.
    static func metNonce(_ body: Data) -> String? {
        guard let o = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any], o["t"] as? String == "met",
              let n = o["n"] as? String, n.utf8.count == 22
        else { return nil }
        return n
    }
}
