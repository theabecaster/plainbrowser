import BrowserCore
import Foundation
import Messages
import Observation
import PerfSignposts

/// The account's Notices in the app (docs/research/mod-notices-design.md §4; api §12b): the list
/// the Passport's row and the Notices screen show, the toast at the next open, the appeals and
/// the banned Passport's appeal. One per process, made with Messages; nothing runs at launch: the
/// list is read when Plain becomes active with a session.
///
/// **An entry is drawn only once the server agreed it was shown** at that revision (`seen`):
/// the appeal window starts when the person could first read it, never at a background read,
/// and no toast shows for an entry the operator just retracted. So `shown` holds what may be
/// drawn; the rest waits for its acknowledgment.
@MainActor
@Observable
public final class NoticesCenter {
    public enum Availability: Equatable, Sendable {
        /// Not read yet (or signed out).
        case unknown
        case available
        /// The server has no Notices (`404`): an old server, or the routes are off. Nothing shows.
        case unavailable
    }

    /// The screen's one line when its read or an acknowledgment did not go through.
    public enum Line: Equatable, Sendable { case offline, couldNotLoad }

    /// An appeal's field, while it is open.
    public enum AppealState: Equatable, Sendable {
        case editing
        case sending
        case failed(AppealFailure)
    }

    public enum AppealFailure: Equatable, Sendable {
        case offline, couldNotSend
        /// The server's limit: try again after this moment.
        case limited(until: Date)
    }

    public private(set) var availability: Availability = .unknown
    /// In the server's order (the standing ban, waiting appeals, unseen, the rest).
    public private(set) var notices: [ModerationNotice] = []
    public private(set) var next: String?
    /// The server's count of unseen entries, from the first page (`unseen`).
    @ObservationIgnored private var unseenTotal = 0
    /// Toasts owed to a later open, gravest first. One the server agreed to that could not show
    /// then (a sheet came up, or Plain left the front, while the server answered) shows at the
    /// next free moment; each goes once Notices or the ban notice has shown its entry (never told
    /// twice). Kept across a quit too (`pendingKey`): the server counted the entry seen when it
    /// answered, so a toast lost with the process would never come again. A claim under way, and
    /// a row's acknowledgment under way, keep theirs here too, at the revision they send: an
    /// answer lost to a closed screen or a quit may still have counted it seen.
    @ObservationIgnored private var kept: [Toast] = []
    /// The toast a later open checks first.
    public var heldToast: Toast? { kept.first }
    /// Every toast owed to a later open (tests).
    var keptToasts: [Toast] { kept }
    /// How long rows coming on screen gather before one acknowledgment goes for them (tests: none).
    @ObservationIgnored var askDelay: Duration = .milliseconds(50)
    /// The first page was read in this open, and the last read of it did not fail: the list is
    /// evidence of what stands now. A failed read leaves an older list, which is not.
    @ObservationIgnored private var listFresh = false
    /// Entries held past the first page through a read again (their appeal field is open) that
    /// no page or answer has confirmed since: nothing (a toast) trusts what they say.
    @ObservationIgnored private var heldPast: Set<String> = []
    /// The same entries by place: under the first page, not where their own page puts them,
    /// until that page loads (an answer for one alone confirms it but does not move it).
    @ObservationIgnored private var outOfPlace: Set<String> = []
    /// Entries an answer wrote since the read under way began (reads run one at a time).
    @ObservationIgnored private var answeredDuringRead: Set<String> = []
    /// The tick each appeal's latest send started at: an older answer never closes its field.
    @ObservationIgnored private var sendStarted: [String: Int] = [:]
    /// When Notices or the ban notice drew each entry at each revision (`toldAt`), on the
    /// `toldTick` count: a claim under way then is not kept for a later open. By revision: an
    /// older revision drawn never stands for a newer one.
    @ObservationIgnored private var toldTick = 0
    /// Notices or the ban notice drew these entries: the shell takes its notice toast away if it
    /// tells one of them, so nothing says it twice on screen.
    @ObservationIgnored public var onTold: ((Set<ModerationNotice.Key>) -> Void)?
    /// The account's session ended (`reset`): the shell takes down the toast it shows for it.
    @ObservationIgnored public var onReset: (() -> Void)?
    @ObservationIgnored private var toldAt: [ModerationNotice.Key: Int] = [:]
    public private(set) var isLoadingMore = false
    /// Under way: the first read, or acknowledging what the screen is about to draw.
    public private(set) var isWorking = false
    public private(set) var line: Line?
    /// Open appeal fields by entry id.
    public private(set) var appeals: [String: AppealState] = [:]
    /// What the person has written, by entry id: kept through a failure, a change of decision and
    /// a closed field, until it is sent.
    public var drafts: [String: String] = [:]
    /// The appeal field that has the keyboard on a Notices screen: which screen, which entry. A row
    /// that turns into a placeholder (a push changed its decision while the person typed) takes
    /// the keyboard back when it returns, on that screen only: a placeholder scrolled away, the
    /// screen closing or a sign-out end it. The banned Passport's field is no screen's.
    public struct TypingIn: Equatable, Sendable {
        public var screen: UUID
        public var id: String
        public init(screen: UUID, id: String) {
            self.screen = screen
            self.id = id
        }
    }
    @ObservationIgnored public var typingIn: TypingIn?
    /// The words of an appeal just sent, shown by its field while the field closes.
    public private(set) var sentWords: [String: String] = [:]
    /// Entries whose appeal this screen just sent: "Appeal sent" lands on them.
    public private(set) var justSent: Set<String> = []
    /// Revisions this app acknowledged.
    public private(set) var acknowledged: Set<ModerationNotice.Key> = []

