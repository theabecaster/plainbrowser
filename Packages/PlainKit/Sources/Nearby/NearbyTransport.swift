import Foundation

/// Whether People Nearby may turn its radio on without its explanation first.
public enum NearbyAuthorization: Equatable, Sendable {
    /// Never asked: the explanation comes first, and iOS asks on Continue.
    case notDetermined
    case allowed
    case denied
}

/// The radio's state, as the transport reports it after `start`.
public enum NearbyRadio: Equatable, Sendable {
    case ready
    /// Wi-Fi is off, so no phone can be found.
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
    /// Whether the phone is on a local network (Wi-Fi or wired), where the server can match
    /// phones behind the same address. Never true on cellular.
    case localNetwork(Bool)
}

/// The radio under People Nearby: Wi-Fi with Bonjour on a phone, a script in tests and captures.
/// Every call may come from any thread; events arrive on the main actor, in order.
public protocol NearbyTransport: AnyObject, Sendable {
    var authorization: NearbyAuthorization { get }
    /// Turns the radio on and starts looking: on a phone this is when iOS asks for Local Network
    /// the first time.
    func start(_ events: @escaping @MainActor @Sendable (NearbyTransportEvent) -> Void)
    /// What to advertise; nil advertises nothing (the token is not published yet).
    func advertise(_ broadcast: String?)
    /// Everything off: no browsing, no advertisement, no connection. `start` may follow.
    func stop()
}
