import Foundation

/// Frecency: how often and how recently a page was visited, as one number for ranking.
///
/// Each visit adds `weight` to a score that decays with a fixed half-life: `sum(weight_i *
/// exp(-rate * (now - t_i)))`. That equals `exp(-rate * now) * sum(weight_i * exp(rate * t_i))`,
/// and the first factor is the same for every page, so Plain stores only the second part, as a log
/// (`key`), and never recomputes stored values as time passes.
public enum Frecency {
    static let rate = log(2) / FixedChoices.frecencyHalfLife

    /// The key after one more visit at `date`. Pass nil for a page's first visit.
    public static func adding(visitAt date: Date, weight: Double = 1, to key: Double?) -> Double {
        let visit = rate * date.timeIntervalSinceReferenceDate + log(weight)
        guard let key else { return visit }
        // log(exp(a) + exp(b)) without overflow.
        let high = max(key, visit), low = min(key, visit)
        return high + log1p(exp(low - high))
    }

    /// The decayed score at `now`: 1.0 for one visit just now. Use it to show or threshold scores;
    /// rank by `key` directly.
    public static func score(key: Double, now: Date) -> Double {
        exp(key - rate * now.timeIntervalSinceReferenceDate)
    }
}

/// How the user reached a page. Typed visits count more in frecency (`weight`).
public enum VisitKind: Int, Hashable, Sendable, Codable, CaseIterable {
    /// A link, a redirect, a restore: anything the user did not ask for by address.
    case link = 0
    /// An address typed in, or a page picked from the address bar's suggestions.
    case typed = 1

    public var weight: Double {
        switch self {
        case .link: 1
        case .typed: FixedChoices.typedVisitWeight
        }
    }
}
