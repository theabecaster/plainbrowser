import BrowserCore
import Foundation
import Messages
import Observation
import PerfSignposts

/// The account's Notices in the app: the list the Passport's row and the Notices screen show, the
/// toast at the next open, and the appeals, the banned Passport's too. One per process, made with
/// Messages; the list is read when Plain becomes active with a session, never at launch.
///
/// **An entry is drawn only once the server agreed it was shown** at that revision (`seen`): the
/// appeal window starts when the person could first read it, never at a background read, and no toast
/// shows for an entry just retracted. `shown` holds what may be drawn; the rest waits for its
/// acknowledgment.
///
/// **The server's facts live in one ledger** (`NoticeLedger`): every answer goes through `apply`, and
/// `notices` is derived from it. No flow writes the list itself.
@MainActor
@Observable
public final class NoticesCenter {
    public enum Availability: Equatable, Sendable {
        case unknown
        case available
        /// The server has no Notices (`404`). Nothing shows.
        case unavailable
    }

    public enum Line: Equatable, Sendable { case offline, couldNotLoad }

    public enum AppealState: Equatable, Sendable {
        case editing
        case sending
        case failed(AppealFailure)
    }

    public enum AppealFailure: Equatable, Sendable {
        case offline, couldNotSend
        case limited(until: Date)
    }

    public private(set) var availability: Availability = .unknown
    /// In the server's order (the standing ban, waiting appeals, unseen, the rest), then each entry the
    /// list no longer places that someone still sees (`derive`).
    public private(set) var notices: [ModerationNotice] = []
    public private(set) var next: String?
    @ObservationIgnored private var ledger = NoticeLedger()
    @ObservationIgnored private var claimPin: String?
    /// Where each entry the list does not place was last shown: the placed entry it followed (nil:
    /// first). Kept while someone still sees the entry, even if the server says it went, so one gone for
    /// a moment (a 404 while Notices were off) comes back to its place.
    @ObservationIgnored private var places: [String: String?] = [:]
    @ObservationIgnored private var probing: [String: Task<Void, Never>] = [:]
    /// Toasts owed once the page is free (this open or a later one), gravest first. Each goes once
    /// Notices or the ban notice has shown its entry. Kept across a quit too (`pendingKey`): the server
    /// counted the entry seen when it answered, so a lost toast would never come again. A claim or a
    /// row's acknowledgment under way keeps its toast here too, at the revision it sends: an answer lost
    /// to a closed screen or a quit may still have counted it seen.
    @ObservationIgnored private var kept: [Toast] = []
    public var heldToast: Toast? { kept.first }
    var keptToasts: [Toast] { kept }
    @ObservationIgnored var askDelay: Duration = .milliseconds(50)
    @ObservationIgnored var askGatherForTests: (@MainActor () async -> Void)?
    /// The first page was read in this open and its last read did not fail, so the list is evidence of
    /// what stands now.
    @ObservationIgnored private var listFresh = false
    /// When Notices or the ban notice drew each entry at each revision (`toldAt`), on the `toldTick`
    /// count: a claim under way then is not kept for a later open.
    @ObservationIgnored private var toldTick = 0
    /// Notices or the ban notice drew these entries: the shell takes away a toast that tells one of
    /// them.
    @ObservationIgnored public var onTold: ((Set<ModerationNotice.Key>) -> Void)?
    @ObservationIgnored public var onReset: (() -> Void)?
    @ObservationIgnored private var toldAt: [ModerationNotice.Key: Int] = [:]
    /// The newest start (`ledger.start()`) of a request whose answer was applied: a word that
    /// Notices are on, as of then. Reset with the ledger.
    @ObservationIgnored private var answeredAt = 0
    /// A 404 for Notices met a newer request already asked: one read of the list, asked after this
    /// start, decides. Nil when no such read is under way.
    @ObservationIgnored private var decidingFrom: Int?
    /// Revisions drawn here that the server still counts unseen (the ban shown while its acknowledgment
    /// is owed): never toasted later. Kept across a quit (`drawnUnseenKey`) until the server counts it
    /// seen or moves it on, or the account signs out.
    @ObservationIgnored private var drawnUnseen: Set<ModerationNotice.Key> = []
    public private(set) var isLoadingMore = false
    public private(set) var isWorking = false
    public private(set) var line: Line?
    public private(set) var appeals: [String: AppealState] = [:] {
        didSet { if appeals.values.contains(.failed(.offline)) { waitForConnection() } }
    }
    @ObservationIgnored private var offlineWait: Task<Void, Never>?
    /// What the person has written, by entry id: kept through a failure, a change of decision, a closed
    /// field and a quit, with the decision it was written against (`draftsKey`). Gone once sent, emptied
    /// or the account signs out (`reset`). Never logged.
    public var drafts: [String: String] = [:] {
        didSet { scheduleDraftSave() }
    }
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
    public private(set) var sentWords: [String: String] = [:]
    public private(set) var justSent: Set<String> = []
    public private(set) var acknowledged: Set<ModerationNotice.Key> = []

    @ObservationIgnored private let client: NoticesClient
    @ObservationIgnored private let isOnline: @MainActor () -> Bool
    /// Plain is in front. Out of it, nothing is acknowledged.
    @ObservationIgnored private let inFront: @MainActor () -> Bool
    /// The server calls under way, from just before each is asked until its answer is taken (`call`):
    /// the model test waits until each one is held at the server.
    @ObservationIgnored private(set) var callsUnderWay = 0
    /// Why an acknowledgment batch is being sent, for the model test.
    enum AcknowledgePurpose: Equatable, Sendable {
        case shown
        case toastClaim
    }

    /// Hears each acknowledgment batch as it is decided, before it is asked. For the model test only.
    @ObservationIgnored var willAcknowledge: (@MainActor (AcknowledgePurpose, [ModerationNotice.Key]) -> Void)?
    @ObservationIgnored private let now: () -> Date
    @ObservationIgnored private let defaults: UserDefaults?
    static let pendingKey = "notices.pendingToasts"
    static let draftsKey = "notices.drafts"
    static let drawnUnseenKey = "notices.drawnUnseen"
    @ObservationIgnored private var lastRead: Date?
    @ObservationIgnored private var reading: Task<Void, Never>?
    @ObservationIgnored private var readingID = 0
    /// A forced refresh came while a read ran: that read reads once more before it ends.
    @ObservationIgnored private var rereadOwed = false
    @ObservationIgnored private var claiming = false
    /// Counts claims: only the claim that set `claiming` clears it.
    @ObservationIgnored private var claimID = 0
    public private(set) var pageFailed = false
    /// One toast per open: set when the shell shows a toast (`didShow`), or when the account push was
    /// tapped (`noToastThisOpen`, `notificationTapped`). Cleared only by `beginOpen`, never by `reset`:
    /// switching accounts inside an open does not grant a second toast.
    @ObservationIgnored private var toldThisOpen = false
    /// This open's toast offer was blocked (page not free, `eligible()` false, or the shell held a
    /// claimed toast), so the page coming free retries it. Cleared when an offer runs unblocked, on a
    /// push tap, and in `beginOpen` and `reset`.
    public private(set) var retryOwed = false
    /// Bumped by `reset` and by a server without Notices, so an answer still on its way is
    /// dropped.
    @ObservationIgnored public private(set) var generation = 0
    /// The account's session: bumped by `reset` only. A toast owed to this account survives Notices
    /// going off and on, and never shows for another account.
    @ObservationIgnored private var session = 0
    /// Entries a surface draws now (a row in Notices, the banned Passport's ban), by how many.
    @ObservationIgnored private var rowsShown: [String: Int] = [:]
    /// Which read of the list the pages follow, bumped as each read begins. Observed: the list's
    /// end asks for its next page again when a read replaces the list (a page asked before places
    /// nothing), even when the new first page is the same as the old.
    private var listEpoch = 0
    public var pagesOf: Int { listEpoch }
    @ObservationIgnored private var paging: (task: Task<Void, Never>, epoch: Int, id: Int)?
    @ObservationIgnored private var pagingID = 0
    @ObservationIgnored var waitsForRead: (() -> Void)?
    /// The account push's tap came before Plain became active, and when: the open about to begin shows
    /// Notices, so it takes no toast. Forgotten if no activation comes within
    /// `NotificationChoices.openWait`.
    @ObservationIgnored private var tapOpensNext: Date?
    /// The server's limit, by entry, until it lifts: Cancel and reopening never get around it.
    @ObservationIgnored private var limitedUntil: [String: Date] = [:]
    /// The decision each open field was written against (its phase and revision): a send names
    /// it, so a draft never moves to a newer decision without the server saying so (`409 changed`).
    @ObservationIgnored private var targets: [String: (phase: String, rev: Int)] = [:] {
        didSet { scheduleDraftSave() }
    }
    @ObservationIgnored var draftSaveDelay: Duration = FixedChoices.noticesDraftSaveDelay
    @ObservationIgnored var draftSaveMaxInterval: Duration = FixedChoices.noticesDraftSaveMaxInterval
    @ObservationIgnored var draftSleep: @MainActor @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    @ObservationIgnored private let draftCleanup = DraftCleanup()
    @ObservationIgnored private var draftsDirty = false
    var hasPendingDraftSave: Bool { draftCleanup.hasPendingTasks }
    @ObservationIgnored private var initialized = false
    @ObservationIgnored private var asked: Set<String> = []
    @ObservationIgnored private var asking: Task<Void, Never>?
    /// Counts calls: only the call under way clears `asking`.
    @ObservationIgnored private var askingID = 0
    /// Pages in a row, of the list `barrenList`, that placed nothing new (`loadMore`).
    @ObservationIgnored private var barrenPages = 0
    @ObservationIgnored private var barrenList = 0
    /// Revisions drawn while Plain was not in front: told when it comes back (`becameActive`).
    @ObservationIgnored private var toldLater: Set<ModerationNotice.Key> = []
    @ObservationIgnored private var onScreen: Set<String> = []
    /// Entries whose last view (row or placeholder) just left while they are still listed. The other view
    /// of the same entry takes the pin in the same update, but one view's disappearance can run before
    /// the other's appearance, so the entry stays pinned until the next main-actor turn.
    @ObservationIgnored private var handing: Set<String> = []
    /// An acknowledgment stopped because Plain left the front: the next read asks again for the
    /// placeholders still on screen.
    @ObservationIgnored private var heldBack = false
    @ObservationIgnored private var limitTasks: [String: Task<Void, Never>] = [:]

