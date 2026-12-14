import Compression
import Foundation
import zlib

/// A minimal ZIP reader for browser exports (docs/decisions.md, "Import from another browser")
/// and Wallet pass bundles (`.pkpasses`, "Wallet passes"): the central directory, stored and
/// deflated entries (raw deflate through Apple's Compression), ZIP64 sizes and offsets, and a
/// CRC-32 check. Nothing is written to disk and entry names are never used as paths. Encrypted or
/// otherwise unreadable archives throw `Failure.unreadable`.
nonisolated package struct ZipReader {
    package enum Failure: Error, Sendable, Equatable {
        /// Not a zip, damaged, encrypted, or a method other than stored or deflate.
        case unreadable
        /// An entry over the caller's limit.
        case tooLarge
    }

    package struct Entry: Equatable, Sendable {
        package var name: String
        package var method: UInt16
        package var flags: UInt16
        package var crc: UInt32
        package var compressedSize: Int
        package var size: Int
        package var localHeaderOffset: Int
    }

    let data: Data
    package let entries: [Entry]

    /// Whether `data` starts like a zip (a local file header, or an empty archive).
    package static func isZip(_ data: Data) -> Bool {
        data.count >= 4 && data.prefix(2).elementsEqual([0x50, 0x4B])
            && (data[data.startIndex + 2], data[data.startIndex + 3]) == (0x03, 0x04)
    }

    package init(_ data: Data) throws {
        let data = Data(data)  // zero-based indices
        self.data = data
        entries = try Self.readDirectory(data)
    }

    /// The uncompressed bytes of `entry`, at most `limit` of them.
    package func contents(of entry: Entry, limit: Int) throws -> Data {
        guard entry.flags & 0x1 == 0 else { throw Failure.unreadable }  // encrypted
        guard entry.size <= limit else { throw Failure.tooLarge }
        let local = entry.localHeaderOffset
        guard data.fits(local, 30), data.u32(at: local) == 0x0403_4B50 else { throw Failure.unreadable }
        let start = local + 30 + Int(data.u16(at: local + 26)) + Int(data.u16(at: local + 28))
        guard data.fits(start, entry.compressedSize) else {
            throw Failure.unreadable
        }
        let packed = data.subdata(in: start..<start + entry.compressedSize)
        let bytes: Data
        switch entry.method {
        case 0: bytes = packed
        case 8: bytes = try Self.inflate(packed, expected: entry.size, limit: limit)
        default: throw Failure.unreadable
        }
        guard bytes.count == entry.size, CRC32.checksum(bytes) == entry.crc else { throw Failure.unreadable }
        return bytes
    }

    private static func readDirectory(_ data: Data) throws -> [Entry] {
        // The end of central directory record: 22 bytes plus a comment of up to 64 KB.
        guard data.count >= 22 else { throw Failure.unreadable }
        let lowest = max(0, data.count - 22 - 65_535)
        var eocd = -1
        var position = data.count - 22
        while position >= lowest {
            if data.u32(at: position) == 0x0605_4B50 { eocd = position; break }
            position -= 1
        }
        guard eocd >= 0 else { throw Failure.unreadable }
        var count = Int(data.u16(at: eocd + 10))
        var directoryOffset = Int(data.u32(at: eocd + 16))
        // ZIP64: the locator sits right before the record and points at the ZIP64 record.
        if eocd >= 20, data.u32(at: eocd - 20) == 0x0706_4B50 {
            let record = Int(clamping: data.u64(at: eocd - 12))
            guard data.fits(record, 56), data.u32(at: record) == 0x0606_4B50 else {
                throw Failure.unreadable
            }
            count = Int(clamping: data.u64(at: record + 32))
            directoryOffset = Int(clamping: data.u64(at: record + 48))
        }
        guard count <= 65_535 * 16 else { throw Failure.unreadable }
        var entries: [Entry] = []
        var offset = directoryOffset
        for _ in 0..<count {
            guard data.fits(offset, 46), data.u32(at: offset) == 0x0201_4B50 else {
                throw Failure.unreadable
            }
            let flags = data.u16(at: offset + 8)
            let method = data.u16(at: offset + 10)
            let crc = data.u32(at: offset + 16)
            var compressed = UInt64(data.u32(at: offset + 20))
            var size = UInt64(data.u32(at: offset + 24))
            let nameLength = Int(data.u16(at: offset + 28))
            let extraLength = Int(data.u16(at: offset + 30))
            let commentLength = Int(data.u16(at: offset + 32))
            var local = UInt64(data.u32(at: offset + 42))
            let nameStart = offset + 46
            let extraStart = nameStart + nameLength
            let next = extraStart + extraLength + commentLength
            guard next <= data.count else { throw Failure.unreadable }
            // The ZIP64 extra field holds, in order, each value that is 0xFFFFFFFF above.
            var field = extraStart
            while field + 4 <= extraStart + extraLength {
                let id = data.u16(at: field), length = Int(data.u16(at: field + 2))
                if id == 0x0001 {
                    var cursor = field + 4
                    let end = field + 4 + length
                    func take() -> UInt64? {
                        guard cursor + 8 <= end, end <= data.count else { return nil }
                        defer { cursor += 8 }
                        return data.u64(at: cursor)
                    }
                    if size == 0xFFFF_FFFF { size = take() ?? size }
                    if compressed == 0xFFFF_FFFF { compressed = take() ?? compressed }
                    if local == 0xFFFF_FFFF { local = take() ?? local }
                }
                field += 4 + length
            }
            let nameBytes = data.subdata(in: nameStart..<extraStart)
            let name = String(decoding: nameBytes, as: UTF8.self)
            entries.append(Entry(
                name: name, method: method, flags: flags, crc: crc,
                compressedSize: Int(clamping: compressed), size: Int(clamping: size), localHeaderOffset: Int(clamping: local)
            ))
            offset = next
        }
        return entries
    }

    /// Raw deflate, streamed, stopping as soon as the output passes `limit`.
    static func inflate(_ packed: Data, expected: Int, limit: Int) throws -> Data {
        var output = Data()
        output.reserveCapacity(min(expected, limit))
        let chunk = 64 * 1_024
        let destination = UnsafeMutablePointer<UInt8>.allocate(capacity: chunk)
        defer { destination.deallocate() }
        var stream = compression_stream(
            dst_ptr: destination, dst_size: chunk, src_ptr: UnsafePointer(destination), src_size: 0, state: nil
        )
        guard compression_stream_init(&stream, COMPRESSION_STREAM_DECODE, COMPRESSION_ZLIB) == COMPRESSION_STATUS_OK else {
            throw Failure.unreadable
        }
        defer { compression_stream_destroy(&stream) }
        try packed.withUnsafeBytes { (source: UnsafeRawBufferPointer) in
            guard let base = source.bindMemory(to: UInt8.self).baseAddress else { return }
            stream.src_ptr = base
            stream.src_size = packed.count
            while true {
                stream.dst_ptr = destination
                stream.dst_size = chunk
                let status = compression_stream_process(&stream, Int32(COMPRESSION_STREAM_FINALIZE.rawValue))
                let produced = chunk - stream.dst_size
                if produced > 0 { output.append(destination, count: produced) }
                guard output.count <= limit else { throw Failure.tooLarge }
                switch status {
                case COMPRESSION_STATUS_END: return
                case COMPRESSION_STATUS_OK:
                    // No progress with no input left: a truncated stream.
                    if produced == 0, stream.src_size == 0 { throw Failure.unreadable }
                default: throw Failure.unreadable
                }
            }
        }
        return output
    }
}

