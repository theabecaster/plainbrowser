import Foundation

/// Accounts, devices and prekeys (wire §4).
extension Wire {
    /// A device list as it travels: `{dl, sig}` (wire §4, protocol §5).
    public struct SignedList: Wire.Model {
        public let dl: B64
        public let sig: B64

        public init(_ list: SignedDeviceList) {
            dl = B64(list.dl)
            sig = B64(list.sig)
        }

        /// The caller checks the signature (`isSignedByOwnKey`).
        public func parsed() throws -> SignedDeviceList { try SignedDeviceList(dl: dl.data, sig: sig.data) }
    }

    /// A prekey as it travels: `{pk, sig}` (wire §4, protocol §7).
    public struct SignedPK: Wire.Model {
        public let pk: B64
        public let sig: B64

        public init(_ prekey: SignedPrekey) {
            pk = B64(prekey.pk)
            sig = B64(prekey.sig)
        }

        /// The caller checks the signature against the device key.
        public func parsed() throws -> SignedPrekey { try SignedPrekey(pk: pk.data, sig: sig.data) }
    }

    /// `POST /v1/account/identity` and `POST /v1/account/identity/replace` (wire §4).
    public struct IdentityRequest: Wire.Model {
        public let deviceID: ID16
        public let accountKey: B64
        public let list: SignedList
        public let prekeys: [SignedPK]
        /// Start Fresh only: this phone's reset proofs (auth §7.8), which the server reads only at
        /// the daily limit.
        public let ended: [String]?

        public init(deviceID: ID16, accountKey: Bytes32, list: SignedList, prekeys: [SignedPK], ended: [Data] = []) {
            self.deviceID = deviceID
            self.accountKey = B64(accountKey.raw)
            self.list = list
            self.prekeys = prekeys
            self.ended = ended.isEmpty ? nil : ended.map(Base64URL.encode)
        }

        enum CodingKeys: String, CodingKey {
            case deviceID = "device_id", accountKey = "account_key", list, prekeys, ended
        }
    }

    /// `POST /v1/devices`: a new or returning device of an existing account (wire §4).
    public struct EnrollRequest: Wire.Model {
        public let deviceID: ID16
        public let list: SignedList
        public let prekeys: [SignedPK]
        /// This build can scan a join code (wire §4D); older servers ignore it.
        public let joins: Bool

        public init(deviceID: ID16, list: SignedList, prekeys: [SignedPK], joins: Bool = true) {
            self.deviceID = deviceID
            self.list = list
            self.prekeys = prekeys
            self.joins = joins
        }

        enum CodingKeys: String, CodingKey { case deviceID = "device_id", list, prekeys, joins }
    }

    /// `GET /v1/account/joins/status` (wire §4D).
    public struct JoinStatus: Wire.Model {
        public let canJoin: String
        enum CodingKeys: String, CodingKey { case canJoin = "can_join" }
    }

    /// `POST /v1/account/joins` (wire §4D).
    public struct JoinStart: Wire.Model {
        public let joinID: B64
        public let kind: Int
        public let commit: B64

        public init(joinID: Data, kind: Int, commit: Data) {
            self.joinID = B64(joinID)
            self.kind = kind
            self.commit = B64(commit)
        }

        enum CodingKeys: String, CodingKey { case joinID = "join_id", kind, commit }
    }

    public struct JoinStarted: Wire.Model {
        public let expiresInS: Int
        enum CodingKeys: String, CodingKey { case expiresInS = "expires_in_s" }
    }

    /// `GET /v1/account/joins/{id}`: what a scanning device checks (wire §4D).
    public struct JoinInfo: Wire.Model {
        public let kind: Int
        public let commit: B64
        public let atCap: Bool
        enum CodingKeys: String, CodingKey { case kind, commit, atCap = "at_cap" }
    }

    /// `GET /v1/account/joins/live`.
    public struct JoinLive: Wire.Model {
        public struct Join: Wire.Model {
            public let joinID: B64
            public let kind: Int
            public let expiresInS: Int
            enum CodingKeys: String, CodingKey { case joinID = "join_id", kind, expiresInS = "expires_in_s" }
        }

        public let joins: [Join]
    }

    /// `PUT /v1/account/joins/{id}`: the sealed answer (wire §4D).
    public struct JoinPut: Wire.Model {
        public let enc: B64
        public let blob: B64

        public init(enc: Data, blob: Data) {
            self.enc = B64(enc)
            self.blob = B64(blob)
        }
    }

    /// `GET /v1/account/joins/mine/blob`: the answer the new device reads back.
    public struct JoinBlob: Wire.Model {
        public let joinID: B64
        public let enc: B64
        public let blob: B64
        enum CodingKeys: String, CodingKey { case joinID = "join_id", enc, blob }
    }

    /// `PUT /v1/account/devices` (wire §4).
    public struct ListRequest: Wire.Model {
        public let list: SignedList

        public init(list: SignedList) { self.list = list }
    }

    public struct VersionResponse: Wire.Model {
        public let version: UInt64
    }

