import CryptoKit
import Foundation

public enum AttachmentError: Error, Equatable, Sendable {
    case badKey
    /// The object's length is not a legal framing, or it differs from the ref.
    case badLength
    case badHash
    /// A chunk did not open with its index and `final` flag.
    case badChunk
}

/// Attachment encryption (protocol §9): 65,536-byte chunks, each sealed with ChaChaPoly under one
/// fresh key, nonce = 4 zero bytes then the chunk index, and the index and a `final` flag in the
/// `aad`, so a truncated or reordered object fails to open.
public enum AttachmentCipher {
    static let chunk = MessagesRules.attachmentChunkBytes
    static let sealedChunk = MessagesRules.attachmentChunkBytes + MessagesRules.attachmentTagBytes

    public static func nonce(_ index: UInt64) -> Data {
        var w = ByteWriter(capacity: 12)
        w.u32(0)
        w.u64(index)
        return w.data
    }

    public static func aad(_ index: UInt64, final: Bool) -> Data {
        var w = ByteWriter(capacity: 32)
        w.label("plain.attachment.v1")
        w.u64(index)
        w.u8(final ? 1 : 0)
        return w.data
    }

    /// The number of chunks of a plaintext: at least 1 (an empty file is one empty chunk).
    public static func chunkCount(plaintextLength: Int) -> Int {
        max(1, plaintextLength / chunk + (plaintextLength % chunk == 0 ? 0 : 1))
    }

    /// The encrypted length of a plaintext of `length` bytes.
    public static func sealedLength(plaintextLength length: Int) -> Int {
        length + chunkCount(plaintextLength: length) * MessagesRules.attachmentTagBytes
    }

    /// Seals chunk `index`. `final` is true for the last chunk only. The caller streams a large
    /// file chunk by chunk, so a 100 MB video never sits in memory.
    public static func sealChunk(_ plaintext: Data, index: UInt64, final: Bool, key: Data) throws -> Data {
        guard key.count == 32 else { throw AttachmentError.badKey }
        // Never an empty chunk, unless the file is empty: then one empty chunk, index 0.
        guard plaintext.count <= chunk, final || plaintext.count == chunk, !plaintext.isEmpty || index == 0 else {
            throw AttachmentError.badLength
        }
        let box = try ChaChaPoly.seal(
            plaintext, using: SymmetricKey(data: key), nonce: try ChaChaPoly.Nonce(data: nonce(index)),
            authenticating: aad(index, final: final)
        )
        return box.ciphertext + box.tag
    }

    public static func openChunk(_ sealed: Data, index: UInt64, final: Bool, key: Data) throws -> Data {
        guard key.count == 32 else { throw AttachmentError.badKey }
        let tag = MessagesRules.attachmentTagBytes
        guard sealed.count >= tag, sealed.count <= sealedChunk, final || sealed.count == sealedChunk else {
            throw AttachmentError.badChunk
        }
        let sealed = Data(sealed)
        do {
            let box = try ChaChaPoly.SealedBox(
                nonce: try ChaChaPoly.Nonce(data: nonce(index)), ciphertext: sealed.prefix(sealed.count - tag),
                tag: sealed.suffix(tag)
            )
            return try ChaChaPoly.open(box, using: SymmetricKey(data: key), authenticating: aad(index, final: final))
        } catch {
            throw AttachmentError.badChunk
        }
    }

    /// The framing an object of `length` bytes must have (protocol §9 "Reading"): `n` = ⌈L /
    /// 65,552⌉, at least 1, and the final chunk at least 16 bytes. Returns the chunk lengths' count
    /// and the last chunk's length, or nil when no plaintext seals to that length.
    public static func framing(objectLength length: Int) -> (chunks: Int, lastLength: Int)? {
        guard length >= MessagesRules.attachmentTagBytes else { return nil }
        let n = max(1, length / sealedChunk + (length % sealedChunk == 0 ? 0 : 1))
        let last = length - (n - 1) * sealedChunk
        guard last >= MessagesRules.attachmentTagBytes else { return nil }
        return (n, last)
    }

    /// Whole-object forms, for photos and tests. Files that do not fit in memory use the chunk calls.
    public static func seal(_ plaintext: Data, key: Data) throws -> Data {
        let plaintext = Data(plaintext)
        let n = chunkCount(plaintextLength: plaintext.count)
        var out = Data(capacity: sealedLength(plaintextLength: plaintext.count))
        for i in 0..<n {
            let part = plaintext.subdata(in: i * chunk..<min(plaintext.count, (i + 1) * chunk))
            out.append(try sealChunk(part, index: UInt64(i), final: i == n - 1, key: key))
        }
        return out
    }

