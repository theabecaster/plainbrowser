import Foundation

// People Nearby's fixed choices (docs/research/nearby.md). In a file of its own so the lanes
// never meet in FixedChoices.swift.
extension FixedChoices {
    /// A broadcast token is replaced this often while the view is open: a token heard once soon
    /// stops naming anyone, and the server's 10-minute life covers a slow publish.
    public static let nearbyTokenRotation: TimeInterval = 240
    /// A token is never advertised longer than this, even when no fresh one could be published
    /// (offline): a minute inside the server's 10-minute life, so a phone that can't rotate stops
    /// broadcasting rather than carrying one token for as long as it is open.
    public static let nearbyAdvertiseMax: TimeInterval = 540
    /// What the server said a heard token names is trusted this long, then asked again: a little
    /// over one rotation, so a recorded token replayed later can't keep someone on the list.
    public static let nearbyNamingLife: TimeInterval = 300
    /// A person not heard for this long leaves the list: three missed answers (one every
    /// `nearbyProbeInterval`), so one dropped packet never hides anyone, and someone who walked
    /// off or closed it goes within half a minute.
    public static let nearbyForget: TimeInterval = 30
    /// Heard tokens are asked about at most this often, in one request.
    public static let nearbyResolveInterval: TimeInterval = 1
    /// A token the server did not name (someone blocked, or a token that just rotated) is not
    /// asked about again for this long, against the 600-an-hour limit.
    public static let nearbyUnknownRetry: TimeInterval = 60
    /// Offline or busy: the token is published again by itself this often, so the list fills
    /// when the signal returns without a tap.
    public static let nearbyRetryInterval: TimeInterval = 10
    /// The server's limit on ids per resolve (wire §8A).
    public static let nearbyResolveBatch = 16
    /// A phone found on the network is checked this often with a bare connection (no data):
    /// Bonjour keeps a phone that walked off in its list for minutes, so only a phone that
    /// answers counts as here.
    public static let nearbyProbeInterval: TimeInterval = 10
    /// A check that gets no answer in this long counts as missed.
    public static let nearbyProbeTimeout: TimeInterval = 5
    /// Checks at once: a crowded room never opens more connections than this.
    public static let nearbyProbesAtOnce = 4
    /// Phones followed at once: anything beyond is left out, so a flood of fake services can't
    /// turn into a flood of connections or server requests.
    public static let nearbyPeersAtMost = 64
    /// A phone that missed this many checks in a row is checked only every `nearbyProbeBackoff`,
    /// and is the first to give up its place to a newcomer when `nearbyPeersAtMost` is full.
    public static let nearbyProbeMisses = 3
    public static let nearbyProbeBackoff: TimeInterval = 60
    /// Connections this phone's own listener takes per second; more wait or are refused by the
    /// system. Each is closed unread, and 64 phones checking every 10 s make about 6.
    public static let nearbyConnectionsPerSecond = 16
    /// This phone's last names it never checks or hears: the browser finds its own service too,
    /// and Bonjour can keep a rotated name for a while (8 names: over half an hour of rotations).
    public static let nearbyOwnNamesKept = 8
    /// A browser or listener that failed (the network changed under it) is made again after this.
    public static let nearbyRestartDelay: TimeInterval = 3
}
