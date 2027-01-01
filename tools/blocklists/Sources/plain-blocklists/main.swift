// plain-blocklists: fetches the filter lists in sources.json, converts them from Adblock syntax to
// WebKit content-rule JSON with SafariConverterLib, splits the result into lists small enough to
// compile reliably on iOS, and writes the JSON, a manifest with content hashes and a NOTICE file.
//
// Lists come out in these groups, in this order (the app compiles them in manifest order; see
// FixedChoices.priorityBlocklist and cosmeticBlocklist):
//   1. blocklist-01, the priority list: filled to the rule limit with the highest-value network
//      rules, in this order: third-party domain blocks from EasyList and EasyPrivacy
//      (`||host^$third-party`), EasyPrivacy's other domain blocks, then EasyPrivacy's other
//      network rules. Trackers and ad servers are where blocking matters most, so on first launch
//      they are blocked after the first compile, not the last.
//   2. blocklist-02: every cosmetic rule (element hiding, `css-display-none`), in one list. Each
//      frame then gets one hide stylesheet, and cosmetic churn recompiles one list. The tool fails
//      if they no longer fit in one list.
//   3. Every other network rule, including what did not fit in the priority list.
//   3b. blocklist-pages: the block rules for pages only (`$document`), moved out of groups 1 and 3
//      and narrowed to the top frame (a copy for iframes stays where the rule was), marked
//      `"kind": "pages"`: the app leaves it off a site where the user chose Open Anyway (see
//      "The page the user opened").
//   4. The cookie lists (blocklist-cookies-01, ...): every rule of a source whose `group` is `cookieBanners` (the EasyList
//      Cookie List), cosmetic and network alike, marked `"kind": "cookieBanners"` in the manifest.
//      They are compiled on their own so the app can leave them out where the user turned Cookie
//      Banner Blocking off, while ad and tracker blocking stays.
//
// Usage (from the repo root; tools/blocklists/generate.sh does this):
//   swift run -c release --package-path tools/blocklists plain-blocklists [options]
//
// Options:
//   --max-rules N   Most WebKit rules per output list (default 35000, see docs/decisions.md).
//   --output DIR    Where the JSON, manifest.json and NOTICE.txt go
//                   (default Packages/PlainKit/Sources/ContentBlocking/Resources/BlockLists).
//   --cache DIR     Where downloads are kept (default build/blocklists, gitignored).
//   --offline       Use the cached downloads instead of fetching.
//   --reprocess     Fetch and convert nothing: run the top-frame step (see "The page the user
//                   opened") on the lists already in --output and update manifest.json. For a
//                   change to that step when the cached downloads are gone; regenerating
//                   instead would change every list.
//
// Output is deterministic: the same downloads give byte-identical files, so an unchanged list keeps
// its hash and the app keeps its compiled copy.

import ContentBlockerConverter
import CryptoKit
import Foundation

// MARK: - Options

struct Options {
    var maxRules = 35_000
    var output = "Packages/PlainKit/Sources/ContentBlocking/Resources/BlockLists"
    var cache = "build/blocklists"
    var sources = "tools/blocklists/sources.json"
    var offline = false
    var reprocess = false

    init(arguments: [String]) throws {
        var iterator = arguments.dropFirst().makeIterator()
        while let argument = iterator.next() {
            func value() throws -> String {
                guard let next = iterator.next() else { throw ToolError("\(argument) needs a value") }
                return next
            }
            switch argument {
            case "--max-rules":
                guard let number = Int(try value()), number > 0 else { throw ToolError("bad --max-rules") }
                maxRules = number
            case "--output": output = try value()
            case "--cache": cache = try value()
            case "--sources": sources = try value()
            case "--offline": offline = true
            case "--reprocess": reprocess = true
            default: throw ToolError("unknown option \(argument)")
            }
        }
    }
}

struct ToolError: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}

// MARK: - Sources

struct Source: Codable {
    let name: String
    let url: String
    let homepage: String
    let license: String
    let licenseURL: String
    let attribution: String
    /// `cookieBanners` puts the source's rules in the cookie lists (group 4 at the top of the
    /// file); absent means the blocking lists.
    var group: String?
}

/// The `group` (sources.json) and `kind` (manifest.json) of the cookie lists.
let cookieBannersGroup = "cookieBanners"

