import Foundation

// The catch-up a mention row's tap waits for (docs/research/comment-mentions-design.md §3 step 2).
extension MessagesEngine {
    /// Reads what the server has now, after the tap: the queue to its head (the card itself, an
    /// unsend, a block row), the block list, the settings record (Hide Media) and the history log
    /// (hidden marks). Each is a pass that began after the tap and ended in full: false when
    /// this device has no session, or any of them failed or stopped short (the tap then takes
    /// the chat path).
    func commentMentionCatchUp() async -> Bool {
        await boot()
        guard let token, session?.enrolled == true, store != nil else { return false }
        guard await drainQueue(), await syncBlocks(token: token), await syncSettings(), await readHistory() else { return false }
        // The session that read them is still this one.
        return self.token == token
    }
}