    /// One device in `GET /v1/accounts/{id}/devices` and in `devices_changed` (wire §4, §5).
    public struct DeviceEntry: Wire.Model {
        public let deviceID: ID16
        public let dormant: Bool
        /// Signed out for good: the account's next enrollment drops it from the list (protocol §5
        /// "Dormant entries"). Absent from older servers.
        public let signedOut: Bool?
        /// The active prekey whose window holds server time, and the next one (protocol §7).
        public let prekeys: [SignedPK]

        enum CodingKeys: String, CodingKey { case deviceID = "device_id", dormant, signedOut = "signed_out", prekeys }
    }

    /// `GET /v1/accounts/{account_id}/devices` (wire §4). `list` is null before a first identity;
    /// `devices` is absent then and for a deleted account.
    public struct DevicesResponse: Wire.Model {
        public let accountID: ID16
        public let handle: String?
        public let deleted: Bool
        @Nullable public var list: SignedList?
        public let devices: [DeviceEntry]?

        enum CodingKeys: String, CodingKey { case accountID = "account_id", handle, deleted, list, devices }
    }

    /// `GET /v1/accounts/{id}/devices/history` (wire §4): lists above `after`, ascending.
    public struct ListHistoryResponse: Wire.Model {
        public let lists: [SignedList]
    }

    /// `POST /v1/devices/me/prekeys`, 1 to 10 prekeys (wire §4).
    public struct PrekeysRequest: Wire.Model {
        public let prekeys: [SignedPK]
        /// Every upload asks for long keeping: one that does not, ends it.
        public let keepLong: Bool

        enum CodingKeys: String, CodingKey { case prekeys, keepLong = "keep_long" }

        public init(prekeys: [SignedPK], keepLong: Bool = true) {
            self.prekeys = prekeys
            self.keepLong = keepLong
        }
    }

    public struct PrekeysResponse: Wire.Model {
        public let windowsAhead: UInt64
        /// The yes to `keep_long`: how long rows wait for this device.
        public let rowLifeS: UInt64?

        enum CodingKeys: String, CodingKey { case windowsAhead = "windows_ahead", rowLifeS = "row_life_s" }
    }

    /// `PUT /v1/devices/me/push` (wire §4).
    public struct PushRegistration: Wire.Model {
        public enum Environment: String, Wire.Model { case sandbox, production }

        /// The APNs token, hex.
        public let token: String
        public let environment: Environment
        public let pushSecret: B64
        /// Whether this device takes clear and unsend pushes (wire §13).
        public let filtering: Bool
        /// Push-to-start token for Live Activities (messages-api.md §4): nil leaves the stored one,
        /// `.clear` sends `null`, `.set` a new one.
        public var activityToken: ActivityToken?
        /// The account's opaque `accountTag` (messages-api.md §4), 1 to 64 bytes of
        /// `[A-Za-z0-9_-]`. Nil, `.clear` and `.set` as above.
        public var activityTag: ActivityToken?
        /// This build's Live Activity follows the content state's pointer `k`, so a sender's
        /// replace may change its card in place. The server treats an absent field as false.
        public var activityInPlace: Bool = true

        public enum ActivityToken: Equatable, Sendable {
            case clear
            case set(String)
        }

        public init(
            token: String, environment: Environment, pushSecret: Data, filtering: Bool,
            activityToken: ActivityToken? = nil, activityTag: ActivityToken? = nil
        ) {
            self.token = token
            self.environment = environment
            self.pushSecret = B64(pushSecret)
            self.filtering = filtering
            self.activityToken = activityToken
            self.activityTag = activityTag
        }

        enum CodingKeys: String, CodingKey {
            case token, environment, pushSecret = "push_secret", filtering
            case activityToken = "activity_token", activityTag = "activity_tag"
            case activityInPlace = "activity_in_place"
        }

        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            token = try c.decode(String.self, forKey: .token)
            environment = try c.decode(Environment.self, forKey: .environment)
            pushSecret = try c.decode(B64.self, forKey: .pushSecret)
            filtering = try c.decode(Bool.self, forKey: .filtering)
            if c.contains(.activityToken) {
                activityToken = try c.decodeNil(forKey: .activityToken) ? .clear : .set(try c.decode(String.self, forKey: .activityToken))
            }
            if c.contains(.activityTag) {
                activityTag = try c.decodeNil(forKey: .activityTag) ? .clear : .set(try c.decode(String.self, forKey: .activityTag))
            }
            activityInPlace = try c.decodeIfPresent(Bool.self, forKey: .activityInPlace) ?? false
        }

        public func encode(to encoder: Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            try c.encode(token, forKey: .token)
            try c.encode(environment, forKey: .environment)
            try c.encode(pushSecret, forKey: .pushSecret)
            try c.encode(filtering, forKey: .filtering)
            switch activityToken {
            case nil: break
            case .clear: try c.encodeNil(forKey: .activityToken)
            case .set(let hex): try c.encode(hex, forKey: .activityToken)
            }
            switch activityTag {
            case nil: break
            case .clear: try c.encodeNil(forKey: .activityTag)
            case .set(let tag): try c.encode(tag, forKey: .activityTag)
            }
            try c.encode(activityInPlace, forKey: .activityInPlace)
        }
    }

    /// `GET /v1/handles/{handle}` (wire §4).
    public struct HandleResponse: Wire.Model {
        public let accountID: ID16
        public let handle: String

        enum CodingKeys: String, CodingKey { case accountID = "account_id", handle }
    }
}