struct FetchedSource {
    let source: Source
    let version: String
    let lines: [String]
}

func fileName(for source: Source) -> String {
    URL(string: source.url)!.lastPathComponent
}

func fetch(_ source: Source, cache: URL, offline: Bool) async throws -> String {
    let cached = cache.appendingPathComponent(fileName(for: source))
    if !offline {
        var request = URLRequest(url: URL(string: source.url)!)
        request.setValue("plain-blocklists", forHTTPHeaderField: "User-Agent")
        let (data, response) = try await URLSession.shared.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else {
            throw ToolError("\(source.url): HTTP \((response as? HTTPURLResponse)?.statusCode ?? 0)")
        }
        try data.write(to: cached)
    }
    guard let text = try? String(contentsOf: cached, encoding: .utf8) else {
        throw ToolError("\(cached.path) missing or not UTF-8 (run without --offline)")
    }
    return text
}

/// The list's own header value for `key` ("! Version: ..."), if it has one.
func header(_ key: String, in text: String) -> String? {
    for line in text.split(separator: "\n", maxSplits: 40).prefix(40) where line.hasPrefix("! \(key):") {
        return line.dropFirst(key.count + 3).trimmingCharacters(in: .whitespacesAndNewlines)
    }
    return nil
}

/// Filter lines with comments, headers and preprocessor blocks removed.
///
/// `!#if` blocks target other blockers (for example `!#if ext_abp`), so they are skipped whole, and
/// `!#include` is ignored: only the rules in the published file are used.
func ruleLines(of text: String) -> [String] {
    var lines: [String] = []
    var skipDepth = 0
    for raw in text.split(omittingEmptySubsequences: true, whereSeparator: \.isNewline) {
        let line = raw.trimmingCharacters(in: .whitespaces)
        if line.hasPrefix("!#if") { skipDepth += 1; continue }
        if line.hasPrefix("!#endif") { skipDepth = max(0, skipDepth - 1); continue }
        if skipDepth > 0 || line.isEmpty || line.hasPrefix("!") || line.hasPrefix("[") { continue }
        lines.append(line)
    }
    return lines
}

/// Element-hiding and other cosmetic rules (`##`, `#?#`, `#$#`, `#%#`), which convert to
/// `css-display-none` (or are dropped as advanced rules).
func isCosmetic(_ line: String) -> Bool {
    line.contains("##") || line.contains("#?#") || line.contains("#$#") || line.contains("#%#")
}

/// A plain domain block: `||host^`, optionally `$third-party`. EasyList's ad-server and
/// third-party sections are made of these.
func isDomainBlock(_ line: String) -> Bool {
    guard line.hasPrefix("||") else { return false }
    let parts = line.dropFirst(2).split(separator: "$", maxSplits: 1, omittingEmptySubsequences: false)
    guard let pattern = parts.first, pattern.hasSuffix("^") else { return false }
    let host = pattern.dropLast()
    guard !host.isEmpty, host.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "." || $0 == "-" }) else { return false }
    guard parts.count == 2 else { return true }
    return parts[1].split(separator: ",").allSatisfy { $0 == "third-party" || $0 == "3p" }
}

/// How valuable a network line is for the priority list; lower is better, nil means "not
/// priority". See the top of the file.
func priorityRank(_ line: String, source: String) -> Int? {
    let thirdPartyDomain = isDomainBlock(line) && line.contains("$")
    switch source {
    case "EasyList": return thirdPartyDomain ? 0 : nil
    case "EasyPrivacy": return thirdPartyDomain ? 0 : isDomainBlock(line) ? 1 : 2
    default: return nil
    }
}

/// The longest start of `lines` that converts, with every exception line, to at most `maxRules`
/// rules. Binary search over the converter, which is monotonic in the lines it gets.
func fill(_ lines: [String], exceptions: [String], maxRules: Int) throws -> (chunk: Chunk, used: Int) {
    func fits(_ count: Int) throws -> Chunk? {
        let chunk = try convert(Array(lines.prefix(count)) + exceptions)
        return chunk.discarded == 0 && chunk.ruleCount <= maxRules ? chunk : nil
    }
    if let all = try fits(lines.count) { return (all, lines.count) }
    var low = 0, high = lines.count // fits(low) holds (or low is 0); fits(high) does not.
    var best: Chunk?
    while high - low > 1 {
        let middle = (low + high) / 2
        if let chunk = try fits(middle) {
            low = middle
            best = chunk
        } else {
            high = middle
        }
    }
    guard let best, low > 0 else { throw ToolError("--max-rules \(maxRules) is too small for the exception lines") }
    return (best, low)
}

