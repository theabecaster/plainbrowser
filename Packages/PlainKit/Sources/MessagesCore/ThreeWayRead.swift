import Foundation

/// Result of a three-way file or Keychain read: present with a value, confirmed absent (a
/// missing-file error for files; `errSecItemNotFound` or the store's `nil` for the Keychain), or
/// unreadable (any other I/O, permission, Keychain, decode or injected error).
public enum ThreeWayRead<Value: Sendable>: Sendable {
    case present(Value)
    case absent
    case unreadable(any Error)

    /// The value when `.present`, `nil` only when confirmed `.absent`; throws the underlying error
    /// when `.unreadable`.
    public func valueOrAbsent() throws -> Value? {
        switch self {
        case .present(let value): value
        case .absent: nil
        case .unreadable(let error): throw error
        }
    }
}

/// Metadata returned by `FileRead.stat(at:)`.
public struct FileStat: Equatable, Sendable {
    public let isDirectory: Bool
    public let size: Int64?
    public let modificationDate: Date?

    public init(isDirectory: Bool, size: Int64?, modificationDate: Date?) {
        self.isDirectory = isDirectory
        self.size = size
        self.modificationDate = modificationDate
    }
}

/// Fault-injection counts shared by `FileRead.FaultSeam` and `SecretRead.FaultSeam`.
private final class FaultBox<Key: Hashable>: @unchecked Sendable { // test seam
    private struct Entry {
        var skip: Int
        /// `nil` = fail until cleared; `Int` = fail for the next `n` accesses after `skip`.
        var remaining: Int?
    }

    private let lock = NSLock()
    private var faults: [Key: Entry] = [:]

    func fail(_ key: Key, skip: Int = 0, count: Int?) {
        lock.lock()
        defer { lock.unlock() }
        if let count, count <= 0 {
            faults.removeValue(forKey: key)
        } else {
            faults[key] = Entry(skip: max(0, skip), remaining: count)
        }
    }

    func clear(_ key: Key) {
        lock.lock()
        defer { lock.unlock() }
        faults.removeValue(forKey: key)
    }

    func clearAll() {
        lock.lock()
        defer { lock.unlock() }
        faults.removeAll()
    }

    func take(_ key: Key) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard var entry = faults[key] else { return false }
        if entry.skip > 0 {
            entry.skip -= 1
            faults[key] = entry
            return false
        }
        if let remaining = entry.remaining {
            if remaining <= 1 {
                faults.removeValue(forKey: key)
            } else {
                entry.remaining = remaining - 1
                faults[key] = entry
            }
        }
        return true
    }
}

/// The single three-way file read and removal primitive for Messages and MessagesCore.
///
/// Only a verified missing-file error (`isNoSuchFile`) counts as `.absent` (or already removed).
/// Every other error is `.unreadable`.
public enum FileRead {
    /// Error surfaced when `FaultSeam` injects an unreadable failure for a file path.
    public struct InjectedFaultError: Error, Equatable, Sendable {
        public let path: String
        public init(path: String) { self.path = path }
    }

    // MARK: Fault seam

    /// Test seam, keyed by standardized file path: each entry makes `FileRead` return `.unreadable`
    /// (or throw on `removeIfPresent`) for the next `count` accesses (`nil`: until cleared).
    public enum FaultSeam { // test seam
        private static let box = FaultBox<String>()

        static func key(for url: URL) -> String {
            url.standardizedFileURL.path
        }

        /// Makes the next `count` accesses at `url` unreadable (`nil`: until cleared).
        public static func fail(_ url: URL, count: Int? = nil) {
            box.fail(key(for: url), count: count)
        }

        /// Lets `skip` accesses at `url` pass, then makes the next `count` unreadable (`nil`: until
        /// cleared).
        public static func failAfter(_ url: URL, skip: Int, count: Int? = nil) {
            box.fail(key(for: url), skip: skip, count: count)
        }

        /// Clears any injected fault for `url`. // test seam
        public static func clear(_ url: URL) {
            box.clear(key(for: url))
        }

