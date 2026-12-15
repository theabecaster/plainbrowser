// plain-tracker-index: derives the tracker index the Privacy Report counts with from the WebKit
// lists plain-blocklists wrote. No downloads: it reads manifest.json and the blocking lists, so the
// index always describes exactly the rules the app compiles (docs/decisions.md, "Privacy Report").
//
// Output, next to the lists:
//   trackers.txt: one line per block rule anchored at a host (`||host…`) whose trigger has no
//     other condition than third-party loads and resource types, sorted by host bytes for a binary
//     search. "host" alone: blocked outright (the url-filter is only `||host^`). Otherwise
//     "host<TAB>options<TAB>rest": options "3p" (third-party loads only) and "t=image,script"
//     (resource types), joined by ";"; rest is the url-filter after the anchored host. Lines
//     starting with "#" are the header: the format and the sha256 of every list it was read from,
//     which a unit test compares with manifest.json, so a list update without a new index fails.
//   tracker-exceptions.json: every `ignore-previous-rules` rule that could unblock a load from one
//     of those hosts: anchored at a tracker host, a parent or a child of one, or not anchored at a
//     host at all. The app treats a matching exception as "may not have been blocked" and doesn't
//     count the load.
//
// Only lists of kind "blocking" are read: the cookie lists are not trackers, and the cosmetic list
// has no network rules.
//
// Usage (from the repo root; tools/blocklists/generate.sh runs it after plain-blocklists):
//   swift run -c release --package-path tools/blocklists plain-tracker-index [--output DIR]

import CryptoKit
import Foundation

struct ToolError: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}

struct Manifest: Decodable {
    struct List: Decodable {
        let file: String
        let name: String
        let sha256: String
        let kind: String?
    }
    let lists: [List]
}

struct Rule: Decodable {
    struct Trigger: Decodable {
        let urlFilter: String
        let ifDomain: [String]?
        let unlessDomain: [String]?
        let loadType: [String]?
        let resourceType: [String]?
        let loadContext: [String]?
        let other: Set<String>

        private struct Key: CodingKey {
            var stringValue: String
            var intValue: Int? { nil }
            init(stringValue: String) { self.stringValue = stringValue }
            init?(intValue: Int) { nil }
        }

        init(from decoder: any Decoder) throws {
            let container = try decoder.container(keyedBy: Key.self)
            urlFilter = try container.decode(String.self, forKey: Key(stringValue: "url-filter"))
            ifDomain = try container.decodeIfPresent([String].self, forKey: Key(stringValue: "if-domain"))
            unlessDomain = try container.decodeIfPresent([String].self, forKey: Key(stringValue: "unless-domain"))
            loadType = try container.decodeIfPresent([String].self, forKey: Key(stringValue: "load-type"))
            resourceType = try container.decodeIfPresent([String].self, forKey: Key(stringValue: "resource-type"))
            loadContext = try container.decodeIfPresent([String].self, forKey: Key(stringValue: "load-context"))
            other = Set(container.allKeys.map(\.stringValue)).subtracting(["url-filter", "if-domain", "unless-domain", "load-type"])
        }
    }

    struct Action: Decodable { let type: String }
    let trigger: Trigger
    let action: Action
}

/// The exception as the app reads it (`TrackerIndex.Exception`).
struct Exception: Encodable, Hashable {
    let filter: String
    let host: String?
    let ifDomain: [String]?
    let unlessDomain: [String]?

}

extension Exception {
    /// A total order, so the file is byte-identical for the same lists.
    private var key: [String] { [host ?? "", filter] + (ifDomain ?? []) + ["|"] + (unlessDomain ?? []) }
    static func lexicographic(_ a: Exception, _ b: Exception) -> Bool { a.key.lexicographicallyPrecedes(b.key) }
}

// SafariConverterLib writes `||host^` as this prefix, then the host with escaped dots, then `[/:]`
// for a bare domain rule or more pattern for a path rule.
let anchorPrefix = #"^[^:]+://+([^:/]+\.)?"#

/// The host a url-filter is anchored at, whether the filter is only that host (`||host^`), and
/// how many characters the anchor and the host take.
func anchoredHost(_ filter: String) -> (host: String, bare: Bool, prefixLength: Int)? {
    guard filter.hasPrefix(anchorPrefix) else { return nil }
    var rest = filter.dropFirst(anchorPrefix.count)
    var host = ""
    while let character = rest.first {
        if character == "\\", rest.dropFirst().first == "." {
            host.append(".")
            rest = rest.dropFirst(2)
        } else if character.isLetter || character.isNumber || character == "-" || character == "_" {
            guard character.isASCII else { return nil }
            host.append(character)
            rest = rest.dropFirst()
        } else {
            break
        }
    }
    guard !host.isEmpty, !host.hasPrefix("."), !host.hasSuffix(".") else { return nil }
    return (host.lowercased(), rest == "[/:]", filter.count - rest.count)
}