/// Rules that remove or weaken other rules. Every output list gets all of them, because WebKit's
/// `ignore-previous-rules` only reaches rules in the same compiled list.
func isException(_ line: String) -> Bool {
    if line.hasPrefix("@@") || line.contains("#@") { return true }
    if let dollar = line.lastIndex(of: "$"), line[dollar...].contains("badfilter") { return true }
    return false
}

// MARK: - Conversion

struct Chunk {
    let json: String
    let ruleCount: Int
    /// Rules the converter dropped because the part went over WebKit's 150k limit.
    let discarded: Int
}

func convert(_ lines: [String]) throws -> Chunk {
    let result = ContentBlockerConverter().convertArray(
        rules: lines,
        // Safari 26 is the newest engine the converter knows; Plain needs iOS 27.2, which has it.
        safariVersion: .safari26,
        advancedBlocking: false
    )
    let protected = try protectTopFrameDocuments(result.safariRulesJSON)
    return Chunk(json: protected.json, ruleCount: protected.ruleCount, discarded: result.discardedSafariRules)
}

// MARK: - The page the user opened

// Adblock filters never block the page the user opened (the top-frame document) unless they say
// `$document`. WebKit has no such default: a block rule without `resource-type` matches every
// load, the page included, so EasyList's `.com/adv/` blocked a shop's ad landing page outright
// (docs/decisions.md, "Content blocking lists", 2026-12-05). Every list with block rules gets one
// rule that undoes them for top-frame documents, placed so that it reaches only the rules that
// never meant to block a page:
//
//   1. what the converter put before the block rules (hiding and its `$generichide`-style
//      exceptions), in place, minus leading exceptions: with nothing above them they did nothing
//   2. block rules that are untyped or typed with more than `document` (default and negated-type
//      filters)
//   3. the top-frame rule (`topFrameRule`)
//   4. block rules whose type is only `document` (explicit `$document` and `$subdocument`)
//   5. the exceptions, then the converter's `$important` block rules and their exceptions, in
//      their order. An important rule that could match a top-frame document is split into the
//      same rule for every other load.
//
// Hiding rules above the top-frame rule keep working: WebKit doesn't undo a page's hiding with an
// ignore-previous-rules for its document (measured, TopFrameTests).
//
// Then the block rules for pages only (`document`, top frame: `ListRule.isPageBlock`) move out of
// the blocking lists into the pages list (`splitPageBlocks`), which the app leaves off a site where
// the user chose Open Anyway, while the blocking lists stay on. `checkList` checks every list
// written; the tool fails on any list that breaks this, and BundledListTests checks the bundled
// lists the same way.

/// The rule that keeps the page the user opened from being blocked by the rules before it.
let topFrameRule = #"{"trigger":{"url-filter":".*","resource-type":["document"],"load-context":["top-frame"]},"action":{"type":"ignore-previous-rules"}}"#

/// Every load type a rule without `resource-type` covers, but `document`.
let nonDocumentTypes = ["image", "style-sheet", "script", "font", "media", "svg-document", "ping", "fetch", "websocket", "other"]

let ignorePreviousRules = "ignore-previous-rules"

/// One rule of a converted list: its JSON as written, and what the checks need from it.
struct ListRule {
    let raw: String
    let action: [String: Any]
    let trigger: [String: Any]

    var type: String { action["type"] as? String ?? "" }
    var resourceTypes: [String]? { trigger["resource-type"] as? [String] }
    var loadContexts: [String]? { trigger["load-context"] as? [String] }

    /// A block rule that can block the page the user opened.
    var blocksTopFrameDocument: Bool {
        type == "block" && (resourceTypes?.contains("document") ?? true) && (loadContexts?.contains("top-frame") ?? true)
    }
    var isDocumentOnly: Bool { resourceTypes == ["document"] }
    /// A block rule for pages only: it can block the page the user opened and nothing but pages.
    var isPageBlock: Bool { type == "block" && isDocumentOnly && (loadContexts?.contains("top-frame") ?? true) }
    var isTopFrameRule: Bool {
        type == ignorePreviousRules && Set(trigger.keys) == ["url-filter", "resource-type", "load-context"]
            && trigger["url-filter"] as? String == ".*" && resourceTypes == ["document"] && loadContexts == ["top-frame"]
    }