        /// Clears all injected file faults. // test seam
        public static func clearAll() {
            box.clearAll()
        }

        static func takeFault(for url: URL) -> (any Error)? {
            let k = key(for: url)
            return box.take(k) ? InjectedFaultError(path: k) : nil
        }
    }

    // MARK: Error classification

    /// True only when `error` (or its `NSUnderlyingErrorKey` chain) proves the file does not exist:
    /// `POSIXErrorCode.ENOENT`, `NSFileReadNoSuchFileError` or `NSFileNoSuchFileError`.
    public static func isNoSuchFile(_ error: any Error) -> Bool {
        let nsError = error as NSError
        if nsError.domain == NSCocoaErrorDomain,
           nsError.code == NSFileReadNoSuchFileError || nsError.code == NSFileNoSuchFileError
        {
            return true
        }
        if nsError.domain == NSPOSIXErrorDomain,
           nsError.code == Int(POSIXErrorCode.ENOENT.rawValue)
        {
            return true
        }
        if let underlying = nsError.userInfo[NSUnderlyingErrorKey] as? NSError {
            return isNoSuchFile(underlying)
        }
        return false
    }

    // MARK: Three-way reads

    /// Three-way presence check (`stat`).
    public static func stat(at url: URL) -> ThreeWayRead<FileStat> {
        if let fault = FaultSeam.takeFault(for: url) { return .unreadable(fault) }
        do {
            let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
            let type = attrs[.type] as? FileAttributeType
            let isDirectory = type == .typeDirectory
            let size = (attrs[.size] as? NSNumber)?.int64Value
            let modificationDate = attrs[.modificationDate] as? Date
            return .present(FileStat(isDirectory: isDirectory, size: size, modificationDate: modificationDate))
        } catch {
            return isNoSuchFile(error) ? .absent : .unreadable(error)
        }
    }

    /// Throwing presence check: false only when confirmed `.absent`; throws when `.unreadable`.
    public static func exists(at url: URL) throws -> Bool {
        try stat(at: url).valueOrAbsent() != nil
    }

    /// Three-way raw byte read.
    public static func bytes(at url: URL) -> ThreeWayRead<Data> {
        if let fault = FaultSeam.takeFault(for: url) { return .unreadable(fault) }
        do {
            return .present(try Data(contentsOf: url))
        } catch {
            return isNoSuchFile(error) ? .absent : .unreadable(error)
        }
    }

    /// Three-way read and decode. A file that exists but does not decode is `.unreadable`, never
    /// `.absent`.
    public static func read<T: Sendable>(at url: URL, decode: (Data) throws -> T) -> ThreeWayRead<T> {
        switch bytes(at: url) {
        case .absent:
            return .absent
        case .unreadable(let error):
            return .unreadable(error)
        case .present(let data):
            do {
                return .present(try decode(data))
            } catch {
                return .unreadable(error)
            }
        }
    }

    /// Three-way JSON read. A file that exists but does not decode is `.unreadable`, never
    /// `.absent`.
    public static func decode<T: Decodable & Sendable>(
        _ type: T.Type,
        at url: URL,
        decoder: JSONDecoder = JSONDecoder()
    ) -> ThreeWayRead<T> {
        read(at: url) { try decoder.decode(type, from: $0) }
    }

    // MARK: Removal

    /// Removes the item, without a `fileExists` check first. A confirmed missing file counts as
    /// removed; any other failure throws, so the erase stays owed.
    public static func removeIfPresent(at url: URL) throws {
        if let fault = FaultSeam.takeFault(for: url) { throw fault }
        do {
            try FileManager.default.removeItem(at: url)
        } catch {
            if isNoSuchFile(error) { return }
            throw error
        }
    }
}