    @ObservationIgnored private let client: NoticesClient
    @ObservationIgnored private let isOnline: @MainActor () -> Bool
    @ObservationIgnored private let now: () -> Date
    /// Where a toast not yet shown is kept across a quit (nil: in memory only).
    @ObservationIgnored private let defaults: UserDefaults?
    static let pendingKey = "notices.pendingToasts"
    @ObservationIgnored private var lastRead: Date?
    @ObservationIgnored private var reading: Task<Void, Never>?
    @ObservationIgnored private var readingID = 0
    /// A forced refresh came while a read ran: that read reads once more before it ends.
    @ObservationIgnored private var rereadOwed = false
    /// A toast is being claimed (one at a time).
    @ObservationIgnored private var claiming = false
    /// Counts claims: only the claim that set `claiming` clears it.
    @ObservationIgnored private var claimID = 0
    /// The last page could not load: its row offers Try Again instead of a spinner.
    public private(set) var pageFailed = false
    /// One toast per open (design §7): set when one was offered in this activation.
    @ObservationIgnored private var toldThisOpen = false
    /// Bumped by `reset` and by a server without Notices, so an answer still on its way is
    /// dropped.
    @ObservationIgnored public private(set) var generation = 0
    /// The account's session: bumped by `reset` only. A toast is kept for it, so one owed to
    /// this account survives Notices going off and on, and never shows for another account.
    @ObservationIgnored private var session = 0
    /// Every request takes the next tick as it starts (`written`: the last request that wrote each
    /// entry). Answers about one revision are reconciled so they only move forward (`reconciled`);
    /// the ticks keep removals from being undone by an older read.
    @ObservationIgnored private var tick = 0
    @ObservationIgnored private var written: [String: Int] = [:]
    /// Entries an answer removed (retracted, gone), by the tick of that answer: an older read
    /// never brings them back.
    @ObservationIgnored private var removedAt: [String: Int] = [:]
    /// When the first page this list shows was asked for: an entry it left out is not put back by
    /// an answer to a request that started before it (a late acknowledgment of a retracted one).
    @ObservationIgnored private var listedAt = 0
    /// Entries a surface draws now (a row in Notices, the banned Passport's ban), by how many.
    @ObservationIgnored private var rowsShown: [String: Int] = [:]
    /// Bumped by each first-page read: a later page of an older list is dropped.
    /// Which read of the list the pages follow. Observed: the list's end asks for its next page
    /// again when a read replaces the list (a page asked before is dropped), even when the new
    /// first page is the same as the old.
    private var listEpoch = 0
    public var pagesOf: Int { listEpoch }
    /// The page under way: the list it was asked of, and which call it is.
    @ObservationIgnored private var paging: (task: Task<Void, Never>, epoch: Int, id: Int)?
    @ObservationIgnored private var pagingID = 0
    /// The cursors this list's pages were asked with (a new first page starts it again).
    @ObservationIgnored private var pagesAsked: Set<String> = []
    /// Tests only: a page about to wait for a read under way.
    @ObservationIgnored var waitsForRead: (() -> Void)?
    /// The account push's tap came before Plain became active, and when: the open about to
    /// begin shows Notices, so it takes no toast. A tap whose activation never came within the
    /// open's wait (`NotificationChoices.openWait`) is forgotten.
    @ObservationIgnored private var tapOpensNext: Date?
    /// The server's limit, by entry, until it lifts: Cancel and reopening never get around it.
    @ObservationIgnored private var limitedUntil: [String: Date] = [:]
    /// The decision each open field was written against (its phase and revision): a send names
    /// it, so a draft never moves to a newer decision without the server saying so (`409 changed`).
    @ObservationIgnored private var targets: [String: (phase: String, rev: Int)] = [:]
    /// Entries the screen asked to acknowledge as they came on screen, sent together.
    @ObservationIgnored private var asked: Set<String> = []
    @ObservationIgnored private var asking: Task<Void, Never>?
    /// Counts calls: only the call under way clears `asking`.
    @ObservationIgnored private var askingID = 0
    /// Placeholders on screen now, by entry id.
    @ObservationIgnored private var onScreen: Set<String> = []
    @ObservationIgnored private var limitTasks: [String: Task<Void, Never>] = [:]

    public init(
        client: NoticesClient, isOnline: @escaping @MainActor () -> Bool = { true }, now: @escaping () -> Date = { Date() },
        defaults: UserDefaults? = nil
    ) {
        self.client = client
        self.isOnline = isOnline
        self.now = now
        self.defaults = defaults
        // Toasts claimed before a quit and never shown: a later open's, once the server says the
        // entry still stands and was seen (`stillStands`).
        kept = (defaults?.array(forKey: Self.pendingKey) as? [[String: Any]] ?? []).compactMap(Toast.init(saved:))
    }

    // MARK: What shows

    /// The Passport's Notices row, and anything else of Notices, shows only while the server has
    /// them and the account has an entry (design §4: no row, no empty state, for the 99%).
    public var showsRow: Bool { availability == .available && !notices.isEmpty }

    /// The entries that may be drawn: seen by the server, or acknowledged by this app.
    public var shown: [ModerationNotice] {
        notices.filter { $0.seen || acknowledged.contains($0.key) }
    }

    public func isDrawable(_ notice: ModerationNotice) -> Bool { notice.seen || acknowledged.contains(notice.key) }

    /// Entries still waiting for their acknowledgment.
    public var unacknowledged: [ModerationNotice] {
        notices.filter { !$0.seen && !acknowledged.contains($0.key) }
    }

    /// The standing ban's entry, once it may be drawn.
    public var ban: ModerationNotice? {
        guard availability == .available else { return nil }
        return shown.first { $0.kind == .ban && $0.state == .active }
    }

    /// Entries other than the standing ban (the banned Passport lists them under its notice).
    public var others: [ModerationNotice] {
        guard availability == .available else { return [] }
        return notices.filter { !($0.kind == .ban && $0.state == .active) }
    }

    public func notice(_ id: String) -> ModerationNotice? { notices.first { $0.id == id } }

    // MARK: Reading

    /// Plain became active with a session: read the list once (design §7: "each activation reads
    /// once") and allow one toast.
    public func becameActive() async {
        beginOpen()
        await refresh(force: true)
    }

    /// A new open: one toast may show again. Only an activation calls it, never an account change.
    public func beginOpen() {
        toldThisOpen = tapOpensNext.map { now().timeIntervalSince($0) <= Double(NotificationChoices.openWait) } ?? false
        tapOpensNext = nil
        // What was read before this open may have changed since.
        listFresh = false
    }

    /// This open already shows Notices (the account push's tap): no toast on top of it.
    public func noToastThisOpen() { toldThisOpen = true }

    /// The account push was tapped: from now on no toast in this open. `active` is whether
    /// Plain was already in front; when it was not, the open it is about to begin takes none
    /// either (its activation can come after the tap).
    public func notificationTapped(active: Bool) {
        toldThisOpen = true
        tapOpensNext = active ? nil : now()
    }

    /// Where the account update's tap opens the Passport.
    public enum NotificationOpen: Equatable, Sendable {
        /// Notices: offline or a passing failure too, with its Try Again.
        case notices
        /// The Passport alone: a server without Notices.
        case passport
    }

    /// The account update's tap: no toast over Notices, the list read, then where the Passport
    /// opens. Nil when another tap took over while the list was read (the caller's task was
    /// cancelled, say for a conversation's notification): nothing opens over what it showed.
    public func openFromNotification() async -> NotificationOpen? {
        noToastThisOpen()
        let session = self.session
        await refresh(force: true)
        // A sign-out meanwhile: nothing of that account opens (a server without Notices still
        // opens the Passport).
        guard !Task.isCancelled, session == self.session else { return nil }
        return availability == .unavailable ? .passport : .notices
    }

    /// Reads the first page; inside the app (the Passport, the screen) at most every 30 s.
    /// `force` reads anyway (an activation, Try Again, a push).
    public func refresh(force: Bool = false) async {
        // One read at a time: a caller that comes while one runs takes its answer. A forced one
        // (a push, a ban, Try Again) may know of a change that read was asked too early to see:
        // the read under way then reads once more before it ends, one more read for every forced
        // caller that came meanwhile. Whoever waits on it (a page asked meanwhile too) waits for
        // that one as well.
        if let reading {
            if force { rereadOwed = true }
            await reading.value
            return
        }
        if !force, let lastRead, now().timeIntervalSince(lastRead) < FixedChoices.noticesRefreshInterval { return }
        let generation = self.generation
        readingID += 1
        let mine = readingID
        let task = Task {
            repeat {
                rereadOwed = false
                await read()
            } while rereadOwed && generation == self.generation && !Task.isCancelled
            // Cleared as it ends, in the same step: a caller after this starts its own read.
            if readingID == mine { reading = nil }
        }
        reading = task
        await task.value
    }

