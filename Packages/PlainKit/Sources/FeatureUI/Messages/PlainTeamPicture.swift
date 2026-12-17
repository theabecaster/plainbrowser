#if os(iOS)
import BrowserCore
import Foundation
import Observation
import UIKit

/// Plain Team's picture: the app icon the person chose (owner, 2026-12-16), never a photo the
/// server sends. Every avatar asks it whether a person is Plain Team; it follows a change of icon
/// at once (`AppIcons.didChange`), so the list, a chat and Info wear the new icon without a
/// relaunch. The icon's preview is read and decoded off the main thread, once per icon.
@MainActor
@Observable
public final class PlainTeamPicture {
    public static let shared = PlainTeamPicture()

    /// Plain Team's account on this server, set when Messages starts (`FixedChoices.plainTeam`).
    /// Nil: no account is Plain Team, and every avatar is a person's.
    public var accountID: UUID?

    /// The app icon in use.
    public private(set) var icon: AppIconChoice

    @ObservationIgnored private let currentIcon: @MainActor () -> AppIconChoice
    @ObservationIgnored private let load: @Sendable (AppIconChoice) async -> UIImage?
    @ObservationIgnored private var images: [AppIconChoice: UIImage] = [:]
    @ObservationIgnored private var loads: [AppIconChoice: Task<UIImage?, Never>] = [:]
    @ObservationIgnored private var observer: (any NSObjectProtocol)?

    /// `currentIcon` and `load` are the system's icon and its preview; tests pass their own.
    public init(
        currentIcon: @escaping @MainActor () -> AppIconChoice = { AppIcons.current },
        load: @escaping @Sendable (AppIconChoice) async -> UIImage? = { await AppIcons.preview($0) },
        notifications: NotificationCenter = .default
    ) {
        self.currentIcon = currentIcon
        self.load = load
        icon = currentIcon()
        // `AppIcons.set` posts on the main thread.
        observer = notifications.addObserver(forName: AppIcons.didChange, object: nil, queue: nil) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh() }
        }
    }

    /// Reads the icon in use again.
    public func refresh() {
        let now = currentIcon()
        if now != icon { icon = now }
    }

    public func isTeam(_ id: UUID?) -> Bool {
        guard let accountID, let id else { return false }
        return id == accountID
    }

    public func isTeam(account: String?) -> Bool {
        isTeam(account.flatMap(UUID.init(uuidString:)))
    }

    /// The icon a person's avatar shows: the chosen app icon for Plain Team, nil for anyone else
    /// (their own photo or initial).
    public func icon(for id: UUID?) -> AppIconChoice? {
        isTeam(id) ? icon : nil
    }

    /// The icon's picture once decoded, without waiting.
    func cached(_ choice: AppIconChoice) -> UIImage? { images[choice] }

    /// The icon's picture, decoded off the main thread on its first use.
    func image(_ choice: AppIconChoice) async -> UIImage? {
        if let hit = images[choice] { return hit }
        if let running = loads[choice] { return await running.value }
        let load = load
        let task = Task.detached(priority: .userInitiated) { await load(choice) }
        loads[choice] = task
        let image = await task.value
        loads[choice] = nil
        if let image { images[choice] = image }
        return image
    }
}
#endif