/// The single three-way Keychain / `SecretStore` read primitive for Messages and MessagesCore.
///
/// Only `errSecItemNotFound` or the store's `nil` counts as `.absent`. Every other error is
/// `.unreadable`.
public enum SecretRead {
    /// Error surfaced when `FaultSeam` injects an unreadable failure for a `SecretItem`.
    public struct InjectedFaultError: Error, Equatable, Sendable {
        public let item: SecretItem
        public init(item: SecretItem) { self.item = item }
    }

    /// The only OSStatus that proves a Keychain item is absent.
    public static let errSecItemNotFoundCode: Int32 = -25300

    // MARK: Fault seam

    /// Test seam, keyed by `SecretItem`: each entry makes `SecretRead` return `.unreadable` for the
    /// next `count` reads (`nil`: until cleared).
    public enum FaultSeam { // test seam
        private static let box = FaultBox<SecretItem>()

        /// Makes the next `count` reads of `item` unreadable (`nil`: until cleared).
        public static func fail(_ item: SecretItem, count: Int? = nil) {
            box.fail(item, count: count)
        }

        /// Clears any injected fault for `item`. // test seam
        public static func clear(_ item: SecretItem) {
            box.clear(item)
        }

        /// Clears all injected Keychain faults. // test seam
        public static func clearAll() {
            box.clearAll()
        }

        static func takeFault(for item: SecretItem) -> (any Error)? {
            box.take(item) ? InjectedFaultError(item: item) : nil
        }
    }

    // MARK: Error classification

    /// True ONLY when `error` is `SecretStoreError.keychain(errSecItemNotFound)`.
    public static func isItemNotFound(_ error: any Error) -> Bool {
        if let secretError = error as? SecretStoreError,
           case .keychain(let status) = secretError,
           status == errSecItemNotFoundCode
        {
            return true
        }
        return false
    }

    // MARK: Three-way reads

    /// Three-way read of `item`'s raw bytes from `store`. Data that is not 32 bytes is
    /// `.unreadable`.
    public static func read(_ item: SecretItem, from store: any SecretStore) -> ThreeWayRead<Data> {
        if let fault = FaultSeam.takeFault(for: item) { return .unreadable(fault) }
        do {
            if let data = try store.read(item) {
                guard data.count == 32 else { return .unreadable(SecretStoreError.badLength) }
                return .present(data)
            }
            return .absent
        } catch {
            return isItemNotFound(error) ? .absent : .unreadable(error)
        }
    }

    /// Three-way read and decode of `item`. An item that exists but does not decode is
    /// `.unreadable`, never `.absent`.
    public static func read<T: Sendable>(
        _ item: SecretItem,
        from store: any SecretStore,
        decode: (Data) throws -> T
    ) -> ThreeWayRead<T> {
        switch read(item, from: store) {
        case .absent:
            return .absent
        case .unreadable(let error):
            return .unreadable(error)
        case .present(let data):
            do {
                return .present(try decode(data))
            } catch {
                return .unreadable(error)
            }
        }
    }
    /// Three-way read of the durable `.signOutToken` ids: `.absent` only when confirmed empty or
    /// `errSecItemNotFound`.
    public static func signOutTokenIDs(from store: any SecretStore) -> ThreeWayRead<[ID16]> {
        do {
            let ids = try store.signOutTokenIDs()
            return ids.isEmpty ? .absent : .present(ids)
        } catch {
            return isItemNotFound(error) ? .absent : .unreadable(error)
        }
    }
}

extension SecretStore {
    /// Three-way read through `SecretRead`.
    public func readThreeWay(_ item: SecretItem) -> ThreeWayRead<Data> {
        SecretRead.read(item, from: self)
    }

    /// Three-way read + decode through `SecretRead`.
    public func readThreeWay<T: Sendable>(_ item: SecretItem, decode: (Data) throws -> T) -> ThreeWayRead<T> {
        SecretRead.read(item, from: self, decode: decode)
    }

    /// Three-way read of durable `.signOutToken` ids through `SecretRead`.
    public func readSignOutTokenIDsThreeWay() -> ThreeWayRead<[ID16]> {
        SecretRead.signOutTokenIDs(from: self)
    }
}