    init(raw: String, object: Any) throws {
        guard let rule = object as? [String: Any], let action = rule["action"] as? [String: Any],
              let trigger = rule["trigger"] as? [String: Any]
        else { throw ToolError("a rule is not {trigger, action}: \(raw.prefix(200))") }
        self.raw = raw
        self.action = action
        self.trigger = trigger
    }

    init(action: [String: Any], trigger: [String: Any]) throws {
        let data = try JSONSerialization.data(
            withJSONObject: ["trigger": trigger, "action": action], options: [.sortedKeys, .withoutEscapingSlashes])
        try self.init(raw: String(decoding: data, as: UTF8.self), object: ["trigger": trigger, "action": action])
    }

    func with(_ changes: [String: [String]]) throws -> ListRule {
        try ListRule(action: action, trigger: trigger.merging(changes) { $1 })
    }
}

/// The top-level elements of a JSON array, each as written.
func elements(ofArray json: String) throws -> [String] {
    let bytes = Array(json.utf8)
    var elements: [String] = []
    var depth = 0, start = 0, inString = false, escaped = false
    for (index, byte) in bytes.enumerated() {
        if inString {
            if escaped { escaped = false } else if byte == UInt8(ascii: "\\") { escaped = true } else if byte == UInt8(ascii: "\"") { inString = false }
            continue
        }
        switch byte {
        case UInt8(ascii: "\""): inString = true
        case UInt8(ascii: "["), UInt8(ascii: "{"):
            depth += 1
            if depth == 2 { start = index }
        case UInt8(ascii: "]"), UInt8(ascii: "}"):
            if depth == 2 { elements.append(String(decoding: bytes[start...index], as: UTF8.self)) }
            depth -= 1
        default: break
        }
    }
    return elements
}

func parseRules(_ json: String) throws -> [ListRule] {
    guard let objects = try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [Any] else {
        throw ToolError("a converted list is not a JSON array")
    }
    let raws = try elements(ofArray: json)
    guard raws.count == objects.count else { throw ToolError("could not split a converted list into rules") }
    return try zip(raws, objects).map { try ListRule(raw: $0, object: $1) }
}

/// Puts `topFrameRule` into a converted list with block rules, ordered as described above. A
/// list without block rules comes back as it was. Running it again on its own output changes
/// nothing.
func protectTopFrameDocuments(_ json: String) throws -> (json: String, ruleCount: Int) {
    let rules = try parseRules(json).filter { !$0.isTopFrameRule }
    guard let firstBlock = rules.firstIndex(where: { $0.type == "block" }) else {
        return (joined(rules), rules.count)
    }
    let blocksEnd = rules[firstBlock...].firstIndex { $0.type != "block" } ?? rules.endIndex
    let blocks = rules[firstBlock..<blocksEnd]
    let head = rules[..<firstBlock].drop { $0.type == ignorePreviousRules }

    var rest: [ListRule] = []
    for rule in rules[blocksEnd...] {
        guard rule.blocksTopFrameDocument, !rule.isDocumentOnly else {
            rest.append(rule)
            continue
        }
        // An `$important` rule after the exceptions: the same rule for every other load.
        let others = (rule.resourceTypes ?? nonDocumentTypes).filter { $0 != "document" }
        if !others.isEmpty { rest.append(try rule.with(["resource-type": others])) }
        if rule.loadContexts?.contains("child-frame") ?? true {
            rest.append(try rule.with(["resource-type": ["document"], "load-context": ["child-frame"]]))
        }
    }

    let topFrame = try ListRule(raw: topFrameRule, object: JSONSerialization.jsonObject(with: Data(topFrameRule.utf8)))
    let ordered = Array(head) + blocks.filter { !$0.isDocumentOnly } + [topFrame] + blocks.filter(\.isDocumentOnly) + rest
    try checkTopFrameRule(ordered)
    return (joined(ordered), ordered.count)
}

func joined(_ rules: [ListRule]) -> String {
    "[" + rules.map(\.raw).joined(separator: ",") + "]"
}

