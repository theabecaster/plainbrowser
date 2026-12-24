import Foundation

// Concrete overloads of `Row`'s generic decoders for the fast-path types.
//
// `package` declarations cannot be `@inlinable` in a way the compiler uses: without library
// evolution, Swift 6.3 does not specialize a `package` generic in another module, so a call like
// `row[0] as Int64` from Storage ran the unspecialized generic and instantiated `Decoded<T>`
// metadata on every value (3 to 4 times slower than raw GRDB, whose accessors are public and
// `@inlinable`). These non-generic overloads win overload resolution, and each one calls the
// generic core inside this module, where it is specialized. Behavior is unchanged.

extension Row {
    @inline(__always)
    package func decode(_: Int64.Type, at index: Int) throws -> Int64 { try require(fast(Int64.self, at: index), at: index) }
    @inline(__always)
    package func decodeIfPresent(_: Int64.Type, at index: Int) throws -> Int64? { try optional(fast(Int64.self, at: index), at: index) }
    package subscript(_ index: Int) -> Int64 {
        do { return try decode(Int64.self, at: index) } catch { fatalError("\(error)") }
    }
    package subscript(_ index: Int) -> Int64? {
        do { return try decodeIfPresent(Int64.self, at: index) } catch { fatalError("\(error)") }
    }
    package subscript(_ name: String) -> Int64 {
        let index = columnIndexOrTrap(name)
        do { return try decode(Int64.self, at: index) } catch { fatalError("\(error)") }
    }
    package subscript(_ name: String) -> Int64? {
        guard let index = index(forColumn: name) else { return nil }
        do { return try decodeIfPresent(Int64.self, at: index) } catch { fatalError("\(error)") }
    }
}

extension Row {
    @inline(__always)
    package func decode(_: Int.Type, at index: Int) throws -> Int { try require(fast(Int.self, at: index), at: index) }
    @inline(__always)
    package func decodeIfPresent(_: Int.Type, at index: Int) throws -> Int? { try optional(fast(Int.self, at: index), at: index) }
    package subscript(_ index: Int) -> Int {
        do { return try decode(Int.self, at: index) } catch { fatalError("\(error)") }
    }
    package subscript(_ index: Int) -> Int? {
        do { return try decodeIfPresent(Int.self, at: index) } catch { fatalError("\(error)") }
    }
    package subscript(_ name: String) -> Int {
        let index = columnIndexOrTrap(name)
        do { return try decode(Int.self, at: index) } catch { fatalError("\(error)") }
    }
    package subscript(_ name: String) -> Int? {
        guard let index = index(forColumn: name) else { return nil }
        do { return try decodeIfPresent(Int.self, at: index) } catch { fatalError("\(error)") }
    }
}

extension Row {
    @inline(__always)
    package func decode(_: Double.Type, at index: Int) throws -> Double { try require(fast(Double.self, at: index), at: index) }
    @inline(__always)
    package func decodeIfPresent(_: Double.Type, at index: Int) throws -> Double? { try optional(fast(Double.self, at: index), at: index) }
    package subscript(_ index: Int) -> Double {
        do { return try decode(Double.self, at: index) } catch { fatalError("\(error)") }
    }
    package subscript(_ index: Int) -> Double? {
        do { return try decodeIfPresent(Double.self, at: index) } catch { fatalError("\(error)") }
    }
    package subscript(_ name: String) -> Double {
        let index = columnIndexOrTrap(name)
        do { return try decode(Double.self, at: index) } catch { fatalError("\(error)") }
    }
    package subscript(_ name: String) -> Double? {
        guard let index = index(forColumn: name) else { return nil }
        do { return try decodeIfPresent(Double.self, at: index) } catch { fatalError("\(error)") }
    }
}

extension Row {
    @inline(__always)
    package func decode(_: Bool.Type, at index: Int) throws -> Bool { try require(fast(Bool.self, at: index), at: index) }
    @inline(__always)
    package func decodeIfPresent(_: Bool.Type, at index: Int) throws -> Bool? { try optional(fast(Bool.self, at: index), at: index) }
    package subscript(_ index: Int) -> Bool {
        do { return try decode(Bool.self, at: index) } catch { fatalError("\(error)") }
    }
    package subscript(_ index: Int) -> Bool? {
        do { return try decodeIfPresent(Bool.self, at: index) } catch { fatalError("\(error)") }
    }
    package subscript(_ name: String) -> Bool {
        let index = columnIndexOrTrap(name)
        do { return try decode(Bool.self, at: index) } catch { fatalError("\(error)") }
    }
    package subscript(_ name: String) -> Bool? {
        guard let index = index(forColumn: name) else { return nil }
        do { return try decodeIfPresent(Bool.self, at: index) } catch { fatalError("\(error)") }
    }
}