    public init(
        client: NoticesClient, isOnline: @escaping @MainActor () -> Bool = { true },
        inFront: @escaping @MainActor () -> Bool = { true }, now: @escaping () -> Date = { Date() }, defaults: UserDefaults? = nil
    ) {
        self.client = client
        self.isOnline = isOnline
        self.inFront = inFront
        self.now = now
        self.defaults = defaults
        // Toasts claimed before a quit and never shown: a later open's, once the server says the
        // entry still stands and was seen (`stillStands`).
        kept = (defaults?.array(forKey: Self.pendingKey) as? [[String: Any]] ?? []).compactMap(Toast.init(saved:))
        // Words written before a quit, each with the decision it was written against.
        for saved in defaults?.array(forKey: Self.draftsKey) as? [[String: Any]] ?? [] {
            guard let id = saved["id"] as? String, let text = saved["text"] as? String, !text.isEmpty else { continue }
            drafts[id] = text
            if let phase = saved["phase"] as? String, let rev = saved["rev"] as? Int { targets[id] = (phase, rev) }
        }
        for saved in defaults?.array(forKey: Self.drawnUnseenKey) as? [[String: Any]] ?? [] {
            guard let id = saved["id"] as? String, let rev = saved["rev"] as? Int else { continue }
            drawnUnseen.insert(.init(id: id, rev: rev))
        }
        initialized = true
    }

    private func setDrawnUnseen(_ keys: Set<ModerationNotice.Key>) {
        guard keys != drawnUnseen else { return }
        drawnUnseen = keys
        guard let defaults else { return }
        if keys.isEmpty {
            defaults.removeObject(forKey: Self.drawnUnseenKey)
        } else {
            defaults.set(keys.sorted { ($0.id, $0.rev) < ($1.id, $1.rev) }.map { ["id": $0.id, "rev": $0.rev] as [String: Any] }, forKey: Self.drawnUnseenKey)
        }
    }

    /// Keeps only what the server still counts unseen at the revision drawn, and what the list does not
    /// hold now.
    private func pruneDrawnUnseen() {
        setDrawnUnseen(drawnUnseen.filter { key in
            guard ledger.isCurrent(key.id) else { return true }
            guard let entry = ledger.entry(key.id) else { return false }
            return entry.rev == key.rev && !entry.seen
        })
    }

    /// Clear History and Data: every unsent appeal's words go, here and as kept. A field still
    /// open stays open, empty, on the decision it was opened against.
    public func clearDrafts() {
        targets = targets.filter { appeals[$0.key] != nil }
        drafts = [:]
        flushDrafts()
    }

    /// Writes the drafts once typing pauses, and at least every `draftSaveMaxInterval` while it goes on,
    /// not on each keystroke.
    private func scheduleDraftSave() {
        guard initialized, defaults != nil else { return }
        draftsDirty = true
        let delay = draftSaveDelay
        let sleep = draftSleep
        draftCleanup.setPauseTask(Task { [weak self] in
            do {
                try await sleep(delay)
            } catch {
                return
            }
            guard !Task.isCancelled else { return }
            self?.flushDrafts()
        })
        if !draftCleanup.hasMaxTask {
            let maxInterval = draftSaveMaxInterval
            draftCleanup.setMaxTask(Task { [weak self] in
                do {
                    try await sleep(maxInterval)
                } catch {
                    return
                }
                guard !Task.isCancelled else { return }
                self?.flushDrafts()
            })
        }
    }

    public func flushDrafts() {
        draftCleanup.cancelAllTasks()
        guard draftsDirty else { return }
        draftsDirty = false
        saveDrafts()
    }

    func draftsSaved() async {
        let tasks = draftCleanup.currentTasks()
        await tasks.pause?.value
        await tasks.max?.value
    }

