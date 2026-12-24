import Foundation

/// The order of a loaded batch of top-level comments (docs/research/site-comments.md, section 5):
/// the server answers newest first, and the phone lets likes and friends lift a comment. Friends
/// are known only on the phone, so the server never learns which host an account reads.
public enum CommentRank {
    /// `created_at + min(48 h, 6 h × log2(1 + likes)) + (24 h if a friend wrote it)`, in seconds.
    public static func rank(created: Date, likes: Int, isFriend: Bool) -> TimeInterval {
        let liked = min(FixedChoices.commentLikeRankCap, FixedChoices.commentLikeRankStep * log2(1 + Double(max(0, likes))))
        return created.timeIntervalSinceReferenceDate + liked + (isFriend ? FixedChoices.commentFriendRankShift : 0)
    }

    /// One batch, highest rank first, ties by id. Each page is ordered within itself and appended,
    /// so nothing on screen moves when the next page arrives.
    public static func ordered<Item>(
        _ batch: [Item], id: (Item) -> UUID, created: (Item) -> Date, likes: (Item) -> Int, isFriend: (Item) -> Bool
    ) -> [Item] {
        batch
            .map { (item: $0, rank: rank(created: created($0), likes: likes($0), isFriend: isFriend($0)), id: id($0).uuidString) }
            .sorted { $0.rank != $1.rank ? $0.rank > $1.rank : $0.id < $1.id }
            .map(\.item)
    }
}
