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
        return await withSession(orElse: false) {
            guard let s = self.scope, let token = s.token, s.stored?.enrolled == true, let startStore = s.store else { return false }
            let drained = await self.drainQueue()
            guard drained else { return false }
            let blocksSynced = await self.syncBlocks(token: token)
            guard blocksSynced else { return false }
            let settingsSynced = await self.syncSettings()
            guard settingsSynced else { return false }
            let historyRead = await self.readHistory()
            guard historyRead else { return false }
            // The session that read them is still this one.
            return s.live && s.token == token && startStore.sameLease(s.store)
        }
    }
}
