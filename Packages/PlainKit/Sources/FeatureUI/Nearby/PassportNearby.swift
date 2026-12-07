#if os(iOS)
import BrowserCore
import DesignSystem
import Foundation
import Messages
import Nearby
import Observation
import PerfSignposts
import UIKit

/// People Nearby for any screen (docs/research/nearby.md, "The API"): the live list
/// (`session.people`), where each person stands with you (`relation`), the people who added you
/// from People Nearby (`incoming`), and Add, Accept and Message in place. Add sends the request and
/// the other phone shows it at once; Add on someone who already added you accepts, so two people
/// who both tap Add are friends. The radio runs only while a screen shows it (`setShown`) and Plain
/// is in front.
@MainActor
@Observable
public final class PassportNearby {
    /// Where you stand with one person nearby.
    public enum Relation: Equatable, Sendable {
        /// Add.
        case none
        case adding
        /// Sent: their phone shows it live; they accept there.
        case sent
        /// They added you: Accept (Add does the same).
        case wantsYou(requestID: String)
        case accepting
        /// Friends now (or already): Message opens the conversation.
        case friends(conversationID: String?)
        /// A friend on this phone whose acceptance the server is asked about (a moment).
        case checking
        /// The one line under the row; Add again tries again.
        case failed(String)
    }

    /// Someone who added this phone from People Nearby while it was shown.
    public struct Incoming: Identifiable, Equatable, Sendable {
        public var id: String { from.id }
        public var from: Friend
        public var requestID: String
    }

    /// Kept for the Passport's row (`AddState` in the first build): Add's progress or its line.
    public enum AddState: Equatable, Sendable {
        case adding
        case failed(String)
    }

    private enum Step: Equatable {
        case adding, accepting
        case sent(conversationID: String)
        case matched(conversationID: String?)
        case failed(String)
    }

    public let session: NearbySession
    public private(set) var isExpanded = false
    /// People who added you from People Nearby while it was shown, newest last. One stays until
    /// you accept, or their request is gone.
    public private(set) var incoming: [Incoming] = []

    @ObservationIgnored private var isVisible = false
    @ObservationIgnored private var isActive = true
    @ObservationIgnored private var shownElsewhere = 0
    @ObservationIgnored private weak var service: (any PassportService)?
    @ObservationIgnored private var listeners: [Task<Void, Never>] = []
    private var steps: [String: Step] = [:]
    /// Friends on this phone whose acceptance the server confirmed (true) or denied (false: they
    /// never accepted, so still "Sent"). Asked once per person while shown.
    private var confirmed: [String: Bool] = [:]
    @ObservationIgnored private var confirming: Set<String> = []
    /// When a confirmation last failed, per account: asked again only after a while.
    @ObservationIgnored private var confirmFailed: [String: Date] = [:]

    public init(session: NearbySession, service: (any PassportService)? = nil) {
        self.session = session
        self.service = service
    }

    isolated deinit {
        for listener in listeners { listener.cancel() }
    }

    /// The account's own card: its profile name, handle and key fingerprint.
    public static func me(_ service: any PassportService) -> @MainActor () -> NearbySession.Me? {
        { [weak service] in
            guard let service, let handle = service.account.account?.handle else { return nil }
            return NearbySession.Me(name: service.profile.name, handle: handle, k: service.codeFingerprint)
        }
    }

    // MARK: When it runs

    /// The Passport's drop-down row.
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

    /// Any other screen that shows People Nearby (Add a Friend, a presence line): true while it is
    /// on screen. Counted, so two screens can each say so.
    public func setShown(_ shown: Bool) {
        shownElsewhere = max(0, shownElsewhere + (shown ? 1 : -1))
        apply()
    }

    /// Plain went to the background or came back.
    public func setActive(_ active: Bool) {
        isActive = active
        apply()
    }

