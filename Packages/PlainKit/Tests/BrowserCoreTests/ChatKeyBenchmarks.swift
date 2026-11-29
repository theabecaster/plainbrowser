@testable import BrowserCore
import Foundation
import Testing

/// Chat keys' costs on the Mac, printed for the perf log and held under ceilings far above the
/// measured numbers, so a regression that multiplies them fails here. Debug builds (`swift
/// test`) run several times slower than the app's release build; the device numbers come from
/// the perf gate once chat is wired into the shell.
@Suite(.serialized) struct ChatKeyBenchmarks {
    /// Addresses of every kind the rules take apart: plain, path-based, AMP, short link, share
    /// link, a hash route, a long query and an overlong address.
    private static let corpus: [URL] = [
        "https://www.nytimes.com/2026/11/29/world/story.html?utm_source=x&fbclid=abc",
        "https://github.com/apple/swift/issues/5",
        "https://www.youtube.com/watch?v=dQw4w9WgXcQ&t=42s",
        "https://www.google.com/amp/s/www.bbc.co.uk/news/story/amp",
        "https://youtu.be/dQw4w9WgXcQ?si=abc",
        "https://docs.google.com/document/d/1BxiMVs0XRA5nFMdKvBdBZjgmUUqptlbs74OgvE2upms/edit",
        "https://example.com/app#/photos/summer-trip?view=grid",
        "https://alice.github.io/blog/how-to-bake-bread-at-home-in-2026",
        "https://example.com/a?" + (0..<200).map { "p\($0)=\($0)" }.joined(separator: "&"),
        "https://example.com/a?" + (0..<2_000).map { "p\($0)=\($0)" }.joined(separator: "&"),
    ].map { URL(string: $0)! }

    @Test func coldPublicSuffixList() {
        let clock = ContinuousClock()
        let times = (0..<5).map { _ in clock.measure { _ = PublicSuffixList(source: PublicSuffixList.source).count } }
        let median = times.sorted()[2]
        print("chat bench: cold Public Suffix List build, median of 5: \(median)")
        #expect(median < .milliseconds(150))
    }

    @Test func warmKeys() {
        let suffixes = PublicSuffixList.shared
        _ = suffixes.count
        let clock = ContinuousClock()
        let rounds = 200
        let total = clock.measure {
            for _ in 0..<rounds {
                for url in Self.corpus { _ = ChatKey.resolve(url, canonical: nil, facts: ChatPageFacts(), suffixes: suffixes) }
            }
        }
        let each = total / (rounds * Self.corpus.count)
        print("chat bench: warm keys, mean per address over \(Self.corpus.count) kinds: \(each)")
        #expect(each < .milliseconds(2))
    }

    @Test func quickRefusalGate() {
        let clock = ContinuousClock()
        let rounds = 20_000
        var refused = 0
        let total = clock.measure {
            for _ in 0..<rounds {
                for url in Self.corpus where ChatKey.quickRefusal(for: url) != nil { refused += 1 }
            }
        }
        let each = total / (rounds * Self.corpus.count)
        print("chat bench: quick refusal gate per address: \(each)")
        #expect(refused == 0)
        #expect(each < .microseconds(20))
    }
}
