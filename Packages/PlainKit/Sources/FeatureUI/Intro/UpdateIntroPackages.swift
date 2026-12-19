import Foundation
import os
import Storage

// The Packages update intro's own rules (docs/research/packages-update-intro.md §1.2). What the
// app's database knows (whether a package is saved) reaches them through
// `PackagesUpdateEligibility.probe`: nothing until the app sets `.live(database:)` with the
// database it opens at launch (SceneDelegate+UpdateIntro.swift).

/// What the eligibility reads. The default reads nothing: unreadable, so the intro waits.
public nonisolated struct PackagesUpdateProbe: Sendable {
    /// Whether a package is saved in the main profile's database: true, false, or nil when it
    /// could not be read (not open, an error). Off the main thread.
    public var hasSavedPackage: @Sendable () async -> Bool?

    public init(hasSavedPackage: @escaping @Sendable () async -> Bool? = { nil }) {
        self.hasSavedPackage = hasSavedPackage
    }

    /// The real read: one row of the saved packages, from the database the app opens at launch
    /// (the same task every window waits for; nil when it failed to open).
    public static func live(database: @escaping @Sendable () async -> AppDatabase?) -> PackagesUpdateProbe {
        PackagesUpdateProbe(hasSavedPackage: {
            guard let database = await database() else { return nil }
            do {
                let saved = try await database.packages(limit: 1)
                return !saved.isEmpty
            } catch {
                return nil
            }
        })
    }
}

/// Packages' eligibility (packages-update-intro.md §1.2). Not for someone who already saved a
/// package; not now when the database can't be read.
public nonisolated struct PackagesUpdateEligibility: UpdateIntroEligibility {
    /// Unreadable until the app wires its database (`PackagesUpdateProbe.live(database:)`).
    public static var probe: PackagesUpdateProbe {
        get { current.withLock { $0 } }
        set { current.withLock { $0 = newValue } }
    }
    private static let current = OSAllocatedUnfairLock(initialState: PackagesUpdateProbe())

    private let override: PackagesUpdateProbe?

    /// - Parameter probe: tests' doubles; nil reads `PackagesUpdateEligibility.probe`.
    public init(probe: PackagesUpdateProbe? = nil) {
        override = probe
    }

    private var reads: PackagesUpdateProbe { override ?? Self.probe }

    /// Nothing about packages is in memory before the first frame: the check decides.
    public func mightShow() -> Bool { true }

    public nonisolated func check() async -> UpdateIntroCheck {
        switch await reads.hasSavedPackage() {
        case .some(true): .notNeeded("saved")
        case .some(false): .show
        case .none: .notNow("store")
        }
    }

    /// No in-memory mirror of every window's packages exists, and a save needs a chat or a page
    /// the splash covers: nothing to catch during it.
    public func stillDue() -> Bool { true }
}
