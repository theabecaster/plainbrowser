import Foundation

/// What iOS lets People Nearby do with Bluetooth.
public enum NearbyAuthorization: Equatable, Sendable {
    /// Never asked: the explanation comes first, and iOS asks on Continue.
    case notDetermined
    case allowed
    case denied
    /// Parental controls or a profile: nothing the person can change in Plain's settings.
    case restricted
}

/// The radio's state, as the transport reports it after `start`.
public enum NearbyRadio: Equatable, Sendable {
    case ready
    case off
    case unauthorized
    case unsupported
}

public enum NearbyTransportEvent: Equatable, Sendable {
    case radio(NearbyRadio)
    /// A phone on the nearby view was heard: its broadcast (a token's 22 characters, unchecked)
    /// and the signal strength in dBm. `peer` is the radio's own id for it, which rotates.
    case heard(peer: UUID, broadcast: String, rssi: Int)
}

/// The radio under People Nearby: Bluetooth on a phone, a script in tests and captures. Every
/// call may come from any thread; events arrive on the main actor, in order.
public protocol NearbyTransport: AnyObject, Sendable {
    var authorization: NearbyAuthorization { get }
    /// Turns the radio on: on a phone this is when iOS asks for Bluetooth the first time.
    func start(_ events: @escaping @MainActor @Sendable (NearbyTransportEvent) -> Void)
    /// What to advertise; nil advertises nothing (the token is not published yet).
    func advertise(_ broadcast: String?)
    func scan(_ on: Bool)
    /// Everything off: no scan, no advertisement, no connection. `start` may follow.
    func stop()
}
