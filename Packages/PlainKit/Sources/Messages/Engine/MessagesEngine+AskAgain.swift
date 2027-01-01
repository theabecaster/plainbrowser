import BrowserCore
import Foundation
import MessagesCore
import PlainSQLite

// A message that did not open is asked for from the device that sealed it (protocol §11 "Resend
// requests"). Each device keeps what it sealed for that long (storage S13.11).

/// `sent_record.header`: what the envelopes of one bundle share, beside the record's own columns.
struct SentHeader: Equatable, Sendable {
    let version: UInt64
    let hash: Bytes32
    let reply: ReplyTarget?

    var data: Data {
        var w = ByteWriter(capacity: 72)
        w.u64(version)
        w.b32(hash)
        if let reply {
            w.id(reply.clientID)
            w.id(reply.senderAccount)
        }
        return w.data
    }

    init(version: UInt64, hash: Bytes32, reply: ReplyTarget?) {
        self.version = version
        self.hash = hash
        self.reply = reply
    }

    init?(_ data: Data) {
        var r = ByteReader(data)
        guard let version = try? r.u64(), let hash = try? r.b32() else { return nil }
        self.version = version
        self.hash = hash
        guard r.remaining > 0 else { reply = nil; return }
        guard let client = try? r.id(), let sender = try? r.id(), r.remaining == 0 else { return nil }
        reply = ReplyTarget(clientID: client, senderAccount: sender)
    }
}

extension MessagesEngine {
    // MARK: Keep

    /// What `bundle` was sealed from and the devices of other accounts it is for, in the caller's
    /// transaction. Only a bundle of class `message`: a control envelope that does not open leaves
    /// no placeholder, so nobody asks for it.
    /// - Parameter message: the row it is about; its client id is the record's target when it is not
    ///   the bundle's own (a reaction, a copy for someone left out).
    nonisolated static func keepSent(
        _ bundle: Wire.BundleRequest, of content: OutboxContent, kind: StoredOutboxKind, message: Int64?, conversationRow: Int64, in db: Database
    ) throws {
        guard content.envelopeClass == EnvelopeClass.message.rawValue, let hash = Bytes32(bundle.membershipHash.data),
              let sentAt = Identifiers.clientIDTimestamp(bundle.clientID)
        else { return }
        let client = bundle.clientID.bytes
        try db.cachedStatement(sql: "DELETE FROM sent_record WHERE client_id = ?").execute(arguments: [client])
        try db.cachedStatement(sql: """
            INSERT INTO sent_record (client_id, conversation_id, target_client_id, header, body, sent_at)
            VALUES (?1, ?2, (SELECT client_id FROM message WHERE id = ?3 AND client_id != ?1), ?4, ?5, ?6)
            """).execute(arguments: [
                client, conversationRow, message, SentHeader(version: bundle.membershipVersion, hash: hash, reply: content.reply).data,
                sealedContent(content, kind: kind, at: hash).body, Int64(clamping: sentAt),
            ])
        let device = try db.cachedStatement(sql: "INSERT INTO sent_audience (client_id, device_id, notify) VALUES (?, ?, ?)")
        for envelope in bundle.envelopes where envelope.envelopeClass == .message {
            try device.execute(arguments: [client, envelope.deviceID.uuidString, Int64(envelope.notify.rawValue)])
        }
    }

    /// Past the days in which a device may ask (storage S13.11).
    func expireSentRecords() async {
        guard let store else { return }
        let before = Int64(clamping: nowMs - min(nowMs, MessagesRules.resendRequestWindowMs))
        while let gone = await store.attempt("messages.expireSent", { db -> Int in
            try db.execute(
                sql: "DELETE FROM sent_record WHERE client_id IN (SELECT client_id FROM sent_record WHERE sent_at < ? LIMIT ?)",
                arguments: [before, FixedChoices.messagesSentRecordsAtOnce]
            )
            return db.changesCount
        }), gone == FixedChoices.messagesSentRecordsAtOnce {}
    }
}
