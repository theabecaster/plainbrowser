import DesignSystem
import Foundation
import Messages
import Observation
import PerfSignposts

/// The Blocked list (docs/messages-moderation.md §4.3: "lists them under Passport, Blocked, with
/// Unblock"). Unblock answers in place: the row leaves at once and comes back if the server says
/// no.
@Observable
public final class BlockedPeopleModel {
    public enum Phase: Equatable { case loading, loaded, failed }

    public private(set) var phase: Phase = .loading
    public private(set) var people: [Friend] = []
    /// Unblock failed for this person: the row is back and says so.
    public private(set) var failedUnblock: String?

    @ObservationIgnored private let engine: any MessagesSafetyEngine
    /// A `403 account_banned` on any call: the owner shows the ban notice (moderation §7.4).
    @ObservationIgnored public var onBanned: (Int?) -> Void = { _ in }

    public init(engine: any MessagesSafetyEngine) {
        self.engine = engine
    }

    public func load() async {
        let state = Signposts.signposter.beginInterval(Signposts.messagesBlockedLoad)
        defer { Signposts.signposter.endInterval(Signposts.messagesBlockedLoad, state) }
        do {
            people = try await engine.blockedPeople().sorted { $0.displayName.localizedStandardCompare($1.displayName) == .orderedAscending }
            phase = .loaded
        } catch MessagesError.banned {
            onBanned(try? await engine.banRule())
        } catch {
            if phase == .loading { phase = .failed }
        }
    }

    public func unblock(_ person: Friend) async {
        guard let index = people.firstIndex(of: person) else { return }
        let state = Signposts.signposter.beginInterval(Signposts.messagesUnblock)
        defer { Signposts.signposter.endInterval(Signposts.messagesUnblock, state) }
        failedUnblock = nil
        people.remove(at: index)
        do {
            try await engine.unblock(accountID: person.id)
        } catch {
            people.insert(person, at: min(index, people.count))
            if case MessagesError.banned = error {
                onBanned(try? await engine.banRule())
                return
            }
            failedUnblock = person.id
            Haptic.failed.play()
        }
    }
}

/// The Passport's privacy rows (placement §8, plan §5): Notifications, Read Receipts, Blocked.
@Observable
public final class MessagesPrivacyModel {
    public enum Notifications: Equatable {
        /// iOS has not asked yet: "Not set up", with a button that asks (review M30). Plain also
        /// asks by itself after the first send.
        case notAsked
        case on
        /// Allowed, with alerts off.
        case quiet
        case off
    }

    public private(set) var notifications: Notifications = .notAsked
    public private(set) var readReceipts = true
    public private(set) var isLoaded = false
    /// Each row's own value has been read: Read Receipts and Notifications never wait for the
    /// blocked list, a server call (their rows stayed blank while it was out, People Nearby
    /// captures on the Duo, 2026-12-06).
    public private(set) var readReceiptsLoaded = false
    public private(set) var notificationsLoaded = false
    public private(set) var readReceiptsFailed = false
    /// A Read Receipts change is on its way: the switch waits for it.
    public private(set) var isSavingReadReceipts = false
    public let blocked: BlockedPeopleModel
    /// A `403 account_banned` on any call: the owner shows the ban notice (moderation §7.4).
    @ObservationIgnored public var onBanned: (Int?) -> Void = { _ in } {
        didSet { blocked.onBanned = onBanned }
    }

    @ObservationIgnored private let engine: any MessagesSafetyEngine
    @ObservationIgnored private let readNotifications: () async -> Notifications
    @ObservationIgnored private let askNotifications: () async -> Void

    /// - Parameter ask: shows iOS's notification question (`PassportNotifications.ask`).
    public init(
        engine: any MessagesSafetyEngine, notifications: @escaping () async -> Notifications, ask: @escaping () async -> Void = {}
    ) {
        self.engine = engine
        self.blocked = BlockedPeopleModel(engine: engine)
        self.readNotifications = notifications
        self.askNotifications = ask
    }

    public func load() async {
        readReceipts = await engine.readReceipts()
        readReceiptsLoaded = true
        notifications = await readNotifications()
        notificationsLoaded = true
        await blocked.load()
        isLoaded = true
    }

    /// The system's answer can change while Plain is in the background (the row opens Settings).
    public func refreshNotifications() async {
        notifications = await readNotifications()
    }

    /// Turn On Notifications, while iOS has not asked: its question, then its answer.
    public func turnOnNotifications() async {
        guard notifications == .notAsked else { return }
        await askNotifications()
        await refreshNotifications()
    }

    public func setReadReceipts(_ on: Bool) async {
        let state = Signposts.signposter.beginInterval(Signposts.messagesReadReceipts)
        defer { Signposts.signposter.endInterval(Signposts.messagesReadReceipts, state) }
        guard !isSavingReadReceipts, on != readReceipts else { return }
        isSavingReadReceipts = true
        defer { isSavingReadReceipts = false }
        readReceiptsFailed = false
        let before = readReceipts
        readReceipts = on
        do {
            try await engine.setReadReceipts(on)
        } catch MessagesError.banned {
            readReceipts = before
            onBanned(try? await engine.banRule())
        } catch {
            readReceipts = before
            readReceiptsFailed = true
            Haptic.failed.play()
        }
    }
}
