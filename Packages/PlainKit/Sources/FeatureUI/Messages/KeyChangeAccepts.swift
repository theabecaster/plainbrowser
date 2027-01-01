/// Accept on a key change plays its `success` when the row shows settled, not on the tap
/// (docs/ui-motion.md §4.5). A row settled without an Accept here plays nothing.
struct KeyChangeAccepts<ID: Hashable> {
    private(set) var waiting: Set<ID> = []

    mutating func accept(_ id: ID) {
        waiting.insert(id)
    }

    /// `rows`: each key change row's id and whether it still waits for Accept. True when a row accepted
    /// here now shows settled.
    mutating func confirm(_ rows: [ID: Bool]) -> Bool {
        guard !waiting.isEmpty else { return false }
        let settled = waiting.filter { rows[$0] == false }
        waiting.subtract(settled)
        return !settled.isEmpty
    }
}