    private func read() async {
        let generation = self.generation
        let interval = Signposts.signposter.beginInterval(Signposts.noticesLoad)
        defer { Signposts.signposter.endInterval(Signposts.noticesLoad, interval) }
        if notices.isEmpty { isWorking = true }
        defer { if generation == self.generation { isWorking = false } }
        let started = nextTick()
        listEpoch += 1
        let epoch = listEpoch
        answeredDuringRead = []
        var open: [String] = []
        var reading: [String] = []
        do {
            let page = try await client.list()
            guard generation == self.generation, epoch == listEpoch else { return }
            lastRead = now()
            listFresh = true
            availability = .available
            let fresh = page.notices.compactMap { merged($0, at: started) }
            let freshIDs = Set(fresh.map(\.id))
            // An entry past the first page with its appeal field open (being written, being
            // sent, or after a failure) stays on screen under it: a push while the person writes
            // or sends never takes the field away. Until the server answers for it, the entry is
            // not trusted (`heldPast`). The server is asked about it alone, below, unless it is
            // being sent: its send's answer settles it.
            let held = notices.filter { !freshIDs.contains($0.id) && appeals[$0.id] != nil }.map(\.id)
            // An entry past the first page that an answer wrote while this read ran (an appeal
            // sent, its field closed since) is newer than the page: it stays, trusted, in its
            // place until its page loads.
            let newer = notices.filter { !freshIDs.contains($0.id) && appeals[$0.id] == nil && answeredDuringRead.contains($0.id) }
                .map(\.id)
            // An entry past the first page that the person is reading (in view) stays in its
            // place while more pages follow, untrusted: a push while they read far down the list
            // never takes the row away. The pages down to it are read again below (one read a
            // page, not one a row), which puts it back in its place or shows it is gone.
            reading = page.next == nil ? [] : notices.filter {
                !freshIDs.contains($0.id) && appeals[$0.id] == nil && !newer.contains($0.id) && rowsShown[$0.id] != nil
            }.map(\.id)
            let kept = held + reading
            open = held.filter { appeals[$0] != .sending }
            notices = fresh + notices.filter { kept.contains($0.id) || newer.contains($0.id) }
            listedAt = started
            heldPast = Set(kept)
            outOfPlace = Set(kept).union(newer)
            next = page.next
            pagesAsked = []
            // A new first page: an earlier page's failure is not this list's.
            pageFailed = false
            unseenTotal = page.unseen
            // Placeholders on screen that a failed acknowledgment left: asked again, and the
            // line (with Try Again) stays until they are.
            let stuck = line == nil ? [] : unacknowledged.filter { onScreen.contains($0.id) }
            if stuck.isEmpty {
                line = nil
            } else {
                asked.formUnion(stuck.map(\.id))
                askSoon()
            }
            pruneAppeals()
        } catch {
            guard generation == self.generation, !Task.isCancelled else { return }
            listFresh = false
            handle(error, line: true)
        }
        // Each open field's entry as the server has it now: one that moved on closes its field;
        // one the server no longer lists leaves the screen, its field closed and its words kept
        // (Notices turned off between the two calls looks the same, and loses nothing). No
        // answer keeps the row, still untrusted.
        for id in open {
            let asked = nextTick()
            do {
                let entry = try await client.one(id)
                guard generation == self.generation else { return }
                put(entry, at: asked)
                heldPast.remove(id)
            } catch {
                guard generation == self.generation else { return }
                // Gone, unless a later request wrote the entry meanwhile (an acknowledgment that
                // confirmed it); an earlier answer arriving after never brings it back.
                if error == .notFound, appeals[id] != .sending, (sendStarted[id] ?? 0) < asked, (written[id] ?? 0) <= asked {
                    notices.removeAll { $0.id == id }
                    appeals[id] = nil
                    heldPast.remove(id)
                    outOfPlace.remove(id)
                    removedAt[id] = asked
                    written[id] = nil
                }
            }
            pruneAppeals()
        }
        // The rows being read past the first page: the pages down to them, again. Each page that
        // holds one puts it back in its place; one no page holds once the list ends is gone.
        var unresolved = Set(reading)
        while !unresolved.isEmpty, let cursor = next, generation == self.generation, epoch == listEpoch, !pageFailed {
            await page(before: cursor, epoch: epoch)
            unresolved.formIntersection(outOfPlace)
        }
        if next == nil, generation == self.generation, epoch == listEpoch {
            for id in unresolved where appeals[id] == nil && (written[id] ?? 0) <= started {
                notices.removeAll { $0.id == id }
                heldPast.remove(id)
                outOfPlace.remove(id)
                removedAt[id] = started
                written[id] = nil
            }
        }
    }

    /// Appeals open on entries that moved on lose their field (their draft stays). An entry no
    /// page read so far holds, while more pages follow, says nothing of itself: its field stays
    /// for when its page loads again (a read again brings the first page only), so a push while
    /// the person writes far down the list never closes what they write.
    /// A new decision not acknowledged yet (a hold that became a removal while the person writes)
    /// keeps its field too: its window opens once its row is drawn, and Send, until then off,
    /// meets the server's `changed` with the words kept.
    private func pruneAppeals() {
        appeals = appeals.filter { id, state in
            if state == .sending { return true }
            if let entry = notice(id) {
                if !entry.seen, entry.state == .active, entry.appeal == nil, entry.kind != .report { return true }
                return entry.canAppeal
            }
            return next != nil
        }
    }

    /// The next page, as the list scrolls to its end. A read of the list under way goes first:
    /// its first page and cursor replace the list, so a page asked with the old cursor would
    /// add to a list that is gone.
    public func loadMore() async {
        while true {
            // Every read under way, with the once-more a forced caller asked of it.
            var waited = -1
            while let reading, readingID != waited {
                waited = readingID
                waitsForRead?()
                await reading.value
            }
            // A page asked of a list a read has since replaced ends first (its answer is
            // dropped); then everything is looked at again, as a read may have begun meanwhile.
            guard let old = paging, old.epoch != listEpoch else { break }
            await old.task.value
        }
        // From here to the page's start nothing waits: its cursor and its list are of one read.
        guard !Task.isCancelled else { return }
        // This list's page is already under way: its end is this call's.
        if let current = paging {
            await current.task.value
            return
        }
        guard let cursor = next else { return }
        pagingID &+= 1
        let id = pagingID
        let epoch = listEpoch
        let task = Task { [weak self] in
            await self?.page(before: cursor, epoch: epoch)
            guard let self, self.paging?.id == id else { return }
            self.paging = nil
        }
        paging = (task, epoch, id)
        await task.value
    }

    /// One page after `cursor`, for the list read at `epoch`.
    private func page(before cursor: String, epoch: Int) async {
        let generation = self.generation
        let started = nextTick()
        isLoadingMore = true
        defer { if generation == self.generation { isLoadingMore = false } }
        do {
            let page = try await client.list(before: cursor)
            guard generation == self.generation, epoch == listEpoch else { return }
            pageFailed = false
            // An entry held past the first page that this page holds takes its place in the
            // page, as the page has it.
            let replaced = outOfPlace.intersection(page.notices.map(\.id))
            let known = Set(notices.map(\.id)).subtracting(replaced)
            let arriving = page.notices.filter { !known.contains($0.id) }.compactMap { merged($0, at: started) }
            // An entry already shown that this page also holds (it moved down the order, say an
            // answered appeal): its newer word is taken in its place, not dropped.
            for incoming in page.notices where known.contains(incoming.id) {
                if let index = notices.firstIndex(where: { $0.id == incoming.id }), let now = merged(incoming, at: started) {
                    notices[index] = now
                }
            }
            notices.removeAll { replaced.contains($0.id) }
            heldPast.subtract(replaced)
            outOfPlace.subtract(replaced)
            notices += arriving
            // A page that brought nothing new and points back to a page this list already asked
            // (itself, or A to B to A) goes nowhere: Try Again, rather than asking forever.
            pagesAsked.insert(cursor)
            if arriving.isEmpty, let after = page.next, pagesAsked.contains(after) { pageFailed = true }
            next = page.next
            pruneAppeals()
        } catch {
            // A page of an older list (the list was read again meanwhile) says nothing of this one.
            guard generation == self.generation, epoch == listEpoch, !Task.isCancelled else { return }
            if case .unavailable = error { handle(error, line: false) } else { pageFailed = true }
        }
    }