    private func apply() {
        if isActive && ((isExpanded && isVisible) || shownElsewhere > 0) {
            session.open()
            listen()
        } else {
            session.close()
            // Nothing is told while nothing shows it: a late add is an ordinary request.
            for listener in listeners { listener.cancel() }
            listeners = []
            incoming = []
            if !isExpanded && shownElsewhere == 0 {
                steps = [:]
                confirmed = [:]
                confirming = []
                confirmFailed = [:]
            }
        }
    }

    /// Adds from People Nearby and accepts of this phone's requests, live, while it runs.
    private func listen() {
        guard listeners.isEmpty, let service else { return }
        let scans = service.scans(), accepts = service.accepts()
        listeners.append(Task { [weak self] in
            for await scan in scans where scan.via == .nearby {
                guard let self, !Task.isCancelled, self.session.isOpen, let requestID = scan.requestID, !scan.from.isBlocked else { continue }
                // Only someone this phone found nearby: the meet code comes from an id the server
                // knows, so an add from anyone else is an ordinary request, never "nearby".
                guard self.session.people.contains(where: { $0.accountID.lowercased() == scan.from.id.lowercased() }) else { continue }
                self.incoming.removeAll { $0.from.id == scan.from.id }
                self.incoming.append(Incoming(from: scan.from, requestID: requestID))
                Signposts.signposter.emitEvent(Signposts.nearbyIncoming)
                Haptic.selection.play()
            }
        })
        listeners.append(Task { [weak self] in
            for await account in accepts {
                guard let self, !Task.isCancelled else { return }
                let account = account.lowercased()
                self.confirmed[account] = true
                guard case .sent(let conversation)? = self.steps[account] else { continue }
                self.steps[account] = .matched(conversationID: conversation)
                Haptic.success.play()
            }
        })
    }

    // MARK: Where you stand

    public func relation(_ person: NearbySession.Person) -> Relation {
        relation(accountID: person.accountID)
    }

    public func relation(accountID: String) -> Relation {
        let account = accountID.lowercased()
        switch steps[account] {
        case .adding?: return .adding
        case .accepting?: return .accepting
        case .matched(let conversation)?: return .friends(conversationID: conversation)
        default: break
        }
        if let request = service?.requests.first(where: { $0.direction == .incoming && $0.from.id.lowercased() == account && !$0.isGroup }) {
            return .wantsYou(requestID: request.id)
        }
        if let live = incoming.first(where: { $0.from.id.lowercased() == account }) {
            return .wantsYou(requestID: live.requestID)
        }
        if case .sent(let conversation)? = steps[account] {
            return confirmed[account] == true ? .friends(conversationID: conversation) : .sent
        }
        if service?.requests.contains(where: { $0.direction == .outgoing && $0.from.id.lowercased() == account }) == true { return .sent }
        if let friend = service?.friends.first(where: { $0.id.lowercased() == account }) {
            // A DM this account started lists as a friend before the other side accepts.
            switch confirmed[account] {
            case true?: return .friends(conversationID: friend.conversationID)
            case false?: return .sent
            case nil:
                // Unknown is never "Friends": a DM this account started lists as a friend early.
                confirm(account)
                return .checking
            }
        }
        if case .failed(let line)? = steps[account] { return .failed(line) }
        return .none
    }

    private func confirm(_ account: String) {
        guard let service, !confirming.contains(account) else { return }
        if let failed = confirmFailed[account], Date().timeIntervalSince(failed) < FixedChoices.nearbyRetryInterval { return }
        confirming.insert(account)
        Task { [weak self] in
            let accepted = await service.peerAccepted(accountID: account)
            guard let self else { return }
            self.confirming.remove(account)
            if let accepted {
                self.confirmed[account] = accepted
            } else {
                // No answer: asked again a little later (a relation read then retries).
                self.confirmFailed[account] = Date()
                self.confirmed[account] = nil
            }
        }
    }

