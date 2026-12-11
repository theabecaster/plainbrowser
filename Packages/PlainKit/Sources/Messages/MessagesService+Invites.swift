import Foundation

// Invites (docs/messages-api.md §11, docs/messages-moderation.md §8).

public enum InvitePreview: Hashable, Sendable {
    case valid(inviterHandle: String?)
    case used
    case expired
}

/// One invite code. `code` is 12 Crockford base32 characters; show it as `XXXX-XXXX-XXXX`.
public struct Invite: Identifiable, Hashable, Sendable {
    public let id: String
    public let code: String
    public let url: URL?
    public let expiresAt: Date

    public init(id: String, code: String, url: URL?, expiresAt: Date) {
        self.id = id
        self.code = code
        self.url = url
        self.expiresAt = expiresAt
    }
}

/// What this account may mint now.
public struct InviteAllowance: Hashable, Sendable {
    public enum Reason: Hashable, Sendable {
        /// The account is too new to invite yet.
        case new
        /// It holds or minted as many as the limits allow.
        case limit
        /// Minting is on hold for this account.
        case hold
    }

    /// Codes that are still valid (not used, not expired).
    public let validCount: Int
    public let canMint: Bool
    /// When minting opens again, when the server or the codes' expiry says.
    public let nextAt: Date?
    public let reason: Reason?

    public init(validCount: Int, canMint: Bool, nextAt: Date? = nil, reason: Reason? = nil) {
        self.validCount = validCount
        self.canMint = canMint
        self.nextAt = nextAt
        self.reason = reason
    }
}

extension MessagesService {
    /// What a code would do, before sign-up. Needs no session. Throws `.notFound` for a code
    /// that never existed, `.rateLimited` after too many tries.
    public func previewInvite(code: String) async throws -> InvitePreview { try await backend.previewInvite(code: code) }

    public func invites() async throws -> InviteAllowance { try await backend.invites() }

    /// Throws `.server(code: "invite_limit")` over the limits.
    public func mintInvite() async throws -> Invite { try await backend.mintInvite() }
}
