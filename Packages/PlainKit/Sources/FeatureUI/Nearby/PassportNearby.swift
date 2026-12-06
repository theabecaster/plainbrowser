#if os(iOS)
import BrowserCore
import DesignSystem
import Foundation
import Messages
import Nearby
import Observation
import PerfSignposts
import UIKit

/// People Nearby in the Passport (docs/research/nearby.md): one quiet row that opens into a
/// drop-down of people around you who have it open too, each with Add. The radio runs only
/// while the drop-down is open, the Passport's home is on screen and Plain is in front.
@MainActor
@Observable
public final class PassportNearby {
    public enum AddState: Equatable, Sendable {
        case adding
        case failed(String)
    }

    public let session: NearbySession
    public private(set) var isExpanded = false
    /// Add's progress or its one line, per account.
    public private(set) var adds: [String: AddState] = [:]

    @ObservationIgnored private var isVisible = false
    @ObservationIgnored private var isActive = true

    public init(session: NearbySession) {
        self.session = session
    }

    /// The account's own card: its profile name, handle and key fingerprint.
    public static func me(_ service: any PassportService) -> @MainActor () -> NearbySession.Me? {
        { [weak service] in
            guard let service, let handle = service.account.account?.handle else { return nil }
            return NearbySession.Me(name: service.profile.name, handle: handle, k: service.codeFingerprint)
        }
    }

    // MARK: When it runs

    public func toggle() {
        isExpanded.toggle()
        Haptic.selection.play()
        apply()
    }

    /// The Passport's home came on screen or left it (a pushed screen, the sheet closing).
    public func setVisible(_ visible: Bool) {
        isVisible = visible
        apply()
    }

    /// Plain went to the background or came back.
    public func setActive(_ active: Bool) {
        isActive = active
        apply()
    }

    private func apply() {
        if isExpanded && isVisible && isActive {
            session.open()
        } else {
            session.close()
            if !isExpanded { adds = [:] }
        }
    }

    // MARK: Add

    /// Add on a person: the same check and add as a typed handle, with the key their own phone
    /// sent. A new person or a friend opens the conversation; anything the check needs to say
    /// (blocked, a changed key) opens the found card, which says it.
    public func add(_ person: NearbySession.Person, coordinator: PassportCoordinator) async {
        guard adds[person.id] != .adding else { return }
        adds[person.id] = .adding
        let interval = Signposts.signposter.beginInterval(Signposts.nearbyAdd)
        defer { Signposts.signposter.endInterval(Signposts.nearbyAdd, interval) }
        let service = coordinator.service
        let code = PassportCode(handle: person.handle, k: person.k)
        do {
            let check = try await withPassportTimeout(FixedChoices.scanCheckTimeout) {
                try await service.check(code, scanned: false)
            }
            switch check.state {
            case .new, .contact:
                let conversation = try await service.add(check, n: nil)
                adds[person.id] = nil
                Haptic.success.play()
                coordinator.onOpenConversation?(conversation)
            default:
                adds[person.id] = nil
                coordinator.showFound(code, source: .link)
            }
        } catch {
            let failure = PassportFailure(error, isOnline: PassportReachability.shared.isOnline)
            let line: String = switch failure {
            case .offline, .unreachable: failure.line ?? ""
            case .rateLimited: "Too many tries. Try again in a few minutes."
            default: "Couldn't add @\(person.handle)."
            }
            adds[person.id] = .failed(line)
            Haptic.failed.play()
        }
    }
}
#endif
