import BrowserCore
import Foundation

// Update intros: a short "what's new" screen for one feature, shown once per device to people who
// finished the intro before it.

public nonisolated struct UpdateIntro: Sendable {
    /// `<feature>-<yyyy-mm>`, unique forever: a retired id is never reused, so a stored "seen" can
    /// never match a different intro.
    public let id: String
    /// Strictly increasing across every intro ever declared. A build whose current intro is older
    /// than the newest this device ran never shows it.
    public let sequence: Int
    /// 1 to N, never empty.
    public let slides: [UpdateIntroSlide]
    /// Off: declared and current, never shown, and onboarding still marks it seen.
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

/// The slide types an update intro is made of: the same steps and views onboarding uses
/// (`IntroModel.Step`). Named apart from it, so the rules build and test on every platform.
public nonisolated enum UpdateIntroSlide: String, Sendable, CaseIterable {
    case messages
    case defaultBrowser
    case packages
    /// In no declared intro; the fixtures use it (`-PlainUpdateIntroFixture`).
    case inside
}

public nonisolated enum UpdateIntroCheck: Sendable, Equatable {
    /// Wait for the splash's end, then validate.
    case show
    /// Not this time (offline, an unreadable store): nothing is written, the next calm startup
    /// tries again.
    case notNow(String)
    /// The person already uses the feature: mark the intro seen, never show it.
    case notNeeded(String)
}

/// An intro's own rules, in the three moments of a launch.
public protocol UpdateIntroEligibility: Sendable {
    /// Before the first frame, on the main thread, from values already in memory only.
    @MainActor func mightShow() -> Bool
    /// During the splash, off the main thread.
    nonisolated func check() async -> UpdateIntroCheck
    /// At the splash's end, from in-memory mirrors only: catches an action in another window during
    /// the splash.
    @MainActor func stillDue() -> Bool
    /// The slides this person still needs, right before the intro shows, from in-memory values only.
    @MainActor func dueSlides(of intro: UpdateIntro) -> [UpdateIntroSlide]
}

public nonisolated extension UpdateIntroEligibility {
    @MainActor func dueSlides(of intro: UpdateIntro) -> [UpdateIntroSlide] { intro.slides }
}

public nonisolated struct AlwaysEligible: UpdateIntroEligibility {
    public init() {}
    public func mightShow() -> Bool { true }
    public nonisolated func check() async -> UpdateIntroCheck { .show }
    public func stillDue() -> Bool { true }
}

/// Adding the next intro: append it, and never reuse an id or sequence.
public nonisolated enum UpdateIntros {
    /// Every declared intro, in sequence order. The current one is the oldest this device hasn't
    /// seen, so a newer intro never retires an older one someone hasn't met yet.
    public static let declared: [UpdateIntro] = [.messages, .packages, .setup]

    public static var current: UpdateIntro? { current(defaults: TestIsolation.defaults) }

    static func current(defaults: UserDefaults, declared: [UpdateIntro] = declared) -> UpdateIntro? {
        declared.first { !UpdateIntroGate.isSeen($0, defaults: defaults) }
    }

    /// Every id ever declared, in sequence order. Never remove one.
    public static let history: [(id: String, sequence: Int)] = [
        ("messages-2026-12", 1),
        ("packages-2026-12", 2),
        ("setup-2026-12", 3),
        // Withdrawn: no longer declared, its id and sequence stay taken.
        ("frameless-2026-12", 4),
    ]

    /// Debug, isolated runs only: `-PlainUpdateIntroFixture one|two|messages|packages` swaps the
    /// presented slides for a fixture. Never changes what is current, seen or marked.
    public static func presentedSlides(_ slides: [UpdateIntroSlide], arguments: [String] = ProcessInfo.processInfo.arguments) -> [UpdateIntroSlide] {
        #if DEBUG
        guard TestIsolation.mode(for: arguments) != .off, let index = arguments.firstIndex(of: "-PlainUpdateIntroFixture"),
              index + 1 < arguments.count else { return slides }
        switch arguments[index + 1] {
        case "one": return [.inside]
        case "two": return [.inside, .messages]
        case "messages": return [.messages]
        case "packages": return [.packages]
        default: return slides
        }
        #else
        return slides
        #endif
    }
}

nonisolated extension UpdateIntro {
    public static let messages = UpdateIntro(
        id: "messages-2026-12",
        sequence: 1,
        slides: [.messages],
        ships: FixedChoices.updateIntroMessagesShips,
        eligibility: MessagesUpdateEligibility()
    )

    public static let packages = UpdateIntro(
        id: "packages-2026-12",
        sequence: 2,
        slides: [.packages],
        ships: true,
        eligibility: PackagesUpdateEligibility()
    )

    /// The intro's setup pages, for people whose intro ended before it had them. Not news: its pages
    /// look as they do in the intro.
    public static let setup = UpdateIntro(
        id: "setup-2026-12",
        sequence: 3,
        slides: [.defaultBrowser, .messages],
        ships: true,
        eligibility: SetupUpdateEligibility()
    )
}