    /// Refuses the object whole on any mismatch: its size or SHA-256 against the ref, its framing,
    /// or any chunk.
    public static func open(_ object: Data, key: Data, expectedSize: Int, expectedSHA256: Bytes32) throws -> Data {
        let object = Data(object)
        guard object.count == expectedSize, let frame = framing(objectLength: object.count) else {
            throw AttachmentError.badLength
        }
        guard Crypto.sha256(object) == expectedSHA256 else { throw AttachmentError.badHash }
        var out = Data(capacity: object.count)
        for i in 0..<frame.chunks {
            let start = i * sealedChunk
            let end = i == frame.chunks - 1 ? object.count : start + sealedChunk
            out.append(try openChunk(object.subdata(in: start..<end), index: UInt64(i), final: i == frame.chunks - 1, key: key))
        }
        return out
    }

    // MARK: Files

    /// Seals the file at `source` into `destination`, chunk by chunk (a 100 MB video never sits in
    /// memory), and returns the object's length and SHA-256. `progress` gets the fraction sealed.
    public static func sealFile(
        from source: URL, to destination: URL, key: Data, progress: ((Double) -> Void)? = nil
    ) throws -> (size: Int, sha256: Bytes32) {
        let length = try FileManager.default.attributesOfItem(atPath: source.path)[.size] as? Int ?? 0
        let input = try FileHandle(forReadingFrom: source)
        defer { try? input.close() }
        FileManager.default.createFile(atPath: destination.path, contents: nil)
        let output = try FileHandle(forWritingTo: destination)
        defer { try? output.close() }
        var hash = SHA256()
        let n = chunkCount(plaintextLength: length)
        var written = 0
        for i in 0..<n {
            let part = try input.read(upToCount: chunk) ?? Data()
            let final = i == n - 1
            // The file changed under us: a chunk short of its framing.
            guard final ? part.count == length - i * chunk : part.count == chunk else { throw AttachmentError.badLength }
            let sealed = try sealChunk(part, index: UInt64(i), final: final, key: key)
            hash.update(data: sealed)
            try output.write(contentsOf: sealed)
            written += sealed.count
            progress?(Double(i + 1) / Double(n))
        }
        try output.synchronize()
        return (written, Bytes32(Data(hash.finalize()))!)
    }

    /// Opens the object at `source` into `destination`, chunk by chunk. Refuses the object whole,
    /// as `open` does: its length against the ref and the framing first, then its SHA-256 over the
    /// whole object before a byte is written, then each chunk; a failure leaves no `destination`.
    public static func openFile(
        from source: URL, to destination: URL, key: Data, expectedSize: Int, expectedSHA256: Bytes32,
        beforeCreateDestination: (() -> Void)? = nil
    ) throws {
        let length = try FileManager.default.attributesOfItem(atPath: source.path)[.size] as? Int ?? -1
        guard length == expectedSize, let frame = framing(objectLength: length) else { throw AttachmentError.badLength }
        let input = try FileHandle(forReadingFrom: source)
        defer { try? input.close() }
        // The hash first, in its own pass: nothing of an object that is not the one named is opened.
        var hash = SHA256()
        while let part = try input.read(upToCount: 1 << 20), !part.isEmpty { hash.update(data: part) }
        guard Bytes32(Data(hash.finalize()))! == expectedSHA256 else { throw AttachmentError.badHash }
        try input.seek(toOffset: 0)
        beforeCreateDestination?()
        FileManager.default.createFile(atPath: destination.path, contents: nil)
        do {
            let output = try FileHandle(forWritingTo: destination)
            defer { try? output.close() }
            for i in 0..<frame.chunks {
                let final = i == frame.chunks - 1
                let sealed = try input.read(upToCount: final ? frame.lastLength : sealedChunk) ?? Data()
                guard sealed.count == (final ? frame.lastLength : sealedChunk) else { throw AttachmentError.badLength }
                try output.write(contentsOf: try openChunk(sealed, index: UInt64(i), final: final, key: key))
            }
            try output.synchronize()
        } catch {
            try? FileManager.default.removeItem(at: destination)
            throw error
        }
    }

    /// The plaintext length of a well-framed object of `length` bytes.
    public static func plaintextLength(objectLength length: Int) -> Int? {
        framing(objectLength: length).map { length - $0.chunks * MessagesRules.attachmentTagBytes }
    }
}
