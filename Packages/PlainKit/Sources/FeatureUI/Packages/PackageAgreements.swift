#if os(iOS)
import BrowserCore
import DataDetection
import Foundation
import PerfSignposts
import Synchronization

/// Apple's word on the texts whose codes need it (docs/research/tracking-codes.md §2.3): a
/// digits-only code counts only where Apple's `DataDetector` found a tracking number on the same
/// run. The detector is asynchronous and the measurer is not, so the answer is kept here by text:
/// the measurer reads what is known (`cached`), and a text it had to leave plain is asked about
/// after the measure (`check`), which measures again once. Plain never opens Apple's
/// `trackingURL`: only its carrier name and range are used.
nonisolated final class PackageAgreements: Sendable {
    static let shared = PackageAgreements()

    /// The answers, by text. Bounded: cleared whole past `limit` (a cheap ask again, never a leak).
    private let answers = Mutex<[String: [PackageAppleMatch]]>([:])
    private static let limit = FixedChoices.packageAgreementsKept

    /// Texts the measurer left plain for want of an answer, asked about after the measure. Kept
    /// here as they are measured, so the conversation never walks its rows to find them (a message
    /// coming in costs the main thread what changed, not the history).
    private let waiting = Mutex<Set<String>>([])

    func cached(_ text: String) -> [PackageAppleMatch]? {
        answers.withLock { $0[text] }
    }

    func noteWaiting(_ text: String) {
        waiting.withLock { _ = $0.insert(text) }
    }

    /// The texts waiting since the last call, emptied.
    func takeWaiting() -> Set<String> {
        waiting.withLock { set in
            defer { set.removeAll() }
            return set
        }
    }

    /// Asks Apple's detector about each text not asked yet; returns whether any answer is new.
    func check(_ texts: some Sequence<String>) async -> Bool {
        let asked = answers.withLock { known in Array(Set(texts).filter { known[$0] == nil }) }
        guard !asked.isEmpty else { return false }
        let interval = Signposts.signposter.beginInterval(Signposts.packageAgreement, "\(asked.count)")
        defer { Signposts.signposter.endInterval(Signposts.packageAgreement, interval) }
        var found: [String: [PackageAppleMatch]] = [:]
        for text in asked {
            found[text] = await Self.matches(in: text)
        }
        answers.withLock { known in
            if known.count + found.count > Self.limit { known.removeAll(keepingCapacity: true) }
            known.merge(found) { _, new in new }
        }
        return true
    }

    private static func matches(in text: String) async -> [PackageAppleMatch] {
        var out: [PackageAppleMatch] = []
        var options = DataDetector.Options()
        options.documentLanguageCode = Locale.current.language.languageCode
        options.documentRegion = Locale.current.region
        for await match in text.dataDetectorMatches(.shipmentTrackingNumber, options: options) {
            guard case .shipmentTrackingNumber(let details) = match.details, let range = match.range else { continue }
            out.append(PackageAppleMatch(range: NSRange(range, in: text), carrier: details.carrier, number: details.trackingNumber))
        }
        return out
    }

    #if DEBUG
    /// Tests: an answer as if Apple gave it.
    func setForTests(_ text: String, _ matches: [PackageAppleMatch]) {
        answers.withLock { $0[text] = matches }
    }
    #endif
}
#endif
