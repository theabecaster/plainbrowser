import CryptoKit
import Foundation

/// A friend-request push's sealed `h` (wire §13, kind `r`): who asks, in which conversation, under
/// which handle, for this device only. base64url(`nonce || AES-256-GCM(key, nonce, json, label)`)
/// with key = `HMAC-SHA256(push_secret, label("plain.pushreq.v1"))`; the label is the additional
/// data. APNs sees neither the handle nor the account (docs/decisions.md, "Friend-request
/// notifications").
public enum RequestPushSeal {
    static let label = "plain.pushreq.v1"

    public struct Opened: Equatable, Sendable {
        public let account: ID16
        public let conversation: ID16
        public let handle: String
    }

    /// Nil for anything that does not open under this device's secret, or does not carry exactly
    /// an account, a conversation and a well-formed handle.
    public static func open(_ sealed: Data, pushSecret: Data) -> Opened? {
        var w = ByteWriter()
        w.label(label)
        let key = SymmetricKey(data: Crypto.hmacSHA256(key: pushSecret, w.data).raw)
        guard let box = try? AES.GCM.SealedBox(combined: sealed),
              let plain = try? AES.GCM.open(box, using: key, authenticating: Data(label.utf8)),
              let object = try? JSONSerialization.jsonObject(with: plain) as? [String: Any], object.count == 3,
              let a = object["a"] as? String, let account = ID16(uuidString: a),
              let c = object["c"] as? String, let conversation = ID16(uuidString: c),
              let handle = object["h"] as? String, isHandle(handle)
        else { return nil }
        return Opened(account: account, conversation: conversation, handle: handle)
    }

    /// A handle as the server issues them: 1 to 64 of `[a-z0-9._]`. Anything else is not shown.
    static func isHandle(_ s: String) -> Bool {
        let u = Array(s.utf8)
        return (1...64).contains(u.count) && u.allSatisfy { (0x61...0x7A).contains($0) || (0x30...0x39).contains($0) || $0 == 0x2E || $0 == 0x5F }
    }
}
