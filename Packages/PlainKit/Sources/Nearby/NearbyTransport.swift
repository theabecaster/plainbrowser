import Foundation

/// Whether People Nearby may turn its radio on without its explanation first.
public enum NearbyAuthorization: Equatable, Sendable {
    /// Never asked: the explanation comes first, and iOS asks on Continue.
    case notDetermined
    case allowed
    case denied
}

public enum NearbyRadio: Equatable, Sendable {
    case ready
    case off
    /// Local Network is off for Plain in Settings.
    case unauthorized
    case unsupported
}

public enum NearbyTransportEvent: Equatable, Sendable {
    case radio(NearbyRadio)
    /// A phone on the nearby view answered just now: its broadcast (a token's 22 characters,
    /// unchecked). It comes again every few seconds while the phone stays in reach.
    case heard(broadcast: String)
    /// The local network the phone is on (Wi-Fi or wired, never cellular or a hotspot), as a key
    /// that names its subnet and nothing else; nil when it is on none. With the public address the
    /// server sees, it lets the server match phones on one network.
    case localNetwork(String?)
}

/// The radio under People Nearby. Every call may come from any thread; events arrive on the main
/// actor, in order.
public protocol NearbyTransport: AnyObject, Sendable {
    var authorization: NearbyAuthorization { get }
    /// Turns the radio on and starts looking. iOS asks for Local Network here the first time.
    func start(_ events: @escaping @MainActor @Sendable (NearbyTransportEvent) -> Void)
    /// What to advertise; nil advertises nothing (the token is not published yet).
    func advertise(_ broadcast: String?)
    /// Everything off: no browsing, no advertisement, no connection. `start` may follow.
    func stop()
}