    func flushDrafts(on notifications: [Notification.Name], in center: NotificationCenter = .default) {
        for name in notifications {
            let token = center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.flushDrafts() }
            }
            draftCleanup.addObserver(token, in: center)
        }
    }

    private func saveDrafts() {
        guard let defaults else { return }
        let list: [[String: Any]] = drafts.filter { !$0.value.isEmpty }.sorted { $0.key < $1.key }.map { id, text in
            // Bounded, so a huge paste costs each keystroke no more than a long appeal.
            var saved: [String: Any] = ["id": id, "text": String(text.prefix(FixedChoices.noticesDraftKeptCharacters))]
            if let target = targets[id] {
                saved["phase"] = target.phase
                saved["rev"] = target.rev
            }
            return saved
        }
        if list.isEmpty { defaults.removeObject(forKey: Self.draftsKey) } else { defaults.set(list, forKey: Self.draftsKey) }
    }

    // MARK: What shows

    /// Notices show anywhere only while the server has them and the account has an entry: no row and no
    /// empty state for the 99%.
    public var showsRow: Bool { availability == .available && !notices.isEmpty }

    public var shown: [ModerationNotice] {
        notices.filter { $0.seen || acknowledged.contains($0.key) }
    }

    public func isDrawable(_ notice: ModerationNotice) -> Bool { notice.seen || acknowledged.contains(notice.key) }

    public var unacknowledged: [ModerationNotice] {
        notices.filter { !$0.seen && !acknowledged.contains($0.key) }
    }

    public var ban: ModerationNotice? {
        guard availability == .available else { return nil }
        return shown.first { $0.kind == .ban && $0.state == .active && $0.current }
    }

    public var standingBan: ModerationNotice? {
        guard availability == .available else { return nil }
        return notices.first { $0.kind == .ban && $0.state == .active && $0.current }
    }

    /// The standing ban whose acknowledgment failed (offline, a server that couldn't answer): the banned
    /// Passport shows it as an acknowledgment would, and asks again on the next connection or
    /// activation.
    public private(set) var owedBan: ModerationNotice.Key?

    /// What the banned Passport shows of the ban: its entry and standing once drawn; while its
    /// acknowledgment is owed, the standing an acknowledgment brings (`expected`).
    public var banShown: (notice: ModerationNotice, standing: NoticeRules.Standing)? {
        if let ban { return (ban, NoticeRules.standing(ban)) }
        guard let owedBan, let held = standingBan, held.key == owedBan else { return nil }
        return (held, Self.expected(held))
    }

    /// A ban's standing once acknowledged: an appeal window that never started starts then, so it can be
    /// appealed; its last day is known only from the server.
    nonisolated static func expected(_ ban: ModerationNotice) -> NoticeRules.Standing {
        if ban.isUnderstood, ban.state == .active, ban.current, ban.appeal == nil, !ban.canAppeal, ban.appealUntil == nil {
            return .canAppeal(until: nil)
        }
        return NoticeRules.standing(ban)
    }

    /// Acknowledges the standing ban's entry while `stillShown`. True when it is drawn (or there
    /// is none); false leaves it owed (`owedBan`).
    public func acknowledgeBan(stillShown: @escaping @MainActor (String) -> Bool) async -> Bool {
        guard let held = standingBan, !isDrawable(held) else {
            owedBan = nil
            return true
        }
        let generation = self.generation
        let done = await acknowledge([held], stillShown: stillShown)
        guard generation == self.generation else { return false }
        // Clear the debt only once the standing ban is drawable or no longer the owed one: when
        // `stillShown` filtered it out nothing was sent, and the debt stays.
        if let owed = owedBan, standingBan?.key != owed || standingBan.map(isDrawable) == true {
            owedBan = nil
        }
        if !done, let current = standingBan, current.key == held.key, !isDrawable(current) {
            // Only the ban as it stands now: an older revision's late failure never puts it back.
            owedBan = held.key
        }
        return done
    }

    public var others: [ModerationNotice] {
        guard availability == .available else { return [] }
        return notices.filter { !($0.kind == .ban && $0.state == .active && $0.current) }
    }

    public func notice(_ id: String) -> ModerationNotice? { notices.first { $0.id == id } }

    // MARK: Reading

    /// Plain became active with a session: reads the list once and allows one toast.
    public func becameActive() async {
        beginOpen()
        await refresh(force: true)
    }

    /// A new open: one toast may show again. Only an activation calls it, never an account change.
    public func beginOpen() {
        // Rows drawn while Plain was away, still on screen at the revision drawn: told now, before this
        // open's toast is chosen.
        let later = toldLater.filter { isShown($0.id) && ledger.entry($0.id)?.rev == $0.rev }
        toldLater = []
        if !later.isEmpty { told(later) }
        toldThisOpen = tapOpensNext.map { now().timeIntervalSince($0) <= Double(NotificationChoices.openWait) } ?? false
        retryOwed = false
        tapOpensNext = nil
        // What was read before this open may have changed since.
        listFresh = false
    }

    public func noToastThisOpen() {
        toldThisOpen = true
        retryOwed = false
    }

    /// The account push was tapped: from now on no toast in this open. `active` is whether
    /// Plain was already in front; when it was not, the open it is about to begin takes none
    /// either (its activation can come after the tap).
    public func notificationTapped(active: Bool) {
        toldThisOpen = true
        retryOwed = false
        tapOpensNext = active ? nil : now()
    }

    public enum NotificationOpen: Equatable, Sendable {
        case notices
        case passport
    }

    /// The account update's tap: no toast over Notices, and where the Passport opens, at once. The list
    /// is read again behind it and its entries arrive into the screen already up. The Passport alone only
    /// when this server is known to have no Notices; if this read finds that out, `NoticesView` goes back
    /// to the Passport.
    public func openFromNotification() -> NotificationOpen {
        noToastThisOpen()
        tapRead = Task { await refresh(force: true) }
        return availability == .unavailable ? .passport : .notices
    }

    @ObservationIgnored private(set) var tapRead: Task<Void, Never>?

    /// Whether the last read in this open succeeded and Notices are available: a failed retry read
    /// claims nothing and keeps `retryOwed` set.
    public var hasFreshList: Bool { listFresh && availability == .available }

    /// Reads the first page; inside the app (the Passport, the screen) at most every 30 s.
    /// `force` reads anyway (an activation, Try Again, a push).
    public func refresh(force: Bool = false) async {
        // One read at a time: a caller that comes while one runs takes its answer. A forced one may know
        // of a change that read was asked too early to see, so the read under way reads once more before
        // it ends, for every forced caller together. Whoever waits on it waits for that one as well.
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
        let started = ledger.start()
        listEpoch += 1
        do {
            let page = try await call { () async throws(NoticesError) in try await client.list() }
            guard generation == self.generation else { return }
            lastRead = now()
            listFresh = true
            availability = .available
            rearmOffline()
            apply(.firstPage(page, ordered: true), at: started)
            pageFailed = false
            // Placeholders on screen still waiting for their acknowledgment: asked again, and the line (with
            // Try Again) stays until they are.
            let stuck = unacknowledged.filter { onScreen.contains($0.id) }
            heldBack = false
            if stuck.isEmpty {
                line = nil
            } else {
                asked.formUnion(stuck.map(\.id))
                askSoon()
            }
        } catch {
            guard generation == self.generation else { return }
            listFresh = false
            guard !Task.isCancelled else { return }
            handle(error, line: true, at: started)
            return
        }
        await place()
    }

    /// Asks about entries someone still sees that the newest first page left unplaced, and whose last
    /// word is older than it. An open field's entry alone (one read each; a field being sent waits for
    /// its send's answer); rows in view through their pages (`noticesPlacePages` at most), then alone.
    /// Never a read of each row at each refresh: the account's reads are 120 an hour.
    private func place() async {
        let generation = self.generation
        let list = ledger.list
        func unsettled() -> [String] {
            notices.map(\.id).filter { !ledger.isListed($0) && !ledger.isCurrent($0) }
        }
        for id in unsettled() where appeals[id] != nil && appeals[id] != .sending {
            await probe(id)
            guard generation == self.generation, list == ledger.list else { return }
        }
        // A toast being claimed needs no place: its claim has its own answer.
        var pages = 0
        while unsettled().contains(where: { appeals[$0] == nil && isShown($0) }), let cursor = next, !pageFailed,
              pages < FixedChoices.noticesPlacePages {
            pages += 1
            // The list's end may be asking for the same page: one read serves both.
            if let under = paging { await under.task.value } else { await startPage(cursor) }
            guard generation == self.generation, list == ledger.list else { return }
        }
        guard next == nil || pages == FixedChoices.noticesPlacePages else { return }
        for id in unsettled() where appeals[id] == nil && isShown(id) {
            await probe(id)
            guard generation == self.generation, list == ledger.list else { return }
        }
    }

    private func probe(_ id: String) async {
        if let under = probing[id] {
            await under.value
            return
        }
        let generation = self.generation
        let started = ledger.start()
        let task = Task { [weak self] in
            guard let self else { return }
            do throws(NoticesError) {
                let entry = try await self.call { () async throws(NoticesError) in try await self.client.one(id) }
                guard generation == self.generation else { return }
                self.apply(.entry(entry), at: started)
            } catch {
                guard generation == self.generation else { return }
                switch error {
                case .notFound: self.apply(.gone(id), at: started)
                case .notSignedIn: self.reset()
                default: break
                }
            }
        }
        probing[id] = task
        await task.value
        if probing[id] == task { probing[id] = nil }
    }

    /// Appeals open on entries that moved on lose their field (their draft stays), and so do fields whose
    /// entry the server no longer has. A new decision not acknowledged yet keeps its field: its window
    /// opens once its row is drawn, and Send, until then off, meets the server's `changed` with the words
    /// kept.
    private func pruneAppeals() {
        let open = appeals.filter { id, state in
            if state == .sending { return true }
            guard let entry = ledger.entry(id) else { return false }
            if !entry.seen, entry.state == .active, entry.current, entry.appeal == nil, entry.kind != .report { return true }
            return entry.current && entry.canAppeal
        }
        if open != appeals { appeals = open }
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
            // A page asked of a list a read has since replaced ends first (its answer places
            // nothing); then everything is looked at again, as a read may have begun meanwhile.
            guard let old = paging, old.epoch != listEpoch else { break }
            await old.task.value
        }
        // From here to the page's start nothing waits: its cursor and its list are of one read.
        guard !Task.isCancelled else { return }
        if let current = paging {
            await current.task.value
            return
        }
        guard let cursor = next else { return }
        let list = ledger.list
        let before = ledger.listedCount
        await startPage(cursor)
        // Pages that place nothing new under fresh cursors (a broken server) stop at Try Again after
        // `noticesBarrenPages` in a row, so the list's end never spends the account's reads on its own.
        guard list == ledger.list else { return }
        if ledger.listedCount > before || next == nil {
            barrenPages = 0
        } else {
            barrenPages = barrenList == list ? barrenPages + 1 : 1
            if barrenPages >= FixedChoices.noticesBarrenPages { pageFailed = true }
        }
        barrenList = list
    }

    private func startPage(_ cursor: String) async {
        pagingID &+= 1
        let id = pagingID
        let epoch = listEpoch
        let list = ledger.list
        let task = Task { [weak self] in
            await self?.page(before: cursor, list: list)
            guard let self, self.paging?.id == id else { return }
            self.paging = nil
        }
        paging = (task, epoch, id)
        await task.value
    }

    private func page(before cursor: String, list: Int) async {
        let generation = self.generation
        let started = ledger.start()
        isLoadingMore = true
        defer { if generation == self.generation { isLoadingMore = false } }
        do {
            let page = try await call { () async throws(NoticesError) in try await client.list(before: cursor) }
            guard generation == self.generation else { return }
            let current = list == ledger.list
            let arriving = page.notices.contains { !ledger.isListed($0.id) }
            apply(.page(page, cursor: cursor, list: list), at: started)
            guard current else { return }
            pageFailed = false
            // A page that brought nothing new and points back to a page this list already asked would be
            // asked forever: Try Again instead.
            if !arriving, let after = page.next, ledger.cursors.contains(after) { pageFailed = true }
        } catch {
            guard generation == self.generation, list == ledger.list, !Task.isCancelled else { return }
            if case .unavailable = error, handle(error, line: false, at: started) {} else { pageFailed = true }
        }
    }

    public func reset() {
        generation += 1
        session += 1
        reading?.cancel()
        reading = nil
        rereadOwed = false
        availability = .unknown
        ledger = NoticeLedger()
        answeredAt = 0
        decidingFrom = nil
        notices = []
        places = [:]
        next = nil
        claimPin = nil
        probing.values.forEach { $0.cancel() }
        probing = [:]
        setKept([])
        retryOwed = false
        typingIn = nil
        tapOpensNext = nil
        listFresh = false
        toldAt = [:]
        setDrawnUnseen([])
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
        flushDrafts()
        limitedUntil = [:]
        listEpoch += 1
        asked = []
        onScreen = []
        handing = []
        toldLater = []
        barrenPages = 0
        owedBan = nil
        offlineWait?.cancel()
        offlineWait = nil
        heldBack = false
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

    /// Tests only: acknowledges every entry not yet acknowledged, as if each were on screen. Not public,
    /// so no caller acknowledges unseen entries. True when nothing is left waiting.
    @discardableResult
    func acknowledgeAll() async -> Bool {
        let waiting = unacknowledged
        guard !waiting.isEmpty else { return true }
        if shown.isEmpty { isWorking = true }
        defer { isWorking = false }
        return await acknowledge(waiting, stillShown: { _ in true })
    }

    /// A placeholder for this entry came on screen: acknowledges it, with the others that arrive in the
    /// same moment, then draws it.
    public func entryAppeared(_ notice: ModerationNotice) {
        guard !isDrawable(notice) else { return }
        onScreen.insert(notice.id)
        asked.insert(notice.id)
        askSoon()
    }

    private func askSoon() {
        guard asking == nil, !asked.isEmpty else { return }
        askingID &+= 1
        let mine = askingID
        asking = Task { [weak self] in
            if let gather = self?.askGatherForTests {
                await gather()
            } else {
                try? await Task.sleep(for: self?.askDelay ?? .zero)
            }
            guard let self, !Task.isCancelled else { return }
            let ids = self.asked
            self.asked = []
            // Only what is still on screen: a row scrolled away meanwhile was never read. By entry, at the
            // revision held now: if a read moved one on meanwhile, the newer revision is what will be drawn.
            let entries = self.notices.filter { ids.contains($0.id) && self.onScreen.contains($0.id) && !self.isDrawable($0) }
            if !entries.isEmpty { await self.acknowledge(entries, stillShown: { [weak self] in self?.onScreen.contains($0) ?? false }) }
            guard self.askingID == mine else { return }
            self.asking = nil
            if !Task.isCancelled { self.askSoon() }
        }
    }

    public func rowAppeared(_ id: String) { rowsShown[id, default: 0] += 1 }

    public func rowDisappeared(_ id: String) {
        guard let n = rowsShown[id] else { return }
        rowsShown[id] = n > 1 ? n - 1 : nil
        handOver(id)
        // An entry the list no longer places goes with its last view.
        derive()
    }

    /// The entry's last view left while it is still listed: it stays pinned until the next
    /// main-actor turn, for its other view to take the pin; then it goes if none did.
    private func handOver(_ id: String) {
        guard notice(id) != nil, !isShown(id), handing.insert(id).inserted else { return }
        Task { @MainActor [weak self] in
            guard let self else { return }
            handing.remove(id)
            derive()
        }
    }

    private func isShown(_ id: String) -> Bool { rowsShown[id] != nil || onScreen.contains(id) }

    /// A placeholder left the screen before its entry was acknowledged. `screen` is the Notices
    /// screen it was on.
    public func entryDisappeared(_ id: String, on screen: UUID? = nil) {
        onScreen.remove(id)
        asked.remove(id)
        handOver(id)
        // A placeholder scrolled away before it was shown: its row no longer takes the keyboard back. One
        // shown already is being replaced by its row, which does.
        if typingIn == screen.map({ TypingIn(screen: $0, id: id) }), let entry = notice(id), !isDrawable(entry) {
            typingIn = nil
        }
        derive()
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
        derive()
    }

    public func retryOnScreen() async {
        let entries = unacknowledged.filter { onScreen.contains($0.id) }
        if !entries.isEmpty { await acknowledge(entries, stillShown: { [weak self] in self?.onScreen.contains($0) ?? false }) }
    }

    public func settled() async {
        await asking?.value
    }

    /// Sends `seen` for these entries at their revisions (50 a call), takes what comes back, and
    /// acknowledges a newer revision in turn (at most `noticesSeenRounds`). An entry the answer leaves out
    /// was retracted: it goes.
    ///
    /// `asking` hears each batch just before it goes (a toast's claim keeps the revision it may spend).
    /// Without it, a screen is acknowledging what it is about to draw: each entry that deserves a toast
    /// keeps one, at the revision sent, until its row is drawn (`told`), as a lost answer may still have
    /// counted it seen.
    ///
    /// `stillShown`: whether an entry can still be seen. Each batch and each round sends only those, so an
    /// entry nobody can see never has its newer revision counted seen, nor its appeal window started.
    @discardableResult
    public func acknowledge(
        _ entries: [ModerationNotice], stillShown: @escaping @MainActor (String) -> Bool, asking: (([ModerationNotice.Key]) -> Void)? = nil
    ) async -> Bool {
        await acknowledging(entries, stillShown: stillShown, asking: asking).agreed
    }

    /// `acknowledge`'s rounds, with the server's last word on each entry asked (`said`): nothing when the
    /// answer left the entry out.
    private func acknowledging(
        _ entries: [ModerationNotice], purpose: AcknowledgePurpose = .shown,
        stillShown: (@MainActor (String) -> Bool)?, asking: (([ModerationNotice.Key]) -> Void)?
    ) async -> (agreed: Bool, said: [String: ModerationNotice]) {
        let generation = self.generation
        var pending = entries.map(\.key)
        var owed: [Toast] = []
        var said: [String: ModerationNotice] = [:]
        for _ in 0..<FixedChoices.noticesSeenRounds {
            if let stillShown { pending.removeAll { !stillShown($0.id) } }
            if pending.isEmpty { break }
            var newer: [ModerationNotice.Key] = []
            for start in stride(from: 0, to: pending.count, by: FixedChoices.noticesSeenBatch) {
                // A screen that went away (its task cancelled) acknowledges nothing more.
                guard !Task.isCancelled else { return (false, said) }
                // Nor while Plain is out of the front, for every caller: the next read asks again for what is
                // still on screen.
                guard inFront() else {
                    heldBack = true
                    return (false, said)
                }
                var batch = Array(pending[start..<min(start + FixedChoices.noticesSeenBatch, pending.count)])
                if let stillShown { batch.removeAll { !stillShown($0.id) } }
                if batch.isEmpty { continue }
                willAcknowledge?(purpose, batch)
                if let asking { asking(batch) } else { owed = owe(batch, replacing: owed) }
                let answer: [ModerationNotice]
                let started = ledger.start()
                do {
                    answer = try await call { () async throws(NoticesError) in try await client.seen(batch) }
                } catch {
                    guard generation == self.generation, !Task.isCancelled else { return (false, said) }
                    handle(error, line: true, at: started)
                    return (false, said)
                }
                guard generation == self.generation else { return (false, said) }
                // An entry the answer leaves out is gone, with its words (unless a later request
                // had it: the ledger's order decides).
                apply(.seen(asked: batch, answered: answer), at: started, words: true)
                let byID = Dictionary(answer.map { ($0.id, $0) }, uniquingKeysWith: { $1 })
                for key in batch {
                    said[key.id] = byID[key.id]
                    guard let now = byID[key.id], let local = ledger.entry(key.id) else { continue }
                    // Counted only when the answer says it is seen at that revision; otherwise it is asked again,
                    // then Try Again.
                    if now.rev == key.rev, local.rev == key.rev, now.seen {
                        acknowledged.insert(key)
                    } else if !isDrawable(local) {
                        // It moved on, in this answer or a read meanwhile: the revision held now is what will be drawn,
                        // so it is acknowledged in turn, and Try Again once the rounds run out.
                        newer.append(local.key)
                    }
                }
            }
            pending = newer
        }
        if let stillShown { pending.removeAll { !stillShown($0.id) } }
        // Acknowledged entries whose window did not open after all lose their field.
        derive()
        // Clear the shared error line only when no on-screen placeholder is still unacknowledged
        // and nothing is held back: another batch succeeding never hides an earlier failure (133-2).
        let stillOwed = unacknowledged.contains { onScreen.contains($0.id) }
        if !pending.isEmpty {
            line = .couldNotLoad
        } else if !stillOwed, !heldBack {
            line = nil
        } else if line != nil {
            line = .couldNotLoad
        }
        return (pending.isEmpty, said)
    }

    // MARK: The toast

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

    public func isThisSessions(_ toast: Toast) -> Bool { toast.session == session }

    /// `toast` against the ledger for this session and revision, its kind and host taken again from the
    /// entry when present: a reversed comment can flip between `.restored` and `.reversed` at the same
    /// revision without ending the toast. Nil once the toast has ended.
    private func reconciledToast(_ toast: Toast) -> Toast? {
        guard toast.session == session, availability == .available else { return nil }
        guard let now = ledger.entry(toast.id) else {
            // Past the pages read since: nothing here says it changed (`claimToast` asks the
            // server before a held one shows), unless the server said it went.
            return next != nil && !ledger.isGone(toast.id) ? toast : nil
        }
        // Shown only once the server agreed it was seen (a kept toast's answer may have been lost), and
        // while it is current and claimed by this phone.
        guard now.rev == toast.rev, now.current, now.claimed, isDrawable(now),
              let kind = NoticeRules.toastKind(now) else { return nil }
        var updated = toast
        updated.kind = kind
        updated.host = now.host
        return updated
    }

    public func stillCurrent(_ toast: Toast) -> Bool {
        guard let current = reconciledToast(toast) else { return false }
        return current.kind == toast.kind && current.host == toast.host
    }

    /// The one toast of this open, if an entry deserves one (the gravest: a closed account, a removal,
    /// then answers). Acknowledged first, so it is never shown for a retracted entry, and never again once
    /// seen. Nil when there is none or the server did not agree. The open counts as told only once the
    /// shell calls `didShow(_:)`; if something covered the page meanwhile it calls `hold(_:)`.
    /// - Parameter requireFresh: set by the page-free retry path, so nothing is claimed (and `retryOwed`
    ///   stays set) when the retry's read failed.
    public func claimToast(
        eligible: @escaping @MainActor () -> Bool = { true },
        requireFresh: Bool = false
    ) async -> Toast? {
        guard availability == .available, !toldThisOpen, !claiming else { return nil }
        if requireFresh, !hasFreshList { return nil }
        guard eligible() else {
            retryOwed = true
            return nil
        }
        retryOwed = false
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
        // revision stands as the held candidate, while each stays kept until it is delivered (so
        // Notices showing it meanwhile drops it).
        var standingHeld: Toast?
        var unknownGravity = Int.max
        for held in kept {
            let standing = await stillStands(held)
            guard generation == self.generation else { return nil }
            guard kept.contains(where: { $0.owes(as: held) }), !told(held, since: held.claimedAt) else {
                release(held)
                continue
            }
            switch standing {
            case .stands:
                if let updated = reconciledToast(held) {
                    if updated != held { keep(updated) }
                    standingHeld = updated
                } else {
                    release(held)
                    continue
                }
            case .unknown:
                // Couldn't ask now: keep waiting and stop here. `kept` is sorted gravest first, so only an
                // already known, strictly graver unseen entry may still be claimed this open.
                unknownGravity = min(unknownGravity, NoticeRules.toastGravity(held.kind))
            case .notYet:
                // Not counted seen yet: the call that may count it could still be on its way, so
                // it stays owed. Unseen, the entry is claimed as any other; its claim, or its row
                // drawn, ends this one.
                continue
            case .ended:
                release(held)
                continue
            }
            if standingHeld != nil || unknownGravity < Int.max { break }
        }
        // A graver unseen entry wins this open; the held toast stays kept for a later one.
        let heldGravity = min(standingHeld.map { NoticeRules.toastGravity($0.kind) } ?? Int.max, unknownGravity)
        let unseenCandidate: ModerationNotice?
        if heldGravity == 0 {
            unseenCandidate = nil
        } else if unknownGravity < Int.max {
            // A held entry could not be checked: page no further, but still claim a known, strictly graver
            // candidate from this open's fresh list.
            unseenCandidate = listFresh ? knownToastCandidate() : nil
        } else {
            unseenCandidate = await toastCandidate()
        }
        guard generation == self.generation else { return nil }
        let graverCandidate = unseenCandidate.flatMap { entry in
            NoticeRules.toastGravity(NoticeRules.toastKind(entry)) < heldGravity ? entry : nil
        }
        func deliverHeld() -> Toast? {
            guard let held = standingHeld else { return nil }
            guard kept.contains(where: { $0.owes(as: held) }), !told(held, since: held.claimedAt),
                  let delivery = reconciledToast(held) else {
                release(held)
                return nil
            }
            guard !toldThisOpen else {
                if delivery != held { keep(delivery) }
                return nil
            }
            guard eligible() else {
                if delivery != held { keep(delivery) }
                retryOwed = true
                return nil
            }
            release(held)
            return delivery
        }
        guard let candidate = graverCandidate else { return deliverHeld() }
        // Kept before each round goes to the server, at the revision it may spend: a lost answer may still
        // have counted it seen, and the next open asks whether it did (`stillStands`). Finding the
        // candidate may have taken pages: a push tap or a sheet meanwhile stops the acknowledgment, so no
        // window starts unseen.
        guard !toldThisOpen else { return nil }
        guard eligible() else {
            retryOwed = true
            return nil
        }
        claimPin = candidate.id
        defer {
            if claimID == mine {
                claimPin = nil
                derive()
            }
        }
        var spending: Toast?
        var sent = candidate.key
        var blockedDuringAck = false
        // Each later round too: a push tap, a sheet, or Plain leaving the front stops the newer revision's
        // acknowledgment. A newer revision that gets no toast is not acknowledged by the claim either:
        // nobody sees it here.
        let answer = await acknowledging([candidate], purpose: .toastClaim, stillShown: { [self] id in
            guard !toldThisOpen else { return false }
            guard eligible() else {
                blockedDuringAck = true
                return false
            }
            return ledger.entry(id).map { $0.current && $0.toast && !isDrawable($0) && NoticeRules.toastKind($0) != nil } == true
        }) { [self] keys in
            guard generation == self.generation else { return }
            if let spending { release(spending) }
            spending = nil
            guard let key = keys.first(where: { $0.id == candidate.id }) else { return }
            sent = key
            if let entry = ledger.entry(key.id), entry.rev == key.rev, entry.current, entry.toast,
               let kind = NoticeRules.toastKind(entry), !told(key, since: claimedAt) {
                let toast = Toast(id: entry.id, kind: kind, host: entry.host, session: session, rev: entry.rev, claimedAt: claimedAt)
                spending = toast
                keep(toast)
            }
        }
        guard generation == self.generation else { return nil }
        guard answer.agreed else {
            if let spending, let entry = ledger.entry(spending.id), entry.rev == spending.rev, !entry.current {
                release(spending)
            }
            if !toldThisOpen, blockedDuringAck || !eligible() { retryOwed = true }
            // No answer: kept for the next open, which shows it only if the server did count it seen. Notices
            // showing it meanwhile already ended it (`told`).
            return nil
        }
        if let spending { release(spending) }
        // The server's word for its entry decides, not whether the list still places it: seen at the
        // revision this claim sent, by this phone's acknowledgment (otherwise the other phone shows the
        // toast), and a decision that gets one. The ledger's entry must still be current and claimed: a
        // newer answer that says otherwise (the account banned again after the unban this toast tells)
        // drops it.
        guard let now = answer.said[candidate.id], now.rev == sent.rev, now.seen, now.current, now.claimed,
              let held = ledger.entry(now.id), held.rev == now.rev, held.current, held.claimed,
              let kind = NoticeRules.toastKind(held)
        else {
            if blockedDuringAck, !toldThisOpen { retryOwed = true }
            return blockedDuringAck ? nil : deliverHeld()
        }
        let toast = Toast(id: held.id, kind: kind, host: held.host, session: session, rev: held.rev, claimedAt: claimedAt)
        if told(toast, since: claimedAt) { return deliverHeld() }
        // This open stopped taking a toast meanwhile (the account push opened Notices): owed to a
        // later open, unless Notices draws its row first.
        guard !toldThisOpen else {
            keep(toast)
            return nil
        }
        return toast
    }

    /// Keeps a toast for a later open, in memory and across a quit, gravest first. One owed for the same
    /// entry, revision and account takes its place. Every path that ends one goes through `release`, which
    /// ends only that one.
    private func keep(_ toast: Toast) {
        var list: [Toast] = []
        var replaced = false
        for item in kept {
            if item.owes(as: toast) {
                if !replaced {
                    list.append(toast)
                    replaced = true
                }
            } else {
                list.append(item)
            }
        }
        if !replaced { list.append(toast) }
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
            guard toldAt[key] == nil, !drawnUnseen.contains(key), let entry = ledger.entry(key.id), entry.rev == key.rev,
                  entry.current, entry.toast, !entry.seen, let kind = NoticeRules.toastKind(entry) else { continue }
            let toast = Toast(id: entry.id, kind: kind, host: entry.host, session: session, rev: entry.rev, claimedAt: toldTick)
            keep(toast)
            out.append(toast)
        }
        return out
    }

    private func told(_ toast: Toast, since tick: Int) -> Bool { told(.init(id: toast.id, rev: toast.rev), since: tick) }

    private func told(_ key: ModerationNotice.Key, since tick: Int) -> Bool {
        (toldAt[key] ?? -1) > tick
    }

    private enum Standing {
        case stands
        /// Not counted seen yet: still owed (a call that counts it may still be on its way).
        case notYet
        case ended
        /// The server couldn't say (offline, failing, Notices off, no read in this open).
        case unknown
    }

    /// A kept toast against the decision as it stands. Only a word as new as the list's first page counts:
    /// an entry past the pages read is read on to (`noticesToastPages` at most), then its own answer
    /// decides. Ended only on the server's word that the entry moved on or is gone, never on "unseen",
    /// which a call still on its way may turn into seen.
    private func stillStands(_ held: Toast) async -> Standing {
        guard held.session == session else { return .ended }
        // Currency at a revision only moves from true to false, so this has ended even without a fresh read.
        if let now = ledger.entry(held.id), now.rev == held.rev, !now.current { return .ended }
        // Unless this open read the list it says nothing of now: a changed or retracted entry still looks
        // as it was.
        guard listFresh, availability == .available else { return .unknown }
        var pages = 0
        while !ledger.isCurrent(held.id), next != nil, pages < FixedChoices.noticesToastPages {
            let before = ledger.listedCount
            await loadMore()
            guard held.session == session else { return .ended }
            guard availability == .available, !pageFailed, ledger.listedCount > before || next == nil else { return .unknown }
            pages += 1
        }
        if !ledger.isCurrent(held.id) {
            await probe(held.id)
            guard held.session == session else { return .ended }
            guard availability == .available else { return .unknown }
        }
        // Offline, the server failing, or the session needing a sign-in again: kept.
        if let now = ledger.entry(held.id), now.rev == held.rev, !now.current { return .ended }
        guard ledger.isCurrent(held.id) else { return .unknown }
        guard let now = ledger.entry(held.id) else { return .ended }
        return standing(of: held, now, seen: isDrawable(now))
    }

    private func standing(of held: Toast, _ now: ModerationNotice, seen: Bool) -> Standing {
        guard now.rev == held.rev, now.current, NoticeRules.toastKind(now) != nil else { return .ended }
        guard seen else { return .notYet }
        // Counted seen by another phone's acknowledgment: its toast, not this one's.
        return now.seen && !now.claimed ? .ended : .stands
    }

    public func didShow(_ toast: Toast) {
        guard toast.session == session else { return }
        toldThisOpen = true
        retryOwed = false
    }

    /// The toast could not show after all (a sheet, or Plain left the front, while the server answered): it
    /// waits for the next free moment in this open or a later one. Never touches the open's told flag.
    public func hold(_ toast: Toast) {
        guard let current = reconciledToast(toast) else { return }
        // Notices or the ban notice showed it while the server answered: told already.
        if told(current, since: current.claimedAt) { return }
        if !toldThisOpen { retryOwed = true }
        keep(current)
    }

    /// Notices drew these entries' rows, or the ban notice drew the ban: a toast for one of them
    /// would tell it twice. Only an entry drawn counts: one never scrolled to keeps its toast.
    public func told(_ keys: Set<ModerationNotice.Key>) {
        // Drawn while Plain is not in front is not seen: told when Plain comes back with the row still on
        // screen, so a kill meanwhile keeps the toast owed.
        guard inFront() else {
            toldLater.formUnion(keys)
            return
        }
        toldTick += 1
        onTold?(keys)
        for key in keys { toldAt[key] = toldTick }
        // Drawn though the server has not counted it seen (no acknowledgment landed): kept, so
        // a later launch does not toast what the person read.
        let unseen = keys.filter { key in
            guard let entry = ledger.entry(key.id), entry.rev == key.rev else { return false }
            return !entry.seen && !acknowledged.contains(key)
        }
        if !unseen.isEmpty { setDrawnUnseen(drawnUnseen.union(unseen)) }
        // Kept for later, or an acknowledgment under way: told now, so no later open says it again. This
        // account's only.
        let ended = kept.filter { $0.session == session && keys.contains(.init(id: $0.id, rev: $0.rev)) }
        if !ended.isEmpty { setKept(kept.filter { held in !ended.contains(where: { $0.owes(as: held) }) }) }
    }

    /// The gravest unseen entry that deserves a toast. Reads on while the server counts unseen entries not
    /// yet read (`noticesToastPages` pages at most), as a graver one can sit past a page of lighter ones. A
    /// page that fails leaves the gravest of those read.
    private func toastCandidate() async -> ModerationNotice? {
        var pages = 1
        while next != nil, ledger.unseen > notices.count(where: { !$0.seen }), pages < FixedChoices.noticesToastPages {
            let before = ledger.listedCount
            await loadMore()
            guard ledger.listedCount > before else { break }
            pages += 1
        }
        return knownToastCandidate()
    }

    private func knownToastCandidate() -> ModerationNotice? {
        // A revision already drawn here, or before a relaunch, is not told again: unseen on the server, yet
        // the person read it.
        pruneDrawnUnseen()
        return NoticeRules.toastCandidate(notices.filter { $0.current && toldAt[$0.key] == nil && !drawnUnseen.contains($0.key) })
    }

    // MARK: Appeals

    public func startAppeal(_ id: String) {
        // The ban shown while its acknowledgment is owed opens its field as an acknowledged one would, and
        // the acknowledgment is tried again now; the send acknowledges first if that still fails.
        let owed = opensOnAcknowledgment(id)
        guard let notice = notice(id), (notice.current && notice.canAppeal) || owed, let phase = notice.appealPhase else { return }
        if owed {
            Task { @MainActor [weak self] in
                guard let self else { return }
                _ = await acknowledgeBan(stillShown: { [weak self] in self?.isShown($0) ?? false })
            }
        }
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

    public func cancelAppeal(_ id: String) {
        guard appeals[id] != .sending else { return }
        appeals[id] = nil
        derive()
        Signposts.signposter.emitEvent(Signposts.noticesAppealCancel)
    }

    public func edited(_ id: String) {
        // The limit's line stays until its time: editing does not lift it.
        if case .failed(let failure)? = appeals[id], !failure.isLimit { appeals[id] = .editing }
    }

    /// The owed ban (`owedBan`) whose window an acknowledgment opens: its field works now, and its send
    /// acknowledges it first.
    private func opensOnAcknowledgment(_ id: String) -> Bool {
        guard owedBan?.id == id, let held = notice(id), !isDrawable(held) else { return false }
        return Self.expected(held) == .canAppeal(until: nil)
    }

    public func canSend(_ id: String) -> Bool {
        switch appeals[id] {
        case .editing?, .failed(.couldNotSend)?: break
        // Failed offline, and the phone is online now: the network may have come back before the failure was
        // told. The send makes the same check.
        case .failed(.offline)? where isOnline(): break
        default: return false
        }
        guard limitedUntil[id] == nil, notice(id).map({ $0.current && $0.canAppeal }) == true || opensOnAcknowledgment(id) else { return false }
        return NoticeRules.appealFit(drafts[id] ?? "") == .fits
    }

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
        if opensOnAcknowledgment(id) {
            // The ban's acknowledgment goes first: its window opens only then. If it still fails, the words stay
            // and the arrow tries again.
            appeals[id] = .sending
            let acknowledged = await acknowledgeBan(stillShown: { [weak self] in self?.isShown($0) ?? false })
            guard generation == self.generation else { return }
            guard acknowledged, notice(id).map({ $0.current && $0.canAppeal }) == true else {
                appeals[id] = acknowledged ? nil : .failed(isOnline() ? .couldNotSend : .offline)
                return
            }
        }
        let started = ledger.start()
        appeals[id] = .sending
        let interval = Signposts.signposter.beginInterval(Signposts.noticesAppeal)
        defer { Signposts.signposter.endInterval(Signposts.noticesAppeal, interval) }
        // The field's end may end the entry's place on the list (`derive`).
        defer { if generation == self.generation { derive() } }
        do {
            let answer = try await call { () async throws(NoticesError) in try await client.appeal(id, text: text, phase: phase, rev: rev) }
            guard generation == self.generation else { return }
            // The server answers with this entry and a waiting appeal on the decision the words were sent against
            // (an appeal moves no revision): anything else keeps the words, and the arrow tries again.
            guard answer.id == id, answer.rev == rev, answer.appealPhase == phase,
                  NoticeRules.appealAnswerIsConsistent(answer), answer.appeal?.state == .waiting else {
                appeals[id] = .failed(.couldNotSend)
                return
            }
            apply(.entry(answer), at: started)
            targets[id] = nil
            if answer.seen { acknowledged.insert(answer.key) }
            // The field keeps the words while it closes, never an empty prompt for a frame.
            sentWords[id] = drafts[id]
            drafts[id] = nil
            flushDrafts()
            appeals[id] = nil
            justSent.insert(id)
        } catch {
            guard generation == self.generation else { return }
            switch error {
            case .changed(let moved):
                await handleChanged(moved, id: id, at: started, generation: generation)
            case .moved(let entry):
                // The target changed without a new decision (`current` is false): take the server's entry and keep
                // the draft with its original target.
                apply(.entry(entry), at: started)
                if let held = ledger.entry(id), !isDrawable(held) {
                    await acknowledge([held], stillShown: { [weak self] in self?.isShown($0) ?? false })
                    guard generation == self.generation else { return }
                }
                if (drafts[id] ?? "").isEmpty { targets[id] = nil }
                flushDrafts()
                appeals[id] = ledger.entry(id).map { $0.current && $0.canAppeal } == true ? .failed(.couldNotSend) : nil
            case .appealExists(let entry):
                // A lost answer: the appeal is in, on the decision the words were sent against. At the same revision
                // only a waiting appeal is accepted: answering bumps the revision, so any other state keeps the words
                // and offers Try Again. A newer revision means the decision moved on and is handled as `changed`.
                guard entry.id == id else {
                    appeals[id] = .failed(.couldNotSend)
                    return
                }
                if entry.rev > rev {
                    await handleChanged(entry, id: id, at: started, generation: generation)
                    return
                }
                guard entry.rev == rev, entry.appealPhase == phase,
                      entry.appeal?.state == .waiting, NoticeRules.appealAnswerIsConsistent(entry) else {
                    appeals[id] = .failed(.couldNotSend)
                    return
                }
                // The words are spent: they and the decision they named go together, before anything waits, so a quit
                // never keeps one without the other. The field shows them while it closes.
                sentWords[id] = drafts[id]
                drafts[id] = nil
                targets[id] = nil
                flushDrafts()
                apply(.entry(entry), at: started)
                await acknowledge([entry], stillShown: { [weak self] in self?.isShown($0) ?? false })
                guard generation == self.generation else { return }
                appeals[id] = nil
            case .appealClosed(let entry):
                // The words stay with the decision they were written for (as above).
                if (drafts[id] ?? "").isEmpty { targets[id] = nil }
                apply(.entry(entry), at: started)
                await acknowledge([entry], stillShown: { [weak self] in self?.isShown($0) ?? false })
                guard generation == self.generation else { return }
                appeals[id] = nil
            case .notFound:
                // The entry's own 404: the ledger takes it as the entry's absence, so the list stops showing it now.
                // Notices off answers 404 on every route too, so the words wait: off keeps them for when Notices come
                // back; on, the entry really went. The field stays sending until the server says which, so there is
                // no second send and no failure shown for a moment.
                apply(.gone(id), at: started)
                // Still there, or the server couldn't say: the words stay and the arrow tries
                // again, on a field kept open only while the entry can be appealed.
                func stays(_ failure: AppealFailure = .couldNotSend) {
                    appeals[id] = ledger.entry(id).map { $0.current && $0.canAppeal } == true ? .failed(failure) : nil
                }
                func probeFailed(_ error: NoticesError, at asked: Int) {
                    switch error {
                    case .unavailable: if !handle(error, line: false, at: asked) { stays() }
                    case .notSignedIn: reset()
                    case .offline: stays(.offline)
                    default: stays()
                    }
                }
                let listed = ledger.start()
                let page: NoticesPage
                do {
                    page = try await call { () async throws(NoticesError) in try await client.list() }
                } catch {
                    guard generation == self.generation else { return }
                    probeFailed(error, at: listed)
                    return
                }
                guard generation == self.generation else { return }
                // Notices are on: the entry itself says whether it went. A page read only to look for it orders
                // nothing.
                apply(.firstPage(page, ordered: false), at: listed)
                if page.notices.contains(where: { $0.id == id }) {
                    stays()
                    return
                }
                let probed = ledger.start()
                do {
                    let entry = try await call { () async throws(NoticesError) in try await client.one(id) }
                    guard generation == self.generation else { return }
                    apply(.entry(entry), at: probed)
                    stays()
                    return
                } catch {
                    guard generation == self.generation else { return }
                    guard error == .notFound else {
                        probeFailed(error, at: probed)
                        return
                    }
                }
                apply(.gone(id), at: probed, words: true)
                guard ledger.entry(id) == nil else {
                    stays()
                    return
                }
                appeals[id] = nil
                forget(id, words: true)
            case .unavailable:
                if !handle(error, line: false, at: started) { appeals[id] = .failed(.couldNotSend) }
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

    /// Applies a newer decision returned on a `409 changed` (or a newer-revision `409 appeal_exists`),
    /// acknowledges it while in view, and keeps the draft while updating or closing the field.
    private func handleChanged(_ moved: ModerationNotice, id: String, at started: Int, generation: Int) async {
        // Shown once acknowledged; the field stays open if the new decision can be appealed.
        apply(.entry(moved), at: started)
        // Only while the entry is in view: an answer that comes after the person left starts no window
        // unseen.
        let asked = await acknowledge([moved], stillShown: { [weak self] in self?.isShown($0) ?? false })
        guard generation == self.generation else { return }
        // Not asked for (the person had left) is not acknowledged: drawn is the proof.
        let shown = asked && (ledger.entry(id).map { isDrawable($0) } ?? true)
        if let now = ledger.entry(id), now.current, now.canAppeal, let phase = now.appealPhase {
            targets[id] = (phase, now.rev)
            flushDrafts()
            appeals[id] = .editing
        } else if !shown {
            // The new decision couldn't be acknowledged yet: the field and its words stay, and the
            // arrow asks again (the server answers `changed` until it is shown).
            appeals[id] = .failed(.couldNotSend)
        } else {
            // The words stay, still naming the decision they were written for, so the server says `changed`
            // before they are spent on another.
            if (drafts[id] ?? "").isEmpty { targets[id] = nil }
            appeals[id] = nil
        }
    }

    /// Reads the list once more, asked after every request so far: its answer says whether
    /// Notices are on (a 200) or off (its own 404, taken).
    private func decideAvailability() {
        guard decidingFrom == nil else { return }
        decidingFrom = ledger.lastStart
        let generation = self.generation
        Task { [weak self] in
            await self?.refresh(force: true)
            guard let self, generation == self.generation else { return }
            decidingFrom = nil
        }
    }

    /// A field that failed offline gets its arrow back once the phone is online again, its words kept.
    private func waitForConnection() {
        guard offlineWait == nil else { return }
        offlineWait = Task { [weak self] in
            let back = await NetworkPath.shared.returns()
            guard let self, !Task.isCancelled else { return }
            offlineWait = nil
            if back { rearmOffline() }
        }
    }

    private func rearmOffline() {
        for (id, state) in appeals where state == .failed(.offline) { appeals[id] = .editing }
    }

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

    func limitLifted(_ id: String) async {
        await limitTasks[id]?.value
    }

    public func settledSent(_ id: String) { justSent.remove(id) }

    // MARK: Pieces

    private func call<T>(_ body: @MainActor () async throws(NoticesError) -> T) async throws(NoticesError) -> T {
        callsUnderWay += 1
        defer { callsUnderWay -= 1 }
        return try await body()
    }

    /// Every answer goes through here: the ledger takes it, an entry it made gone loses what hung
    /// on it (`words`: its draft too, when the answer is the server's word on the entry itself),
    /// and the list is derived again.
    private func apply(_ answer: NoticeLedger.Answer, at started: Int, words: Bool = false) {
        answeredAt = max(answeredAt, started)
        for id in ledger.apply(answer, startedAt: started) { forget(id, words: words) }
        derive()
    }

    /// An entry the server no longer has: its field closes. Its words stay unless `words`: a 404 alone can't
    /// tell a retraction from Notices turned off for a moment. A field being sent is closed by its own send's
    /// answer.
    private func forget(_ id: String, words: Bool) {
        if appeals[id] != .sending { appeals[id] = nil }
        sentWords[id] = nil
        justSent.remove(id)
        guard words else { return }
        drafts[id] = nil
        targets[id] = nil
        flushDrafts()
        limitedUntil[id] = nil
        limitTasks[id]?.cancel()
        limitTasks[id] = nil
    }

    /// Someone still sees the entry: a row in view, a placeholder on screen, its open field, or
    /// its toast being claimed.
    private func isPinned(_ id: String) -> Bool { appeals[id] != nil || isShown(id) || handing.contains(id) || claimPin == id }

    /// The list the screens show, from the ledger: the entries that stand, in the server's order, and each
    /// one it no longer places that someone still sees, kept after the entry it followed so a row in view
    /// never jumps. Fields whose entry moved on or went close first.
    private func derive() {
        pruneAppeals()
        // A held toast's claim never outlives its entry's currency at the same revision.
        let lostCurrency = kept.filter { toast in
            toast.session == session && ledger.entry(toast.id).map { $0.rev == toast.rev && !$0.current } == true
        }
        for toast in lostCurrency { release(toast) }
        let placed = ledger.placed
        let ids = Set(placed.map(\.id))
        // Each shown entry the list does not place notes the placed entry it followed; then only
        // the places of entries someone still sees, and does not see placed, stay.
        var order: [String] = []
        var anchor: String?
        for old in notices {
            if ids.contains(old.id) {
                anchor = old.id
            } else {
                places[old.id] = .some(anchor)
                order.append(old.id)
            }
        }
        places = places.filter { !ids.contains($0.key) && isPinned($0.key) }
        let shownLast = Set(order)
        order += places.keys.filter { !shownLast.contains($0) }.sorted()
        var first: [ModerationNotice] = []
        var after: [String: [ModerationNotice]] = [:]
        var last: [ModerationNotice] = []
        for id in order {
            guard let place = places[id], let now = ledger.entry(id) else { continue }
            if let anchor = place {
                if ids.contains(anchor) { after[anchor, default: []].append(now) } else { last.append(now) }
            } else {
                first.append(now)
            }
        }
        var list = first
        for entry in placed {
            list.append(entry)
            list += after[entry.id] ?? []
        }
        list += last
        if list != notices { notices = list }
        if next != ledger.next { next = ledger.next }
    }

    static func reconciled(_ a: ModerationNotice, _ b: ModerationNotice) -> ModerationNotice { NoticeLedger.reconciled(a, b) }

    /// Says whether the error was taken: a 404 for Notices (`unavailable`) from a request that started before
    /// an answer already applied is older than that answer's word that Notices are on, and changes nothing.
    @discardableResult
    private func handle(_ error: NoticesError, line shows: Bool, at started: Int) -> Bool {
        switch error {
        case .unavailable:
            guard started > answeredAt else { return false }
            // A request asked after this one may still find Notices on, and clearing now would drop its answer.
            // One read of the list asked from now on decides; a 404 asked after that read began is taken.
            if started <= (decidingFrom ?? (started < ledger.lastStart ? Int.max : 0)) {
                decideAvailability()
                return false
            }
            // No Notices on this server: nothing shows, and no answer still on its way brings anything back.
            generation += 1
            answeredAt = 0
            decidingFrom = nil
            reading = nil
            asking?.cancel()
            asking = nil
            askingID &+= 1
            availability = .unavailable
            ledger = NoticeLedger()
            notices = []
            places = [:]
            next = nil
            appeals = [:]
            probing.values.forEach { $0.cancel() }
            probing = [:]
            line = nil
            // The calls under way end with the old generation and leave these alone: clear them here, so a
            // spinner never sticks.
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
        return true
    }
}

extension NoticesCenter.Toast {
    /// The same entry at the same revision, for the same account, whenever it was claimed.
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

/// Cancels pending draft saves and unregisters notification observers on deallocation without
/// requiring `isolated deinit` (which has a newer macOS deployment target than the package).
private nonisolated final class DraftCleanup: @unchecked Sendable {
    private let lock = NSLock()
    private var pauseTask: Task<Void, Never>?
    private var maxTask: Task<Void, Never>?
    private var observers: [(center: NotificationCenter, token: any NSObjectProtocol)] = []

    func setPauseTask(_ next: Task<Void, Never>?) {
        lock.lock()
        let previous = pauseTask
        pauseTask = next
        lock.unlock()
        previous?.cancel()
    }

    var hasMaxTask: Bool {
        lock.lock()
        defer { lock.unlock() }
        return maxTask != nil
    }

    func setMaxTask(_ next: Task<Void, Never>?) {
        lock.lock()
        let previous = maxTask
        maxTask = next
        lock.unlock()
        previous?.cancel()
    }

    func cancelAllTasks() {
        lock.lock()
        let pause = pauseTask
        let max = maxTask
        pauseTask = nil
        maxTask = nil
        lock.unlock()
        pause?.cancel()
        max?.cancel()
    }

    func currentTasks() -> (pause: Task<Void, Never>?, max: Task<Void, Never>?) {
        lock.lock()
        defer { lock.unlock() }
        return (pauseTask, maxTask)
    }

    var hasPendingTasks: Bool {
        lock.lock()
        defer { lock.unlock() }
        return pauseTask != nil || maxTask != nil
    }

    func addObserver(_ token: any NSObjectProtocol, in center: NotificationCenter) {
        lock.lock()
        observers.append((center, token))
        lock.unlock()
    }

    deinit {
        lock.lock()
        let pause = pauseTask
        let max = maxTask
        let observers = self.observers
        pauseTask = nil
        maxTask = nil
        self.observers = []
        lock.unlock()
        pause?.cancel()
        max?.cancel()
        for observer in observers { observer.center.removeObserver(observer.token) }
    }
}
