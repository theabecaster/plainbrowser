import Foundation

/// Unread (wire §7), attachments (wire §9), invites (wire §11) and reports (wire §12).
extension Wire {
    /// `GET /v1/unread` (wire §7).
    public struct UnreadResponse: Wire.Model {
        public struct Conversation: Wire.Model {
            public let id: ID16
            public let unread: UInt64
            public let pings: UInt64
            public let readSeq: UInt64
            /// The highest `seq` the count covered.
            public let lastSeq: UInt64

            enum CodingKeys: String, CodingKey { case id, unread, pings, readSeq = "read_seq", lastSeq = "last_seq" }
        }

        public let badge: UInt64
        public let conversations: [Conversation]
    }

    /// `POST /v1/attachments` (wire §9). `size` is the encrypted size; `sha256` is standard base64.
    public struct AttachmentReserveRequest: Wire.Model {
        public enum Kind: String, Wire.Model {
            case image, video
            case cardImage = "card_image"
        }

        public let conversationID: ID16
        public let size: UInt64
        public let sha256: StdB64
        public let kind: Kind
        /// Asks for an upload in parts; an older server ignores it.
        public let resumable: Bool?

        public init(conversationID: ID16, size: UInt64, sha256: Bytes32, kind: Kind, resumable: Bool? = nil) {
            self.conversationID = conversationID
            self.size = size
            self.sha256 = StdB64(sha256.raw)
            self.kind = kind
            self.resumable = resumable
        }

        enum CodingKeys: String, CodingKey { case conversationID = "conversation_id", size, sha256, kind, resumable }
    }

    public struct AttachmentReserveResponse: Wire.Model {
        /// A presigned `PUT`; `headers` are exactly the signed ones (wire §9).
        public struct Upload: Wire.Model {
            public let url: String
            public let method: String
            public let headers: [String: String]
            public let expiresAt: UInt64

            enum CodingKeys: String, CodingKey { case url, method, headers, expiresAt = "expires_at" }
        }

        public let attachmentID: ID16
        public let upload: Upload

        enum CodingKeys: String, CodingKey { case attachmentID = "attachment_id", upload }
    }

    /// The answer to a reserve that asked for parts: `parts`, or `upload` from an older server.
    public struct AttachmentReserveAnswer: Wire.Model {
        public struct Parts: Wire.Model {
            public let unit: UInt64
            public let max: UInt64
            public let endsAt: UInt64

            enum CodingKeys: String, CodingKey { case unit, max, endsAt = "ends_at" }
        }

        public let attachmentID: ID16
        public let upload: AttachmentReserveResponse.Upload?
        public let parts: Parts?

        enum CodingKeys: String, CodingKey { case attachmentID = "attachment_id", upload, parts }
    }

    /// `PUT /v1/attachments/{id}/parts`.
    public struct AttachmentPartResponse: Wire.Model {
        public let receivedBytes: UInt64
        public let complete: Bool

        enum CodingKeys: String, CodingKey { case receivedBytes = "received_bytes", complete }
    }

    /// `GET /v1/attachments/{id}/parts`. `received`: `[start, end)` each.
    public struct AttachmentPartsResponse: Wire.Model {
        public let size: UInt64
        public let received: [[UInt64]]
        public let complete: Bool
        public let final: Bool
        public let unit: UInt64
        public let max: UInt64
        public let endsAt: UInt64

        enum CodingKeys: String, CodingKey { case size, received, complete, final, unit, max, endsAt = "ends_at" }
    }

    /// `POST /v1/attachments/{id}/finalize` (wire §9). `expires_at` is the object's deletion time.
    public struct AttachmentFinalizeResponse: Wire.Model {
        public let attachmentID: ID16
        public let size: UInt64
        public let expiresAt: UInt64

        enum CodingKeys: String, CodingKey { case attachmentID = "attachment_id", size, expiresAt = "expires_at" }
    }

