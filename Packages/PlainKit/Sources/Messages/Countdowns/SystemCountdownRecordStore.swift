import Darwin
import Foundation
import MessagesCore
import PlainShared

// Production `CountdownRecordStoreLike` over the App Group `countdowns.json` file that
// `CountdownActivityWidget` reads (l2-design-plan §3.2, §5.1; §13.4, §14.8 R17, G9).
// Runs all disk I/O inside its actor executor (off the main thread), writes atomically, preserves
// the file's existing name, location, and redaction rules, reports `isUnlocked() == false` when
// data protection blocks reading an existing file, and degrades any unreadable file to empty
// (generic view). Zero output calls (V5).

public actor SystemCountdownRecordStore: CountdownRecordStoreLike {
    /// Failures surfaced when sign-out cannot durably delete or verify App Group records (L2 r2 F4b).
    public enum SignOutDeleteError: Error, Equatable, Sendable {
        case readFailed
        case writeFailed
        case deleteFailed
        case verificationFailed
    }

    /// Failures surfaced when writing or deleting the App Group countdown record file fails (L2 r2 G4, I1 #4).
    public enum WriteError: Error, Equatable, Sendable {
        case missingContainerURL
        case encodeFailed
        case writeFailed
        case deleteFailed
    }

    public nonisolated let url: URL?
    #if DEBUG
    private let readFileHook: @Sendable (URL) throws -> Data
    private let writeFileHook: @Sendable (Data, URL) throws -> Void
    private let removeFileHook: @Sendable (URL) throws -> Void
    #endif
    private var lastRevCounter: Int = 0

    #if DEBUG
    public init(
        url: URL? = CountdownActivityRecords.fileURL,
        readFile: (@Sendable (URL) throws -> Data)? = nil,
        writeFile: (@Sendable (Data, URL) throws -> Void)? = nil,
        removeFile: (@Sendable (URL) throws -> Void)? = nil
    ) {
        self.url = url
        self.readFileHook = readFile ?? { try SystemCountdownRecordStore.defaultReadFile($0) }
        self.writeFileHook = writeFile ?? { try SystemCountdownRecordStore.defaultWriteFile($0, to: $1) }
        self.removeFileHook = removeFile ?? { try SystemCountdownRecordStore.defaultRemoveFile($0) }
    }
    #else
    public init(url: URL? = CountdownActivityRecords.fileURL) {
        self.url = url
    }
    #endif

    private static func defaultReadFile(_ url: URL) throws -> Data {
        try Data(contentsOf: url)
    }

    private static func defaultWriteFile(_ data: Data, to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        #if os(iOS)
        let options: Data.WritingOptions = [.atomic, .completeFileProtectionUntilFirstUserAuthentication]
        #else
        let options: Data.WritingOptions = [.atomic]
        #endif
        try data.write(to: url, options: options)
    }

    private static func defaultRemoveFile(_ url: URL) throws {
        try FileManager.default.removeItem(at: url)
    }

    private func readFile(_ url: URL) throws -> Data {
        #if DEBUG
        try readFileHook(url)
        #else
        try Self.defaultReadFile(url)
        #endif
    }

    private func writeFile(_ data: Data, _ url: URL) throws {
        #if DEBUG
        try writeFileHook(data, url)
        #else
        try Self.defaultWriteFile(data, to: url)
        #endif
    }

    private func removeFile(_ url: URL) throws {
        #if DEBUG
        try removeFileHook(url)
        #else
        try Self.defaultRemoveFile(url)
        #endif
    }

    public func readAll() async -> (revCounter: Int, records: [String: CountdownRecordContent]) {
        readAllSync()
    }

    public func write(revCounter: Int, records: [String: CountdownRecordContent]) async throws {
        try writeSync(revCounter: revCounter, records: records)
    }

    @discardableResult
    public func update<T: Sendable>(
        _ transform: @Sendable (_ revCounter: inout Int, _ records: inout [String: CountdownRecordContent]) -> T
    ) async throws -> T {
        let before = readAllSync()
        var rev = before.revCounter
        var records = before.records
        let result = transform(&rev, &records)
        if rev != before.revCounter || records != before.records {
            try writeSync(revCounter: rev, records: records)
        }
        return result
    }

    public func removeRecordsForSignOut(signOutTag: String, keepingAccountTag: String?) async throws {
        guard !signOutTag.isEmpty else { return }
        guard let url else {
            lastRevCounter += 1
            return
        }
        guard FileManager.default.fileExists(atPath: url.path) else {
            lastRevCounter += 1
            return
        }
        let isWildcard = CountdownAccountEffectsStore.isWildcardSignOutTag(signOutTag)
        let keepTag = keepingAccountTag.flatMap { $0.isEmpty ? nil : $0 }

        // Fail closed when wildcard sign-out runs while signed out: delete the file directly,
        // even if its contents are unreadable or corrupt, throwing if deletion fails (L2 r2 F4a/b).
        if isWildcard, keepTag == nil {
            do {
                try removeFile(url)
            } catch {
                throw SignOutDeleteError.deleteFailed
            }
            if FileManager.default.fileExists(atPath: url.path) {
                throw SignOutDeleteError.verificationFailed
            }
            lastRevCounter += 1
            return
        }

        let data: Data
        do {
            data = try readFile(url)
        } catch {
            throw SignOutDeleteError.readFailed
        }
        let decoded: [String: CountdownActivityRecord]
        do {
            decoded = try JSONDecoder().decode([String: CountdownActivityRecord].self, from: data)
        } catch {
            do {
                try removeFile(url)
            } catch {
                throw SignOutDeleteError.deleteFailed
            }
            if FileManager.default.fileExists(atPath: url.path) {
                throw SignOutDeleteError.verificationFailed
            }
            lastRevCounter += 1
            return
        }
        let maxRev = decoded.values.map(\.rev).max() ?? 0
        if maxRev > lastRevCounter { lastRevCounter = maxRev }

        let filtered = decoded.filter { _, rec in
            !CountdownEffects.matchesSignOutTarget(
                artifactAccountTag: rec.accountTag,
                signOutTag: signOutTag,
                signedInAccountTag: keepTag
            )
        }
        if filtered.isEmpty {
            do {
                try removeFile(url)
            } catch {
                throw SignOutDeleteError.deleteFailed
            }
            if FileManager.default.fileExists(atPath: url.path) {
                throw SignOutDeleteError.verificationFailed
            }
            lastRevCounter += 1
            return
        }

        do {
            let encoded = try JSONEncoder().encode(filtered)
            try writeFile(encoded, url)
        } catch {
            throw SignOutDeleteError.writeFailed
        }
        guard let readBackData = try? readFile(url),
              let readBack = try? JSONDecoder().decode([String: CountdownActivityRecord].self, from: readBackData),
              !readBack.values.contains(where: {
                  CountdownEffects.matchesSignOutTarget(
                      artifactAccountTag: $0.accountTag,
                      signOutTag: signOutTag,
                      signedInAccountTag: keepTag
                  )
              })
        else {
            throw SignOutDeleteError.verificationFailed
        }
        lastRevCounter += 1
    }

    nonisolated static func decodeRecords(from data: Data) -> [String: CountdownRecordContent]? {
        guard let decoded = try? JSONDecoder().decode([String: CountdownActivityRecord].self, from: data) else {
            return nil
        }
        var records: [String: CountdownRecordContent] = [:]
        records.reserveCapacity(decoded.count)
        for (key, rec) in decoded {
            let showWords = rec.label != nil
            let words: CountdownWordsVisibility = showWords ? .full : .redacted
            let offsetMs = Int64((rec.offset * 1_000.0).rounded())
            let startServerMs = UInt64(max(0, ((rec.start + rec.offset) * 1_000.0).rounded()))
            records[key] = CountdownRecordContent(
                rev: rec.rev,
                accountTag: rec.accountTag ?? "",
                key: rec.key,
                conversationID: rec.conversationID,
                messageID: rec.messageID,
                words: words,
                label: showWords ? rec.label : nil,
                senderName: showWords ? rec.sender : nil,
                startServerMs: startServerMs,
                selection: rec.answer.flatMap(CountdownAnswer.init(rawValue:)),
                buttons: rec.canAnswer,
                serverMinusWallMs: offsetMs,
                goingNames: showWords ? rec.goingNames : [],
                isMine: rec.isMine
            )
        }
        return records
    }

    private func readAllSync() -> (revCounter: Int, records: [String: CountdownRecordContent]) {
        guard let url,
              let data = try? readFile(url),
              let records = Self.decodeRecords(from: data)
        else {
            return (lastRevCounter, [:])
        }
        let maxRev = records.values.map(\.rev).max() ?? 0
        if maxRev > lastRevCounter { lastRevCounter = maxRev }
        return (lastRevCounter, records)
    }

    private func writeSync(revCounter: Int, records: [String: CountdownRecordContent]) throws {
        guard let url else {
            throw WriteError.missingContainerURL
        }
        if records.isEmpty {
            if FileManager.default.fileExists(atPath: url.path) {
                do {
                    try removeFile(url)
                } catch {
                    if !Self.isFileNotFoundError(error) {
                        throw WriteError.deleteFailed
                    }
                }
            }
            if revCounter > lastRevCounter { lastRevCounter = revCounter }
            return
        }
        var encoded: [String: CountdownActivityRecord] = [:]
        encoded.reserveCapacity(records.count)
        for (key, content) in records {
            let showWords = content.words == .full
            let offsetSec = Double(content.serverMinusWallMs) / 1_000.0
            let startWallSec = Double(content.startServerMs) / 1_000.0 - offsetSec
            encoded[key] = CountdownActivityRecord(
                key: content.key,
                conversationID: content.conversationID,
                messageID: content.messageID,
                label: showWords ? content.label : nil,
                sender: (showWords && !content.isMine) ? content.senderName : nil,
                start: startWallSec,
                canAnswer: content.buttons,
                answer: content.selection?.rawValue,
                rev: content.rev,
                offset: offsetSec,
                accountTag: content.accountTag.isEmpty ? nil : content.accountTag,
                goingNames: showWords ? content.goingNames : [],
                isMine: content.isMine
            )
        }
        let data: Data
        do {
            data = try JSONEncoder().encode(encoded)
        } catch {
            throw WriteError.encodeFailed
        }
        do {
            try writeFile(data, url)
        } catch {
            throw WriteError.writeFailed
        }
        if revCounter > lastRevCounter { lastRevCounter = revCounter }
    }

    /// Returns `false` when `countdowns.json` exists on disk but cannot be read due to file data
    /// protection / permission denial; `true` when the file is readable or absent.
    public func isUnlocked() async -> Bool {
        guard let url else { return true }
        guard FileManager.default.fileExists(atPath: url.path) else { return true }
        do {
            _ = try readFile(url)
            return true
        } catch {
            return !Self.isDataProtectionError(error)
        }
    }

    private static func isDataProtectionError(_ error: any Error) -> Bool {
        var current: NSError? = error as NSError
        var depth = 0
        while let nsError = current, depth < 8 {
            if nsError.domain == NSCocoaErrorDomain && nsError.code == NSFileReadNoPermissionError {
                return true
            }
            if nsError.domain == NSPOSIXErrorDomain && (nsError.code == Int(EPERM) || nsError.code == Int(EACCES)) {
                return true
            }
            current = nsError.userInfo[NSUnderlyingErrorKey] as? NSError
            depth += 1
        }
        return false
    }

    private static func isFileNotFoundError(_ error: any Error) -> Bool {
        var current: NSError? = error as NSError
        var depth = 0
        while let nsError = current, depth < 8 {
            if nsError.domain == NSCocoaErrorDomain && nsError.code == NSFileNoSuchFileError {
                return true
            }
            if nsError.domain == NSPOSIXErrorDomain && nsError.code == Int(ENOENT) {
                return true
            }
            current = nsError.userInfo[NSUnderlyingErrorKey] as? NSError
            depth += 1
        }
        return false
    }
}
