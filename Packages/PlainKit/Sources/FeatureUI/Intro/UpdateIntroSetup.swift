import BrowserCore
import Foundation
import os

// The setup update intro's own rules (docs/research/update-intro.md, "Setup"): the intro's two setup
// pages, for people who finished the intro before it had them. Each sees only what they lack.

/// Which setup pages someone lacks. The account is read once, off the main thread, during the
/// splash (`check`); whether Plain is the default is a stored value, read as the pages are chosen.
public nonisolated struct SetupUpdateEligibility: UpdateIntroEligibility {
    private let probe: MessagesUpdateProbe?
    private let offersDefault: @Sendable () -> Bool
    /// `check` found a session or an account key.
    private let hasAccount = OSAllocatedUnfairLock(initialState: false)

    /// - Parameters: tests' doubles; `probe` nil reads `MessagesUpdateEligibility.probe`.
    init(
        probe: MessagesUpdateProbe? = nil,
        offersDefault: @escaping @Sendable () -> Bool = { DefaultBrowserPrompts.offersIntroStep() }
    ) {
        self.probe = probe
        self.offersDefault = offersDefault
    }

    private var reads: MessagesUpdateProbe { probe ?? MessagesUpdateEligibility.probe }

    public func mightShow() -> Bool { true }

    public nonisolated func check() async -> UpdateIntroCheck {
        let reads = reads
        let session = reads.session()
        let key = session == .present ? .present : reads.accountKey()
        let account = session == .present || key == .present
        hasAccount.withLock { $0 = account }
        if account { return offersDefault() ? .show : .notNeeded("setUp") }
        if session == .unavailable || key == .unavailable { return .notNow("keychain") }
        // The account page could only fail: both pages wait, so the one showing is whole.
        guard await reads.networkSatisfied() else { return .notNow("offline") }
        return .show
    }

    public func stillDue() -> Bool { !dueSlides(of: .setup).isEmpty }

    public func dueSlides(of intro: UpdateIntro) -> [UpdateIntroSlide] {
        let account = hasAccount.withLock { $0 } || reads.hasSession()
        return intro.slides.filter { $0 == .messages ? !account : offersDefault() }
    }
}