/// Moves every block rule for pages only out of `lists` (the blocking lists, after
/// `protectTopFrameDocuments`) into the pages list, narrowed to the top frame; a rule that blocked
/// iframes too leaves a copy for iframes only (`load-context child-frame`) in its place, so Open
/// Anyway (which leaves the pages list off) never lets those iframes in. The pages list: those
/// rules in list order (after the ones
/// already in `pages`, the pages list written before, if any), then every exception, as each list
/// has them, since WebKit's ignore-previous-rules only reaches its own list. Running it again on
/// its own output gives the same lists.
func splitPageBlocks(_ lists: [String], pages: String?) throws -> (lists: [String], pages: String) {
    var pageBlocks: [ListRule] = []
    var seen = Set<String>()
    var exceptions: [ListRule]?
    var kept: [String] = []
    for json in (pages.map { [$0] } ?? []) + lists {
        let rules = try parseRules(json)
        for rule in rules where rule.isPageBlock {
            // The pages list's copy reaches the page the user opened only.
            let page = rule.loadContexts == ["top-frame"] ? rule : try rule.with(["load-context": ["top-frame"]])
            if seen.insert(page.raw).inserted { pageBlocks.append(page) }
        }
        if json == pages { continue }
        if exceptions == nil, let position = rules.firstIndex(where: \.isTopFrameRule) {
            exceptions = rules[(position + 1)...].filter { $0.type == ignorePreviousRules }
        }
        guard rules.contains(where: \.isPageBlock) else {
            kept.append(json)
            continue
        }
        // What the rule blocks in iframes stays in the blocking list, which Open Anyway leaves on.
        kept.append(joined(try rules.compactMap { rule in
            guard rule.isPageBlock else { return rule }
            return rule.loadContexts?.contains("child-frame") ?? true ? try rule.with(["load-context": ["child-frame"]]) : nil
        }))
    }
    guard let exceptions else { throw ToolError("no blocking list with the top-frame rule to take exceptions from") }
    return (kept, joined(pageBlocks + exceptions))
}

/// Fails unless a converted list keeps the page the user opened as Adblock does: with block rules,
/// exactly one `topFrameRule`; above it every block rule that could block a page without being
/// `document`-only; below it every `document`-only block rule; every exception either below it or
/// above every block rule (where it reaches only hiding).
func checkTopFrameRule(_ rules: [ListRule]) throws {
    let known: Set<String> = ["block", "css-display-none", ignorePreviousRules]
    if let unknown = rules.first(where: { !known.contains($0.type) }) {
        throw ToolError("no place decided for \(unknown.type) rules relative to the top-frame rule (main.swift)")
    }
    let topFrame = rules.indices.filter { rules[$0].isTopFrameRule }
    guard let firstBlock = rules.firstIndex(where: { $0.type == "block" }) else {
        guard topFrame.isEmpty else { throw ToolError("a list without block rules has the top-frame rule") }
        return
    }
    guard topFrame.count == 1, let position = topFrame.first else {
        throw ToolError("a list with block rules has \(topFrame.count) top-frame rules, not 1")
    }
    for (index, rule) in rules.enumerated() where index != position {
        let wrong = switch rule.type {
        case "block": rule.isDocumentOnly ? index < position : rule.blocksTopFrameDocument && index > position
        case ignorePreviousRules: index > firstBlock && index < position
        default: false
        }
        if wrong { throw ToolError("rule \(index) is on the wrong side of the top-frame rule (\(position)): \(rule.raw.prefix(200))") }
    }
}

/// Fails unless a list as written is right for its kind: the pages list holds block rules for pages
/// only, then exceptions, and no top-frame rule or hiding; every other list passes
/// `checkTopFrameRule` and holds no block rule for pages only.
func checkList(_ json: String, name: String, isPages: Bool) throws {
    let rules = try parseRules(json)
    do {
        if isPages {
            let firstException = rules.firstIndex { $0.type == ignorePreviousRules } ?? rules.endIndex
            for (index, rule) in rules.enumerated() {
                let right = index < firstException
                    ? rule.isPageBlock && rule.loadContexts == ["top-frame"]
                    : rule.type == ignorePreviousRules && !rule.isTopFrameRule
                if !right { throw ToolError("rule \(index) does not belong in the pages list here: \(rule.raw.prefix(200))") }
            }
        } else {
            try checkTopFrameRule(rules)
            if let rule = rules.first(where: \.isPageBlock) {
                throw ToolError("a block rule for pages only outside the pages list: \(rule.raw.prefix(200))")
            }
        }
    } catch {
        throw ToolError("\(name): \(error)")
    }
}

