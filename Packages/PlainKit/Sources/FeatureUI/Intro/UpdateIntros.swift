import BrowserCore
import Foundation
#if canImport(UIKit)
import UIKit
#endif

// Update intros (docs/research/update-intro.md): a short "what's new" screen for one feature the
// owner chose, shown once per device to people who finished the intro before it. Declared here,
// one at a time (`UpdateIntros.current`).

/// One update intro (update-intro.md §1.1).
public nonisolated struct UpdateIntro: Sendable {
    /// `<feature>-<yyyy-mm>`, unique forever: a retired id is never reused, so a stored "seen" can
    /// never match a different intro.
    public let id: String
    /// Strictly increasing across every intro ever declared (`UpdateIntrosHistoryTests`). A build
    /// whose current intro is older than the newest this device ran never shows it (§2.2).
    public let sequence: Int
    /// 1 to N, never empty. One is the norm; more only when the owner's order asks.
    public let slides: [UpdateIntroSlide]
    /// Whether it shows: a `FixedChoices` flag with its reason, or `true` for an intro declared
    /// after the owner forbade off switches (2026-12-11). Off: declared and current, never shown,
    /// and onboarding still marks it seen.
    public let ships: Bool
    public let eligibility: any UpdateIntroEligibility

    public init(id: String, sequence: Int, slides: [UpdateIntroSlide], ships: Bool, eligibility: any UpdateIntroEligibility) {
        precondition(!slides.isEmpty, "An update intro has at least one slide")
        self.id = id
        self.sequence = sequence
        self.slides = slides
        self.ships = ships
        self.eligibility = eligibility
    }
}

/// The slide types an update intro is made of: intro step types (`IntroModel.Step`), the same
/// views onboarding uses; an update intro never designs a second version of a step. Each keeps its
/// state in the intro's model, shows a one-tap way out in every state and keeps any setup
/// voluntary (update-intro.md §1.1). Named here, apart from `IntroModel.Step`, so the rules build
/// and test on every platform.
public nonisolated enum UpdateIntroSlide: String, Sendable, CaseIterable {
    /// Messages: the offer to sign in or create a Passport (messages-update-intro.md §2).
    case messages
    /// The intro's default-browser page (the setup intro's first).
    case defaultBrowser
    /// Packages: a tracking code in a chat, its strip's glyph filling in, and the saved package
    /// (packages-update-intro.md §2). Informational: no buttons of its own.
    case packages
    /// Hiding the controls: the button to look for and the way back. Informational, as Packages'.
    case frameless
    /// "What's inside": an informational step with no buttons of its own. In no declared intro;
    /// the fixtures use it (`-PlainUpdateIntroFixture`).
    case inside
}

/// What an intro's `check()` decided (update-intro.md §1.2, §3.3).
public nonisolated enum UpdateIntroCheck: Sendable, Equatable {
    /// Wait for the splash's end, then validate.
    case show
    /// Not this time (offline, an unreadable store): nothing is written, the next calm startup
    /// tries again.
    case notNow(String)
    /// The person already uses the feature: mark the intro seen, never show it.
    case notNeeded(String)
}

/// An intro's own rules, in the three moments of a launch (update-intro.md §1.2).
public protocol UpdateIntroEligibility: Sendable {
    /// Before the first frame, on the main thread, from values already in memory only.
    @MainActor func mightShow() -> Bool
    /// During the splash, off the main thread.
    nonisolated func check() async -> UpdateIntroCheck
    /// At the splash's end, on the main actor, from in-memory mirrors only: catches an action in
    /// another window during the splash.
    @MainActor func stillDue() -> Bool
    /// The slides this person still needs, right before the intro shows, from in-memory values only.
    @MainActor func dueSlides(of intro: UpdateIntro) -> [UpdateIntroSlide]
}

public nonisolated extension UpdateIntroEligibility {
    /// All of them, for an intro that is the same for everyone.
    @MainActor func dueSlides(of intro: UpdateIntro) -> [UpdateIntroSlide] { intro.slides }
}

/// An intro with no rules of its own.
public nonisolated struct AlwaysEligible: UpdateIntroEligibility {
    public init() {}
    public func mightShow() -> Bool { true }
    public nonisolated func check() async -> UpdateIntroCheck { .show }
    public func stillDue() -> Bool { true }
}

