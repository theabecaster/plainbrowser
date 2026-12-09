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

        /// Parses `dl` strictly; the signature is checked by the caller (`isSignedByOwnKey`).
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

        /// Parses `pk` strictly; the signature is checked by the caller against the device key.
        public func parsed() throws -> SignedPrekey { try SignedPrekey(pk: pk.data, sig: sig.data) }
    }

    /// `POST /v1/account/identity` and `POST /v1/account/identity/replace` (wire §4).
    public struct IdentityRequest: Wire.Model {
        public let deviceID: ID16
        public let accountKey: B64
        public let list: SignedList
        public let prekeys: [SignedPK]

        public init(deviceID: ID16, accountKey: Bytes32, list: SignedList, prekeys: [SignedPK]) {
            self.deviceID = deviceID
            self.accountKey = B64(accountKey.raw)
            self.list = list
            self.prekeys = prekeys
        }

        enum CodingKeys: String, CodingKey {
            case deviceID = "device_id", accountKey = "account_key", list, prekeys
        }
    }

    /// `POST /v1/devices`: a new or returning device of an existing account (wire §4).
    public struct EnrollRequest: Wire.Model {
        public let deviceID: ID16
        public let list: SignedList
        public let prekeys: [SignedPK]

        public init(deviceID: ID16, list: SignedList, prekeys: [SignedPK]) {
            self.deviceID = deviceID
            self.list = list
            self.prekeys = prekeys
        }

        enum CodingKeys: String, CodingKey { case deviceID = "device_id", list, prekeys }
    }

    /// `PUT /v1/account/devices` (wire §4).
    public struct ListRequest: Wire.Model {
        public let list: SignedList

        public init(list: SignedList) { self.list = list }
    }

    /// The answer to enrollment and list publication: `{"version": n}` (wire §4).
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

        public init(prekeys: [SignedPK]) { self.prekeys = prekeys }
    }

    public struct PrekeysResponse: Wire.Model {
        public let windowsAhead: UInt64

        enum CodingKeys: String, CodingKey { case windowsAhead = "windows_ahead" }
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
        /// The Live Activities push-to-start token (countdowns tier B, messages-api.md §4): nil
        /// leaves the stored one, `.clear` sends `null` (Live Activities off), `.set` a new one.
        public var activityToken: ActivityToken?

        public enum ActivityToken: Equatable, Sendable {
            case clear
            case set(String)
        }

        public init(token: String, environment: Environment, pushSecret: Data, filtering: Bool, activityToken: ActivityToken? = nil) {
            self.token = token
            self.environment = environment
            self.pushSecret = B64(pushSecret)
            self.filtering = filtering
            self.activityToken = activityToken
        }

        enum CodingKeys: String, CodingKey { case token, environment, pushSecret = "push_secret", filtering, activityToken = "activity_token" }

        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            token = try c.decode(String.self, forKey: .token)
            environment = try c.decode(Environment.self, forKey: .environment)
            pushSecret = try c.decode(B64.self, forKey: .pushSecret)
            filtering = try c.decode(Bool.self, forKey: .filtering)
            if c.contains(.activityToken) {
                activityToken = try c.decodeNil(forKey: .activityToken) ? .clear : .set(try c.decode(String.self, forKey: .activityToken))
            }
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
        }
    }

    /// `GET /v1/handles/{handle}` (wire §4).
    public struct HandleResponse: Wire.Model {
        public let accountID: ID16
        public let handle: String

        enum CodingKeys: String, CodingKey { case accountID = "account_id", handle }
    }
}
