import Foundation

/// The erase of this phone's Plain Team help log after a delete, one sequence per delete (review
/// r25), driven by `MessagesService`: every lease from before the delete ends and the help chats
/// close, once per delete; the file goes; the engine is told; then chats opened meanwhile may save
/// (`TeamLogStore.settle`). A step that cannot finish (the store unreadable, the file not
/// removable, the acknowledgement not stored, the settle not confirmed) answers `later`, and the
/// next step starts where it stopped: it never closes chats opened since, and a later "none" still
/// settles the delete it acknowledged.
@MainActor
public final class TeamEraseSequence {
    /// What one step does, given by the service for the account it runs for.
    public struct Actions {
        /// The engine's record of an erase owed.
        public var state: @Sendable () async -> TeamHelpEraseState
        /// Ends every lease from before the delete with this token (`TeamLogStore.owe`).
        public var owe: @Sendable (String) async -> Void
        /// Closes the help chats held open.
        public var close: @MainActor () -> Void
        /// Removes the file; true when it is gone.
        public var remove: @Sendable () async -> Bool
        /// Tells the engine the file is gone for this token.
        public var acknowledge: @Sendable (String) async -> Void
        /// Lets chats opened while this token was owed save (`TeamLogStore.settle`).
        public var settle: @Sendable (String) async -> Void

        public init(
            state: @escaping @Sendable () async -> TeamHelpEraseState, owe: @escaping @Sendable (String) async -> Void,
            close: @escaping @MainActor () -> Void, remove: @escaping @Sendable () async -> Bool,
            acknowledge: @escaping @Sendable (String) async -> Void, settle: @escaping @Sendable (String) async -> Void
        ) {
            self.state = state
            self.owe = owe
            self.close = close
            self.remove = remove
            self.acknowledge = acknowledge
            self.settle = settle
        }
    }

    /// Where a step left the erase: finished, go on now, or try again later.
    public enum Step: Equatable, Sendable { case done, next, later }

    /// The token whose chats were closed (once per delete).
    private var closed: String?
    /// The chats were closed by a delete's event before its token was read.
    private var closedEarly = false
    /// The token whose removal was acknowledged, and the one still to settle.
    private var acknowledged: String?
    private var unsettled: String?
    /// Counts delete events: a step that was suspended across one stops, and the next step reads
    /// the newer delete, so it never undoes that delete's bookkeeping (review r26).
    private var generation = 0

    public init() {}

    /// A delete's event: the chats close now, before the store is read (review r24); the step
    /// that reads its token does not close them again.
    public func deleted(close: @MainActor () -> Void) {
        generation += 1
        closedEarly = true
        close()
    }

    /// The account changed or signed out (review r27): a step under way stops, and the next
    /// account's erase starts from nothing.
    public func reset() {
        generation += 1
        closed = nil
        closedEarly = false
        acknowledged = nil
        unsettled = nil
    }

    /// One step of the erase.
    public func step(_ actions: Actions) async -> Step {
        let started = generation
        let state = await actions.state()
        // A delete came while the store was read: the next step reads it.
        guard generation == started else { return .next }
        switch state {
        case .unknown:
            // A read that failed is never "none" (review r23).
            return .later
        case .none:
            // A removal acknowledged earlier whose settle could not run settles now (review r25).
            // The bookkeeping is reset before the settle's wait, so a delete during it keeps its own.
            let token = unsettled
            unsettled = nil
            acknowledged = nil
            closedEarly = false
            if let token { await actions.settle(token) }
            return generation == started ? .done : .next
        case .owed(let token):
            // Every lease from before this delete ends; chats opened while it is owed keep theirs.
            await actions.owe(token)
            guard generation == started else { return .next }
            if closed != token {
                closed = token
                if closedEarly { closedEarly = false } else { actions.close() }
            }
            // A newer delete: the older one's waiting chats were from before it (`owe` dropped them).
            if unsettled != token { unsettled = nil }
            let removed = await actions.remove()
            guard generation == started else { return .next }
            guard removed else { return .later }
            await actions.acknowledge(token)
            guard generation == started else { return .next }
            // Read again now: none settles, a newer delete goes on. The same token again means the
            // acknowledgement was not stored: tried again later.
            let first = acknowledged != token
            acknowledged = token
            unsettled = token
            return first ? .next : .later
        }
    }
}