extension Row {
    @inline(__always)
    package func decode(_: String.Type, at index: Int) throws -> String { try require(fast(String.self, at: index), at: index) }
    @inline(__always)
    package func decodeIfPresent(_: String.Type, at index: Int) throws -> String? { try optional(fast(String.self, at: index), at: index) }
    package subscript(_ index: Int) -> String {
        do { return try decode(String.self, at: index) } catch { fatalError("\(error)") }
    }
    package subscript(_ index: Int) -> String? {
        do { return try decodeIfPresent(String.self, at: index) } catch { fatalError("\(error)") }
    }
    package subscript(_ name: String) -> String {
        let index = columnIndexOrTrap(name)
        do { return try decode(String.self, at: index) } catch { fatalError("\(error)") }
    }
    package subscript(_ name: String) -> String? {
        guard let index = index(forColumn: name) else { return nil }
        do { return try decodeIfPresent(String.self, at: index) } catch { fatalError("\(error)") }
    }
}

extension Row {
    @inline(__always)
    package func decode(_: Data.Type, at index: Int) throws -> Data { try require(fast(Data.self, at: index), at: index) }
    @inline(__always)
    package func decodeIfPresent(_: Data.Type, at index: Int) throws -> Data? { try optional(fast(Data.self, at: index), at: index) }
    package subscript(_ index: Int) -> Data {
        do { return try decode(Data.self, at: index) } catch { fatalError("\(error)") }
    }
    package subscript(_ index: Int) -> Data? {
        do { return try decodeIfPresent(Data.self, at: index) } catch { fatalError("\(error)") }
    }
    package subscript(_ name: String) -> Data {
        let index = columnIndexOrTrap(name)
        do { return try decode(Data.self, at: index) } catch { fatalError("\(error)") }
    }
    package subscript(_ name: String) -> Data? {
        guard let index = index(forColumn: name) else { return nil }
        do { return try decodeIfPresent(Data.self, at: index) } catch { fatalError("\(error)") }
    }
}

extension Row {
    @inline(__always)
    package func decode(_: Date.Type, at index: Int) throws -> Date { try require(fast(Date.self, at: index), at: index) }
    @inline(__always)
    package func decodeIfPresent(_: Date.Type, at index: Int) throws -> Date? { try optional(fast(Date.self, at: index), at: index) }
    package subscript(_ index: Int) -> Date {
        do { return try decode(Date.self, at: index) } catch { fatalError("\(error)") }
    }
    package subscript(_ index: Int) -> Date? {
        do { return try decodeIfPresent(Date.self, at: index) } catch { fatalError("\(error)") }
    }
    package subscript(_ name: String) -> Date {
        let index = columnIndexOrTrap(name)
        do { return try decode(Date.self, at: index) } catch { fatalError("\(error)") }
    }
    package subscript(_ name: String) -> Date? {
        guard let index = index(forColumn: name) else { return nil }
        do { return try decodeIfPresent(Date.self, at: index) } catch { fatalError("\(error)") }
    }
}

extension Row {
    @inline(__always)
    package func decode(_: UUID.Type, at index: Int) throws -> UUID { try require(fast(UUID.self, at: index), at: index) }
    @inline(__always)
    package func decodeIfPresent(_: UUID.Type, at index: Int) throws -> UUID? { try optional(fast(UUID.self, at: index), at: index) }
    package subscript(_ index: Int) -> UUID {
        do { return try decode(UUID.self, at: index) } catch { fatalError("\(error)") }
    }
    package subscript(_ index: Int) -> UUID? {
        do { return try decodeIfPresent(UUID.self, at: index) } catch { fatalError("\(error)") }
    }
    package subscript(_ name: String) -> UUID {
        let index = columnIndexOrTrap(name)
        do { return try decode(UUID.self, at: index) } catch { fatalError("\(error)") }
    }
    package subscript(_ name: String) -> UUID? {
        guard let index = index(forColumn: name) else { return nil }
        do { return try decodeIfPresent(UUID.self, at: index) } catch { fatalError("\(error)") }
    }
}