    /// Signed out, or another account: everything goes.
    public func reset() {
        generation += 1
        session += 1
        reading?.cancel()
        reading = nil
        rereadOwed = false
        availability = .unknown
        notices = []
        next = nil
        pagesAsked = []
        unseenTotal = 0
        setKept([])
        heldPast = []
        outOfPlace = []
        answeredDuringRead = []
        typingIn = nil
        tapOpensNext = nil
        sendStarted = [:]
        listFresh = false
        toldAt = [:]
        onTold = nil
        let ended = onReset
        onReset = nil
        ended?()
        line = nil
        appeals = [:]
        drafts = [:]
        justSent = []
        sentWords = [:]
        acknowledged = []
        targets = [:]
        written = [:]
        removedAt = [:]
        listedAt = 0
        limitedUntil = [:]
        listEpoch += 1
        asked = []
        onScreen = []
        // Rows of the account that left: a late callback from one finds nothing to undo.
        rowsShown = [:]
        asking?.cancel()
        asking = nil
        askingID &+= 1
        limitTasks.values.forEach { $0.cancel() }
        limitTasks = [:]
        lastRead = nil
        isWorking = false
        isLoadingMore = false
        pageFailed = false
        claiming = false
    }

    // MARK: Acknowledging

    /// Acknowledges every entry not yet acknowledged, so the screen may draw it (design §4:
    /// "Opening Notices acknowledges the entries on screen"). True when nothing is left waiting.
    @discardableResult
    public func acknowledgeAll() async -> Bool {
        let waiting = unacknowledged
        guard !waiting.isEmpty else { return true }
        if shown.isEmpty { isWorking = true }
        defer { isWorking = false }
        return await acknowledge(waiting)
    }

    /// The screen drew a placeholder for this entry (it came on screen): acknowledge it, with the
    /// others that arrive in the same moment, then draw it (design §4: "the entries on screen").
    public func entryAppeared(_ notice: ModerationNotice) {
        guard !isDrawable(notice) else { return }
        onScreen.insert(notice.id)
        asked.insert(notice.id)
        askSoon()
    }

    /// One call for the rows asked for since the last one.
    private func askSoon() {
        guard asking == nil, !asked.isEmpty else { return }
        askingID &+= 1
        let mine = askingID
        asking = Task { [weak self] in
            // One frame's worth of rows arrive together; one call for them.
            try? await Task.sleep(for: self?.askDelay ?? .zero)
            guard let self, !Task.isCancelled else { return }
            let ids = self.asked
            self.asked = []
            // Only what is still on screen: a row scrolled away or a screen closed meanwhile
            // was never read. By entry, at the revision held now: a read that moved one on
            // meanwhile keeps its placeholder up, and the newer revision is what will be drawn.
            let entries = self.notices.filter { ids.contains($0.id) && self.onScreen.contains($0.id) && !self.isDrawable($0) }
            if !entries.isEmpty { await self.acknowledge(entries, stillShown: { [weak self] in self?.onScreen.contains($0) ?? false }) }
            // Only this call's own end: a screen closed and opened again meanwhile has its own.
            guard self.askingID == mine else { return }
            self.asking = nil
            // Rows that came on screen while it was asked: their own call.
            if !Task.isCancelled { self.askSoon() }
        }
    }

    /// A drawn entry came into view (a row in Notices, the banned Passport's ban).
    public func rowAppeared(_ id: String) { rowsShown[id, default: 0] += 1 }

    /// A drawn entry left the view.
    public func rowDisappeared(_ id: String) {
        guard let n = rowsShown[id] else { return }
        rowsShown[id] = n > 1 ? n - 1 : nil
    }

    /// Someone can see this entry now: drawn in view, or its placeholder on screen.
    private func isShown(_ id: String) -> Bool { rowsShown[id] != nil || onScreen.contains(id) }

    /// A placeholder left the screen before its entry was acknowledged. `screen` is the Notices
    /// screen it was on.
    public func entryDisappeared(_ id: String, on screen: UUID? = nil) {
        onScreen.remove(id)
        asked.remove(id)
        // A placeholder scrolled away before it was shown: its row no longer takes the keyboard
        // back (one shown already is the row replacing it, which does). Only on its own screen.
        if typingIn == screen.map({ TypingIn(screen: $0, id: id) }), let entry = notice(id), !isDrawable(entry) {
            typingIn = nil
        }
    }

    /// The screen closed: nothing it asked for and did not draw is acknowledged. `screen` is the
    /// Notices screen that closed: the keyboard's place on another screen stays.
    public func screenClosed(_ screen: UUID? = nil) {
        onScreen = []
        asked = []
        if typingIn?.screen == screen { typingIn = nil }
        asking?.cancel()
        asking = nil
        askingID &+= 1
    }

    /// Try Again: the placeholders on screen are asked for again.
    public func retryOnScreen() async {
        let entries = unacknowledged.filter { onScreen.contains($0.id) }
        if !entries.isEmpty { await acknowledge(entries, stillShown: { [weak self] in self?.onScreen.contains($0) ?? false }) }
    }

    /// Waits for the acknowledgment under way, if any (the open's signpost ends with it).
    public func settled() async {
        await asking?.value
    }

