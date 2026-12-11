/// Accept on a key change plays its `success` when the engine has settled the row, not on the tap
/// (docs/ui-motion.md §4.5 and §6.5: an outcome after a wait plays when it shows). The screen
/// notes each row the user accepted, and asks on every new set of rows whether one of them now
/// shows settled. A row that settles without an Accept here (another of the account's devices
/// took it) plays nothing; a row still pending, or not on screen yet, keeps waiting.
struct KeyChangeAccepts<ID: Hashable> {
    private(set) var waiting: Set<ID> = []

    mutating func accept(_ id: ID) {
        waiting.insert(id)
    }

    /// `rows`: each key change row's id and whether it still waits for Accept. true when a row
    /// accepted here now shows settled (once for any number of them); those stop waiting. Only
    /// the rows accepted here are looked up: a message that comes in costs what is waiting, not
    /// every key change the loaded history holds (Codex review on 9931d0444).
    mutating func confirm(_ rows: [ID: Bool]) -> Bool {
        guard !waiting.isEmpty else { return false }
        let settled = waiting.filter { rows[$0] == false }
        waiting.subtract(settled)
        return !settled.isEmpty
    }
}
