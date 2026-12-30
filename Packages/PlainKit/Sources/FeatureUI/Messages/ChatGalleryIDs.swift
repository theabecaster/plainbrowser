import Synchronization

/// Compact `Int` ids for diffable snapshots. Entries are never removed, so an id is stable for the
/// table's lifetime.
nonisolated final class ChatGalleryIDs: Sendable {
    private let state = Mutex(State())

    init() {}

    /// The id for `string`, assigned on first sight.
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

    func string(for id: Int) -> String? {
        state.withLock { state in
            id > 0 && id <= state.strings.count ? state.strings[id - 1] : nil
        }
    }

    func existingID(for string: String) -> Int? {
        state.withLock { $0.byString[string] }
    }
}

fileprivate nonisolated struct State: Sendable {
    var byString: [String: Int] = [:]
    var strings: [String] = []
}