    /// Sends `seen` for these entries at their revisions (50 a call), takes what comes back, and
    /// acknowledges a newer revision in turn (at most `noticesSeenRounds`). An entry the answer
    /// leaves out was retracted: it goes.
    ///
    /// `asking` hears each batch just before it goes (a toast's claim keeps the revision it may
    /// spend). Without it, the screen is acknowledging what it is about to draw: each entry that
    /// deserves a toast keeps one, at the revision sent, until its row is drawn (`told`). An
    /// answer lost to a closed screen or a quit may still have counted it seen, and a later open
    /// then owes its toast.
    ///
    /// `stillShown`: whether an entry asked for can still be seen (a list row still on screen,
    /// `entryDisappeared`; the toast still free to show). Each batch and each round sends only
    /// those: an entry nobody can see by then never has its newer revision counted seen, nor its
    /// appeal window started.
    @discardableResult
    public func acknowledge(
        _ entries: [ModerationNotice], stillShown: (@MainActor (String) -> Bool)? = nil, asking: (([ModerationNotice.Key]) -> Void)? = nil
    ) async -> Bool {
        let generation = self.generation
        var pending = entries.map(\.key)
        var owed: [Toast] = []
        var inconclusive = false
        for _ in 0..<FixedChoices.noticesSeenRounds {
            if let stillShown { pending.removeAll { !stillShown($0.id) } }
            if pending.isEmpty { break }
            var newer: [ModerationNotice.Key] = []
            for start in stride(from: 0, to: pending.count, by: FixedChoices.noticesSeenBatch) {
                // A screen that went away (its task cancelled) acknowledges nothing more: what
                // nobody can read is never counted seen, nor its appeal window started.
                guard !Task.isCancelled else { return false }
                var batch = Array(pending[start..<min(start + FixedChoices.noticesSeenBatch, pending.count)])
                if let stillShown { batch.removeAll { !stillShown($0.id) } }
                if batch.isEmpty { continue }
                if let asking { asking(batch) } else { owed = owe(batch, replacing: owed) }
                let answer: [ModerationNotice]
                let started = nextTick()
                do {
                    answer = try await client.seen(batch)
                } catch {
                    guard generation == self.generation, !Task.isCancelled else { return false }
                    handle(error, line: true)
                    return false
                }
                guard generation == self.generation else { return false }
                let byID = Dictionary(answer.map { ($0.id, $0) }, uniquingKeysWith: { $1 })
                for key in batch {
                    guard let now = byID[key.id] else {
                        remove(key.id, at: started)
                        continue
                    }
                    put(now, at: started)
                    if notice(key.id) == nil, started < listedAt, (removedAt[key.id] ?? 0) < started {
                        // A first page asked for after this request left the entry out: retracted,
                        // or further down the list. The server says which, so a toast owed for it
                        // is neither lost nor told for a decision that is gone.
                        let probed = nextTick()
                        do {
                            let entry = try await client.one(key.id)
                            guard generation == self.generation else { return false }
                            put(entry, at: probed)
                            // Yet another first page left it out meanwhile: still not known
                            // whether it went. Not agreed, so a toast owed stays owed.
                            if notice(key.id) == nil { inconclusive = true }
                        } catch {
                            guard generation == self.generation, !Task.isCancelled else { return false }
                            guard error == .notFound else {
                                handle(error, line: true)
                                return false
                            }
                            remove(key.id, at: probed)
                        }
                    }
                    guard let local = notice(key.id) else { continue }
                    if now.rev == key.rev, local.rev == key.rev {
                        acknowledged.insert(key)
                    } else if local.rev > key.rev, !isDrawable(local) {
                        // Moved on, in this answer or a read meanwhile: the revision held now is
                        // what will be drawn, so it is the one acknowledged in turn.
                        newer.append(local.key)
                    } else if !isDrawable(local) {
                        // An answer older than what was asked (never the server's contract):
                        // asked again, and Try Again once the rounds run out.
                        newer.append(local.key)
                    }
                }
            }
            pending = newer
        }
        // An entry nobody can see any more after the last round is not owed.
        if let stillShown { pending.removeAll { !stillShown($0.id) } }
        // A server that kept moving past the last round: Try Again asks once more.
        line = pending.isEmpty ? nil : .couldNotLoad
        // Acknowledged entries whose window did not open after all lose their field.
        pruneAppeals()
        return pending.isEmpty && !inconclusive
    }

    // MARK: The toast

    /// What the shell's toast says, after the server agreed to its acknowledgment.
    public struct Toast: Equatable, Sendable {
        public var id: String
        public var kind: NoticeRules.ToastKind
        public var host: String?
        /// The session it belongs to and the revision it tells: a toast queued under a sheet
        /// never shows for an account that has since gone, or for a decision that has since
        /// changed.
        public var session = 0
        public var rev = 0
        /// `toldTick` when its claim began: Notices showing the entry while the server answered
        /// keeps it from being held for a later open.
        public var claimedAt = 0
    }

    /// The toast belongs to the account signed in now (no sign-out since it was claimed).
    public func isThisSessions(_ toast: Toast) -> Bool { toast.session == session }

    /// The toast still speaks for this session and this decision: checked just before it shows.
    public func stillCurrent(_ toast: Toast) -> Bool {
        guard toast.session == session, availability == .available else { return false }
        guard let now = notice(toast.id) else {
            // Past the pages read since: nothing here says it changed (`claimToast` asks the
            // server before a held one shows), unless an answer removed it.
            return next != nil && removedAt[toast.id] == nil
        }
        // Shown only once the server agreed it was seen: a toast kept from a claim whose answer
        // was lost is not, if the server never got it.
        return now.rev == toast.rev && NoticeRules.toastKind(now) == toast.kind && isDrawable(now)
    }

    /// The one toast of this open, if an entry deserves one (the gravest: a closed account, a
    /// removal, then answers): acknowledged first, so it is never shown for an entry the server
    /// retracted, and never again once seen. Nil when there is none or the server did not agree.
    public func claimToast(eligible: @escaping @MainActor () -> Bool = { true }) async -> Toast? {
        guard availability == .available, !toldThisOpen, !claiming else { return nil }
        // Bound to this session and this claim: a claim that outlives a sign-out never joins the
        // next account's, nor ends its lock.
        let generation = self.generation
        let session = self.session
        claimID &+= 1
        let mine = claimID
        claiming = true
        defer { if claimID == mine { claiming = false } }
        let claimedAt = toldTick
        // Owed before and never shown, gravest first: the first the server counts seen at its
        // revision is this open's toast, with no second claim. Each stays kept while the server
        // is asked, so Notices showing it meanwhile drops it.
        for held in kept {
            let standing = await stillStands(held)
            guard generation == self.generation else { return nil }
            // Notices or the ban notice showed it while the server was asked: told already.
            guard kept.contains(where: { $0.owes(as: held) }), !told(held, since: held.claimedAt) else {
                release(held)
                continue
            }
            switch standing {
            case .stands:
                guard !toldThisOpen else { return nil }
                toldThisOpen = true
                // The shell shows it now, or holds it again (`hold`).
                release(held)
                return held
            case .unknown:
                // Couldn't ask now (offline, the server failing, a list not read in this open):
                // every one keeps waiting, and nothing new is claimed on top of them.
                return nil
            case .notYet:
                // Not counted seen yet: the call that may count it could still be on its way, so
                // it stays owed. Unseen, the entry is claimed as any other; its claim, or its row
                // drawn, ends this one.
                continue
            case .ended:
                release(held)
            }
        }
        guard let candidate = await toastCandidate(), generation == self.generation else { return nil }
        // Kept before each round goes to the server, at the revision that round may spend: an
        // answer lost to a quit or a dropped connection may still have counted it seen. The next
        // open asks whether it did (`stillStands`). Notices showing the entry meanwhile drops it.
        // The candidate may have taken pages to find: a sheet or Plain leaving the front meanwhile
        // means nobody would see the toast, so nothing is acknowledged (no window starts) and
        // the entry waits for the next free moment.
        guard eligible() else { return nil }
        var spending: Toast?
        // Each later round too: a sheet or Plain leaving the front while a round was on its way
        // stops the newer revision's acknowledgment (its window would start unseen).
        let agreed = await acknowledge([candidate], stillShown: { _ in eligible() }) { [self] keys in
            guard generation == self.generation else { return }
            if let spending { release(spending) }
            spending = nil
            if let key = keys.first(where: { $0.id == candidate.id }), let entry = notice(key.id), entry.rev == key.rev,
               let kind = NoticeRules.toastKind(entry), !told(key, since: claimedAt) {
                let toast = Toast(id: entry.id, kind: kind, host: entry.host, session: session, rev: entry.rev, claimedAt: claimedAt)
                spending = toast
                keep(toast)
            }
        }
        guard generation == self.generation else { return nil }
        guard agreed else {
            // No answer: kept for the next open, which shows it only if the server did count it
            // seen (a claim it never got is claimed again then, as any unseen entry). An entry
            // missing from the list now may only be past the pages read: the next open asks.
            // Notices showing it meanwhile already ended it (`told`).
            return nil
        }
        if let spending { release(spending) }
        // The answer may have moved the entry on (a newer revision acknowledged in turn), to one
        // that gets no toast: the server's word, nothing owed.
        // Another phone's acknowledgment counted it first: that phone shows the toast.
        guard let now = notice(candidate.id), acknowledged.contains(now.key), !(now.seen && !now.claimed),
              let kind = NoticeRules.toastKind(now)
        else {
            return nil
        }
        let toast = Toast(id: now.id, kind: kind, host: now.host, session: session, rev: now.rev, claimedAt: claimedAt)
        // Notices showed it while the server answered: it was seen there.
        if told(toast, since: claimedAt) { return nil }
        // This open stopped taking a toast meanwhile (the account push opened Notices): owed to a
        // later open, unless Notices draws its row first.
        guard !toldThisOpen else {
            keep(toast)
            return nil
        }
        toldThisOpen = true
        // The shell shows it now (its signpost is there), or holds it (`hold`).
        return toast
    }

