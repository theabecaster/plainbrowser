// Checks on the generated lists themselves: plain JSON, no WebKit, so they run on macOS too.
import BrowserCore
@testable import ContentBlocking
import CryptoKit
import Foundation
import Testing

@Suite struct BundledListTests {
    let directory = RuleListManifest.bundledDirectory!

    func actions(in list: RuleListManifest.List) throws -> [String: Int] {
        let data = try Data(contentsOf: directory.appendingPathComponent(list.file))
        let rules = try #require(try JSONSerialization.jsonObject(with: data) as? [[String: Any]])
        var counts: [String: Int] = [:]
        for rule in rules {
            let type = (rule["action"] as? [String: Any])?["type"] as? String ?? "?"
            counts[type, default: 0] += 1
        }
        return counts
    }

    @Test func manifestMatchesTheFiles() async throws {
        let manifest = try await RuleListManifest.load(from: directory)
        #expect(!manifest.lists.isEmpty)
        for list in manifest.lists {
            let data = try Data(contentsOf: directory.appendingPathComponent(list.file))
            #expect(SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() == list.sha256, "\(list.name)")
            #expect(list.ruleCount <= 35_000, "\(list.name)")
        }
    }

    /// All the blocking lists' `css-display-none` rules are in the cosmetic list, and it holds
    /// nothing else but exceptions; the priority list holds network blocks only. The cookie lists
    /// (their own kind, after the blocking lists) hide too.
    @Test func cosmeticRulesAreInOneListAndThePriorityListIsNetworkOnly() async throws {
        let manifest = try await RuleListManifest.load(from: directory)
        var cosmeticLists: [String] = []
        let kinds = manifest.lists.map(\.kind)
        #expect(kinds.contains(.cookieBanners))
        #expect(kinds.filter { $0 == .pages }.count == 1, "one pages list")
        #expect(
            kinds == kinds.filter { $0 == .blocking } + kinds.filter { $0 == .pages } + kinds.filter { $0 == .cookieBanners },
            "blocking, then the pages list, then the cookie lists")
        for list in manifest.lists where list.kind == .blocking {
            let counts = try actions(in: list)
            if counts["css-display-none", default: 0] > 0 { cosmeticLists.append(list.name) }
            switch list.name {
            case FixedChoices.priorityBlocklist:
                #expect(Set(counts.keys).isSubset(of: ["block", "block-cookies", "ignore-previous-rules", "make-https"]))
            case FixedChoices.cosmeticBlocklist:
                #expect(Set(counts.keys) == ["css-display-none", "ignore-previous-rules"])
            default:
                break
            }
        }
        #expect(cosmeticLists == [FixedChoices.cosmeticBlocklist])
    }

    /// Every list keeps the page the user opened as Adblock does: a rule that doesn't say
    /// `$document` never blocks it (tools/blocklists, "The page the user opened"; the owner's
    /// Instagram ad link to a `/adv/` page, 2026-12-05), so a regenerate or a converter update
    /// can't ship without it. With block rules: exactly one top-frame rule, every block rule that
    /// could block a page without being `document`-only above it, `document`-only blocks below
    /// it, exceptions below it or above every block rule. No block rule for pages only (type
    /// `document`, top frame) outside the pages list, which holds only those, narrowed to the top
    /// frame (their iframe copies stay in the blocking lists), then exceptions.
    @Test func everyListKeepsThePageTheUserOpened() async throws {
        let manifest = try await RuleListManifest.load(from: directory)
        for list in manifest.lists {
            let data = try Data(contentsOf: directory.appendingPathComponent(list.file))
            let rules = try #require(try JSONSerialization.jsonObject(with: data) as? [[String: Any]])
            var topFrame: [Int] = []
            var firstBlock: Int?
            var firstException: Int?
            var checks: [(index: Int, kind: String)] = []
            for (index, rule) in rules.enumerated() {
                let type = (rule["action"] as? [String: Any])?["type"] as? String ?? "?"
                let trigger = rule["trigger"] as? [String: Any] ?? [:]
                let types = trigger["resource-type"] as? [String]
                let contexts = trigger["load-context"] as? [String]
                let topFrameCapable = contexts?.contains("top-frame") ?? true
                #expect(["block", "css-display-none", "ignore-previous-rules"].contains(type), "\(list.name) rule \(index): \(type)")
                if type == "ignore-previous-rules", Set(trigger.keys) == ["url-filter", "resource-type", "load-context"],
                   trigger["url-filter"] as? String == ".*", types == ["document"], contexts == ["top-frame"] {
                    topFrame.append(index)
                    continue
                }
                switch type {
                case "block":
                    firstBlock = firstBlock ?? index
                    if types == ["document"] {
                        checks.append((index, topFrameCapable ? "page block" : "below"))
                        if list.kind == .pages {
                            #expect(contexts == ["top-frame"], "\(list.name) rule \(index): a page block that reaches iframes too")
                        }
                    } else if (types?.contains("document") ?? true) && topFrameCapable {
                        checks.append((index, "above"))
                    }
                    if list.kind == .pages { #expect(firstException == nil, "\(list.name) rule \(index): a block rule after the exceptions") }
                case "ignore-previous-rules":
                    firstException = firstException ?? index
                    checks.append((index, "exception"))
                default:
                    #expect(list.kind != .pages, "\(list.name) rule \(index): hiding in the pages list")
                }
            }
            if list.kind == .pages {
                #expect(topFrame.isEmpty, "\(list.name): the top-frame rule would undo nothing")
                #expect(checks.filter { $0.kind == "above" || $0.kind == "below" }.isEmpty, "\(list.name): only page blocks")
                continue
            }
            #expect(!checks.contains { $0.kind == "page block" }, "\(list.name): a block rule for pages only outside the pages list")
            guard let firstBlock else {
                #expect(topFrame.isEmpty, "\(list.name): no block rules, so no top-frame rule")
                continue
            }
            #expect(topFrame.count == 1, "\(list.name): \(topFrame.count) top-frame rules")
            guard let position = topFrame.first else { continue }
            for check in checks {
                let right = switch check.kind {
                case "above": check.index < position
                case "below": check.index > position
                default: check.index > position || check.index < firstBlock
                }
                #expect(right, "\(list.name) rule \(check.index) (\(check.kind)) is on the wrong side of the top-frame rule")
            }
        }
    }

    /// Which lists a page gets (`ContentBlocker.attaches`): Open Anyway leaves only the pages
    /// list off, and Content Blocking off takes both blocking kinds.
    @Test func openAnywayLeavesOnlyThePagesListOff() {
        func attached(blocking: Bool, opened: Bool, cookiesOff: Bool = false) -> [RuleListManifest.Kind] {
            [.blocking, .pages, .cookieBanners].filter {
                ContentBlocker.attaches($0, blocking: blocking, pageOpened: opened, cookieBannersOff: cookiesOff)
            }
        }
        #expect(attached(blocking: true, opened: false) == [.blocking, .pages, .cookieBanners])
        #expect(attached(blocking: true, opened: true) == [.blocking, .cookieBanners])
        #expect(attached(blocking: false, opened: false) == [.cookieBanners])
        #expect(attached(blocking: false, opened: true) == [.cookieBanners])
        #expect(attached(blocking: true, opened: true, cookiesOff: true) == [.blocking])
    }

    @Test func priorityThenCosmeticCompileFirst() {
        func list(_ name: String) -> RuleListManifest.List {
            .init(name: name, file: name + ".json", sha256: String(repeating: "0", count: 64), ruleCount: 1)
        }
        let order = ContentBlocker.compileOrder(["blocklist-04", "blocklist-02", "blocklist-03", "blocklist-01"].map(list))
        #expect(order.map(\.name) == ["blocklist-01", "blocklist-02", "blocklist-04", "blocklist-03"])
    }

    /// The cosmetic list came out of format 2 byte for byte as format 1 had it, so it keeps its
    /// format-1 identifier and an update looks it up instead of compiling it. Every kept entry
    /// must name a bundled list with exactly that content: a changed list gets a new identifier,
    /// and its entry is dead and goes.
    @Test func keptIdentifiersNameUnchangedBundledLists() async throws {
        let manifest = try await RuleListManifest.load(from: directory)
        for (key, identifier) in RuleListManifest.keptIdentifiers {
            let list = try #require(manifest.lists.first { $0.name == key.name }, "\(key.name) is not bundled")
            #expect(list.sha256 == key.sha256, "\(key.name) changed: remove its kept identifier")
            #expect(list.identifier == identifier)
            #expect(identifier == "\(key.name)-\(key.sha256.prefix(16))", "a format-1 identifier")
        }
        let cosmetic = try #require(manifest.lists.first { $0.name == FixedChoices.cosmeticBlocklist })
        #expect(cosmetic.identifier == "blocklist-02-01780d703678a0d0")
        // Same name, other bytes: the current format's identifier.
        let changed = RuleListManifest.List(
            name: cosmetic.name, file: cosmetic.file, sha256: String(repeating: "a", count: 64), ruleCount: 1)
        #expect(changed.identifier == "blocklist-02-f\(RuleListManifest.formatVersion)-aaaaaaaaaaaaaaaa")
        // Every other list has the current format's.
        for list in manifest.lists where list.name != cosmetic.name {
            #expect(RuleListManifest.isCurrentFormat(list.identifier), "\(list.name)")
        }
    }
}

