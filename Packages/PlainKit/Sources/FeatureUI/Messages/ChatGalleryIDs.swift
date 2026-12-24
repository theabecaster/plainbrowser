import Synchronization

/// First-seen interning table mapping gallery item string identifiers to compact `Int` values
/// (assigned from 1 upward) for diffable data source snapshots. Entries are never removed, so
/// assigned ids stay stable for the table's lifetime.
nonisolated final class ChatGalleryIDs: Sendable {
    private let state = Mutex(State())

    init() {}

    /// Returns the stable `Int` id for `string`, assigning the next id from 1 upward on first sight.
    func id(for string: String) -> Int {
        state.withLock { state in
            if let existing = state.byString[string] {
                return existing
            }
            state.strings.append(string)
            let id = state.strings.count
            state.byString[string] = id
            return id
        }
    }

    /// Returns the original `String` for an interned `id`, or `nil` if `id` has not been assigned.
    func string(for id: Int) -> String? {
        state.withLock { state in
            id > 0 && id <= state.strings.count ? state.strings[id - 1] : nil
        }
    }

    /// Returns the assigned `Int` id for `string` without interning it, or `nil` if unseen.
    func existingID(for string: String) -> Int? {
        state.withLock { $0.byString[string] }
    }
}

fileprivate nonisolated struct State: Sendable {
    var byString: [String: Int] = [:]
    var strings: [String] = []
}
