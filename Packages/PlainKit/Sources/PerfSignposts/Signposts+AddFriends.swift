/// Add Friends' signposts (docs/research/add-friends-redesign.md).
extension Signposts {
    /// Interval: Add Friends asked for, until its first frame (message: where it opened from).
    public static let addFriendsOpen: StaticString = "addFriends.open"
    /// Interval: a typed username looked up, until its row shows (message: auto or return).
    public static let addFriendsLookup: StaticString = "addFriends.lookup"
    /// Interval: Add on a row, until it says Requested or its line (message: search, nearby, card).
    public static let addFriendsAdd: StaticString = "addFriends.add"
    /// Event: People Nearby turned on or off from Add Friends (message: on, off).
    public static let addFriendsNearby: StaticString = "addFriends.nearby"
}