    /// Keeps a toast for a later open, in memory and across a quit, gravest first. One owed for
    /// the same entry, revision and account is the same toast: it takes its place. Every path
    /// that ends one goes through `release`, which ends only that one: another entry's, another
    /// revision's or another account's stays.
    private func keep(_ toast: Toast) {
        var list = kept.filter { !$0.owes(as: toast) }
        list.append(toast)
        // Stable: among equals, the one kept first.
        list = list.enumerated().sorted { a, b in
            let ga = NoticeRules.toastGravity(a.element.kind), gb = NoticeRules.toastGravity(b.element.kind)
            return ga != gb ? ga < gb : a.offset < b.offset
        }.map(\.element)
        setKept(list)
    }

    private func release(_ toast: Toast) {
        guard kept.contains(where: { $0.owes(as: toast) }) else { return }
        setKept(kept.filter { !$0.owes(as: toast) })
    }

    private func setKept(_ list: [Toast]) {
        kept = list
        guard let defaults else { return }
        if list.isEmpty { defaults.removeObject(forKey: Self.pendingKey) } else { defaults.set(list.map(\.saved), forKey: Self.pendingKey) }
    }

    /// The screen is about to send `seen` for this batch: each entry in it that deserves a toast
    /// keeps one at the revision sent, until its row is drawn. The call's earlier ones for the
    /// same entries (an older revision) go; the rest of the call's stay.
    private func owe(_ batch: [ModerationNotice.Key], replacing owed: [Toast]) -> [Toast] {
        let ids = Set(batch.map(\.id))
        for old in owed where ids.contains(old.id) { release(old) }
        var out = owed.filter { !ids.contains($0.id) }
        for key in batch {
            // Drawn before at this revision: told already, nothing owed.
            guard toldAt[key] == nil, let entry = notice(key.id), entry.rev == key.rev, entry.toast, !entry.seen,
                  let kind = NoticeRules.toastKind(entry) else { continue }
            let toast = Toast(id: entry.id, kind: kind, host: entry.host, session: session, rev: entry.rev, claimedAt: toldTick)
            keep(toast)
            out.append(toast)
        }
        return out
    }

    /// Notices (every entry) or the ban notice (its own) showed the toast's entry after `tick`.
    private func told(_ toast: Toast, since tick: Int) -> Bool { told(.init(id: toast.id, rev: toast.rev), since: tick) }

    private func told(_ key: ModerationNotice.Key, since tick: Int) -> Bool {
        (toldAt[key] ?? -1) > tick
    }

    /// What the server's word says of a kept toast.
    private enum Standing {
        /// Counted seen at its revision, still this decision: it shows.
        case stands
        /// Not counted seen yet: still owed (a call that counts it may still be on its way).
        case notYet
        /// The entry moved on, or is gone: nothing owed.
        case ended
        /// The server couldn't say (offline, failing, Notices off, no read in this open).
        case unknown
    }

    /// A kept toast against the decision as it stands. The list is the evidence: an entry past
    /// the pages read since is read on to, page by page, until it is found or the list ends
    /// (gone). Past `noticesToastPages` pages, the entry's own answer decides. Ended only on the
    /// server's word that the entry moved on or is gone; never on "unseen", which a call still
    /// on its way may turn into seen.
    private func stillStands(_ held: Toast) async -> Standing {
        guard held.session == session else { return .ended }
        // The list says nothing of now unless this open read it: a read that failed leaves an
        // older one, where an entry since changed or retracted still looks as it was.
        guard listFresh, availability == .available, !heldPast.contains(held.id) else { return .unknown }
        var pages = 0
        while notice(held.id) == nil, removedAt[held.id] == nil, next != nil, pages < FixedChoices.noticesToastPages {
            let before = notices.count
            await loadMore()
            guard held.session == session else { return .ended }
            // Notices off (a 404 on the page), a page that failed, or a read already under way.
            guard availability == .available, !pageFailed, notices.count > before || next == nil else { return .unknown }
            pages += 1
        }
        if let now = notice(held.id) { return standing(of: held, now, seen: isDrawable(now)) }
        // Removed by an answer, or not in a list read to its end: gone.
        if removedAt[held.id] != nil || next == nil { return .ended }
        let now: ModerationNotice
        do {
            now = try await client.one(held.id)
        } catch {
            guard held.session == session else { return .ended }
            switch error {
            case .notFound: return .ended
            default:
                // Offline, the server failing, or the session needing a sign-in again (a sign-out's
                // reset ends the toast): kept.
                return .unknown
            }
        }
        guard held.session == session else { return .ended }
        guard availability == .available else { return .unknown }
        return standing(of: held, now, seen: now.seen)
    }

    private func standing(of held: Toast, _ now: ModerationNotice, seen: Bool) -> Standing {
        guard now.rev == held.rev, NoticeRules.toastKind(now) == held.kind else { return .ended }
        guard seen else { return .notYet }
        // Counted seen by another phone's acknowledgment: its toast, not this one's.
        return now.seen && !now.claimed ? .ended : .stands
    }

    /// The toast could not show after all (a sheet, or Plain left the front, while the server
    /// answered): it waits for the next free moment instead of being lost.
    public func hold(_ toast: Toast) {
        guard stillCurrent(toast) else { return }
        // Notices or the ban notice showed it while the server answered: told already.
        if told(toast, since: toast.claimedAt) { return }
        keep(toast)
    }

    /// Notices drew these entries' rows, or the ban notice drew the ban: a toast for one of them
    /// would tell it twice. Only an entry drawn counts: one never scrolled to keeps its toast.
    public func told(_ keys: Set<ModerationNotice.Key>) {
        toldTick += 1
        onTold?(keys)
        for key in keys { toldAt[key] = toldTick }
        // Kept for later, or a claim or a row's acknowledgment under way: told now, so no later
        // open or launch says it again. This account's only: another's entry is not this one.
        let ended = kept.filter { $0.session == session && keys.contains(.init(id: $0.id, rev: $0.rev)) }
        if !ended.isEmpty { setKept(kept.filter { held in !ended.contains(where: { $0.owes(as: held) }) }) }
    }

