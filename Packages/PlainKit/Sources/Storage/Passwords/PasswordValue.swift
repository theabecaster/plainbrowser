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
/// The replaced password is kept one step back, so an Update the user regrets (a sign-in Plain
/// took for a success, a typo saved) can be undone from the Passwords screen.
struct PasswordValue {
    static let format: UInt8 = 0x01

    let password: SecretText
    let previous: (password: SecretText, replacedAt: Date)?

    init(password: SecretText, previous: (password: SecretText, replacedAt: Date)? = nil) {
        self.password = password
        self.previous = previous
    }

    /// The item's bytes. The caller empties them (`resetBytes`) once the Keychain has them.
    func encoded() -> Data {
        var data = Data([Self.format])
        Self.append(password, to: &data)
        if let previous {
            Self.append(previous.password, to: &data)
            let seconds = UInt64(max(0, previous.replacedAt.timeIntervalSince1970))
            withUnsafeBytes(of: seconds.bigEndian) { data.append(contentsOf: $0) }
        } else {
            data.append(contentsOf: [0, 0])
        }
        return data
    }

    private static func append(_ secret: SecretText, to data: inout Data) {
        precondition(secret.byteCount <= Int(UInt16.max))
        withUnsafeBytes(of: UInt16(secret.byteCount).bigEndian) { data.append(contentsOf: $0) }
        secret.withBytes { data.append(contentsOf: $0) }
    }

    /// Reads an item's bytes: `.newerFormat` for another format byte, `.damaged` for anything
    /// that is not exactly this layout (short, long, an empty password).
    init(decoding data: Data) throws(PasswordStoreError) {
        var reader = Reader(data: data)
        guard let format = reader.byte() else { throw .damaged }
        guard format == Self.format else { throw .newerFormat }
        guard let password = reader.secret(), !password.isEmpty else { throw .damaged }
        guard let previous = reader.secret() else { throw .damaged }
        if previous.isEmpty {
            self.previous = nil
        } else {
            guard let seconds = reader.seconds() else { throw .damaged }
            self.previous = (previous, Date(timeIntervalSince1970: TimeInterval(seconds)))
        }
        guard reader.isAtEnd else { throw .damaged }
        self.password = password
    }

    private struct Reader {
        let data: Data
        var offset = 0

        init(data: Data) {
            // A slice keeps its parent's indices: read from zero whatever was passed.
            self.data = data.startIndex == 0 ? data : Data(data)
        }

        var isAtEnd: Bool { offset == data.count }

        mutating func byte() -> UInt8? {
            guard offset < data.count else { return nil }
            defer { offset += 1 }
            return data[offset]
        }

        mutating func secret() -> SecretText? {
            guard let high = byte(), let low = byte() else { return nil }
            let count = Int(high) << 8 | Int(low)
            guard data.count - offset >= count else { return nil }
            defer { offset += count }
            return SecretText(utf8: data[offset..<offset + count])
        }

        mutating func seconds() -> UInt64? {
            guard data.count - offset >= 8 else { return nil }
            var value: UInt64 = 0
            for _ in 0..<8 {
                value = value << 8 | UInt64(data[offset])
                offset += 1
            }
            return value
        }
    }
}
