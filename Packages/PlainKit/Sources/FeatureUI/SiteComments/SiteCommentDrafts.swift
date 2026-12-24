#if os(iOS)
import Foundation

/// Whose words a comment draft is (owner, 2026-12-12: comment drafts clear on account switch).
/// The owner is the last signed-in handle; another handle signing in ends the draft. Signing out,
/// setting up or a ban keeps it: a session the server ended offers Sign In with the words still
/// there, and the same person signing in again finds them. Words written before any sign-in
/// belong to whoever signs in to post them.
nonisolated public struct SiteCommentDraftOwner: Equatable, Sendable {
    public private(set) var handle: String?

    public init(_ account: SiteCommentsAccount) {
        follow(account)
    }

    /// Follows the account. True when the draft written so far must go.
    @discardableResult
    public mutating func follow(_ account: SiteCommentsAccount) -> Bool {
        switch account {
        case .signedIn(let name, _):
            let new = name.lowercased()
            defer { handle = new }
            return handle != nil && handle != new
        default:
            return false
        }
    }
}

/// Site Comments drafts kept per host while the app runs (never on disk), with the owner of
/// their words. Opening signed out drops an account's drafts (the shell does not watch who signs
/// in and out while the sheet is closed, and whoever holds the phone now is no account), and so
/// does another handle; a draft kept for another owner than the others drops the others. Words
/// written signed out stay until someone signs in, who takes them.
nonisolated public struct SiteCommentKeptDrafts: Sendable {
    private var drafts: [String: String] = [:]
    private var owner = SiteCommentDraftOwner(.signedOut)

    public init() {}

    /// The host's kept draft ("" when none) and whose words it is, as the sheet opens for
    /// `account`.
    public mutating func draft(for host: String, as account: SiteCommentsAccount) -> (text: String, owner: SiteCommentDraftOwner) {
        if (account == .signedOut && owner.handle != nil) || owner.follow(account) {
            drafts = [:]
            owner = SiteCommentDraftOwner(account)
        }
        return (drafts[host] ?? "", owner)
    }

    /// Keeps the host's draft as the sheet closes, with its owner; an empty one is forgotten.
    public mutating func keep(_ draft: String, for host: String, owner draftOwner: SiteCommentDraftOwner) {
        if draftOwner.handle != owner.handle {
            // Words written signed out go with whoever signs in: they stay.
            if owner.handle != nil { drafts = [:] }
            owner = draftOwner
        }
        drafts[host] = draft.isEmpty ? nil : draft
    }
}
#endif