/// Splits `blocking` into the fewest parts whose converted lists each hold at most `maxRules`
/// rules. Each part is converted together with every exception line.
///
/// Lines are dealt round-robin rather than cut into runs: the lists group rules by kind (network,
/// element hiding), which convert to very different rule counts, so dealing keeps parts even.
func split(blocking: [String], exceptions: [String], maxRules: Int) throws -> [Chunk] {
    var parts = 1
    while true {
        var groups = Array(repeating: [String](), count: parts)
        for (index, line) in blocking.enumerated() { groups[index % parts].append(line) }
        let chunks = try groups.map { try convert($0 + exceptions) }
        // A part that lost rules to the converter's own limit counts as over the limit too.
        let largest = chunks.map { $0.ruleCount + $0.discarded }.max() ?? 0
        if largest <= maxRules && chunks.allSatisfy({ $0.discarded == 0 }) { return chunks }
        // Grow by the overshoot, at least one part, so this converges in a couple of passes.
        parts = max(parts + 1, Int((Double(parts) * Double(largest) / Double(maxRules)).rounded(.up)))
        if parts > blocking.count { throw ToolError("--max-rules \(maxRules) is too small") }
    }
}

// MARK: - Output

struct Manifest: Codable {
    struct SourceEntry: Codable {
        let name: String
        let url: String
        let version: String
        let license: String
        let ruleLines: Int
    }

    struct ListEntry: Codable {
        let name: String
        let file: String
        let sha256: String
        let ruleCount: Int
        let bytes: Int
        /// `cookieBanners` for a cookie list; absent for a blocking list.
        var kind: String?
    }

    let formatVersion: Int
    let converter: String
    let maxRulesPerList: Int
    let sources: [SourceEntry]
    let lists: [ListEntry]
}

func notice(sources: [FetchedSource], converter: String) -> String {
    var text = """
        Plain content-blocking lists: sources and licenses
        ==================================================

        The blocklist-*.json files in this folder are generated by tools/blocklists from the filter
        lists below, converted to WebKit content-rule JSON with \(converter) (https://github.com/AdguardTeam/SafariConverterLib, GPL-3.0),
        which runs at build time only and is not part of the app. The lists marked
        "kind": "cookieBanners" in manifest.json hold the EasyList Cookie List; the others hold
        EasyList and EasyPrivacy. Every list also carries the exception rules of all three.

        The generated files are distributed under GPL-3.0-or-later, the GPL option of the EasyList
        dual license, which is compatible with Plain's AGPL-3.0-only license. The text of the GPL,
        version 3, is in GPL-3.0.txt in this folder. The attributions below are kept as the source
        licenses require.


        """
    for fetched in sources {
        let source = fetched.source
        text += """
            \(source.name) (version \(fetched.version))
              Source:      \(source.url)
              Homepage:    \(source.homepage)
              License:     \(source.license) (\(source.licenseURL))
              Attribution: \(source.attribution)


            """
    }
    return text
}

func sha256Hex(_ data: Data) -> String {
    SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
}

// MARK: - Main

