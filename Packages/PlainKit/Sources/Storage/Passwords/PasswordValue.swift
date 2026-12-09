import BrowserCore
import Foundation

/// What a saved login's Keychain item holds, and its bytes
/// (docs/research/passwords-design.md, "Where a password lives").
///
/// Bytes, not JSON: the password goes from the Keychain's data into a `SecretText` without ever
/// being a `String`.
///
///     0x01                      the format; anything else is a newer Plain's
///     u16  n, n bytes           the password, UTF-8
///     u16  m, m bytes           the password it replaced, or m = 0
///     u64  seconds since 1970   when it was replaced; present only when m > 0
///
/// Integers are big-endian. The replaced password is kept one step back, so an Update the user
/// regrets (a sign-in Plain took for a success, a typo saved) can be undone from the Passwords
/// screen. The format is also an attribute of the item (`PasswordKeychainRow.format`), where a
/// list can see it and a write can be made to depend on it.
struct PasswordValue {
    static let format: UInt8 = 0x01

    let password: SecretText
    let previous: (password: SecretText, replacedAt: Date)?

    /// Both passwords must be ones Plain keeps (`PasswordRules.canKeep`): the store checks
    /// before it makes a value.
    init(password: SecretText, previous: (password: SecretText, replacedAt: Date)? = nil) {
        precondition(PasswordRules.canKeep(password))
        precondition(previous.map { PasswordRules.canKeep($0.password) } ?? true)
        self.password = password
        self.previous = previous
    }

    /// The item's bytes, in one buffer of exactly their size that zeroes itself when its last
    /// holder lets go: Swift's, or the copy-free bridge the Keychain call holds. (A plain
    /// `Data` would grow by reallocating, keep short values inline and copy them when bridged,
    /// and leave each of those copies behind unwiped.)
    func encoded() -> Data {
        let count = 1 + 2 + password.byteCount + 2 + (previous.map { $0.password.byteCount + 8 } ?? 0)
        let buffer = UnsafeMutableRawBufferPointer.allocate(byteCount: count, alignment: 1)
        var offset = 0
        func put(_ bytes: some Collection<UInt8>) {
            UnsafeMutableRawBufferPointer(rebasing: buffer[offset...]).copyBytes(from: bytes)
            offset += bytes.count
        }
        func putSecret(_ secret: SecretText) {
            withUnsafeBytes(of: UInt16(secret.byteCount).bigEndian) { put($0) }
            secret.withBytes { put($0) }
        }
        put([Self.format])
        putSecret(password)
        if let previous {
            putSecret(previous.password)
            let interval = previous.replacedAt.timeIntervalSince1970
            // A date before 1970, or not a number, is written as 1970: never a trap.
            let seconds = interval.isFinite && interval > 0 ? UInt64(min(interval, 253_402_300_800)) : 0
            withUnsafeBytes(of: seconds.bigEndian) { put($0) }
        } else {
            put([0, 0])
        }
        precondition(offset == count)
        return Data(bytesNoCopy: buffer.baseAddress!, count: count, deallocator: .custom { pointer, length in
            memset_s(pointer, length, 0, length)
            pointer.deallocate()
        })
    }

    /// Reads an item's bytes: `.newerFormat` for another format byte, `.damaged` for anything
    /// that is not exactly this layout (short, long) or holds a password Plain would not have
    /// kept (empty, not text, past the limit).
    init(decoding data: Data) throws(PasswordStoreError) {
        var reader = Reader(data: data)
        guard let format = reader.byte() else { throw .damaged }
        guard format == Self.format else { throw .newerFormat }
        guard let password = reader.secret(), PasswordRules.canKeep(password) else { throw .damaged }
        guard let previous = reader.secret() else { throw .damaged }
        if previous.isEmpty {
            self.previous = nil
        } else {
            guard PasswordRules.canKeep(previous), let seconds = reader.seconds() else { throw .damaged }
            self.previous = (previous, Date(timeIntervalSince1970: TimeInterval(seconds)))
        }
        guard reader.isAtEnd else { throw .damaged }
        self.password = password
    }

    /// Reads in place, from wherever the data starts (a slice keeps its parent's indices).
    private struct Reader {
        let data: Data
        var offset: Data.Index

        init(data: Data) {
            self.data = data
            offset = data.startIndex
        }

        var isAtEnd: Bool { offset == data.endIndex }
        private var left: Int { data.endIndex - offset }

        mutating func byte() -> UInt8? {
            guard left >= 1 else { return nil }
            defer { offset += 1 }
            return data[offset]
        }

        mutating func secret() -> SecretText? {
            guard let high = byte(), let low = byte() else { return nil }
            let count = Int(high) << 8 | Int(low)
            guard left >= count else { return nil }
            defer { offset += count }
            return SecretText(utf8: data[offset..<offset + count])
        }

        mutating func seconds() -> UInt64? {
            guard left >= 8 else { return nil }
            var value: UInt64 = 0
            for _ in 0..<8 {
                value = value << 8 | UInt64(data[offset])
                offset += 1
            }
            return value
        }
    }
}
