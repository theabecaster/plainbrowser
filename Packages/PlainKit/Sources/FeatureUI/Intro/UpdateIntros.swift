import BrowserCore
import Foundation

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
    /// Whether it shows. Passed `true` directly since the owner forbade off switches
    /// (2026-12-11; update-intro.md §13 item 8). Off: declared and current, never shown, and
    /// onboarding still marks it seen.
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
    /// Messages: the offer to sign in or create a Passport (messages-update-intro.md §2). In no
    /// declared intro since Packages replaced it; the fixtures use it (`-PlainUpdateIntroFixture`).
    case messages
    /// Packages: a tracking code in a chat, its strip's glyph filling in, and the live status
    /// moving on (packages-update-intro.md §2). Informational: no buttons of its own.
    case packages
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
}

/// An intro with no rules of its own.
public nonisolated struct AlwaysEligible: UpdateIntroEligibility {
    public init() {}
    public func mightShow() -> Bool { true }
    public nonisolated func check() async -> UpdateIntroCheck { .show }
    public func stillDue() -> Bool { true }
}

/// The one current intro. Adding the next one: update-intro.md §13 (owner's order only; replace,
/// never add; never reuse an id or sequence).
public nonisolated enum UpdateIntros {
    /// Nil when the build has no intro, or its feature is not in the build.
    public static var current: UpdateIntro? { .packages }

    /// Every id ever declared, in sequence order (§13 item 2). Never remove one.
    public static let history: [(id: String, sequence: Int)] = [
        ("messages-2026-12", 1),
        ("packages-2026-12", 2),
    ]

    /// Debug, isolated runs only: `-PlainUpdateIntroFixture one|two|messages` swaps the presented
    /// slides for a fixture, so the matrix and the tests see the top row with one slide and with
    /// two, and the Messages slide (retired as an intro, still a slide type) under the update's
    /// flavor. Never changes what is current, seen or marked.
    public static func presentedSlides(of intro: UpdateIntro, arguments: [String] = ProcessInfo.processInfo.arguments) -> [UpdateIntroSlide] {
        #if DEBUG
        guard TestIsolation.mode(for: arguments) != .off, let index = arguments.firstIndex(of: "-PlainUpdateIntroFixture"),
              index + 1 < arguments.count else { return intro.slides }
        switch arguments[index + 1] {
        case "one": return [.inside]
        case "two": return [.inside, .messages]
        case "messages": return [.messages]
        default: return intro.slides
        }
        #else
        return intro.slides
        #endif
    }
}

nonisolated extension UpdateIntro {
    /// The second update intro: Packages (owner, 2026-12-18; packages-update-intro.md §1). It
    /// replaced Messages' (`messages-2026-12`, sequence 1), whose id stays in `history`.
    public static let packages = UpdateIntro(
        id: "packages-2026-12",
        sequence: 2,
        slides: [.packages],
        // Always on: the owner forbids feature flags and off switches (2026-12-11), which
        // supersedes the per-intro ships flag of update-intro.md §13 item 8.
        ships: true,
        eligibility: PackagesUpdateEligibility()
    )
}