    /// The incoming side only: whether they added this phone, whatever this phone is doing.
    private func relationIgnoringStep(_ account: String) -> Relation? {
        if let request = service?.requests.first(where: { $0.direction == .incoming && $0.from.id.lowercased() == account && !$0.isGroup }) {
            return .wantsYou(requestID: request.id)
        }
        return incoming.first { $0.from.id.lowercased() == account }.map { .wantsYou(requestID: $0.requestID) }
    }

    /// The first build's per-row state, for the Passport's row.
    public var adds: [String: AddState] {
        steps.compactMapValues { step in
            switch step {
            case .adding, .accepting: .adding
            case .failed(let line): .failed(line)
            default: nil
            }
        }
    }

    // MARK: Add, Accept, Message

    /// Add: the same check as a typed handle, with the key their own phone sent, and their meet
    /// code so their phone shows it live. On someone who already added you it accepts. A key
    /// that doesn't match, a block or a changed identity opens the found card, which says why.
    public func add(_ person: NearbySession.Person, coordinator: PassportCoordinator) async {
        let account = person.accountID.lowercased()
        switch relation(person) {
        case .wantsYou(let requestID):
            return await accept(requestID: requestID, from: Friend(id: person.accountID, handle: person.handle, name: person.name.isEmpty ? nil : person.name))
        case .none, .failed: break
        default: return
        }
        steps[account] = .adding
        let interval = Signposts.signposter.beginInterval(Signposts.nearbyAdd)
        defer { Signposts.signposter.endInterval(Signposts.nearbyAdd, interval) }
        let service = coordinator.service
        let code = PassportCode(handle: person.handle, k: person.k)
        do {
            let check = try await withPassportTimeout(FixedChoices.scanCheckTimeout) {
                try await service.check(code, scanned: false)
            }
            // They may have added this phone while the check ran: accept theirs, never a second request.
            if case .wantsYou(let requestID) = relationIgnoringStep(account) {
                steps[account] = nil
                return await accept(requestID: requestID, from: check.friend)
            }
            switch check.state {
            case .new, .contact:
                let conversation = try await service.addFromNearby(check, meetCode: person.meetCode)
                // Their accept may have arrived during the add; an existing DM is not an accept.
                if confirmed[account] == true {
                    steps[account] = .matched(conversationID: conversation)
                } else {
                    steps[account] = .sent(conversationID: conversation)
                    if check.state == .contact { confirmed[account] = nil; confirm(account) }
                }
                Haptic.success.play()
            default:
                steps[account] = nil
                coordinator.showFound(code, source: .link)
            }
        } catch {
            steps[account] = .failed(Self.line(error, handle: person.handle))
            Haptic.failed.play()
        }
    }

    /// Accept on someone who added you from People Nearby.
    public func accept(_ incoming: Incoming) async {
        await accept(requestID: incoming.requestID, from: incoming.from)
    }

    private func accept(requestID: String, from: Friend) async {
        guard let service else { return }
        let account = from.id.lowercased()
        steps[account] = .accepting
        let request = service.requests.first { $0.id == requestID }
            ?? FriendRequest(id: requestID, direction: .incoming, from: from, preview: nil, receivedAt: Date())
        do {
            try await service.accept(request)
            steps[account] = .matched(conversationID: requestID)
            incoming.removeAll { $0.from.id.lowercased() == account }
            Haptic.success.play()
        } catch {
            steps[account] = .failed(Self.line(error, handle: from.handle))
            Haptic.failed.play()
        }
    }

    /// Message on a friend: opens the conversation.
    public func open(accountID: String, coordinator: PassportCoordinator) {
        guard case .friends(let conversation?) = relation(accountID: accountID) else { return }
        coordinator.onOpenConversation?(conversation)
    }

    private static func line(_ error: any Error, handle: String) -> String {
        let failure = PassportFailure(error, isOnline: PassportReachability.shared.isOnline)
        return switch failure {
        case .offline, .unreachable: failure.line ?? ""
        case .rateLimited: "Too many tries. Try again in a few minutes."
        default: "Couldn't add @\(handle)."
        }
    }
}
#endif
