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
    /// "Close range": a phone heard weaker than this is left out. About one room in practice
    /// (-60 at arm's length, -80 across a large room); farther away is not "nearby".
    public static let nearbySignalFloor = -82
    /// A person not heard for this long leaves the list: longer than a scan pause and a body
    /// blocking the signal for a moment, short enough that someone who walked off goes.
    public static let nearbyForget: TimeInterval = 30
    /// Scanning runs without a pause this long after the view opens, so the first people show
    /// within seconds…
    public static let nearbyContinuousScan: TimeInterval = 20
    /// …then on and off in these spans: half the radio time, and a phone that advertises the
    /// whole time is still heard within one cycle.
    public static let nearbyScanOn: TimeInterval = 4
    public static let nearbyScanOff: TimeInterval = 4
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
    /// A phone that offers its service but no token in its advertisement is asked over a
    /// connection at most this often (the GATT read fallback).
    public static let nearbyReadRetry: TimeInterval = 30
    /// GATT reads at once: a crowded room never opens more connections than this.
    public static let nearbyReadsAtOnce = 2
}
