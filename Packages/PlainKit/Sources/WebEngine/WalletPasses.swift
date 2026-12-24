#if canImport(UIKit)
import BrowserCore
import Foundation
import ObjectiveC
import PerfSignposts
import UIKit

/// Which responses and downloads are Wallet passes (docs/decisions.md, "Wallet passes from
/// pages"). A page's "Add to Apple Wallet" button serves a pass (`.pkpass`) or a bundle of them
/// (`.pkpasses`, a zip of passes). Safari offers them to Wallet; saving them as files did nothing
/// for the person (owner, TestFlight, 2026-12-07).
nonisolated enum WalletPassRules {
    static let passType = "application/vnd.apple.pkpass"
    static let bundleType = "application/vnd.apple.pkpasses"
    static let extensions: Set<String> = ["pkpass", "pkpasses"]

    /// Types servers send for any file: a pass behind one is recognized by its name.
    static let genericTypes: Set<String> = [
        "", "application/octet-stream", "binary/octet-stream", "application/zip", "application/x-zip",
        "application/x-zip-compressed", "application/download", "application/force-download",
        "application/x-download", "application/unknown",
    ]

    /// A pass by its type, or by its name (`Content-Disposition`'s, then the address's) when the
    /// type says only "a file". A page of another type (an HTML error page at a `.pkpass`
    /// address) is never a pass.
    /// - Parameter filename: the name the response or download gives the file (its
    ///   `Content-Disposition`, or a link's `download` attribute).
    static func isPass(mimeType: String?, filename: String?, url: URL?) -> Bool {
        let type = essence(of: mimeType)
        if type == passType || type == bundleType { return true }
        guard genericTypes.contains(type) else { return false }
        if let filename, !filename.isEmpty {
            return extensions.contains((filename as NSString).pathExtension.lowercased())
        }
        guard let url, ["http", "https", "blob", "data"].contains(url.scheme?.lowercased() ?? "") else { return false }
        return extensions.contains(url.pathExtension.lowercased())
    }

    /// `name` with a pass's extension when it has none (`.pkpasses` for a bundle's type).
    static func passFilename(_ name: String, mimeType: String?) -> String {
        guard !extensions.contains((name as NSString).pathExtension.lowercased()) else { return name }
        return name + (essence(of: mimeType) == bundleType ? ".pkpasses" : ".pkpass")
    }

    /// `type/subtype` in lower case, without parameters.
    static func essence(of mimeType: String?) -> String {
        guard let mimeType else { return "" }
        let bare = mimeType.split(separator: ";", maxSplits: 1, omittingEmptySubsequences: false).first ?? ""
        return bare.trimmingCharacters(in: .whitespaces).lowercased()
    }

    /// The file name a `Content-Disposition` header gives: `filename*=UTF-8''…` first (RFC 6266),
    /// then `filename=`, quoted or not. Nil when it gives none.
    static func filename(fromContentDisposition header: String?) -> String? {
        guard let header else { return nil }
        var plain: String?
        var extended: String?
        for part in splitParameters(header).dropFirst() {
            guard let equals = part.firstIndex(of: "=") else { continue }
            let key = part[..<equals].trimmingCharacters(in: .whitespaces).lowercased()
            var value = part[part.index(after: equals)...].trimmingCharacters(in: .whitespaces)
            if key == "filename*" {
                // charset'language'percent-encoded
                let pieces = value.split(separator: "'", maxSplits: 2, omittingEmptySubsequences: false)
                if pieces.count == 3 { extended = String(pieces[2]).removingPercentEncoding }
            } else if key == "filename" {
                if value.count >= 2, value.hasPrefix("\""), value.hasSuffix("\"") {
                    value = String(value.dropFirst().dropLast()).replacingOccurrences(of: "\\\"", with: "\"")
                }
                plain = value
            }
        }
        let name = extended ?? plain
        return name?.isEmpty == false ? name : nil
    }

    /// `;`-separated parts, keeping a `;` inside quotes.
    private static func splitParameters(_ header: String) -> [String] {
        var parts: [String] = []
        var current = ""
        var quoted = false
        var escaped = false
        for character in header {
            if escaped {
                escaped = false
            } else if character == "\\" && quoted {
                escaped = true
            } else if character == "\"" {
                quoted.toggle()
            } else if character == ";" && !quoted {
                parts.append(current)
                current = ""
                continue
            }
            current.append(character)
        }
        parts.append(current)
        return parts
    }
}

