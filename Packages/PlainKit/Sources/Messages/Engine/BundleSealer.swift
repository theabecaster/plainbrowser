import Foundation
import MessagesCore

/// Signing and sealing one bundle (docs/messages-protocol.md §8 "Signing and sealing"): one
/// envelope per device of an audience already planned, each signed by the sending device and
/// sealed to that device's prekey. It holds no state and reads none: the outbox and the Share
/// extension's own send (protocol §14) both seal through it, so there is one sealing path.
enum BundleSealer {
    struct Failure: Error, Equatable { let reason: String }

    struct Sender: Sendable {
        let account: ID16
        let device: ID16
        let key: DeviceKey
    }

    /// - Parameter excluded: the member accounts the bundle names as left out (api §5).
    static func seal(
        _ content: OutboxContent, kind: StoredOutboxKind, clientID: ID16, conversation: ID16, version: UInt64, hash: Bytes32,
        sender: Sender, targets: [SealTarget], excluded: [ID16]
    ) throws(Failure) -> Wire.BundleRequest {
        guard let senderTs = Identifiers.clientIDTimestamp(clientID), let envelopeClass = EnvelopeClass(rawValue: content.envelopeClass)
        else { throw Failure(reason: "bad_item") }
        let reply: ReplyTarget? = {
            guard let c = content.replyClientID.flatMap(ID16.init(uuidString:)), let a = content.replyAuthor.flatMap(ID16.init(uuidString:))
            else { return nil }
            return ReplyTarget(clientID: c, senderAccount: a)
        }()
        let bodyHash = Crypto.sha256(content.body)
        let isMessageKind = kind == .message
        var envelopes = [BundleHashInput.Envelope]()
        for target in targets {
            let isOwn = target.account == sender.account
            // The own devices get a `self` copy; the others the bundle's class (protocol §8).
            let cls: EnvelopeClass = isOwn ? .selfCopy : envelopeClass
            var notify = Notify.none
            if !isOwn {
                if content.retractSeq != nil {
                    notify = .retract
                } else if kind == .reaction {
                    notify = content.quietAccount == target.account.uuidString ? .quiet : .none
                } else if isMessageKind, envelopeClass == .message, BodyEncoder.metNonce(content.body) == nil {
                    let pinged = content.pingAccounts.contains(target.account.uuidString) || reply?.senderAccount == target.account
                    notify = pinged ? .ping : .normal
                }
            }
            let header = EnvelopeHeader(
                envelopeClass: cls, notify: notify, conversationID: conversation, membershipVersion: version,
                membershipHash: hash, senderAccount: sender.account, senderDevice: sender.device, recipientAccount: target.account,
                recipientDevice: target.device, prekeyID: target.prekey.prekey.prekeyID, clientID: clientID, senderTs: senderTs,
                reply: reply, bodyLen: UInt32(content.body.count), bodyHash: bodyHash
            )
            let sealed: SealedEnvelope
            do {
                sealed = try Envelope.seal(header: header, body: content.body, deviceKey: sender.key, recipientPrekey: target.prekey.prekey.prekeyPub)
            } catch { throw Failure(reason: "seal") }
            envelopes.append(.init(
                deviceID: target.device, prekeyID: target.prekey.prekey.prekeyID, envelopeClass: cls, notify: notify, enc: sealed.enc, ct: sealed.ct
            ))
        }
        let input = BundleHashInput(
            clientID: clientID, conversationID: conversation, membershipVersion: version, membershipHash: hash,
            retractSeq: content.retractSeq, excluded: excluded, envelopes: envelopes
        )
        do { return try Wire.BundleRequest(input) } catch { throw Failure(reason: "bundle") }
    }
}
