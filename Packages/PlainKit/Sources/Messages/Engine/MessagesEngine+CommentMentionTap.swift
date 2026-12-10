import Foundation

// The catch-up a mention row's tap waits for (docs/research/comment-mentions-design.md §3 step 2).
extension MessagesEngine {
    /// Reads what the server has now, after the tap: the queue to its head (the card itself, an
    /// unsend, a block row), the block list, the settings record (Hide Media) and the history log
    /// (hidden marks). False when this device has no session or the queue could not be read.
    func commentMentionCatchUp() async -> Bool {
        await boot()
        guard let token, session?.enrolled == true, store != nil else { return false }
        guard await drainQueue() else { return false }
        await syncBlocks(token: token)
        await syncSettings()
        await readHistory()
        return true
    }
}
