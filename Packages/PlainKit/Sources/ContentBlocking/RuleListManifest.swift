import CryptoKit
import Foundation

/// The bundled content-blocking lists, as described by `Resources/manifest.json`.
///
/// `tools/blocklists` generates the lists and this manifest at build time. The app never converts
/// filter lists itself; it only compiles the generated WebKit JSON, and only when a list's content
/// hash is not in the store yet.
public struct RuleListManifest: Codable, Sendable {
    /// What a list is for, so the blocker can attach it only where its feature is on.
    public enum Kind: String, Codable, Sendable {
        /// Ads and trackers (EasyList, EasyPrivacy): off where Content Blocking is off.
        case blocking
        /// The EasyList Cookie List's hiding and blocking: off where Cookie Banner Blocking is off.
        case cookieBanners
        /// The block rules for pages only (`$document`): off where Content Blocking is off, and on
        /// a site where the user chose Open Anyway on a page it blocked
        /// (`ContentBlocker.openPageAnyway`), while the blocking lists stay on there.
        case pages

        /// The kind of a compiled list from its identifier alone, for an older version the
        /// manifest no longer names (a stand-in during an update): the pages list and the cookie
        /// lists have names of their own (`blocklist-pages`, `blocklist-cookies-01`, ...).
        /// Before 2026-12-05 the cookie list was numbered like the others and counts as blocking.
        /// Only for identifiers of the current format (`isCurrentFormat`).
        public init(inferredFrom identifier: String) {
            if identifier.hasPrefix(RuleListManifest.namePrefix + "pages-") {
                self = .pages
            } else if identifier.hasPrefix(RuleListManifest.namePrefix + "cookies-") {
                self = .cookieBanners
            } else {
                self = .blocking
            }
        }
    }

    public struct List: Codable, Sendable, Equatable {
        /// Stable name, for example `blocklist-01`. Every bundled list starts with `namePrefix`.
        public let name: String
        /// File name in the resource directory.
        public let file: String
        /// SHA-256 of the file, lowercase hex.
        public let sha256: String
        public let ruleCount: Int
        /// `blocking` when the manifest names none.
        public let kind: Kind

        public init(name: String, file: String, sha256: String, ruleCount: Int, kind: Kind = .blocking) {
            self.name = name
            self.file = file
            self.sha256 = sha256
            self.ruleCount = ruleCount
            self.kind = kind
        }

        private enum CodingKeys: String, CodingKey {
            case name, file, sha256, ruleCount, kind
        }

        public init(from decoder: any Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            name = try container.decode(String.self, forKey: .name)
            file = try container.decode(String.self, forKey: .file)
            sha256 = try container.decode(String.self, forKey: .sha256)
            ruleCount = try container.decode(Int.self, forKey: .ruleCount)
            kind = try container.decodeIfPresent(Kind.self, forKey: .kind) ?? .blocking
        }

        /// `<name>-f<format>-<hash>`: the name, the manifest format (`formatVersion`) and the first
        /// 16 hex digits of the file's SHA-256. A changed list gets a new identifier, so it
        /// compiles once; an unchanged one is looked up. A list `keptIdentifiers` names keeps the
        /// identifier it had before the last format change.
        public var identifier: String {
            RuleListManifest.keptIdentifiers[KeptKey(name: name, sha256: sha256)]
                ?? "\(name)-f\(RuleListManifest.formatVersion)-\(sha256.prefix(16))"
        }
    }

    /// Every bundled list's name starts with this. Store entries with this prefix that the
    /// manifest does not name are old versions and get removed.
    public static let namePrefix = "blocklist-"

    /// The manifest format this app reads, and the `f<format>` in every compiled identifier. 2
    /// (2026-12-05): the lists never block the page the user opened unless a rule says
    /// `$document`, and those rules are in the pages list. A list compiled from an older format
    /// never stands in during an update (`isCurrentFormat`): it could block what the fix opened,
    /// and its kind is unknown (the cookie list was `blocklist-06`).
    public static let formatVersion = 2

    /// A list by its name and full SHA-256: the same bytes under the same name.
    struct KeptKey: Hashable, Sendable {
        let name: String
        let sha256: String
    }

    /// Lists a format change left byte for byte as they were, with the identifier they were
    /// compiled under before it: an update that changes the format looks them up instead of
    /// compiling them again, since the same bytes compile to the same rules. Keyed by name and
    /// full hash, so a list whose content changes gets the current format's identifier as usual,
    /// and its entry here is dead (`BundledListTests` asks for it to go).
    ///
    /// Format 2 (2026-12-05) changed which pages the network lists may block; the cosmetic list
    /// (`FixedChoices.cosmeticBlocklist`, element hiding only, which never blocks a page) came
    /// out identical. Keeping its format-1 copy saves its compile (about 0.8 s on the Duo) on
    /// the update. A Plain Dev install that already compiled it as format 2 compiles it once more.
    static let keptIdentifiers: [KeptKey: String] = [
        KeptKey(name: "blocklist-02", sha256: "01780d703678a0d09cbbfd538e80e38da701e019733de3935528f10e8d885937"):
            "blocklist-02-01780d703678a0d0",
    ]

    /// Whether a compiled list's identifier is of the current format.
    public static func isCurrentFormat(_ identifier: String) -> Bool {
        let parts = identifier.split(separator: "-")
        return parts.count >= 3 && parts[parts.count - 2] == "f\(formatVersion)"
    }

    public let lists: [List]

    public init(lists: [List]) {
        self.lists = lists
    }

    private enum CodingKeys: String, CodingKey {
        case formatVersion, lists
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let format = try container.decodeIfPresent(Int.self, forKey: .formatVersion) ?? 1
        guard format == Self.formatVersion else {
            throw DecodingError.dataCorruptedError(
                forKey: .formatVersion, in: container, debugDescription: "manifest format \(format), not \(Self.formatVersion)")
        }
        lists = try container.decode([List].self, forKey: .lists)
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(Self.formatVersion, forKey: .formatVersion)
        try container.encode(lists, forKey: .lists)
    }

    /// The directory that holds the bundled lists, the manifest and NOTICE.txt.
    public static var bundledDirectory: URL? {
        Bundle.module.url(forResource: "BlockLists", withExtension: nil)
    }

    /// Reads and decodes `manifest.json` from `directory`. Runs off the main thread.
    @concurrent
    public static func load(from directory: URL) async throws -> RuleListManifest {
        let data = try Data(contentsOf: directory.appendingPathComponent("manifest.json"))
        return try JSONDecoder().decode(RuleListManifest.self, from: data)
    }

    /// Reads one list's JSON for compiling and checks it against the manifest's hash, so a damaged
    /// file never compiles under the identifier of a good one. Runs off the main thread.
    ///
    /// Returns an `NSString` made off the main thread, so WebKit's compile call does not have to
    /// transcode a Swift string on the main thread.
    @concurrent
    static func readJSON(of list: List, in directory: URL) async throws -> SendableString {
        let data = try Data(contentsOf: directory.appendingPathComponent(list.file), options: .mappedIfSafe)
        let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        guard digest == list.sha256 else { throw ContentBlockerError.hashMismatch(list.name) }
        guard let string = NSString(data: data, encoding: NSUTF8StringEncoding) else {
            throw ContentBlockerError.notUTF8(list.name)
        }
        return SendableString(value: string)
    }
}

/// An immutable `NSString` handed from a background read to the main actor.
struct SendableString: @unchecked Sendable {
    let value: NSString
}

public enum ContentBlockerError: Error, Equatable {
    case missingResources
    case hashMismatch(String)
    case notUTF8(String)
}