    /// The gravest unseen entry that deserves a toast, looking past the first page while the
    /// server counts unseen entries not yet read (`noticesToastPages` pages at most).
    /// Every unseen entry is read first, as far as those pages go: a graver one (a removal) can
    /// sit past a page of lighter ones (reversals). A page that fails leaves the gravest of those
    /// read.
    private func toastCandidate() async -> ModerationNotice? {
        var pages = 1
        while next != nil, unseenTotal > notices.count(where: { !$0.seen }), pages < FixedChoices.noticesToastPages {
            let before = notices.count
            await loadMore()
            guard notices.count > before else { break }
            pages += 1
        }
        return NoticeRules.toastCandidate(notices)
    }

    // MARK: Appeals

    /// Appeal opens the field in place (no second screen, no confirmation).
    public func startAppeal(_ id: String) {
        guard let notice = notice(id), notice.canAppeal, let phase = notice.appealPhase else { return }
        // A new field starts from its own draft, never from the words of an appeal sent before.
        sentWords[id] = nil
        // Words written against an earlier decision keep naming it: the server then says it
        // changed, and nothing is spent on a decision the words were not written for.
        if targets[id] == nil || (drafts[id] ?? "").isEmpty { targets[id] = (phase, notice.rev) }
        if let until = limitedUntil[id], until <= now() { limitedUntil[id] = nil }
        if let until = limitedUntil[id] {
            appeals[id] = .failed(.limited(until: until))
        } else {
            appeals[id] = .editing
        }
        Signposts.signposter.emitEvent(Signposts.noticesAppealOpen)
    }

    /// Cancel closes the field; the words stay for the next time.
    public func cancelAppeal(_ id: String) {
        guard appeals[id] != .sending else { return }
        appeals[id] = nil
        Signposts.signposter.emitEvent(Signposts.noticesAppealCancel)
    }

    /// The person edited the text: a failure's line goes with the change.
    public func edited(_ id: String) {
        // The limit's line stays until its time: editing does not lift it.
        if case .failed(let failure)? = appeals[id], !failure.isLimit { appeals[id] = .editing }
    }

    /// The send arrow is on: the field is open, not sending, the text fits the server's bounds,
    /// and the server's limit has lifted. After a server failure the arrow is the way to try
    /// again; under "You're offline." it is off until the text is edited (docs/state-rules.md).
    public func canSend(_ id: String) -> Bool {
        switch appeals[id] {
        case .editing?, .failed(.couldNotSend)?: break
        default: return false
        }
        guard limitedUntil[id] == nil, notice(id)?.canAppeal == true else { return false }
        return NoticeRules.appealFit(drafts[id] ?? "") == .fits
    }

    /// Sends the appeal. On success the entry shows "Appeal sent" (the waiting state the server
    /// returns); on a failure the text stays with one line saying why.
    public func sendAppeal(_ id: String) async {
        guard canSend(id), let current = notice(id), let phase = targets[id]?.phase ?? current.appealPhase else { return }
        let rev = targets[id]?.rev ?? current.rev
        let text = NoticeRules.appealText(drafts[id] ?? "")
        guard NoticeRules.appealFit(text) == .fits else { return }
        guard isOnline() else {
            appeals[id] = .failed(.offline)
            return
        }
        let generation = self.generation
        let started = nextTick()
        sendStarted[id] = started
        appeals[id] = .sending
        let interval = Signposts.signposter.beginInterval(Signposts.noticesAppeal)
        defer { Signposts.signposter.endInterval(Signposts.noticesAppeal, interval) }
        do {
            let answer = try await client.appeal(id, text: text, phase: phase, rev: rev)
            guard generation == self.generation else { return }
            // The server answers with this entry and its appeal (its contract): anything else
            // keeps the words, and the arrow tries again.
            guard answer.id == id, answer.appeal != nil else {
                appeals[id] = .failed(.couldNotSend)
                return
            }
            put(answer, at: started)
            targets[id] = nil
            if answer.seen { acknowledged.insert(answer.key) }
            // The field keeps the words while it closes, never an empty prompt for a frame.
            sentWords[id] = drafts[id]
            drafts[id] = nil
            appeals[id] = nil
            justSent.insert(id)
        } catch {
            guard generation == self.generation else { return }
            switch error {
            case .changed(let moved):
                // A new decision: show it once acknowledged, and keep the draft; the field stays
                // open if the new decision can be appealed.
                put(moved, at: started)
                // Only while the entry is in view: an answer that comes after the person left
                // starts no window unseen (the next look at it acknowledges it).
                let asked = await acknowledge([moved], stillShown: { [weak self] in self?.isShown($0) ?? false })
                guard generation == self.generation else { return }
                // Not asked for (the person had left) is not acknowledged: drawn is the proof.
                let shown = asked && (notice(id).map { isDrawable($0) } ?? true)
                if let now = notice(id), now.canAppeal, let phase = now.appealPhase {
                    targets[id] = (phase, now.rev)
                    appeals[id] = .editing
                } else if !shown {
                    // The new decision couldn't be acknowledged yet: the field and its words stay,
                    // and the arrow asks again (the server answers `changed` until it is shown).
                    appeals[id] = .failed(.couldNotSend)
                } else {
                    targets[id] = nil
                    appeals[id] = nil
                }
            case .appealExists(let entry):
                // A lost answer: the appeal is in.
                targets[id] = nil
                put(entry, at: started)
                await acknowledge([entry], stillShown: { [weak self] in self?.isShown($0) ?? false })
                guard generation == self.generation else { return }
                drafts[id] = nil
                appeals[id] = nil
            case .appealClosed(let entry):
                targets[id] = nil
                put(entry, at: started)
                await acknowledge([entry], stillShown: { [weak self] in self?.isShown($0) ?? false })
                guard generation == self.generation else { return }
                appeals[id] = nil
            case .notFound:
                // The entry is gone, or the server turned Notices off (§12b: every route answers
                // 404 then). The words stay until the list says which: off keeps them for when
                // Notices come back; on, the entry really went. The field stays sending until the
                // server says which: no second send meanwhile, and no failure shown for a moment.
                //
                // Still there, or the server couldn't say: the words stay and the arrow tries
                // again, on a field kept open only while the entry can be appealed.
                func stays(_ failure: AppealFailure = .couldNotSend) {
                    appeals[id] = notice(id)?.canAppeal == true ? .failed(failure) : nil
                }
                func probeFailed(_ error: NoticesError) {
                    switch error {
                    case .unavailable: handle(error, line: false)
                    case .notSignedIn: reset()
                    case .offline: stays(.offline)
                    default: stays()
                    }
                }
                let page: NoticesPage
                do {
                    page = try await client.list()
                } catch {
                    guard generation == self.generation else { return }
                    probeFailed(error)
                    return
                }
                guard generation == self.generation else { return }
                // Notices are on: the entry itself says whether it went. Still there (Notices came
                // back on between the calls): the words stay and the arrow tries again.
                if let listed = page.notices.first(where: { $0.id == id }) {
                    put(listed, at: started)
                    stays()
                    return
                }
                // The probe's own tick: its 404 is newer than any read before it, older than any
                // read that starts after it.
                let probed = nextTick()
                do {
                    let entry = try await client.one(id)
                    guard generation == self.generation else { return }
                    put(entry, at: probed)
                    stays()
                    return
                } catch {
                    guard generation == self.generation else { return }
                    guard error == .notFound else {
                        probeFailed(error)
                        return
                    }
                }
                // A later read that confirmed the entry keeps it, with the words: the arrow sends again.
                guard remove(id, at: probed) else {
                    stays()
                    return
                }
                appeals[id] = nil
                drafts[id] = nil
            case .unavailable:
                handle(error, line: false)
            case .offline:
                appeals[id] = .failed(.offline)
            case .limited(let until):
                appeals[id] = .failed(.limited(until: until))
                limitedUntil[id] = until
                liftLimit(id, at: until)
            case .notSignedIn:
                reset()
            case .server:
                appeals[id] = .failed(.couldNotSend)
            }
        }
    }

