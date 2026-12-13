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
    public nonisolated let url: URL?
    private let readFile: @Sendable (URL) throws -> Data
    private var lastRevCounter: Int = 0

    public init(
        url: URL? = CountdownActivityRecords.fileURL,
        readFile: @escaping @Sendable (URL) throws -> Data = { try Data(contentsOf: $0) }
    ) {
        self.url = url
        self.readFile = readFile
    }

    public func readAll() async -> (revCounter: Int, records: [String: CountdownRecordContent]) {
        readAllSync()
    }

    public func write(revCounter: Int, records: [String: CountdownRecordContent]) async {
        writeSync(revCounter: revCounter, records: records)
    }

    @discardableResult
    public func update<T: Sendable>(
        _ transform: @Sendable (_ revCounter: inout Int, _ records: inout [String: CountdownRecordContent]) -> T
    ) async -> T {
        let before = readAllSync()
        var rev = before.revCounter
        var records = before.records
        let result = transform(&rev, &records)
        if rev != before.revCounter || records != before.records {
            writeSync(revCounter: rev, records: records)
        }
        return result
    }

    private func readAllSync() -> (revCounter: Int, records: [String: CountdownRecordContent]) {
        guard let url,
              let data = try? readFile(url),
              let decoded = try? JSONDecoder().decode([String: CountdownActivityRecord].self, from: data)
        else {
            return (lastRevCounter, [:])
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
        let maxRev = records.values.map(\.rev).max() ?? 0
        if maxRev > lastRevCounter { lastRevCounter = maxRev }
        return (lastRevCounter, records)
    }

    private func writeSync(revCounter: Int, records: [String: CountdownRecordContent]) {
        if revCounter > lastRevCounter { lastRevCounter = revCounter }
        guard let url else { return }
        if records.isEmpty {
            try? FileManager.default.removeItem(at: url)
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
        guard let data = try? JSONEncoder().encode(encoded) else { return }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        #if os(iOS)
        let options: Data.WritingOptions = [.atomic, .completeFileProtectionUntilFirstUserAuthentication]
        #else
        let options: Data.WritingOptions = [.atomic]
        #endif
        try? data.write(to: url, options: options)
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
}
