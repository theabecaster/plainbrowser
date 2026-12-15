import Darwin
import Foundation

// App Group NSE countdown verification records (`nse/verify/<accountTag>.<key>.json`) and removal
// marks (`nse/marks/<accountTag>.<key>`), per L3c design (§13.3). Every write publishes via a
// sibling temp file and atomic `rename(2)` with default class C file protection on iOS so readers
// stay lock-free and never observe torn files (and read nothing before first unlock, R2). All I/O
// is synchronous inside `CountdownNSEFiles`; callers must invoke it off the main thread. Zero
// output calls (V5).

/// Verification record written by Plain under the key's effect lock before adding/replacing a
/// countdown reminder, and rewritten when the held fold's end extends later (§13.3).
public struct CountdownVerificationRecord: Codable, Equatable, Hashable, Sendable {
    public var accountTag: String
    public var key: String
    public var conversationID: String
    public var senderID: String
    public var seq: UInt64
    public var fireServerMs: UInt64
    public var endServerMs: UInt64
    public var serverMinusWallMs: Int64

    public init(
        accountTag: String,
        key: String,
        conversationID: String,
        senderID: String,
        seq: UInt64,
        fireServerMs: UInt64,
        endServerMs: UInt64,
        serverMinusWallMs: Int64
    ) {
        self.accountTag = accountTag
        self.key = key
        self.conversationID = conversationID
        self.senderID = senderID
        self.seq = seq
        self.fireServerMs = fireServerMs
        self.endServerMs = endServerMs
        self.serverMinusWallMs = serverMinusWallMs
    }
}

/// Synchronous file store over `<countdownsDirectory>/nse/verify/` and
/// `<countdownsDirectory>/nse/marks/`. Safe to share across threads (`Sendable`); callers must
/// invoke its methods off the main thread.
public struct CountdownNSEFiles: CountdownNSEFilesLike, Sendable {
    public enum Failure: Error, Equatable, Sendable {
        case missingDirectory
        case invalidName
        case ioFailed(Int32)
    }

    private static let ioQueue = DispatchQueue(
        label: "plain.countdown.nse-files",
        qos: .utility,
        attributes: .concurrent
    )

    public let directory: URL?

    public init(directory: URL?) {
        self.directory = directory
    }

    /// Runs synchronous NSE file work off the main thread on the dedicated utility queue.
    public static func offMain<T: Sendable>(_ work: @escaping @Sendable () -> T) async -> T {
        await withCheckedContinuation { continuation in
            ioQueue.async {
                continuation.resume(returning: work())
            }
        }
    }