/// CRC-32 (IEEE), as zip stores it.
nonisolated package enum CRC32 {
    package static func checksum(_ data: Data) -> UInt32 {
        var crc = zlib.crc32(0, nil, 0)
        guard !data.isEmpty else { return UInt32(truncatingIfNeeded: crc) }
        data.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
            guard let base = bytes.bindMemory(to: Bytef.self).baseAddress else { return }
            var offset = 0
            let total = bytes.count
            let maxChunk = Int(uInt.max)
            while offset < total {
                let length = min(total - offset, maxChunk)
                crc = zlib.crc32(crc, base.advanced(by: offset), uInt(length))
                offset += length
            }
        }
        return UInt32(truncatingIfNeeded: crc)
    }
}

nonisolated extension Data {
    /// Whether `length` bytes at `offset` are inside the data, without overflowing on hostile
    /// offsets (a ZIP64 value clamped to `Int.max`).
    func fits(_ offset: Int, _ length: Int) -> Bool {
        offset >= 0 && length >= 0 && offset <= count && length <= count - offset
    }

    /// Little-endian reads at a zero-based offset; out of range reads as 0.
    func u16(at offset: Int) -> UInt16 {
        guard fits(offset, 2) else { return 0 }
        return UInt16(self[startIndex + offset]) | UInt16(self[startIndex + offset + 1]) << 8
    }

    func u32(at offset: Int) -> UInt32 {
        guard fits(offset, 4) else { return 0 }
        return UInt32(u16(at: offset)) | UInt32(u16(at: offset + 2)) << 16
    }

    func u64(at offset: Int) -> UInt64 {
        guard fits(offset, 8) else { return 0 }
        return UInt64(u32(at: offset)) | UInt64(u32(at: offset + 4)) << 32
    }
}