/// PassKit, loaded the first time a page serves a pass, never at launch (docs/decisions.md,
/// "PassKit loads on the first pass"). `import PassKit` anywhere in the app links the framework,
/// and dyld then loads it and everything it needs before `main`: 50 to 70 ms of every launch and
/// 4 MB, for a framework most launches never use (perf A/B, 2026-12-07). So no source imports
/// it (`scripts/check.sh --lint` checks), and its three public calls go through the Objective-C
/// runtime: `PKPass(data:)`, `PKAddPassesViewController.canAddPasses()` and
/// `PKAddPassesViewController(passes:)`.
nonisolated public enum WalletPassKit {
    /// The framework's path on the device; the simulator's dyld reads it under its runtime root.
    static let path = "/System/Library/Frameworks/PassKit.framework/PassKit"

    /// Loaded once per process (a `static let` runs once, whatever thread asks first).
    private static let isLoaded: Bool = {
        let state = Signposts.signposter.beginInterval(Signposts.walletLoad)
        let loaded = dlopen(path, RTLD_NOW) != nil
        Signposts.signposter.endInterval(Signposts.walletLoad, state, "\(loaded ? "loaded" : "missing", privacy: .public)")
        return loaded
    }()

    /// Loads PassKit off the main thread: the load is tens of milliseconds the first time. False
    /// when the system has no PassKit to load.
    @concurrent
    static func load() async -> Bool { isLoaded }

    /// `PKAddPassesViewController.canAddPasses()`. False until `load()` has run.
    @MainActor
    static func canAddPasses() -> Bool {
        typealias CanAdd = @convention(c) (AnyClass, Selector) -> Bool
        let selector = NSSelectorFromString("canAddPasses")
        guard let sheet = NSClassFromString("PKAddPassesViewController"),
              let method = class_getClassMethod(sheet, selector)
        else { return false }
        return unsafeBitCast(method_getImplementation(method), to: CanAdd.self)(sheet, selector)
    }

    /// `PKPass(data:)`: the pass in a file's bytes, or nil with PassKit's error when it is not a
    /// pass Wallet can add. Nil with no error until `load()` has run.
    static func pass(_ data: Data) -> (pass: NSObject?, error: NSError?) {
        typealias Make = @convention(c) (
            UnsafeMutableRawPointer, Selector, NSData, AutoreleasingUnsafeMutablePointer<NSError?>?
        ) -> UnsafeMutableRawPointer?
        var error: NSError?
        let made = make("PKPass", "initWithData:error:") { memory, implementation, selector in
            unsafeBitCast(implementation, to: Make.self)(memory, selector, data as NSData, &error)
        }
        return (made, error)
    }

    /// `PKAddPassesViewController(passes:)`: the system's Add to Wallet sheet for passes `pass`
    /// read, or nil when PassKit gives none. `delegate` hears
    /// `addPassesViewControllerDidFinish:` (`PKAddPassesViewControllerDelegate`); the sheet holds
    /// it weakly.
    @MainActor
    public static func addSheet(for passes: [NSObject], delegate: NSObject) -> UIViewController? {
        typealias Make = @convention(c) (UnsafeMutableRawPointer, Selector, NSArray) -> UnsafeMutableRawPointer?
        let made = make("PKAddPassesViewController", "initWithPasses:") { memory, implementation, selector in
            unsafeBitCast(implementation, to: Make.self)(memory, selector, passes as NSArray)
        }
        guard let sheet = made as? UIViewController else { return nil }
        // The delegate is its protocol's by name too, should PassKit ever ask.
        if let delegates = objc_getProtocol("PKAddPassesViewControllerDelegate") {
            class_addProtocol(type(of: delegate), delegates)
        }
        let setDelegate = NSSelectorFromString("setDelegate:")
        guard sheet.responds(to: setDelegate) else { return nil }
        _ = sheet.perform(setDelegate, with: delegate)
        return sheet
    }

    /// `[[Class alloc] init...]` by name. An Objective-C initializer takes the memory `alloc`
    /// gave, and gives back the object, owned, or nil (it then freed the memory itself): raw
    /// pointers keep Swift's own retains and releases out of that hand-over.
    /// - Parameter initialize: calls the initializer's implementation on the memory.
    private static func make(
        _ className: String, _ initializer: String,
        _ initialize: (UnsafeMutableRawPointer, IMP, Selector) -> UnsafeMutableRawPointer?
    ) -> NSObject? {
        typealias Alloc = @convention(c) (AnyClass, Selector) -> UnsafeMutableRawPointer?
        let alloc = NSSelectorFromString("alloc")
        let selector = NSSelectorFromString(initializer)
        guard let made = NSClassFromString(className), class_respondsToSelector(made, selector),
              let allocMethod = class_getClassMethod(made, alloc),
              let implementation = class_getMethodImplementation(made, selector),
              let memory = unsafeBitCast(method_getImplementation(allocMethod), to: Alloc.self)(made, alloc),
              let object = initialize(memory, implementation, selector)
        else { return nil }
        return Unmanaged<NSObject>.fromOpaque(object).takeRetainedValue()
    }
}

/// Passes PassKit read, for the Add to Wallet sheet. A `PKPass` is read once off the main thread
/// and never changed after, so handing it to the main thread is safe. Held as `NSObject`:
/// PassKit's types are not linked (`WalletPassKit`).
nonisolated public struct WalletPasses: @unchecked Sendable {
    public let passes: [NSObject]
    /// How many passes there are. Equal to `passes.count`, except for a test stand-in, which has
    /// no `PKPass` (PassKit reads only passes Apple's certificates signed).
    public let count: Int

    public init(passes: [NSObject]) {
        self.passes = passes
        count = passes.count
    }

    /// A stand-in with `count` passes and no `PKPass`, for tests.
    public init(standInCount count: Int) {
        passes = []
        self.count = count
    }
}