/// Hiding the controls waits while VoiceOver or Switch Control runs: its button never comes up there
/// (docs/state-rules.md, "Frameless").
public nonisolated struct FramelessUpdateEligibility: UpdateIntroEligibility {
    private let usesAssistiveTech: @MainActor @Sendable () -> Bool

    /// - Parameter usesAssistiveTech: tests' double.
    init(usesAssistiveTech: @escaping @MainActor @Sendable () -> Bool = {
        #if canImport(UIKit)
        UIAccessibility.isVoiceOverRunning || UIAccessibility.isSwitchControlRunning
        #else
        false
        #endif
    }) {
        self.usesAssistiveTech = usesAssistiveTech
    }

    public func mightShow() -> Bool { !usesAssistiveTech() }
    public nonisolated func check() async -> UpdateIntroCheck { .show }
    public func stillDue() -> Bool { !usesAssistiveTech() }
}

/// The one current intro. Adding the next one: update-intro.md §13 (owner's order only; replace,
/// never add; never reuse an id or sequence).
public nonisolated enum UpdateIntros {
    /// Every declared intro, in sequence order. Each shows once, in turn: the current one is
    /// the oldest this device hasn't seen, so a newer intro never retires an older one someone
    /// hasn't met yet (lead, 2026-12-18: Packages' does not replace Messages').
    public static let declared: [UpdateIntro] = [.messages, .packages, .setup, .frameless]

    /// The intro due next on this device; nil when every declared one is seen.
    public static var current: UpdateIntro? { current(defaults: TestIsolation.defaults) }

    static func current(defaults: UserDefaults, declared: [UpdateIntro] = declared) -> UpdateIntro? {
        declared.first { !UpdateIntroGate.isSeen($0, defaults: defaults) }
    }

    /// Every id ever declared, in sequence order (§13 item 2). Never remove one.
    public static let history: [(id: String, sequence: Int)] = [
        ("messages-2026-12", 1),
        ("packages-2026-12", 2),
        ("setup-2026-12", 3),
        ("frameless-2026-12", 4),
    ]

    /// Debug, isolated runs only: `-PlainUpdateIntroFixture one|two|messages|packages|frameless` swaps the
    /// presented slides for a fixture, so the matrix and the tests see the top row with one slide
    /// and with two, and each declared intro's slide whichever is current. Never changes what is
    /// current, seen or marked.
    public static func presentedSlides(_ slides: [UpdateIntroSlide], arguments: [String] = ProcessInfo.processInfo.arguments) -> [UpdateIntroSlide] {
        #if DEBUG
        guard TestIsolation.mode(for: arguments) != .off, let index = arguments.firstIndex(of: "-PlainUpdateIntroFixture"),
              index + 1 < arguments.count else { return slides }
        switch arguments[index + 1] {
        case "one": return [.inside]
        case "two": return [.inside, .messages]
        case "messages": return [.messages]
        case "packages": return [.packages]
        case "frameless": return [.frameless]
        default: return slides
        }
        #else
        return slides
        #endif
    }
}

nonisolated extension UpdateIntro {
    /// The first update intro: Messages (messages-update-intro.md §1.1).
    public static let messages = UpdateIntro(
        id: "messages-2026-12",
        sequence: 1,
        slides: [.messages],
        ships: FixedChoices.updateIntroMessagesShips,
        eligibility: MessagesUpdateEligibility()
    )

    /// The second update intro: Packages (owner, 2026-12-18; packages-update-intro.md §1),
    /// shown after Messages' (`UpdateIntros.declared`), never instead of it.
    public static let packages = UpdateIntro(
        id: "packages-2026-12",
        sequence: 2,
        slides: [.packages],
        // Always on: the owner forbids feature flags and off switches (2026-12-11), which
        // supersedes the per-intro ships flag of update-intro.md §13 item 8.
        ships: true,
        eligibility: PackagesUpdateEligibility()
    )

    /// The third: the intro's setup pages (the default browser, the account), for people whose
    /// intro ended before it had them (owner, 2026-12-21). Not news: its pages look as they do in the
    /// intro ("Setup", no "New in Plain", no Skip).
    public static let setup = UpdateIntro(
        id: "setup-2026-12",
        sequence: 3,
        slides: [.defaultBrowser, .messages],
        ships: true,
        eligibility: SetupUpdateEligibility()
    )

    /// The fourth: hiding the controls while reading (owner, 2026-12-23; words approved 2026-12-24).
    public static let frameless = UpdateIntro(
        id: "frameless-2026-12",
        sequence: 4,
        slides: [.frameless],
        ships: true,
        eligibility: FramelessUpdateEligibility()
    )
}