    /// `GET /v1/attachments/{id}` (wire §9): two expiries, the URL's and the object's.
    public struct AttachmentDownloadResponse: Wire.Model {
        public let url: String
        public let urlExpiresAt: UInt64
        public let expiresAt: UInt64

        enum CodingKeys: String, CodingKey { case url, urlExpiresAt = "url_expires_at", expiresAt = "expires_at" }
    }

    public enum InviteState: String, Wire.Model { case valid, used, expired }

    /// `POST /v1/invites` (wire §11). `code` is returned only here.
    public struct InviteCreateResponse: Wire.Model {
        public let id: B64
        public let code: String
        public let url: String
        public let expiresAt: UInt64

        enum CodingKeys: String, CodingKey { case id, code, url, expiresAt = "expires_at" }
    }

    /// `GET /v1/invites` (wire §11).
    public struct InvitesResponse: Wire.Model {
        public struct Invite: Wire.Model {
            public let id: B64
            public let expiresAt: UInt64
            public let state: InviteState

            enum CodingKeys: String, CodingKey { case id, expiresAt = "expires_at", state }
        }

        public let invites: [Invite]
    }

    /// `GET /v1/invites/{code}/preview` (wire §11): `inviter_handle` only when valid.
    public struct InvitePreview: Wire.Model {
        public let state: InviteState
        public let inviterHandle: String?

        enum CodingKeys: String, CodingKey { case state, inviterHandle = "inviter_handle" }
    }

    /// `POST /v1/reports` (wire §12, protocol §12). `report_id` is the idempotency key.
    public struct ReportRequest: Wire.Model {
        public struct Item: Wire.Model {
            public enum Role: String, Wire.Model { case chosen, context }

            public let role: Role
            /// The envelope header `H`.
            public let h: B64
            public let body: B64
            public let sig: B64

            public init(role: Role, header: Data, body: Data, sig: Data) {
                self.role = role
                h = B64(header)
                self.body = B64(body)
                self.sig = B64(sig)
            }
        }

        public let reportID: ID16
        public let conversationID: ID16
        public let category: UInt8
        public let note: String
        public let reportedAccountIDs: [ID16]
        public let items: [Item]
        /// A person as People Nearby showed them; absent from a report of messages only.
        public let profile: ReportManifest.Profile?
        public let createdAt: UInt64
        public let manifestSig: B64

        public init(
            reportID: ID16, conversationID: ID16, category: UInt8, note: String, reportedAccountIDs: [ID16],
            items: [Item], profile: ReportManifest.Profile? = nil, createdAt: UInt64, manifestSig: Data
        ) {
            self.reportID = reportID
            self.conversationID = conversationID
            self.category = category
            self.note = note
            self.reportedAccountIDs = reportedAccountIDs
            self.items = items
            self.profile = profile
            self.createdAt = createdAt
            self.manifestSig = B64(manifestSig)
        }

        /// The reporter is the session's account and device, which the body does not repeat.
        public func manifest(reporterAccount: ID16, reporterDevice: ID16) throws -> ReportManifest {
            try ReportManifest(
                reportID: reportID, reporterAccount: reporterAccount, reporterDevice: reporterDevice,
                conversationID: conversationID, category: category, note: note, reportedAccounts: reportedAccountIDs,
                items: items.map {
                    ReportManifest.Item(
                        role: $0.role == .chosen ? .chosen : .context,
                        itemHash: ReportManifest.itemHash(header: $0.h.data, body: $0.body.data, sig: $0.sig.data)
                    )
                },
                profile: profile, createdAt: createdAt
            )
        }

        enum CodingKeys: String, CodingKey {
            case reportID = "report_id", conversationID = "conversation_id", category, note,
                 reportedAccountIDs = "reported_account_ids", items, profile, createdAt = "created_at", manifestSig = "manifest_sig"
        }
    }

    /// `202 {"report_id", "status": "received"}` (wire §12).
    public struct ReportResponse: Wire.Model {
        public let reportID: ID16
        public let status: String

        enum CodingKeys: String, CodingKey { case reportID = "report_id", status }
    }
}