func run() async throws {
    let options = try Options(arguments: CommandLine.arguments)
    // Without a fixed hash seed the converter orders some rules differently on every run, which
    // would change every list's hash and force a recompile on every device for nothing.
    guard ProcessInfo.processInfo.environment["SWIFT_DETERMINISTIC_HASHING"] == "1" else {
        throw ToolError("set SWIFT_DETERMINISTIC_HASHING=1 (tools/blocklists/generate.sh does)")
    }
    if options.reprocess { return try reprocess(options) }
    let fileManager = FileManager.default
    let cache = URL(fileURLWithPath: options.cache, isDirectory: true)
    let output = URL(fileURLWithPath: options.output, isDirectory: true)
    try fileManager.createDirectory(at: cache, withIntermediateDirectories: true)
    try fileManager.createDirectory(at: output, withIntermediateDirectories: true)

    let sources = try JSONDecoder().decode(
        [Source].self, from: Data(contentsOf: URL(fileURLWithPath: options.sources)))

    var fetched: [FetchedSource] = []
    for source in sources {
        let text = try await fetch(source, cache: cache, offline: options.offline)
        // A captive portal or an error page is not a filter list.
        guard let title = header("Title", in: text),
            title.caseInsensitiveCompare(source.name) == .orderedSame
        else {
            throw ToolError("\(source.url) does not look like \(source.name)")
        }
        let version = header("Version", in: text) ?? header("Last modified", in: text) ?? "unknown"
        let lines = ruleLines(of: text)
        guard lines.count > 1_000 else { throw ToolError("\(source.name) has only \(lines.count) rules") }
        fetched.append(FetchedSource(source: source, version: version, lines: lines))
        print("\(source.name) \(version): \(lines.count) rule lines")
    }

    // Lists overlap a little; keep the first copy of each line.
    var seen = Set<String>()
    var ranked: [(rank: Int, line: String)] = []
    var cosmetic: [String] = []
    var network: [String] = []
    var cookies: [String] = []
    var exceptions: [String] = []
    for fetchedSource in fetched {
        let isCookieSource = fetchedSource.source.group == cookieBannersGroup
        for line in fetchedSource.lines where seen.insert(line).inserted {
            if isException(line) {
                exceptions.append(line)
            } else if isCookieSource {
                cookies.append(line)
            } else if isCosmetic(line) {
                cosmetic.append(line)
            } else if let rank = priorityRank(line, source: fetchedSource.source.name) {
                ranked.append((rank, line))
            } else {
                network.append(line)
            }
        }
    }
    // Stable: within a rank, lines keep their list order.
    let priority = ranked.enumerated().sorted { ($0.element.rank, $0.offset) < ($1.element.rank, $1.offset) }
        .map(\.element.line)

    let (priorityChunk, used) = try fill(priority, exceptions: exceptions, maxRules: options.maxRules)
    network = Array(priority.dropFirst(used)) + network
    print("""
        priority list: \(used) of \(priority.count) priority lines; \(cosmetic.count) cosmetic lines; \
        \(network.count) other network lines; \(cookies.count) cookie lines; \(exceptions.count) exception \
        lines in every list
        """)
    let cosmeticChunks = try split(blocking: cosmetic, exceptions: exceptions, maxRules: options.maxRules)
    guard cosmeticChunks.count == 1 else {
        throw ToolError("cosmetic rules need \(cosmeticChunks.count) lists; they must fit in one (raise --max-rules or trim)")
    }
    let networkChunks = try split(blocking: network, exceptions: exceptions, maxRules: options.maxRules)
    let cookieChunks = cookies.isEmpty ? [] : try split(blocking: cookies, exceptions: exceptions, maxRules: options.maxRules)
    let pageSplit = try splitPageBlocks([priorityChunk.json] + networkChunks.map(\.json), pages: nil)
    let outputs: [Output] = [Output(json: pageSplit.lists[0], kind: nil), Output(json: cosmeticChunks[0].json, kind: nil)]
        + pageSplit.lists.dropFirst().map { Output(json: $0, kind: nil) }
        + [Output(json: pageSplit.pages, kind: pagesKind)]
        + cookieChunks.map { Output(json: $0.json, kind: cookieBannersGroup) }

    // Replace the previous output whole, so a list that is no longer produced does not linger.
    for file in try fileManager.contentsOfDirectory(atPath: output.path)
    where file.hasPrefix("blocklist-") && file.hasSuffix(".json") {
        try fileManager.removeItem(at: output.appendingPathComponent(file))
    }

    let lists = try write(outputs, to: output)
    for list in lists {
        print("\(list.name)\(list.kind.map { " (\($0))" } ?? ""): \(list.ruleCount) rules, \(list.bytes / 1024) KiB")
    }

    let converter = "SafariConverterLib \(ContentBlockerConverterVersion.library)"
    let manifest = Manifest(
        formatVersion: manifestFormat,
        converter: converter,
        maxRulesPerList: options.maxRules,
        sources: fetched.map {
            .init(
                name: $0.source.name, url: $0.source.url, version: $0.version,
                license: $0.source.license, ruleLines: $0.lines.count)
        },
        lists: lists
    )
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
    try encoder.encode(manifest).write(to: output.appendingPathComponent("manifest.json"))
    try Data(notice(sources: fetched, converter: converter).utf8)
        .write(to: output.appendingPathComponent("NOTICE.txt"))
    print("Wrote \(lists.count) lists, \(lists.map(\.ruleCount).reduce(0, +)) rules, to \(output.path)")
}

