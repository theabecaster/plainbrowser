/// People Nearby's signposts (docs/research/nearby.md).
extension Signposts {
    /// Event: the nearby drop-down opened or closed (message: open, close, allow).
    public static let nearbyToggle: StaticString = "nearby.toggle"
    /// Interval: a token sealed and published, until the server answered (message: the outcome).
    public static let nearbyPublish: StaticString = "nearby.publish"
    /// Interval: heard tokens asked about, until the people they name are on screen.
    public static let nearbyResolve: StaticString = "nearby.resolve"
    /// Interval: Add on a nearby person, until the conversation opens or the line shows.
    public static let nearbyAdd: StaticString = "nearby.add"
    /// Event: someone added this phone from People Nearby, shown live.
    public static let nearbyIncoming: StaticString = "nearby.incoming"
}
