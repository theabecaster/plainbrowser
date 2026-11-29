@testable import BrowserCore
import Foundation
import Testing

/// Chat keys' costs on the Mac, printed for the perf log and held, case by case, under ceilings
/// well above the measured numbers, so a regression on any one input fails here. Debug builds
/// (`swift test`) run several times slower than the app's release build; the device numbers
/// come from the perf gate once chat is wired into the shell.
@Suite(.serialized) struct ChatKeyBenchmarks {
    /// Each kind of address the rules take apart, its debug ceiling per call, and the answer it
    /// must give (the eligibility), so the loop measures the real path.
    private static let cases: [(name: String, url: String, ceiling: Duration, answer: ChatEligibility)] = [
        ("article", "https://www.nytimes.com/2026/11/29/world/story.html?utm_source=x&fbclid=abc", .microseconds(400), .siteAndPage),
        ("code", "https://github.com/apple/swift/issues/5", .microseconds(400), .siteAndPage),
        ("video", "https://www.youtube.com/watch?v=dQw4w9WgXcQ&t=42s&list=PLx0sYbCqOb8TBPRdmBHs5Iftvv9TPboYG", .microseconds(400), .siteAndPage),
        ("AMP cache", "https://www.google.com/amp/s/www.bbc.co.uk/news/story", .microseconds(800), .siteAndPage),
        ("short link", "https://youtu.be/dQw4w9WgXcQ?si=abc", .microseconds(800), .siteAndPage),
        ("alias", "https://www.reddit.com/r/swift/comments/1h2abcd/using_swift_on_linux/", .microseconds(800), .siteAndPage),
        ("share link", "https://docs.google.com/document/d/1BxiMVs0XRA5nFMdKvBdBZjgmUUqptlbs74OgvE2upms/edit", .microseconds(400), .siteOnly(.shareLink)),
        ("hash route", "https://example.com/app#/photos/summer-trip?view=grid&id=4", .microseconds(400), .siteAndPage),
        ("2 KB query", "https://example.com/a?" + (0..<200).map { "p\($0)=\($0)" }.joined(separator: "&"), .milliseconds(8), .siteAndPage),
        ("8 KB query", "https://example.com/a?" + (0..<800).map { "p\($0)=\($0)" }.joined(separator: "&"), .milliseconds(30), .siteAndPage),
        ("over the cap", "https://example.com/a?" + (0..<20_000).map { "p\($0)=\($0)" }.joined(separator: "&"), .microseconds(400), .siteOnly(.tooLong)),
        ("huge authority", "https://" + String(repeating: "a.", count: 10_000) + "com/x", .microseconds(400), .none(.invalidHost)),
    ]

    @Test func coldPublicSuffixList() {
        let clock = ContinuousClock()
        var rules = 0
        let times = (0..<5).map { _ in clock.measure { rules += PublicSuffixList(source: PublicSuffixList.source).count } }
        let median = times.sorted()[2]
        print("chat bench: cold Public Suffix List build, median of 5: \(median)")
        #expect(rules == 5 * 10_509)
        #expect(median < .milliseconds(150))
    }

    @Test(arguments: cases.indices)
    func warmKeys(index: Int) throws {
        let item = Self.cases[index]
        let url = try #require(URL(string: item.url))
        let suffixes = PublicSuffixList.shared
        _ = suffixes.count
        let clock = ContinuousClock()
        let rounds = 50
        var answers: [ChatEligibility] = []
        answers.reserveCapacity(rounds)
        let total = clock.measure {
            for _ in 0..<rounds {
                switch ChatKey.resolve(url, canonical: nil, facts: ChatPageFacts(), suffixes: suffixes) {
                case .keys(let keys): answers.append(keys.eligibility)
                case .refused(let reason): answers.append(.none(reason))
                }
            }
        }
        let each = total / rounds
        print("chat bench: warm \(item.name): \(each)")
        #expect(answers.count == rounds && answers.allSatisfy { $0 == item.answer }, "\(item.name)")
        #expect(each < item.ceiling, "\(item.name)")
    }

    @Test func quickRefusalGate() throws {
        let urls = try Self.cases.map { try #require(URL(string: $0.url)) }
        let clock = ContinuousClock()
        let rounds = 20_000
        var refused = 0
        let total = clock.measure {
            for _ in 0..<rounds {
                for url in urls where ChatKey.quickRefusal(for: url) != nil { refused += 1 }
            }
        }
        let each = total / (rounds * urls.count)
        print("chat bench: quick refusal gate per address: \(each)")
        #expect(refused == 0)
        #expect(each < .microseconds(20))
    }
}
