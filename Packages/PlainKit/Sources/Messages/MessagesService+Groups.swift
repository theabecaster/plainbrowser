import Foundation

// Groups (docs/messages-protocol.md §10).

public struct GroupMember: Identifiable, Hashable, Sendable {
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
    /// The creator included (protocol §10).
    public nonisolated static let maxGroupMembers = 32

    /// Creates a group with this account as its admin and returns its conversation id. The name may be empty. Throws
    /// `.notAllowed` when the server refuses a member, `.notFound` for an account without keys, `.tooLong` over 32 members or
    /// a name over 64 characters.
    public func createGroup(name: String, memberAccountIDs: [String]) async throws -> String {
        try await backend.createGroup(name: name, memberAccountIDs: memberAccountIDs)
    }

    /// Admins first, then by handle.
    public func members(of conversationID: String) async -> [GroupMember] {
        await backend.members(conversationID: conversationID)
    }

    /// Admins only. Throws `.notAllowed` otherwise or when the server refuses a member.
    public func addMembers(_ accountIDs: [String], to conversationID: String) async throws {
        try await backend.changeGroup(conversationID: conversationID, change: .add(accountIDs))
    }

    /// Admins only; not for oneself (`leaveGroup`).
    public func removeMember(_ accountID: String, from conversationID: String) async throws {
        try await backend.changeGroup(conversationID: conversationID, change: .remove([accountID]))
    }

    /// Admins only; one admin always remains.
    public func setAdmin(_ isAdmin: Bool, accountID: String, in conversationID: String) async throws {
        try await backend.changeGroup(conversationID: conversationID, change: isAdmin ? .promote([accountID]) : .demote([accountID]))
    }

    /// Leaves the group and removes it from this device. Others see that this account left.
    public func leaveGroup(_ conversationID: String) async throws {
        try await backend.changeGroup(conversationID: conversationID, change: .leave)
    }

    /// Any member. The empty name clears it.
    @discardableResult
    public func renameGroup(_ conversationID: String, name: String) async throws -> Bool {
        try await backend.renameGroup(conversationID: conversationID, name: name)
    }

    /// Any member. A square JPEG, or nil to remove the photo. True once the group has it; false while it is still on its way.
    /// With no network at the start it throws and nothing is sent.
    @discardableResult
    public func setGroupPhoto(_ conversationID: String, jpeg: Data?) async throws -> Bool {
        try await backend.setGroupPhoto(conversationID: conversationID, jpeg: jpeg)
    }
}

enum GroupChange: Sendable, Equatable {
    case add([String]), remove([String]), promote([String]), demote([String]), leave
}