/// manifest.json's format. 2 (2026-12-05): lists never block the page the user opened unless a
/// rule says `$document`, which moved into the pages list. The app compiles lists under
/// identifiers with this number and never lets a list of an older format stand in.
let manifestFormat = 2

/// The kind (manifest.json) of the list of block rules for pages only.
let pagesKind = "pages"
/// The pages list's name: not numbered, so the app knows an old copy's kind by name.
let pagesListName = "blocklist-pages"

struct Output {
    let json: String
    let kind: String?
}

/// Checks and writes `outputs` in order: the pages list as `pagesListName`, the cookie lists as
/// `blocklist-cookies-01`, ..., the others `blocklist-01`, `-02`, .... The app tells an old
/// compiled list's kind by these names (`RuleListManifest.Kind(inferredFrom:)`). Returns their
/// manifest entries.
func write(_ outputs: [Output], to output: URL) throws -> [Manifest.ListEntry] {
    var lists: [Manifest.ListEntry] = []
    var number = 0, cookieNumber = 0
    for item in outputs {
        let name: String
        if item.kind == pagesKind {
            name = pagesListName
        } else if item.kind == cookieBannersGroup {
            cookieNumber += 1
            name = String(format: "blocklist-cookies-%02d", cookieNumber)
        } else {
            number += 1
            name = String(format: "blocklist-%02d", number)
        }
        try checkList(item.json, name: name, isPages: item.kind == pagesKind)
        let data = Data(item.json.utf8)
        try data.write(to: output.appendingPathComponent("\(name).json"))
        lists.append(.init(
            name: name, file: "\(name).json", sha256: sha256Hex(data), ruleCount: try elements(ofArray: item.json).count,
            bytes: data.count, kind: item.kind))
    }
    return lists
}

/// `--reprocess`: the top-frame step on the lists in the output folder, in place.
func reprocess(_ options: Options) throws {
    let output = URL(fileURLWithPath: options.output, isDirectory: true)
    let manifestURL = output.appendingPathComponent("manifest.json")
    let manifest = try JSONDecoder().decode(Manifest.self, from: Data(contentsOf: manifestURL))
    func read(_ list: Manifest.ListEntry) throws -> String {
        String(decoding: try Data(contentsOf: output.appendingPathComponent(list.file)), as: UTF8.self)
    }
    let pages = try manifest.lists.first { $0.kind == pagesKind }.map(read)
    let blocking = try manifest.lists.filter { $0.kind == nil }.map { try protectTopFrameDocuments(read($0)).json }
    let cookies = try manifest.lists.filter { $0.kind == cookieBannersGroup }.map { try protectTopFrameDocuments(read($0)).json }
    let split = try splitPageBlocks(blocking, pages: pages)
    let outputs = split.lists.map { Output(json: $0, kind: nil) } + [Output(json: split.pages, kind: pagesKind)]
        + cookies.map { Output(json: $0, kind: cookieBannersGroup) }
    for file in try FileManager.default.contentsOfDirectory(atPath: output.path)
    where file.hasPrefix("blocklist-") && file.hasSuffix(".json") {
        try FileManager.default.removeItem(at: output.appendingPathComponent(file))
    }
    let lists = try write(outputs, to: output)
    let before = Dictionary(manifest.lists.map { ($0.name, $0) }) { first, _ in first }
    for list in lists {
        guard list.ruleCount <= manifest.maxRulesPerList else {
            throw ToolError("\(list.name): \(list.ruleCount) rules, over \(manifest.maxRulesPerList)")
        }
        let old = before[list.name]
        print("\(list.name): \(old.map { "\($0.ruleCount)" } ?? "new") -> \(list.ruleCount) rules\(old?.sha256 == list.sha256 ? " (unchanged)" : "")")
    }
    let updated = Manifest(
        formatVersion: manifestFormat, converter: manifest.converter,
        maxRulesPerList: manifest.maxRulesPerList, sources: manifest.sources, lists: lists)
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
    try encoder.encode(updated).write(to: manifestURL)
}

do {
    try await run()
} catch {
    FileHandle.standardError.write(Data("plain-blocklists: \(error)\n".utf8))
    exit(1)
}
