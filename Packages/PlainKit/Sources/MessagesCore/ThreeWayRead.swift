import Foundation

/// A file or Keychain read: present, confirmed absent, or unreadable (any other I/O, permission,
/// Keychain or decode error), which must never be taken for absent.
public enum ThreeWayRead<Value: Sendable>: Sendable {
    case present(Value)
    case absent
    case unreadable(any Error)

    /// `nil` only when confirmed `.absent`; throws when `.unreadable`.
    public func valueOrAbsent() throws -> Value? {
        switch self {
        case .present(let value): value
        case .absent: nil
        case .unreadable(let error): throw error
        }
    }
}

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

private final class FaultBox<Key: Hashable>: @unchecked Sendable { // test seam
    private struct Entry {
        var skip: Int
        /// `nil`: fail until cleared; otherwise the next `n` accesses after `skip`.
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

/// The only file read and removal primitive for Messages. Only a verified missing-file error
/// (`isNoSuchFile`) counts as `.absent` or already removed.
public enum FileRead {
    public struct InjectedFaultError: Error, Equatable, Sendable {
        public let path: String
        public init(path: String) { self.path = path }
    }

    // MARK: Fault seam

    /// Test seam, keyed by standardized file path: `FileRead` returns `.unreadable` (or
    /// `removeIfPresent` throws) for the next `count` accesses (`nil`: until cleared).
    public enum FaultSeam { // test seam
        private static let box = FaultBox<String>()

        static func key(for url: URL) -> String {
            url.standardizedFileURL.path
        }

        /// `nil`: until cleared.
        public static func fail(_ url: URL, count: Int? = nil) {
            box.fail(key(for: url), count: count)
        }

        /// Lets `skip` accesses pass first.
        public static func failAfter(_ url: URL, skip: Int, count: Int? = nil) {
            box.fail(key(for: url), skip: skip, count: count)
        }

        public static func clear(_ url: URL) {
            box.clear(key(for: url))
        }

        public static func clearAll() {
            box.clearAll()
        }

        static func takeFault(for url: URL) -> (any Error)? {
            let k = key(for: url)
            return box.take(k) ? InjectedFaultError(path: k) : nil
        }
    }

    // MARK: Error classification

    /// True only when `error` or its underlying chain proves the file does not exist.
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

    /// False only when confirmed `.absent`; throws when `.unreadable`.
    public static func exists(at url: URL) throws -> Bool {
        try stat(at: url).valueOrAbsent() != nil
    }

    public static func bytes(at url: URL) -> ThreeWayRead<Data> {
        if let fault = FaultSeam.takeFault(for: url) { return .unreadable(fault) }
        do {
            return .present(try Data(contentsOf: url))
        } catch {
            return isNoSuchFile(error) ? .absent : .unreadable(error)
        }
    }

    /// A file that exists but does not decode is `.unreadable`, never `.absent`.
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

    /// A file that exists but does not decode is `.unreadable`, never `.absent`.
    public static func decode<T: Decodable & Sendable>(
        _ type: T.Type,
        at url: URL,
        decoder: JSONDecoder = JSONDecoder()
    ) -> ThreeWayRead<T> {
        read(at: url) { try decoder.decode(type, from: $0) }
    }

    // MARK: Removal

    /// No `fileExists` check first. A confirmed missing file counts as removed; any other failure
    /// throws, so the erase stays owed.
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

/// The only Keychain read primitive for Messages. Only `errSecItemNotFound` or the store's `nil`
/// counts as `.absent`.
public enum SecretRead {
    public struct InjectedFaultError: Error, Equatable, Sendable {
        public let item: SecretItem
        public init(item: SecretItem) { self.item = item }
    }

    /// The only OSStatus that proves a Keychain item is absent.
    public static let errSecItemNotFoundCode: Int32 = -25300

    // MARK: Fault seam

    /// Test seam: `SecretRead` returns `.unreadable` for the next `count` reads (`nil`: until
    /// cleared).
    public enum FaultSeam { // test seam
        private static let box = FaultBox<SecretItem>()

        /// `nil`: until cleared.
        public static func fail(_ item: SecretItem, count: Int? = nil) {
            box.fail(item, count: count)
        }

        public static func clear(_ item: SecretItem) {
            box.clear(item)
        }

        public static func clearAll() {
            box.clearAll()
        }

        static func takeFault(for item: SecretItem) -> (any Error)? {
            box.take(item) ? InjectedFaultError(item: item) : nil
        }
    }

    // MARK: Error classification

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

    /// Data that is not 32 bytes is `.unreadable`.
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

    /// An item that exists but does not decode is `.unreadable`, never `.absent`.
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
    /// `.absent` only when confirmed empty or `errSecItemNotFound`.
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
    public func readThreeWay(_ item: SecretItem) -> ThreeWayRead<Data> {
        SecretRead.read(item, from: self)
    }

    public func readThreeWay<T: Sendable>(_ item: SecretItem, decode: (Data) throws -> T) -> ThreeWayRead<T> {
        SecretRead.read(item, from: self, decode: decode)
    }

    public func readSignOutTokenIDsThreeWay() -> ThreeWayRead<[ID16]> {
        SecretRead.signOutTokenIDs(from: self)
    }
}