    /// Runs throwing synchronous NSE file work off the main thread on the dedicated utility queue.
    public static func offMainThrowing<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            ioQueue.async {
                do {
                    continuation.resume(returning: try work())
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    /// True when `value` is a safe single filename component for an `accountTag` or countdown `key`:
    /// non-empty, within `CountdownChoices.nseMaxNameComponentBytes`, and composed strictly of
    /// unpadded base64url ASCII characters (`A-Z`, `a-z`, `0-9`, `_`, `-`). Rejects dots (including
    /// leading `.` and `..`), path separators (`/` and `\`), wildcards (`*`), whitespace, NUL, and
    /// any non-ASCII byte so `<accountTag>.<key>` and `<accountTag>.<key>.json` parse unambiguously.
    public static func isValidNameComponent(_ value: String) -> Bool {
        let utf8 = value.utf8
        guard !utf8.isEmpty, utf8.count <= CountdownChoices.nseMaxNameComponentBytes else { return false }
        for byte in utf8 {
            let isUpper = byte >= 0x41 && byte <= 0x5A
            let isLower = byte >= 0x61 && byte <= 0x7A
            let isDigit = byte >= 0x30 && byte <= 0x39
            let isSafePunct = byte == 0x2D || byte == 0x5F // '-' or '_'
            if !(isUpper || isLower || isDigit || isSafePunct) {
                return false
            }
        }
        return true
    }

    // MARK: Verification Records

    public func writeVerification(_ record: CountdownVerificationRecord) throws {
        Self.assertOffMainThread()
        guard let directory else { throw Failure.missingDirectory }
        guard Self.isValidNameComponent(record.accountTag),
              Self.isValidNameComponent(record.key)
        else { throw Failure.invalidName }

        let data: Data
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            data = try encoder.encode(record)
        } catch {
            throw Failure.ioFailed(EINVAL)
        }
        let verifyDir = Self.verifyDirectoryURL(in: directory)
        let destURL = verifyDir.appending(path: Self.verifyFileName(accountTag: record.accountTag, key: record.key))
        try Self.publishAtomically(data, to: destURL, in: verifyDir)
    }

    public func readVerifications(accountTag: String) -> [CountdownVerificationRecord] {
        Self.assertOffMainThread()
        guard let directory, Self.isValidNameComponent(accountTag) else { return [] }
        let verifyDir = Self.verifyDirectoryURL(in: directory)
        guard let entries = try? FileManager.default.contentsOfDirectory(atPath: verifyDir.path) else {
            return []
        }
        let decoder = JSONDecoder()
        var records: [CountdownVerificationRecord] = []
        for name in entries.sorted() {
            guard let parsed = Self.parseVerifyFileName(name), parsed.accountTag == accountTag else {
                continue
            }
            let fileURL = verifyDir.appending(path: name)
            guard let data = try? Data(contentsOf: fileURL),
                  let record = try? decoder.decode(CountdownVerificationRecord.self, from: data),
                  record.accountTag == accountTag,
                  record.key == parsed.key
            else { continue }
            records.append(record)
        }
        return records
    }

    public func verification(accountTag: String, key: String) -> CountdownVerificationRecord? {
        Self.assertOffMainThread()
        guard let directory,
              Self.isValidNameComponent(accountTag),
              Self.isValidNameComponent(key)
        else { return nil }
        let fileURL = Self.verifyDirectoryURL(in: directory)
            .appending(path: Self.verifyFileName(accountTag: accountTag, key: key))
        guard let data = try? Data(contentsOf: fileURL),
              let record = try? JSONDecoder().decode(CountdownVerificationRecord.self, from: data),
              record.accountTag == accountTag,
              record.key == key
        else { return nil }
        return record
    }

    // MARK: Removal Marks

    public func writeMark(accountTag: String, key: String) throws {
        Self.assertOffMainThread()
        guard let directory else { throw Failure.missingDirectory }
        guard Self.isValidNameComponent(accountTag),
              Self.isValidNameComponent(key)
        else { throw Failure.invalidName }

        let marksDir = Self.marksDirectoryURL(in: directory)
        let destURL = marksDir.appending(path: Self.markFileName(accountTag: accountTag, key: key))
        try Self.publishAtomically(Data(), to: destURL, in: marksDir)
    }

    public func hasMark(accountTag: String, key: String) -> Bool {
        Self.assertOffMainThread()
        guard let directory,
              Self.isValidNameComponent(accountTag),
              Self.isValidNameComponent(key)
        else { return false }
        let fileURL = Self.marksDirectoryURL(in: directory)
            .appending(path: Self.markFileName(accountTag: accountTag, key: key))
        // Read bytes rather than stat so class C protection fails closed before first unlock (R2)
        // and unreadable files return false.
        return (try? Data(contentsOf: fileURL)) != nil
    }

    public func markedKeys(accountTag: String) -> Set<String> {
        Self.assertOffMainThread()
        guard let directory, Self.isValidNameComponent(accountTag) else { return [] }
        let marksDir = Self.marksDirectoryURL(in: directory)
        guard let entries = try? FileManager.default.contentsOfDirectory(atPath: marksDir.path) else {
            return []
        }
        var keys = Set<String>()
        for name in entries {
            guard let parsed = Self.parseMarkFileName(name), parsed.accountTag == accountTag else {
                continue
            }
            keys.insert(parsed.key)
        }
        return keys
    }

    // MARK: Deletion & Maintenance

    public func delete(accountTag: String, key: String) {
        Self.assertOffMainThread()
        guard let directory,
              Self.isValidNameComponent(accountTag),
              Self.isValidNameComponent(key)
        else { return }
        let verifyURL = Self.verifyDirectoryURL(in: directory)
            .appending(path: Self.verifyFileName(accountTag: accountTag, key: key))
        let markURL = Self.marksDirectoryURL(in: directory)
            .appending(path: Self.markFileName(accountTag: accountTag, key: key))
        Self.removeIfPresent(at: verifyURL)
        Self.removeIfPresent(at: markURL)
    }

    public func deleteAll(accountTag: String) {
        Self.assertOffMainThread()
        guard let directory, Self.isValidNameComponent(accountTag) else { return }
        let nowMs = Self.currentWallMs()
        let maxAgeMs = CountdownChoices.nseTempFileMaxAgeMs
        let verifyDir = Self.verifyDirectoryURL(in: directory)
        if let entries = try? FileManager.default.contentsOfDirectory(atPath: verifyDir.path) {
            for name in entries {
                if Self.isTempFileName(name) {
                    Self.removeStaleTempFileIfEligible(name: name, in: verifyDir, olderThanMs: maxAgeMs, nowMs: nowMs)
                    continue
                }
                guard let parsed = Self.parseVerifyFileName(name), parsed.accountTag == accountTag else {
                    continue
                }
                Self.removeIfPresent(at: verifyDir.appending(path: name))
            }
        }
        let marksDir = Self.marksDirectoryURL(in: directory)
        if let entries = try? FileManager.default.contentsOfDirectory(atPath: marksDir.path) {
            for name in entries {
                if Self.isTempFileName(name) {
                    Self.removeStaleTempFileIfEligible(name: name, in: marksDir, olderThanMs: maxAgeMs, nowMs: nowMs)
                    continue
                }
                guard let parsed = Self.parseMarkFileName(name), parsed.accountTag == accountTag else {
                    continue
                }
                Self.removeIfPresent(at: marksDir.appending(path: name))
            }
        }
    }

    public func deleteAll(exceptAccountTag: String?) {
        deleteAll(exceptAccountTag: exceptAccountTag, olderThanMs: nil)
    }

    /// Deletes the records and marks of every account tag but `exceptAccountTag`; with
    /// `olderThanMs`, only files whose last write is older than that. Stale temp files go too.
    public func deleteAll(exceptAccountTag: String?, olderThanMs minAgeMs: UInt64?) {
        Self.assertOffMainThread()
        guard let directory else { return }
        let nowMs = Self.currentWallMs()
        let maxAgeMs = CountdownChoices.nseTempFileMaxAgeMs
        let verifyDir = Self.verifyDirectoryURL(in: directory)
        if let entries = try? FileManager.default.contentsOfDirectory(atPath: verifyDir.path) {
            for name in entries {
                if Self.isTempFileName(name) {
                    Self.removeStaleTempFileIfEligible(name: name, in: verifyDir, olderThanMs: maxAgeMs, nowMs: nowMs)
                    continue
                }
                guard let parsed = Self.parseVerifyFileName(name) else { continue }
                if let keep = exceptAccountTag, parsed.accountTag == keep { continue }
                if let minAgeMs, !Self.isOlder(name: name, in: verifyDir, thanMs: minAgeMs, nowMs: nowMs) { continue }
                Self.removeIfPresent(at: verifyDir.appending(path: name))
            }
        }
        let marksDir = Self.marksDirectoryURL(in: directory)
        if let entries = try? FileManager.default.contentsOfDirectory(atPath: marksDir.path) {
            for name in entries {
                if Self.isTempFileName(name) {
                    Self.removeStaleTempFileIfEligible(name: name, in: marksDir, olderThanMs: maxAgeMs, nowMs: nowMs)
                    continue
                }
                guard let parsed = Self.parseMarkFileName(name) else { continue }
                if let keep = exceptAccountTag, parsed.accountTag == keep { continue }
                if let minAgeMs, !Self.isOlder(name: name, in: marksDir, thanMs: minAgeMs, nowMs: nowMs) { continue }
                Self.removeIfPresent(at: marksDir.appending(path: name))
            }
        }
    }

    public func sweep(accountTag: String, keeping: Set<String>) {
        Self.assertOffMainThread()
        guard let directory, Self.isValidNameComponent(accountTag) else { return }
        let nowMs = Self.currentWallMs()
        let maxAgeMs = CountdownChoices.nseTempFileMaxAgeMs
        let verifyDir = Self.verifyDirectoryURL(in: directory)
        if let entries = try? FileManager.default.contentsOfDirectory(atPath: verifyDir.path) {
            for name in entries {
                if Self.isTempFileName(name) {
                    Self.removeStaleTempFileIfEligible(name: name, in: verifyDir, olderThanMs: maxAgeMs, nowMs: nowMs)
                    continue
                }
                guard let parsed = Self.parseVerifyFileName(name),
                      parsed.accountTag == accountTag,
                      !keeping.contains(parsed.key)
                else { continue }
                Self.removeIfPresent(at: verifyDir.appending(path: name))
            }
        }
        let marksDir = Self.marksDirectoryURL(in: directory)
        if let entries = try? FileManager.default.contentsOfDirectory(atPath: marksDir.path) {
            for name in entries {
                if Self.isTempFileName(name) {
                    Self.removeStaleTempFileIfEligible(name: name, in: marksDir, olderThanMs: maxAgeMs, nowMs: nowMs)
                    continue
                }
                guard let parsed = Self.parseMarkFileName(name),
                      parsed.accountTag == accountTag,
                      !keeping.contains(parsed.key)
                else { continue }
                Self.removeIfPresent(at: marksDir.appending(path: name))
            }
        }
    }

    // MARK: Private Helpers

    private static func assertOffMainThread() {
        #if DEBUG
        if Thread.isMainThread {
            assertionFailure("CountdownNSEFiles disk I/O called on the main thread")
        }
        #endif
    }

    private static func verifyDirectoryURL(in base: URL) -> URL {
        base.appending(path: "nse", directoryHint: .isDirectory)
            .appending(path: "verify", directoryHint: .isDirectory)
    }

    private static func marksDirectoryURL(in base: URL) -> URL {
        base.appending(path: "nse", directoryHint: .isDirectory)
            .appending(path: "marks", directoryHint: .isDirectory)
    }

    private static func verifyFileName(accountTag: String, key: String) -> String {
        "\(accountTag).\(key).json"
    }

    private static func markFileName(accountTag: String, key: String) -> String {
        "\(accountTag).\(key)"
    }

    private static func parseVerifyFileName(_ name: String) -> (accountTag: String, key: String)? {
        guard !name.hasPrefix("."), name.hasSuffix(".json") else { return nil }
        let stem = name.dropLast(".json".count)
        guard let dot = stem.firstIndex(of: ".") else { return nil }
        let accountTag = String(stem[..<dot])
        let key = String(stem[stem.index(after: dot)...])
        guard isValidNameComponent(accountTag), isValidNameComponent(key) else { return nil }
        return (accountTag, key)
    }

    private static func parseMarkFileName(_ name: String) -> (accountTag: String, key: String)? {
        guard !name.hasPrefix(".") else { return nil }
        guard let dot = name.firstIndex(of: ".") else { return nil }
        let accountTag = String(name[..<dot])
        let key = String(name[name.index(after: dot)...])
        guard isValidNameComponent(accountTag), isValidNameComponent(key) else { return nil }
        return (accountTag, key)
    }

    private static func isTempFileName(_ name: String) -> Bool {
        name.hasPrefix(".tmp.")
    }

    private static func currentWallMs() -> UInt64 {
        var tv = timeval()
        gettimeofday(&tv, nil)
        guard tv.tv_sec >= 0 else { return 0 }
        return UInt64(tv.tv_sec) * 1_000 + UInt64(tv.tv_usec / 1_000)
    }

    private static func fileModTimeMs(atPath path: String) -> UInt64? {
        var st = stat()
        guard lstat(path, &st) == 0 else { return nil }
        let sec = st.st_mtimespec.tv_sec
        let nsec = st.st_mtimespec.tv_nsec
        guard sec >= 0 else { return 0 }
        let secMs = UInt64(sec).multipliedReportingOverflow(by: 1_000)
        if secMs.overflow { return UInt64.max }
        let nsecMs = nsec > 0 ? UInt64(nsec) / 1_000_000 : 0
        let total = secMs.partialValue.addingReportingOverflow(nsecMs)
        return total.overflow ? UInt64.max : total.partialValue
    }

    private static func isOlder(name: String, in directory: URL, thanMs minAgeMs: UInt64, nowMs: UInt64) -> Bool {
        guard let mtimeMs = fileModTimeMs(atPath: directory.appending(path: name).path) else { return false }
        return (nowMs > mtimeMs ? nowMs - mtimeMs : 0) > minAgeMs
    }

    private static func removeStaleTempFileIfEligible(
        name: String,
        in directory: URL,
        olderThanMs maxAgeMs: UInt64,
        nowMs: UInt64
    ) {
        guard isTempFileName(name) else { return }
        let fileURL = directory.appending(path: name)
        guard let mtimeMs = fileModTimeMs(atPath: fileURL.path) else { return }
        let ageMs = nowMs > mtimeMs ? nowMs - mtimeMs : 0
        if ageMs > maxAgeMs {
            removeIfPresent(at: fileURL)
        }
    }

    private static func removeIfPresent(at url: URL) {
        if unlink(url.path) != 0, errno != ENOENT {
            try? FileManager.default.removeItem(at: url)
        }
    }

    private static func publishAtomically(_ data: Data, to destination: URL, in parentDirectory: URL) throws {
        do {
            try FileManager.default.createDirectory(at: parentDirectory, withIntermediateDirectories: true)
        } catch {
            throw Failure.ioFailed(errno != 0 ? errno : EIO)
        }

        let tempURL = parentDirectory.appending(path: ".tmp.\(UUID().uuidString)")
        let fd = open(tempURL.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        guard fd >= 0 else {
            throw Failure.ioFailed(errno)
        }

        var writeError: Int32?
        data.withUnsafeBytes { rawBuffer in
            guard let base = rawBuffer.baseAddress, !rawBuffer.isEmpty else { return }
            var offset = 0
            while offset < rawBuffer.count {
                let written = Darwin.write(fd, base.advanced(by: offset), rawBuffer.count - offset)
                if written < 0 {
                    if errno == EINTR { continue }
                    writeError = errno
                    return
                }
                offset += written
            }
        }

        if writeError == nil {
            _ = fsync(fd)
        }
        let closeResult = close(fd)
        let closeError = closeResult == 0 ? nil : errno

        if let err = writeError ?? closeError {
            _ = unlink(tempURL.path)
            throw Failure.ioFailed(err)
        }

        #if os(iOS)
        try? FileManager.default.setAttributes(
            [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
            ofItemAtPath: tempURL.path
        )
        #endif

        if rename(tempURL.path, destination.path) != 0 {
            let err = errno
            _ = unlink(tempURL.path)
            throw Failure.ioFailed(err)
        }
    }
}
