import Foundation

/// A password in memory (docs/research/passwords-design.md, "Hygiene").
///
/// Its bytes live in one buffer that is zeroed when the last reference goes. It prints as
/// `<secret>` everywhere a value can be printed by accident (`print`, string interpolation,
/// `dump`, a debugger summary, a failed test's message), it is not `Codable`, and it compares in
/// constant time. The text comes out only through `reveal()`, at the one place that needs it.
/// What this can't do: a `String` made from it (by `reveal()`, or the one it was made from) is
/// Swift's to free, and is not zeroed.
public final class SecretText: @unchecked Sendable {
    // Written once in init, zeroed in deinit, read-only in between: safe to share. Every read
    // holds `self` until it is done (`withExtendedLifetime`): the buffer is a plain pointer, and
    // without that the last reference could be let go, and the bytes wiped, mid-read.
    private let storage: UnsafeMutableRawBufferPointer

    public init(utf8 bytes: some Collection<UInt8>) {
        storage = UnsafeMutableRawBufferPointer.allocate(byteCount: bytes.count, alignment: 1)
        storage.copyBytes(from: bytes)
    }

    public convenience init(_ text: String) {
        // Straight from the string's own bytes: no array of them in between to free unwiped.
        self.init(utf8: text.utf8)
    }

    deinit {
        // `memset_s` is never dropped as a dead store before the free.
        if let base = storage.baseAddress, storage.count > 0 {
            memset_s(base, storage.count, 0, storage.count)
        }
        storage.deallocate()
    }

    public var byteCount: Int { storage.count }
    public var isEmpty: Bool { storage.isEmpty }

    /// The bytes, for as long as `body` runs. Don't let them out.
    public func withBytes<Result>(_ body: (UnsafeRawBufferPointer) throws -> Result) rethrows -> Result {
        try withExtendedLifetime(self) { try body(UnsafeRawBufferPointer(storage)) }
    }

    /// Whether the bytes are text at all. Checked in place: no `String` is made to find out.
    public var isValidUTF8: Bool {
        withBytes { bytes in
            var iterator = bytes.makeIterator()
            var decoder = UTF8()
            while true {
                switch decoder.decode(&iterator) {
                case .scalarValue: continue
                case .emptyInput: return true
                case .error: return false
                }
            }
        }
    }

    /// The text itself: for the one fill call and the shown field, nowhere else. Nil when the
    /// bytes are not UTF-8 (a damaged item): never a best guess.
    public func reveal() -> String? {
        withBytes { String(bytes: $0, encoding: .utf8) }
    }
}

extension SecretText: Equatable {
    /// Constant time for equal lengths (`timingsafe_bcmp`), so a comparison never tells how
    /// many bytes matched.
    public static func == (left: SecretText, right: SecretText) -> Bool {
        left.withBytes { one in
            right.withBytes { other in
                guard one.count == other.count else { return false }
                guard let first = one.baseAddress, let second = other.baseAddress, one.count > 0 else { return true }
                return timingsafe_bcmp(first, second, one.count) == 0
            }
        }
    }
}

extension SecretText: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    public var description: String { "<secret>" }
    public var debugDescription: String { "<secret>" }
    public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }
}
