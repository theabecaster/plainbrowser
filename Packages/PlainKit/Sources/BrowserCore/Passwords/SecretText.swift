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
    // Written once in init, zeroed in deinit, read-only in between: safe to share.
    private let storage: UnsafeMutableRawBufferPointer

    public init(utf8 bytes: some Collection<UInt8>) {
        storage = UnsafeMutableRawBufferPointer.allocate(byteCount: bytes.count, alignment: 1)
        storage.copyBytes(from: bytes)
    }

    public convenience init(_ text: String) {
        self.init(utf8: Array(text.utf8))
    }

    deinit {
        // Volatile writes: the optimizer may not drop them as dead stores before the free.
        if let base = storage.baseAddress {
            memset_s(base, storage.count, 0, storage.count)
        }
        storage.deallocate()
    }

    public var byteCount: Int { storage.count }
    public var isEmpty: Bool { storage.isEmpty }

    /// The bytes, for as long as `body` runs. Don't let them out.
    public func withBytes<Result>(_ body: (UnsafeRawBufferPointer) throws -> Result) rethrows -> Result {
        try body(UnsafeRawBufferPointer(storage))
    }

    /// The text itself: for the one fill call and the shown field, nowhere else. Nil when the
    /// bytes are not UTF-8 (a damaged item): never a best guess.
    public func reveal() -> String? {
        String(bytes: UnsafeRawBufferPointer(storage), encoding: .utf8)
    }
}

extension SecretText: Equatable {
    /// Constant time for equal lengths, so a comparison never tells how many bytes matched.
    public static func == (left: SecretText, right: SecretText) -> Bool {
        guard left.storage.count == right.storage.count else { return false }
        var difference: UInt8 = 0
        for index in 0..<left.storage.count {
            difference |= left.storage[index] ^ right.storage[index]
        }
        return difference == 0
    }
}

extension SecretText: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    public var description: String { "<secret>" }
    public var debugDescription: String { "<secret>" }
    public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }
}
