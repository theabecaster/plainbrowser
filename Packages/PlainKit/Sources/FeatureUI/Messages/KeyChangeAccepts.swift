/// Accept on a key change plays its `success` when the row shows settled, not on the tap
/// (docs/ui-motion.md §4.5 and §6.5). The screen notes each row the user accepted and asks on
/// every new set of rows whether one has settled. A row settled without an Accept here (another of
/// the account's devices took it) plays nothing.
struct KeyChangeAccepts<ID: Hashable> {
    private(set) var waiting: Set<ID> = []

    mutating func accept(_ id: ID) {
        waiting.insert(id)
    }

    /// `rows`: each key change row's id and whether it still waits for Accept. True when a row
    /// accepted here now shows settled (once for any number of them); those stop waiting. It looks up
    /// only the rows accepted here, not every key change in the history.
    mutating func confirm(_ rows: [ID: Bool]) -> Bool {
        guard !waiting.isEmpty else { return false }
        let settled = waiting.filter { rows[$0] == false }
        waiting.subtract(settled)
        return !settled.isEmpty
    }
}