/// Reads a downloaded pass or bundle into `WalletPasses`, off the main thread. A value so tests
/// can stand in for PassKit, which refuses any pass not signed through Apple (checked in the
/// iOS 27.2 simulator with an unsigned and a self-signed pass: both "isn't valid").
nonisolated public struct WalletPassReader: Sendable {
    /// Whether this device can add passes at all (`PKAddPassesViewController.canAddPasses()`).
    /// Asked only once a page has served a pass: it loads PassKit, off the main thread.
    public var canAddPasses: @MainActor @Sendable () async -> Bool
    /// The passes in a file's bytes, or nil when they are not passes Wallet can add.
    public var read: @Sendable (Data) async -> WalletPasses?

    public init(canAddPasses: @escaping @MainActor @Sendable () async -> Bool, read: @escaping @Sendable (Data) async -> WalletPasses?) {
        self.canAddPasses = canAddPasses
        self.read = read
    }

    public static let passKit = WalletPassReader(
        canAddPasses: { await WalletPassKit.load() && WalletPassKit.canAddPasses() },
        read: { data in await WalletPassReader.decode(data) }
    )

    /// One pass, or a bundle: a zip of `.pkpass` files, at most `walletMaxPassesPerBundle`. Read
    /// by content, not by the name or type the server gave, since servers mislabel bundles. Every
    /// pass of a bundle must read, or none is offered (the file then goes to Downloads whole).
    @concurrent
    nonisolated static func decode(_ data: Data) async -> WalletPasses? {
        guard await WalletPassKit.load() else { return nil }
        let state = Signposts.signposter.beginInterval(Signposts.walletRead)
        let passes = readPasses(data)
        Signposts.signposter.endInterval(Signposts.walletRead, state, "\(passes == nil ? "unreadable" : "read", privacy: .public)")
        return passes.map { WalletPasses(passes: $0) }
    }

    nonisolated private static func readPasses(_ data: Data) -> [NSObject]? {
        guard data.count <= FixedChoices.walletMaxBytes else { return nil }
        if let pass = WalletPassKit.pass(data).pass { return [pass] }
        guard let entries = bundleEntries(data), !entries.isEmpty else { return nil }
        var passes: [NSObject] = []
        for entry in entries {
            guard let pass = WalletPassKit.pass(entry).pass else { return nil }
            passes.append(pass)
        }
        return passes
    }

    /// The `.pkpass` files of a bundle; nil when `data` is not one, or holds too many.
    nonisolated static func bundleEntries(_ data: Data) -> [Data]? {
        guard ZipReader.isZip(data), let zip = try? ZipReader(data) else { return nil }
        let passes = zip.entries.filter { entry in
            let last = entry.name.split(separator: "/").last.map(String.init) ?? entry.name
            return !entry.name.hasPrefix("__MACOSX/") && !last.hasPrefix(".") && last.lowercased().hasSuffix(".pkpass")
        }
        guard !passes.isEmpty, passes.count <= FixedChoices.walletMaxPassesPerBundle else { return nil }
        var budget = FixedChoices.walletMaxBytes
        var contents: [Data] = []
        for entry in passes {
            guard let bytes = try? zip.contents(of: entry, limit: budget) else { return nil }
            budget -= bytes.count
            contents.append(bytes)
        }
        return contents
    }

    #if DEBUG
    /// UI and engine tests (`-PlainTestWalletPasses`): PassKit refuses any pass not signed through
    /// Apple, so this reads the structure only: a pass is a zip with `pass.json` and
    /// `manifest.json`, a bundle a zip of those. Its passes are stand-ins (`WalletPasses.count`).
    public static let standIn = WalletPassReader(
        canAddPasses: { true },
        read: { data in await WalletPassReader.readStandIn(data) }
    )

    @concurrent
    nonisolated static func readStandIn(_ data: Data) async -> WalletPasses? {
        guard data.count <= FixedChoices.walletMaxBytes else { return nil }
        if isPassArchive(data) { return WalletPasses(standInCount: 1) }
        guard let entries = bundleEntries(data), entries.allSatisfy(isPassArchive) else { return nil }
        return WalletPasses(standInCount: entries.count)
    }

    nonisolated static func isPassArchive(_ data: Data) -> Bool {
        guard ZipReader.isZip(data), let names = (try? ZipReader(data))?.entries.map(\.name) else { return false }
        return names.contains("pass.json") && names.contains("manifest.json")
    }
    #endif

    /// A file's bytes, when it is small enough to be a pass. Disk work, so off the main thread.
    @concurrent
    nonisolated static func contents(of file: URL) async -> Data? {
        let size = (try? FileManager.default.attributesOfItem(atPath: file.path)[.size] as? NSNumber)?.intValue ?? 0
        guard size <= FixedChoices.walletMaxBytes else { return nil }
        return try? Data(contentsOf: file)
    }
}
#endif