    /// The limit's line goes and the arrow comes back on at the time the server named.
    private func liftLimit(_ id: String, at until: Date) {
        limitTasks[id]?.cancel()
        let left = until.timeIntervalSince(now())
        let wait = left.isFinite ? min(max(0, left), FixedChoices.noticesLimitWaitMax) : 0
        limitTasks[id] = Task { [weak self] in
            try? await Task.sleep(for: .seconds(wait))
            guard !Task.isCancelled, let self else { return }
            self.limitedUntil[id] = nil
            if case .failed(.limited)? = self.appeals[id] { self.appeals[id] = .editing }
            self.limitTasks[id] = nil
        }
    }

    /// Waits for the limit's lift under way, if any (tests: the event, not a pause).
    func limitLifted(_ id: String) async {
        await limitTasks[id]?.value
    }

    /// "Appeal sent" was shown; it settles into the entry's waiting line.
    public func settledSent(_ id: String) { justSent.remove(id) }

    // MARK: Pieces

    private func nextTick() -> Int {
        tick += 1
        return tick
    }

    /// What a read started at `started` brings for an entry, against what this app holds: a
    /// revision older than ours never replaces it; at the same revision ours wins when a later
    /// request wrote it; an entry a later answer removed stays removed.
    private func merged(_ incoming: ModerationNotice, at started: Int) -> ModerationNotice? {
        if let removed = removedAt[incoming.id], started < removed { return nil }
        guard let local = notice(incoming.id) else {
            written[incoming.id] = started
            return incoming
        }
        if local.rev > incoming.rev { return local }
        if local.rev == incoming.rev {
            written[incoming.id] = max(started, written[incoming.id] ?? 0)
            return Self.reconciled(local, incoming)
        }
        written[incoming.id] = started
        return incoming
    }

    /// Two answers about the same revision, in either order: what only moves forward stays
    /// forward (seen, the window once started, an appeal once in), whichever arrived last.
    static func reconciled(_ a: ModerationNotice, _ b: ModerationNotice) -> ModerationNotice {
        var out = b
        out.seen = a.seen || b.seen
        out.toast = a.toast && b.toast && !out.seen
        // Which phone counted the revision seen never changes once it did: a seen answer says.
        out.claimed = b.seen ? b.claimed : (a.seen ? a.claimed : b.claimed)
        out.appealUntil = b.appealUntil ?? a.appealUntil
        out.appeal = advanced(a.appeal, b.appeal)
        // The later answer says whether the window is open, unless it was taken before the
        // acknowledgment that opened it. A window the server closed on a seen entry never opens
        // again at the same revision, whatever order the answers arrive in.
        let closed = (a.seen && !a.canAppeal && a.appeal == nil) || (b.seen && !b.canAppeal && b.appeal == nil)
        out.canAppeal = out.appeal == nil && out.state == .active && !closed && (b.canAppeal || (a.canAppeal && !b.seen))
        return out
    }

    private static func advanced(_ a: ModerationNotice.Appeal?, _ b: ModerationNotice.Appeal?) -> ModerationNotice.Appeal? {
        guard let a else { return b }
        guard let b else { return a }
        func step(_ x: ModerationNotice.Appeal) -> Int { x.state == .waiting ? 0 : 1 }
        return step(a) > step(b) ? a : b
    }

    /// Replaces an entry in place, keeping the server's order; a new one goes first. An answer
    /// never replaces a newer revision, nor one written by a later request.
    private func put(_ notice: ModerationNotice, at started: Int) {
        if let index = notices.firstIndex(where: { $0.id == notice.id }) {
            let local = notices[index]
            guard notice.rev >= local.rev else { return }
            notices[index] = notice.rev == local.rev ? Self.reconciled(local, notice) : notice
        } else {
            if let removed = removedAt[notice.id], started < removed { return }
            // Left out by a first page asked for after this request: that page is newer (the entry
            // was retracted, or it is further down and comes with its page).
            if started < listedAt { return }
            notices.insert(notice, at: 0)
        }
        written[notice.id] = max(started, written[notice.id] ?? 0)
        // The server's word on the entry, as new as the row or newer: it is trusted again.
        heldPast.remove(notice.id)
        answeredDuringRead.insert(notice.id)
    }

    /// An entry an answer left out (retracted, gone). An answer older than what a later request
    /// wrote for the entry (a read that confirmed it, a newer revision) removes nothing: false.
    @discardableResult
    private func remove(_ id: String, at started: Int) -> Bool {
        if let wrote = written[id], wrote > started { return false }
        notices.removeAll { $0.id == id }
        appeals[id] = nil
        drafts[id] = nil
        targets[id] = nil
        limitedUntil[id] = nil
        limitTasks[id]?.cancel()
        limitTasks[id] = nil
        sentWords[id] = nil
        justSent.remove(id)
        removedAt[id] = started
        written[id] = nil
        heldPast.remove(id)
        outOfPlace.remove(id)
        return true
    }

    private func handle(_ error: NoticesError, line shows: Bool) {
        switch error {
        case .unavailable:
            // No Notices on this server: nothing shows, no dead row, and no answer still on its
            // way brings anything back.
            generation += 1
            reading = nil
            asking?.cancel()
            asking = nil
            askingID &+= 1
            availability = .unavailable
            notices = []
            next = nil
            appeals = [:]
            line = nil
            // The calls under way end with the old generation and leave these alone: cleared
            // here, so Notices coming back never meet a spinner stuck from this answer.
            isWorking = false
            isLoadingMore = false
            pageFailed = false
        case .notSignedIn:
            reset()
        case .offline:
            if shows { line = .offline }
        default:
            if shows { line = .couldNotLoad }
        }
    }
}

extension NoticesCenter.Toast {
    /// The same toast owed: the same entry at the same revision, for the same account. When it
    /// was claimed does not change what it owes.
    func owes(as other: NoticesCenter.Toast) -> Bool { id == other.id && rev == other.rev && session == other.session }

    /// What is kept across a quit: the entry, its revision and what the toast says. The session
    /// is the one the process starts with (a sign-out clears it).
    var saved: [String: Any] {
        var out: [String: Any] = ["id": id, "rev": rev, "kind": Self.name(kind)]
        if let host { out["host"] = host }
        return out
    }

    init?(saved: [String: Any]) {
        guard let id = saved["id"] as? String, let rev = saved["rev"] as? Int,
              let name = saved["kind"] as? String, let kind = Self.kind(name) else { return nil }
        self.init(id: id, kind: kind, host: saved["host"] as? String, rev: rev)
    }

    private static let names: [(NoticeRules.ToastKind, String)] = [
        (.closed, "closed"), (.removed, "removed"), (.restored, "restored"),
        (.reversed, "reversed"), (.reopened, "reopened"), (.answered, "answered"),
    ]
    private static func name(_ kind: NoticeRules.ToastKind) -> String { names.first { $0.0 == kind }?.1 ?? "" }
    private static func kind(_ name: String) -> NoticeRules.ToastKind? { names.first { $0.1 == name }?.0 }
}

extension NoticesCenter.AppealFailure {
    var isLimit: Bool { if case .limited = self { true } else { false } }
}
