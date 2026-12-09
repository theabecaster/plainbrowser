import Foundation

// Groups (plan §5 "Groups"; docs/messages-protocol.md §10): a name, members, admins, up to 32.

/// One member of a conversation.
public struct GroupMember: Identifiable, Hashable, Sendable {
    /// The account id.
    public var id: String { friend.id }
    public var friend: Friend
    public var isAdmin: Bool
    public var isMe: Bool

    public init(friend: Friend, isAdmin: Bool, isMe: Bool) {
        self.friend = friend
        self.isAdmin = isAdmin
        self.isMe = isMe
    }
}

extension MessagesService {
    /// The most members a group holds, the creator included (protocol §10).
    public nonisolated static let maxGroupMembers = 32

    /// Creates a group with this account as its admin and returns its conversation id. The
    /// name may be empty. People who have not accepted this account see a request. Throws
    /// `.notAllowed` when the server refuses a member ("Couldn't add @ana."), `.notFound` for
    /// an account without keys, `.tooLong` over 32 members or a name over 64 characters.
    public func createGroup(name: String, memberAccountIDs: [String]) async throws -> String {
        try await backend.createGroup(name: name, memberAccountIDs: memberAccountIDs)
    }

    /// The conversation's current members, admins first, then by handle.
    public func members(of conversationID: String) async -> [GroupMember] {
        await backend.members(conversationID: conversationID)
    }

    /// Admins only. Throws `.notAllowed` otherwise or when the server refuses a member.
    public func addMembers(_ accountIDs: [String], to conversationID: String) async throws {
        try await backend.changeGroup(conversationID: conversationID, change: .add(accountIDs))
    }

    /// Admins only; not for removing oneself (that is `leaveGroup`).
    public func removeMember(_ accountID: String, from conversationID: String) async throws {
        try await backend.changeGroup(conversationID: conversationID, change: .remove([accountID]))
    }

    /// Makes a member an admin, or an admin a member. Admins only; one admin always remains.
    public func setAdmin(_ isAdmin: Bool, accountID: String, in conversationID: String) async throws {
        try await backend.changeGroup(conversationID: conversationID, change: isAdmin ? .promote([accountID]) : .demote([accountID]))
    }

    /// Leaves the group and removes it from this device. Others see that this account left.
    public func leaveGroup(_ conversationID: String) async throws {
        try await backend.changeGroup(conversationID: conversationID, change: .leave)
    }

    /// Any member. The empty name clears it (the group then shows its members).
    @discardableResult
    public func renameGroup(_ conversationID: String, name: String) async throws -> Bool {
        try await backend.renameGroup(conversationID: conversationID, name: name)
    }

    /// Any member. Sets the group's photo (a square JPEG, as the profile's own), or with nil
    /// removes it. Everyone in the group gets it sealed, as they get a friend's photo, and it
    /// shows here once the group has it: true then, false while it is still on its way (it is
    /// sent when it can be). With no network at the start it throws and nothing is sent.
    @discardableResult
    public func setGroupPhoto(_ conversationID: String, jpeg: Data?) async throws -> Bool {
        try await backend.setGroupPhoto(conversationID: conversationID, jpeg: jpeg)
    }
}

/// A membership change, as the backend takes it.
enum GroupChange: Sendable, Equatable {
    case add([String]), remove([String]), promote([String]), demote([String]), leave
}