func parents(of host: String) -> [String] {
    let labels = host.split(separator: ".")
    return (0..<labels.count).map { labels[$0...].joined(separator: ".") }
}

func run() throws {
    var output = "Packages/PlainKit/Sources/ContentBlocking/Resources/BlockLists"
    var arguments = CommandLine.arguments.dropFirst().makeIterator()
    while let argument = arguments.next() {
        switch argument {
        case "--output":
            guard let value = arguments.next() else { throw ToolError("--output needs a value") }
            output = value
        default: throw ToolError("unknown option \(argument)")
        }
    }
    let directory = URL(fileURLWithPath: output)
    let manifest = try JSONDecoder().decode(Manifest.self, from: Data(contentsOf: directory.appendingPathComponent("manifest.json")))
    let blocking = manifest.lists.filter { ($0.kind ?? "blocking") == "blocking" }

    /// Each tracker host's rules, as their lines in trackers.txt (without the host).
    var rulesByHost: [String: Set<String>] = [:]
    var exceptionRules: [Rule.Trigger] = []
    var header = ["# plain-tracker-index 2"]
    for list in blocking {
        let data = try Data(contentsOf: directory.appendingPathComponent(list.file))
        let hash = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        guard hash == list.sha256 else { throw ToolError("\(list.file): hash differs from manifest.json") }
        header.append("# \(list.name) \(hash)")
        for rule in try JSONDecoder().decode([Rule].self, from: data) {
            let trigger = rule.trigger
            switch rule.action.type {
            case "block":
                // Only what the app can judge for certain: anchored at a host, and conditioned on
                // nothing but third-party loads and resource types.
                guard let anchored = anchoredHost(trigger.urlFilter),
                      trigger.ifDomain == nil, trigger.unlessDomain == nil,
                      trigger.other.subtracting(["resource-type"]).isEmpty
                else { continue }
                var options: [String] = []
                switch trigger.loadType {
                case nil: break
                case ["third-party"]?: options.append("3p")
                default: continue
                }
                if let types = trigger.resourceType { options.append("t=" + types.sorted().joined(separator: ",")) }
                let rest = String(trigger.urlFilter.dropFirst(anchored.prefixLength))
                rulesByHost[anchored.host, default: []].insert(
                    options.isEmpty && anchored.bare ? "" : options.joined(separator: ";") + "\t" + rest)
            case "ignore-previous-rules":
                // An exception for the page the user opened (plain-blocklists' top-frame rule)
                // never reaches a tracker load, which is never the top-frame document.
                if trigger.resourceType == ["document"], trigger.loadContext == ["top-frame"] { continue }
                exceptionRules.append(trigger)
            default:
                continue
            }
        }
    }
    // A host blocked outright needs no other line.
    for (host, rules) in rulesByHost where rules.contains("") { rulesByHost[host] = [""] }
    let trackers = Set(rulesByHost.keys)
    var trackerParents = Set<String>()
    for tracker in trackers {
        var index = tracker.startIndex
        while let dot = tracker[index...].firstIndex(of: ".") {
            let next = tracker.index(after: dot)
            if next < tracker.endIndex {
                trackerParents.insert(String(tracker[next...]))
            }
            index = next
        }
    }

    var exceptions = Set<Exception>()
    for trigger in exceptionRules {
        let anchored = anchoredHost(trigger.urlFilter)
        if let host = anchored?.host {
            // A tracker host or a parent of it (the exception reaches its subdomains), or a child.
            let related = parents(of: host).contains(where: trackers.contains)
                || trackerParents.contains(host)
            guard related else { continue }
        }
        exceptions.insert(Exception(
            filter: trigger.urlFilter, host: anchored?.host, ifDomain: trigger.ifDomain, unlessDomain: trigger.unlessDomain))
    }

    let lines = trackers.sorted { Array($0.utf8).lexicographicallyPrecedes(Array($1.utf8)) }.flatMap { host in
        rulesByHost[host, default: []].sorted().map { $0.isEmpty ? host : host + "\t" + $0 }
    }
    let text = (header + lines).joined(separator: "\n") + "\n"
    try Data(text.utf8).write(to: directory.appendingPathComponent("trackers.txt"))

    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
    let sorted = exceptions.sorted(by: Exception.lexicographic)
    try encoder.encode(sorted).write(to: directory.appendingPathComponent("tracker-exceptions.json"))
    print("trackers: \(trackers.count) hosts, \(lines.count) rules; exceptions: \(sorted.count)")
}

do {
    try run()
} catch {
    FileHandle.standardError.write(Data("plain-tracker-index: \(error)\n".utf8))
    exit(1)
}
