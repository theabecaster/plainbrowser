import BrowserCore
import CryptoKit
import Foundation

/// Friends first, without telling the server who your friends are. The first page carries an index
/// of older comments by author tag; the phone matches its friends' tags and always asks for exactly
/// eight comments of eight distinct tags, match or not, so the request says nothing.
public enum CommentFriends {
    /// The first 4 bytes of `SHA-256("plain-comment-author-v1" ‖ host ‖ account id)`, the account
    /// id as its 16 bytes.
    public static func tag(host: String, accountID: String) -> UInt32? {
        guard let id = UUID(uuidString: accountID) else { return nil }
        var hash = SHA256()
        hash.update(data: Data("plain-comment-author-v1".utf8))
        hash.update(data: Data(host.utf8))
        withUnsafeBytes(of: id.uuid) { hash.update(bufferPointer: $0) }
        return hash.finalize().prefix(4).reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
    }

    /// The ids to ask for: the newest comment of up to `count` matched friends, filled with
    /// comments of other tags picked at random. Nil (no request) when the index holds fewer than
    /// `count` distinct tags.
    public static func lookup<Random: RandomNumberGenerator>(
        index: [CommentIndexEntry], friendTags: Set<UInt32>, count: Int = FixedChoices.commentFriendsLookup,
        using random: inout Random
    ) -> [UUID]? {
        // The index is newest first: a tag's first entry is that author's newest comment.
        var newest: [UInt32: UUID] = [:]
        var order: [UInt32] = []
        for entry in index where newest[entry.tag] == nil {
            newest[entry.tag] = entry.id
            order.append(entry.tag)
        }
        guard order.count >= count else { return nil }
        var picked = Array(order.filter(friendTags.contains).prefix(count))
        var others = order.filter { !friendTags.contains($0) }
        others.shuffle(using: &random)
        picked += others.prefix(count - picked.count)
        // Shuffled, so a friend's place in the request says nothing either.
        picked.shuffle(using: &random)
        return picked.compactMap { newest[$0] }
    }
}
