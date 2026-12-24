#if os(iOS)
import AVFoundation
import BrowserCore
import CoreImage
import DesignSystem
import ImageIO
import os
import PerfSignposts
import UIKit
import UniformTypeIdentifiers

/// A conversation's decoded media pictures (bubbles and grid tiles), keyed by item, decoded off the
/// main thread once however many cells ask: a photo's file through ImageIO at bubble size, a
/// video's first frame through AVFoundation, or the message's tiny stand-in until either lands.
/// A decode's live, revocable authorization, created on the main actor when `mayStart` permits it
/// and checked off the main thread at decoder entry and before returning a result: invalidated
/// synchronously on main whenever the item is covered or leaves the list (chat-gallery design §6.2:
/// nothing covered is decoded).
nonisolated final class DecodeTicket: Sendable {
    private let valid = OSAllocatedUnfairLock(initialState: true)
    init() {}
    var isValid: Bool { valid.withLock { $0 } }
    func invalidate() { valid.withLock { $0 = false } }
    func cancel() { invalidate() }
    var isCancelled: Bool { !isValid }
}

final class ChatMediaPictures {
    private let cache = NSCache<NSString, UIImage>()
    /// Each decode's ticket, by its key (a stand-in's: "t|" and the item).
    private var tickets: [String: DecodeTicket] = [:]
    /// Every outstanding authorization ticket (stand-ins, tile pictures, and viewer full decodes),
    /// keyed by media id, so coverage changes invalidate them synchronously on main.
    private var outstandingTickets: [String: [DecodeTicket]] = [:]
    private var thumbWaiting: [String: [(UIImage?) -> Void]] = [:]
    private let thumbs = NSCache<NSString, UIImage>()
    private var waiting: [String: [(UIImage?) -> Void]] = [:]
    /// The largest side a picture is decoded at, in pixels: a bubble's, or a gallery tile's.
    private let maxPixels: Int
    /// At most this many decodes at once (the gallery's fling); nil: no limit (the chat's).
    private let limit: Int?
    private var running = 0
    /// Decodes waiting for a place, oldest first, while `limit` is reached.
    private var queued: [(key: String, mediaID: String, start: () -> Void)] = []
    /// Decodes started, for a test: the gallery decodes nothing while it is covered.
    private(set) var decodesStarted = 0
    #if DEBUG
    nonisolated enum DecodeKindForTest: Sendable { case thumb, load, viewerFull }

    private nonisolated struct DecoderEntriesForTest: Sendable {
        var thumb: [String: Int] = [:]
        var load: [String: Int] = [:]
        var viewerFull: [String: Int] = [:]
    }

    private nonisolated struct DecodeHoldStateForTest: @unchecked Sendable {
        var holds = false
        var mediaID: String?
        var waiting: [CheckedContinuation<Void, Never>] = []
        var thumbHeld: [String: Int] = [:]
        var loadHeld: [String: Int] = [:]
        var viewerFullHeld: [String: Int] = [:]
    }

    /// Decodes scheduled (`Started`), refused, held, active, delivered, and real decoder entries
    /// inside the detached decode closures (`DecoderEntries`), by media id and kind, for tests.
    private(set) var thumbDecodesStartedForTest: [String: Int] = [:]
    private(set) var loadDecodesStartedForTest: [String: Int] = [:]
    private(set) var viewerFullDecodesStartedForTest: [String: Int] = [:]
    private(set) var thumbDecodesRefusedForTest: [String: Int] = [:]
    private(set) var loadDecodesRefusedForTest: [String: Int] = [:]
    private(set) var viewerFullDecodesRefusedForTest: [String: Int] = [:]
    private(set) var thumbImagesDeliveredForTest: [String: Int] = [:]
    private(set) var loadImagesDeliveredForTest: [String: Int] = [:]
    private(set) var viewerFullImagesDeliveredForTest: [String: Int] = [:]
    private(set) var activeDecodesForTest: [String: Int] = [:]
    private nonisolated let decoderEntriesBoxForTest = OSAllocatedUnfairLock(initialState: DecoderEntriesForTest())
    private nonisolated let decodeHoldBoxForTest = OSAllocatedUnfairLock(initialState: DecodeHoldStateForTest())
    var thumbDecoderEntriesForTest: [String: Int] { decoderEntriesBoxForTest.withLock(\.thumb) }
    var loadDecoderEntriesForTest: [String: Int] { decoderEntriesBoxForTest.withLock(\.load) }
    var viewerFullDecoderEntriesForTest: [String: Int] { decoderEntriesBoxForTest.withLock(\.viewerFull) }
    var thumbDecodesHeldForTest: [String: Int] { decodeHoldBoxForTest.withLock(\.thumbHeld) }
    var loadDecodesHeldForTest: [String: Int] { decodeHoldBoxForTest.withLock(\.loadHeld) }
    var viewerFullDecodesHeldForTest: [String: Int] { decodeHoldBoxForTest.withLock(\.viewerFullHeld) }
    var onDecodeEventForTest: (() -> Void)?

    /// While true, accepted decode tasks pause inside their detached closures before checking
    /// `ticket.isValid` and entering the decoder, so a test can revoke coverage past every
    /// main-actor check. When `heldMediaIDForTest` is set, only decodes for that media id pause.
    var holdsDecodesForTest: Bool {
        get { decodeHoldBoxForTest.withLock(\.holds) }
        set {
            let waiting: [CheckedContinuation<Void, Never>] = decodeHoldBoxForTest.withLock { state in
                state.holds = newValue
                guard !newValue else { return [] }
                let pending = state.waiting
                state.waiting = []
                return pending
            }
            for continuation in waiting { continuation.resume() }
            if !newValue { onDecodeEventForTest?() }
        }
    }
    var heldMediaIDForTest: String? {
        get { decodeHoldBoxForTest.withLock(\.mediaID) }
        set { decodeHoldBoxForTest.withLock { $0.mediaID = newValue } }
    }

    nonisolated func waitIfHeldOffMainForTest(_ mediaID: String, kind: DecodeKindForTest) async {
        let shouldWait = decodeHoldBoxForTest.withLock { state in
            state.holds && (state.mediaID == nil || state.mediaID == mediaID)
        }
        guard shouldWait else { return }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let resumeImmediately: Bool = decodeHoldBoxForTest.withLock { state in
                guard state.holds, state.mediaID == nil || state.mediaID == mediaID else {
                    return true
                }
                switch kind {
                case .thumb: state.thumbHeld[mediaID, default: 0] += 1
                case .load: state.loadHeld[mediaID, default: 0] += 1
                case .viewerFull: state.viewerFullHeld[mediaID, default: 0] += 1
                }
                state.waiting.append(continuation)
                return false
            }
            if resumeImmediately {
                continuation.resume()
            } else {
                Task { @MainActor [weak self] in self?.onDecodeEventForTest?() }
            }
        }
    }

    deinit {
        let waiting: [CheckedContinuation<Void, Never>] = decodeHoldBoxForTest.withLock { state in
            let pending = state.waiting
            state.waiting = []
            return pending
        }
        for continuation in waiting { continuation.resume() }
    }

    func noteDecodeActiveForTest(_ mediaID: String, delta: Int) {
        activeDecodesForTest[mediaID, default: 0] += delta
        onDecodeEventForTest?()
    }

    nonisolated func recordThumbDecoderEntryForTest(_ mediaID: String) {
        decoderEntriesBoxForTest.withLock { $0.thumb[mediaID, default: 0] += 1 }
    }

    nonisolated func recordLoadDecoderEntryForTest(_ mediaID: String) {
        decoderEntriesBoxForTest.withLock { $0.load[mediaID, default: 0] += 1 }
    }

    nonisolated func recordViewerFullDecoderEntryForTest(_ mediaID: String) {
        decoderEntriesBoxForTest.withLock { $0.viewerFull[mediaID, default: 0] += 1 }
    }

    func noteViewerFullDecodeStartedForTest(_ mediaID: String) {
        viewerFullDecodesStartedForTest[mediaID, default: 0] += 1
        onDecodeEventForTest?()
    }

    func noteViewerFullDecodeRefusedForTest(_ mediaID: String) {
        viewerFullDecodesRefusedForTest[mediaID, default: 0] += 1
        onDecodeEventForTest?()
    }

    func noteViewerFullImageDeliveredForTest(_ mediaID: String) {
        viewerFullImagesDeliveredForTest[mediaID, default: 0] += 1
        onDecodeEventForTest?()
    }

    /// Whether the underlying image or stand-in cache holds an entry for `item`, bypassing
    /// `mayStart`, so tests can assert nothing was stored for a covered item.
    func hasRawCachedForTest(_ item: ChatMedia) -> Bool {
        (item.file != nil && cache.object(forKey: Self.key(item) as NSString) != nil)
            || thumbs.object(forKey: item.id as NSString) != nil
    }
    #endif

    /// The decode's signpost: the chat's, or the gallery's (`messages.gallery.decode`).
    private let decodeSignpost: StaticString

    init(
        maxPixels: Int = FixedChoices.messagesMediaBubblePixels, limit: Int? = nil, cacheBytes: Int = FixedChoices.messagesMediaCacheBytes,
        decodeSignpost: StaticString = Signposts.messagesMediaDecode
    ) {
        self.decodeSignpost = decodeSignpost
        self.maxPixels = maxPixels
        self.limit = limit
        cache.totalCostLimit = cacheBytes
    }

    /// The key a picture is cached under: the item, whatever its file is called now. An upload
    /// moves from the picked copy to the prepared one, and both show the same picture: it is made
    /// once, and stays through the send (owner, 2026-12-22).
    nonisolated static func key(_ item: ChatMedia) -> String { item.id + "|" }

    /// The item as asked for again while its picture was made: the picked copy goes once the
    /// prepared one is there, perhaps from under the decode.
    private var asked: [String: ChatMedia] = [:]

    /// A picture shown elsewhere (the composer's tray) stands in for the item until its own is made.
    func keepStandIn(_ image: UIImage, for mediaID: String) { thumbs.setObject(image, forKey: mediaID as NSString) }

    func cached(_ item: ChatMedia) -> UIImage? {
        guard item.file != nil, mayStart?(item.id) ?? true else { return nil }
        return cache.object(forKey: Self.key(item) as NSString)
    }

    /// Issues a live, revocable authorization ticket on the main actor when `mayStart` permits
    /// decoding `mediaID`, tracked until `releaseTicket(_:for:)` or revocation.
    func authorize(_ mediaID: String) -> DecodeTicket? {
        guard mayStart?(mediaID) ?? true else { return nil }
        let ticket = DecodeTicket()
        outstandingTickets[mediaID, default: []].append(ticket)
        return ticket
    }

    /// Drops `ticket` from the outstanding table once its decode finishes or is replaced.
    func releaseTicket(_ ticket: DecodeTicket, for mediaID: String) {
        guard var list = outstandingTickets[mediaID] else { return }
        list.removeAll { $0 === ticket }
        if list.isEmpty {
            outstandingTickets.removeValue(forKey: mediaID)
        } else {
            outstandingTickets[mediaID] = list
        }
    }

    /// Synchronously invalidates every outstanding decode ticket for `mediaID` (stand-ins, tile
    /// pictures, and viewer full decodes) and drops queued/waiting callbacks for it.
    func invalidateTickets(for mediaID: String) {
        if let list = outstandingTickets.removeValue(forKey: mediaID) {
            for ticket in list { ticket.invalidate() }
        }
        queued.removeAll { $0.mediaID == mediaID }
        let prefix = mediaID + "|"
        let thumbKey = "t|" + mediaID
        for key in Array(tickets.keys) where key == thumbKey || key.hasPrefix(prefix) {
            tickets.removeValue(forKey: key)?.invalidate()
        }
        for key in Array(waiting.keys) where key.hasPrefix(prefix) {
            for callback in waiting.removeValue(forKey: key) ?? [] { callback(nil) }
        }
        if let waiters = thumbWaiting.removeValue(forKey: thumbKey) {
            for callback in waiters { callback(nil) }
        }
    }

    /// Synchronously invalidates every outstanding ticket whose `mediaID` is no longer permitted
    /// by `mayStart` (called on visit revisions, model hide changes, and gallery removals).
    func invalidateDisallowedTickets() {
        guard let mayStart else { return }
        for mediaID in Array(outstandingTickets.keys) where !mayStart(mediaID) {
            invalidateTickets(for: mediaID)
        }
    }

    func thumb(_ item: ChatMedia, then done: @escaping (UIImage?) -> Void) {
        let key = item.id as NSString
        let cached = thumbs.object(forKey: key)
        guard cached != nil || item.thumb != nil else { return done(nil) }
        // Gate (a): ask the live visit before delivering a cached stand-in or scheduling a decode.
        guard mayStart?(item.id) ?? true else {
            #if DEBUG
            thumbDecodesRefusedForTest[item.id, default: 0] += 1
            onDecodeEventForTest?()
            #endif
            return done(nil)
        }
        if let cached { return done(cached) }
        guard let data = item.thumb else { return done(nil) }
        let ticketKey = "t|" + item.id
        // One decode per stand-in however many ask: a second ask waits on the first's ticket.
        if thumbWaiting[ticketKey] != nil {
            thumbWaiting[ticketKey]?.append(done)
            return
        }
        guard let ticket = authorize(item.id) else {
            #if DEBUG
            thumbDecodesRefusedForTest[item.id, default: 0] += 1
            onDecodeEventForTest?()
            #endif
            return done(nil)
        }
        thumbWaiting[ticketKey] = [done]
        tickets[ticketKey] = ticket
        #if DEBUG
        thumbDecodesStartedForTest[item.id, default: 0] += 1
        noteDecodeActiveForTest(item.id, delta: 1)
        #endif
        Task { [weak self] in
            #if DEBUG
            defer { self?.noteDecodeActiveForTest(item.id, delta: -1) }
            #endif
            defer { self?.releaseTicket(ticket, for: item.id) }
            // Gate (b): recheck permission on the main actor immediately before detached decode.
            guard let self, self.tickets[ticketKey] === ticket, ticket.isValid else {
                if let self, !ticket.isValid {
                    #if DEBUG
                    self.thumbDecodesRefusedForTest[item.id, default: 0] += 1
                    self.onDecodeEventForTest?()
                    #endif
                }
                return
            }
            guard self.mayStart?(item.id) ?? true else {
                #if DEBUG
                self.thumbDecodesRefusedForTest[item.id, default: 0] += 1
                self.onDecodeEventForTest?()
                #endif
                ticket.invalidate()
                self.tickets[ticketKey] = nil
                let waiters = self.thumbWaiting.removeValue(forKey: ticketKey) ?? []
                for waiter in waiters { waiter(nil) }
                return
            }
            let image = await Task.detached(priority: .userInitiated) { [weak self] () -> UIImage? in
                #if DEBUG
                await self?.waitIfHeldOffMainForTest(item.id, kind: .thumb)
                #endif
                guard ticket.isValid else { return nil }
                #if DEBUG
                self?.recordThumbDecoderEntryForTest(item.id)
                #endif
                let decoded = ChatPictures.decodeSmall(data, maxPixels: 64).flatMap(Self.softened)
                guard ticket.isValid else { return nil }
                return decoded
            }.value
            guard ticket.isValid else {
                #if DEBUG
                self.thumbDecodesRefusedForTest[item.id, default: 0] += 1
                self.onDecodeEventForTest?()
                #endif
                if self.tickets[ticketKey] === ticket {
                    self.tickets[ticketKey] = nil
                    for waiter in self.thumbWaiting.removeValue(forKey: ticketKey) ?? [] { waiter(nil) }
                }
                return
            }
            guard self.tickets[ticketKey] === ticket else { return }
            self.tickets[ticketKey] = nil
            let waiters = self.thumbWaiting.removeValue(forKey: ticketKey) ?? []
            // Gate (c): recheck permission before caching or delivering the decoded stand-in.
            let allowed = ticket.isValid && (self.mayStart?(item.id) ?? true)
            let shown = allowed ? image : nil
            if let shown {
                self.thumbs.setObject(shown, forKey: key)
                #if DEBUG
                self.thumbImagesDeliveredForTest[item.id, default: 0] += 1
                #endif
            } else if !allowed {
                #if DEBUG
                self.thumbDecodesRefusedForTest[item.id, default: 0] += 1
                self.onDecodeEventForTest?()
                #endif
            }
            for waiter in waiters { waiter(shown) }
        }
    }

    // CIContext is safe to share across threads (Core Image).
    private nonisolated(unsafe) static let softening = CIContext(options: [.cacheIntermediates: false])

    /// The stand-in, blurred: shown large (a gallery tile, a bubble) it reads as a soft picture,
    /// never as enlarged blocks (lead, chat-gallery captures-1). Off the main thread.
    nonisolated static func softened(_ image: UIImage) -> UIImage? {
        guard let cg = image.cgImage else { return image }
        let input = CIImage(cgImage: cg)
        let radius = max(1.5, Double(max(cg.width, cg.height)) / 24)
        let blurred = input.clampedToExtent().applyingGaussianBlur(sigma: radius).cropped(to: input.extent)
        guard let out = softening.createCGImage(blurred, from: input.extent) else { return image }
        return UIImage(cgImage: out, scale: image.scale, orientation: image.imageOrientation)
    }

    /// The item's picture at bubble size; nil when it has no file yet or it is no picture.
    /// Asked as each decode begins, by media id: false and none starts (the gallery asks its
    /// visit, which may have covered the item before the gallery heard; independent review 13).
    var mayStart: ((String) -> Bool)?

    func load(_ item: ChatMedia, then done: @escaping (UIImage?) -> Void) {
        guard let file = item.file else { return done(nil) }
        // Gate (a): ask the live visit before delivering a cached picture or queueing a decode.
        guard mayStart?(item.id) ?? true else {
            #if DEBUG
            loadDecodesRefusedForTest[item.id, default: 0] += 1
            onDecodeEventForTest?()
            #endif
            return done(nil)
        }
        let key = Self.key(item)
        if let image = cache.object(forKey: key as NSString) { return done(image) }
        if waiting[key] != nil {
            waiting[key]?.append(done)
            asked[key] = item
            return
        }
        guard let ticket = authorize(item.id) else {
            #if DEBUG
            loadDecodesRefusedForTest[item.id, default: 0] += 1
            onDecodeEventForTest?()
            #endif
            return done(nil)
        }
        waiting[key] = [done]
        asked[key] = nil
        let video = item.kind == .video
        let pixels = maxPixels
        let signpost = decodeSignpost
        tickets[key] = ticket
        let start = { [weak self] in
            guard let self else { return }
            guard self.tickets[key] === ticket, self.waiting[key] != nil, ticket.isValid else {
                self.releaseTicket(ticket, for: item.id)
                return
            }
            guard self.mayStart?(item.id) ?? true else {
                #if DEBUG
                self.loadDecodesRefusedForTest[item.id, default: 0] += 1
                self.onDecodeEventForTest?()
                #endif
                ticket.invalidate()
                self.releaseTicket(ticket, for: item.id)
                if self.tickets[key] === ticket { self.tickets[key] = nil }
                for callback in self.waiting.removeValue(forKey: key) ?? [] { callback(nil) }
                return
            }
            running += 1
            #if DEBUG
            loadDecodesStartedForTest[item.id, default: 0] += 1
            noteDecodeActiveForTest(item.id, delta: 1)
            #endif
            Task { [weak self] in
                #if DEBUG
                defer { self?.noteDecodeActiveForTest(item.id, delta: -1) }
                #endif
                defer { self?.releaseTicket(ticket, for: item.id) }
                // Nobody waits any more (cancelled before the decode began), or the owner says the
                // picture may not be made now (covered since it was asked for, before the owner
                // heard): none starts.
                guard let self else { return }
                guard self.tickets[key] === ticket, self.waiting[key] != nil, ticket.isValid else {
                    if !ticket.isValid {
                        #if DEBUG
                        self.loadDecodesRefusedForTest[item.id, default: 0] += 1
                        self.onDecodeEventForTest?()
                        #endif
                    }
                    self.running -= 1
                    self.startQueued()
                    return
                }
                // Gate (b): recheck permission on the main actor immediately before detached decode.
                guard self.mayStart?(item.id) ?? true else {
                    #if DEBUG
                    self.loadDecodesRefusedForTest[item.id, default: 0] += 1
                    self.onDecodeEventForTest?()
                    #endif
                    ticket.invalidate()
                    if self.tickets[key] === ticket { self.tickets[key] = nil }
                    for callback in self.waiting.removeValue(forKey: key) ?? [] { callback(nil) }
                    self.running -= 1
                    self.startQueued()
                    return
                }
                self.decodesStarted += 1
                let image = await Task.detached(priority: .userInitiated) { [weak self] () -> UIImage? in
                    #if DEBUG
                    await self?.waitIfHeldOffMainForTest(item.id, kind: .load)
                    #endif
                    // Revoked between Gate (b) and decoder entry (a tile covered or gone): none.
                    guard ticket.isValid else { return nil }
                    #if DEBUG
                    self?.recordLoadDecoderEntryForTest(item.id)
                    #endif
                    let interval = Signposts.signposter.beginInterval(signpost)
                    defer { Signposts.signposter.endInterval(signpost, interval) }
                    let decoded = video ? await Self.firstFrame(file, maxPixels: pixels) : ChatPictures.decode(.file(file), maxPixels: pixels)
                    guard ticket.isValid else { return nil }
                    return decoded
                }.value
                self.running -= 1
                defer { self.startQueued() }
                guard ticket.isValid else {
                    #if DEBUG
                    self.loadDecodesRefusedForTest[item.id, default: 0] += 1
                    self.onDecodeEventForTest?()
                    #endif
                    if self.tickets[key] === ticket {
                        self.tickets[key] = nil
                        for callback in self.waiting.removeValue(forKey: key) ?? [] { callback(nil) }
                    }
                    return
                }
                // Cancelled, and asked for again since: the newer decode answers its waiters.
                guard self.tickets[key] === ticket || self.tickets[key] == nil else { return }
                if self.tickets[key] === ticket { self.tickets[key] = nil }
                // Gate (c): cancelled or covered while it ran: keep nothing, deliver nil.
                let allowed = ticket.isValid && (self.mayStart?(item.id) ?? true)
                let delivered = allowed ? image : nil
                if let delivered, self.waiting[key] != nil {
                    let cost = Int(delivered.size.width * delivered.scale * delivered.size.height * delivered.scale * 4)
                    self.cache.setObject(delivered, forKey: key as NSString, cost: cost)
                    #if DEBUG
                    self.loadImagesDeliveredForTest[item.id, default: 0] += 1
                    #endif
                } else if !allowed {
                    #if DEBUG
                    self.loadDecodesRefusedForTest[item.id, default: 0] += 1
                    self.onDecodeEventForTest?()
                    #endif
                }
                let callbacks = self.waiting.removeValue(forKey: key) ?? []
                // The file went from under the decode, and the item has another: that one is read.
                if allowed, image == nil, let now = self.asked.removeValue(forKey: key), now.file != file {
                    for callback in callbacks { self.load(now, then: callback) }
                    return
                }
                self.asked[key] = nil
                for callback in callbacks { callback(delivered) }
            }
        }
        if let limit, running >= limit {
            queued.append((key: key, mediaID: item.id, start: start))
        } else {
            start()
        }
    }

    /// No one wants `item`'s picture any more (its tile scrolled away, or covered): a queued
    /// decode is dropped, and one already scheduled or running is neither begun nor kept.
    func cancel(_ item: ChatMedia) {
        let key = Self.key(item)
        queued.removeAll { $0.key == key }
        waiting[key] = nil
        if let ticket = tickets.removeValue(forKey: key) {
            ticket.invalidate()
            releaseTicket(ticket, for: item.id)
        }
        let thumbKey = "t|" + item.id
        if let ticket = tickets.removeValue(forKey: thumbKey) {
            ticket.invalidate()
            releaseTicket(ticket, for: item.id)
        }
        thumbWaiting[thumbKey] = nil
    }

    /// Everything stops: nothing queued starts, nothing scheduled begins (a viewer closing).
    func cancelAll() {
        for list in outstandingTickets.values {
            for ticket in list { ticket.invalidate() }
        }
        outstandingTickets.removeAll()
        for ticket in tickets.values { ticket.invalidate() }
        tickets.removeAll()
        for waiters in waiting.values { for callback in waiters { callback(nil) } }
        waiting.removeAll()
        for waiters in thumbWaiting.values { for callback in waiters { callback(nil) } }
        thumbWaiting.removeAll()
        queued.removeAll()
    }

    /// Drops every decode not yet begun (the gallery covered): nothing more starts. Ones under
    /// way finish into the cache; their tiles are gone from the list.
    func cancelQueued() {
        for entry in queued {
            waiting[entry.key] = nil
            if let ticket = tickets.removeValue(forKey: entry.key) {
                ticket.invalidate()
                releaseTicket(ticket, for: entry.mediaID)
            }
        }
        queued.removeAll()
    }

    private func startQueued() {
        while let limit, running < limit, !queued.isEmpty {
            queued.removeFirst().start()
        }
    }

    /// A video's first frame, upright, decoded.
    nonisolated static func firstFrame(_ url: URL, maxPixels: Int) async -> UIImage? {
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: maxPixels, height: maxPixels)
        guard let frame = try? await generator.image(at: .zero).image else { return nil }
        return UIImage(cgImage: frame, scale: 3, orientation: .up)
    }
}

/// How far a download has come: a thin ring on a dark veil. With no fraction yet a short arc
/// turns, only while on screen.
final class ChatProgressRing: UIView {
    private let veil = UIView()
    private let track = CAShapeLayer()
    private let arc = CAShapeLayer()
    private var spinning = false

    override init(frame: CGRect) {
        super.init(frame: frame)
        veil.backgroundColor = UIColor.black.withAlphaComponent(0.42)
        veil.isUserInteractionEnabled = false
        addSubview(veil)
        for shape in [track, arc] {
            shape.fillColor = UIColor.clear.cgColor
            shape.lineWidth = 2.5
            shape.lineCap = .round
            layer.addSublayer(shape)
        }
        track.strokeColor = UIColor.white.withAlphaComponent(0.3).cgColor
        arc.strokeColor = UIColor.white.cgColor
        arc.strokeEnd = 0
        isUserInteractionEnabled = false
        accessibilityElementsHidden = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func layoutSubviews() {
        super.layoutSubviews()
        veil.frame = bounds
        veil.layer.cornerRadius = bounds.width / 2
        let path = UIBezierPath(
            arcCenter: CGPoint(x: bounds.midX, y: bounds.midY), radius: bounds.width / 2 - 5, startAngle: -.pi / 2, endAngle: .pi * 1.5,
            clockwise: true
        ).cgPath
        for shape in [track, arc] {
            shape.frame = bounds
            shape.path = path
        }
    }

    /// `nil` or 0: still starting (a short arc turns). Animates the arc forward only.
    func set(_ fraction: Double?) {
        let value = CGFloat(fraction ?? 0)
        if value <= 0.001 {
            arc.strokeStart = 0
            arc.strokeEnd = 0.18
            startSpinning()
            return
        }
        stopSpinning()
        arc.strokeStart = 0
        arc.strokeEnd = min(1, max(0.04, value))
    }

    private func startSpinning() {
        guard !spinning, window != nil, !UIAccessibility.isReduceMotionEnabled else { return }
        spinning = true
        let turn = CABasicAnimation(keyPath: "transform.rotation.z")
        turn.fromValue = 0
        turn.toValue = CGFloat.pi * 2
        turn.duration = 1
        turn.repeatCount = .infinity
        arc.add(turn, forKey: "spin")
    }

    private func stopSpinning() {
        guard spinning else { return }
        spinning = false
        arc.removeAnimation(forKey: "spin")
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        // Loops only on screen (ui-motion §5, rule 6).
        if window == nil { stopSpinning() } else if arc.strokeEnd <= 0.18, arc.strokeStart == 0, !isHidden { set(nil) }
    }
}

/// One photo or video's picture in a bubble, a stack card or a grid tile: the picture (its
/// stand-in first), a play plate and the length for a video, and what waits on it (a download to
/// tap, "No longer available").
final class ChatMediaTile: UIView {
    private static let playImage = UIImage(glyph: .play)
    private static var captionFonts: [UIContentSizeCategory: UIFont] = [:]

    private static func captionFont(for category: UIContentSizeCategory) -> UIFont {
        if let font = captionFonts[category] { return font }
        let font = UIFontMetrics(forTextStyle: .caption2).scaledFont(
            for: .monospacedDigitSystemFont(ofSize: 11, weight: .semibold),
            maximumPointSize: 16
        )
        captionFonts[category] = font
        return font
    }

    let imageView = UIImageView()
    // Made the first time this tile shows them: most tiles are photos that never do, and a new
    // gallery tile made during a landing was paying for all four (perf-log, 2026-12-18).
    private var playPlate: UIView?
    private var playGlyph: UIImageView?
    private var duration: PaddedLabel?
    private var badge: PaddedLabel?
    /// Both captions' font, taken when the tile is made, so the two always match.
    private let captionFont: UIFont
    private(set) var item: ChatMedia?
    private var shownKey: String?
    /// A gallery tile (chat-gallery design §5.2): what waits on it is a glyph, not words, and a
    /// video says so by its length alone where it has one.
    var isCompact = false

    override init(frame: CGRect) {
        captionFont = Self.captionFont(for: UITraitCollection.current.preferredContentSizeCategory)
        super.init(frame: frame)
        clipsToBounds = true
        layer.cornerCurve = .continuous
        backgroundColor = Palette.iconLetterFill
        imageView.contentMode = .scaleAspectFill
        imageView.clipsToBounds = true
        addSubview(imageView)
        isAccessibilityElement = false
    }

    /// The play plate, made on first need, above the picture and under the labels.
    private func ensurePlayPlate() -> UIView {
        if let playPlate { return playPlate }
        let plate = UIView()
        // The ×'s darkness: sent, received and picked videos have one play sign, and it stays in
        // sight on a busy picture.
        plate.backgroundColor = UIColor.black.withAlphaComponent(FixedChoices.messagesSendingCancelShade)
        plate.isUserInteractionEnabled = false
        let glyph = UIImageView()
        glyph.image = Self.playImage
        glyph.tintColor = .white
        glyph.contentMode = .center
        plate.addSubview(glyph)
        insertSubview(plate, aboveSubview: imageView)
        playPlate = plate
        playGlyph = glyph
        setNeedsLayout()
        return plate
    }

    /// A caption label (the length, or the badge), made on first need; the badge stays on top.
    private func makeLabel() -> PaddedLabel {
        let label = PaddedLabel()
        label.font = captionFont
        label.textColor = .white
        label.backgroundColor = UIColor.black.withAlphaComponent(0.45)
        label.clipsToBounds = true
        label.insets = UIEdgeInsets(top: 2, left: 6, bottom: 2, right: 6)
        setNeedsLayout()
        return label
    }

    private func ensureDuration() -> PaddedLabel {
        if let duration { return duration }
        let label = makeLabel()
        if let badge { insertSubview(label, belowSubview: badge) } else { addSubview(label) }
        duration = label
        return label
    }

    private func ensureBadge() -> PaddedLabel {
        if let badge { return badge }
        let label = makeLabel()
        label.numberOfLines = 1
        addSubview(label)
        badge = label
        return label
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    /// Shows `item`: the decoded picture at once when cached, else its stand-in now and the
    /// picture fading in when ready.
    func show(_ item: ChatMedia, pictures: ChatMediaPictures, radius: CGFloat) {
        self.item = item
        layer.cornerRadius = radius
        let video = item.kind == .video
        // Play only where it can play: a video still on the server says how to get it instead.
        // A gallery tile on its way shows its ring there instead (chat-gallery design §5.2).
        let hidesPlay = !video || item.state == .unavailable || item.state == .remote
            || (isCompact && (item.durationSeconds != nil || item.state == .loading))
        if hidesPlay { playPlate?.isHidden = true } else { ensurePlayPlate().isHidden = false }
        // Gone for good: the stand-in stays, faded, under its line.
        imageView.alpha = item.state == .unavailable ? 0.35 : 1
        if video, let seconds = item.durationSeconds {
            let label = ensureDuration()
            label.isHidden = false
            label.text = MessagesWording.duration(seconds)
        } else if let duration {
            duration.isHidden = true
            duration.text = nil
        }
        switch item.state {
        case .remote:
            let badge = ensureBadge()
            badge.isHidden = false
            if isCompact { badge.attributedText = Self.glyphText("arrow.down") } else { badge.text = "↓ " + MessagesWording.tapToLoad }
        case .unavailable:
            let badge = ensureBadge()
            badge.isHidden = false
            if isCompact { badge.attributedText = Self.glyphText("exclamationmark") } else { badge.text = MessagesWording.noLongerAvailable }
        default:
            badge?.isHidden = true
        }
        let key = ChatMediaPictures.key(item)
        if let image = pictures.cached(item) {
            shownKey = key
            imageView.image = image
            return
        }
        if !(pictures.mayStart?(item.id) ?? true) {
            pictures.invalidateTickets(for: item.id)
            imageView.image = nil
        }
        // Another item, or this one with nothing drawn yet (its stand-in's decode was cancelled
        // when the tile scrolled away; review indep-8): its stand-in is asked for again.
        if shownKey != key || imageView.image == nil {
            // Another item: its stand-in replaces the old picture now, never a stale one.
            if shownKey?.hasPrefix(item.id + "|") != true { imageView.image = nil }
            shownKey = key
            pictures.thumb(item) { [weak self] thumb in
                guard let self, self.shownKey == key, let thumb, self.imageView.image == nil,
                      pictures.mayStart?(item.id) ?? true else { return }
                self.imageView.image = thumb
            }
        }
        pictures.load(item) { [weak self] image in
            guard let self, self.shownKey == key, let image, pictures.mayStart?(item.id) ?? true else { return }
            UIView.transition(with: self.imageView, duration: Motion.suggestionFade, options: [.transitionCrossDissolve, .allowUserInteraction]) {
                self.imageView.image = image
            }
        }
    }

    /// The length stands at the leading foot (the tray, whose × is at the trailing corner).
    private var lengthLeads = false
    /// The play plate's side where it is not a share of the tile's (the tray).
    private var plateSide: CGFloat?
    /// A low tile of the tray: play at its leading end, clear of the ×, and no length (VoiceOver
    /// still says it).
    var isLow = false {
        didSet { if isLow != oldValue { setNeedsLayout() } }
    }

    /// A photo or a video picked and not sent yet, in the composer's tray: its picture is handed
    /// over. One still read has no play sign and no length.
    func showPicked(_ draft: ChatAttachmentDraft, picture: UIImage?, radius: CGFloat) {
        layer.cornerRadius = radius
        lengthLeads = true
        imageView.image = picture
        guard draft.kind == .video, !draft.isReading else { return }
        // One family with the × beside it: a size up.
        plateSide = CGFloat(FixedChoices.messagesTrayPlay)
        ensurePlayPlate().isHidden = false
        let label = ensureDuration()
        label.isHidden = false
        label.text = draft.durationSeconds.map(MessagesWording.duration) ?? MessagesWording.video
    }

    /// A symbol as the badge's text, in its font and color.
    private static func glyphText(_ symbol: String) -> NSAttributedString {
        let attachment = NSTextAttachment()
        attachment.image = UIImage(systemName: symbol, withConfiguration: UIImage.SymbolConfiguration(pointSize: 10, weight: .bold))?
            .withTintColor(.white, renderingMode: .alwaysOriginal)
        return NSAttributedString(attachment: attachment)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        imageView.frame = bounds
        if let playPlate, let playGlyph {
            let plate = isLow ? CGFloat(FixedChoices.messagesTrayLowPlay) : plateSide ?? min(44, bounds.width * 0.36)
            let start = effectiveUserInterfaceLayoutDirection == .leftToRight ? Spacing.s : bounds.maxX - Spacing.s - plate
            playPlate.frame = CGRect(x: isLow ? start : bounds.midX - plate / 2, y: bounds.midY - plate / 2, width: plate, height: plate)
            playPlate.layer.cornerRadius = plate / 2
            playGlyph.frame = playPlate.bounds
            playGlyph.preferredSymbolConfiguration = GlyphSize.plate(diameter: Double(plate)).configuration
        }
        if let duration {
            duration.sizeToFit()
            let atLeft = lengthLeads && effectiveUserInterfaceLayoutDirection == .leftToRight
            duration.frame.origin = CGPoint(x: atLeft ? 8 : bounds.maxX - duration.bounds.width - 8, y: bounds.maxY - duration.bounds.height - 8)
            duration.layer.cornerRadius = duration.bounds.height / 2
            duration.alpha = isLow ? 0 : 1
        }
        if let badge {
            badge.sizeToFit()
            badge.frame.size.width = min(badge.bounds.width, bounds.width - 16)
            badge.frame.origin = CGPoint(x: 8, y: bounds.maxY - badge.bounds.height - 8)
            badge.layer.cornerRadius = badge.bounds.height / 2
        }
    }
}

/// A label with room around its text.
final class PaddedLabel: UILabel {
    var insets = UIEdgeInsets.zero

    override func drawText(in rect: CGRect) { super.drawText(in: rect.inset(by: insets)) }

    override var intrinsicContentSize: CGSize {
        let inner = super.intrinsicContentSize
        return CGSize(width: ceil(inner.width + insets.left + insets.right), height: ceil(inner.height + insets.top + insets.bottom))
    }

    override func sizeThatFits(_ size: CGSize) -> CGSize {
        let inner = super.sizeThatFits(CGSize(width: size.width - insets.left - insets.right, height: size.height))
        return CGSize(width: ceil(inner.width + insets.left + insets.right), height: ceil(inner.height + insets.top + insets.bottom))
    }
}

/// A message's photos, videos or file, as `ChatMediaLayout` placed them: one picture, a stack of
/// cards (swiped through in place), a grid, or a file's card. Frames only, no Auto Layout.
final class ChatMediaView: UIView {
    private var tiles: [ChatMediaTile] = []
    /// The stack's cards on screen, top first (three at most: the rest are under them).
    private var cards: [ChatMediaTile] = []
    private let ring = ChatProgressRing()
    private let collapseButton = UIView()
    private let collapseGlyph = UIImageView(image: UIImage(glyph: .stack))
    private let countBadge = PaddedLabel()
    // A file's card.
    private let fileIcon = UIView()
    private let fileGlyph = UIImageView()
    private let fileName = UILabel()
    private let fileDetail = UILabel()
    private let fileRing = ChatProgressRing()
    /// The × of a photo or video on its way up; a file's is its icon.
    private let cancelDisc = UIView()
    private let cancelGlyph = UIImageView(image: UIImage(glyph: .close))
    /// The file's icon is the × now.
    private var fileCancels = false
    /// The top of what is in sight, in this view: above 0 where the header covers the picture's top.
    private var sightTop: CGFloat = 0

    private(set) var layout: ChatMediaLayout?
    private(set) var message: ChatMessage?
    /// The stack's top card: an index into `message.media`.
    private(set) var stackTop = 0
    private var own = false

    override init(frame: CGRect) {
        super.init(frame: frame)
        layer.cornerCurve = .continuous
        collapseButton.backgroundColor = UIColor.black.withAlphaComponent(0.4)
        collapseButton.layer.cornerRadius = 15
        collapseGlyph.tintColor = .white
        collapseGlyph.contentMode = .center
        collapseGlyph.preferredSymbolConfiguration = GlyphSize.plate(diameter: 30).configuration
        collapseButton.addSubview(collapseGlyph)
        countBadge.font = UIFontMetrics(forTextStyle: .caption2).scaledFont(for: .systemFont(ofSize: 11, weight: .semibold), maximumPointSize: 16)
        countBadge.textColor = .white
        countBadge.backgroundColor = UIColor.black.withAlphaComponent(0.45)
        countBadge.insets = UIEdgeInsets(top: 2, left: 7, bottom: 2, right: 7)
        countBadge.clipsToBounds = true
        fileIcon.layer.cornerRadius = 10
        fileIcon.layer.cornerCurve = .continuous
        fileGlyph.contentMode = .center
        fileGlyph.tintColor = .white
        fileIcon.addSubview(fileGlyph)
        fileName.numberOfLines = 2
        fileName.lineBreakMode = .byTruncatingMiddle
        // Two lines at the largest text sizes (`ChatMediaLayout`): the size keeps its unit.
        fileDetail.numberOfLines = 2
        let disc = CGFloat(FixedChoices.messagesSendingCancel)
        cancelDisc.backgroundColor = UIColor.black.withAlphaComponent(FixedChoices.messagesSendingCancelShade)
        cancelDisc.layer.cornerRadius = disc / 2
        cancelDisc.bounds = CGRect(x: 0, y: 0, width: disc, height: disc)
        cancelDisc.isUserInteractionEnabled = false
        cancelDisc.isHidden = true
        cancelGlyph.tintColor = .white
        cancelGlyph.contentMode = .center
        cancelGlyph.preferredSymbolConfiguration = GlyphSize.plate(diameter: Double(disc)).configuration
        cancelGlyph.frame = cancelDisc.bounds
        cancelDisc.addSubview(cancelGlyph)
        for view in [fileIcon, fileName, fileDetail, fileRing, ring, collapseButton, countBadge, cancelDisc] { addSubview(view) }
        isAccessibilityElement = false
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func configure(
        _ message: ChatMessage, layout: ChatMediaLayout, fonts: ChatFonts, pictures: ChatMediaPictures, stackTop: Int, transfer: Double?
    ) {
        let sameMessage = self.message?.id == message.id
        if !sameMessage { sightTop = 0 }
        let previous = sameMessage ? self.layout : nil
        let newTop = message.media.isEmpty ? 0 : stackTop % message.media.count
        // The same shapes as now: only the pictures and states change, so a move under way
        // (the stack opening, a card going to the back) is never cut short by a reconfigure.
        let place = previous != layout || newTop != self.stackTop
        self.message = message
        self.layout = layout
        self.own = message.isOwn
        self.stackTop = newTop
        let isFile = layout.style == .file
        for view in [fileIcon, fileName, fileDetail] { view.isHidden = !isFile }
        collapseButton.isHidden = layout.style != .grid
        countBadge.isHidden = layout.style != .stack
        switch layout.style {
        case .file:
            backgroundColor = message.isOwn ? MessagesDesign.ownBubble : MessagesDesign.theirBubble
            layer.cornerRadius = MessagesDesign.bubbleRadius
            layer.borderWidth = message.isOwn ? 0 : 0.5
            layer.borderColor = Palette.paperHairline.resolvedColor(with: traitCollection).cgColor
            clipsToBounds = true
            for tile in tiles + cards { tile.isHidden = true }
            configureFile(message, layout: layout, fonts: fonts)
        case .single:
            backgroundColor = .clear
            layer.borderWidth = 0
            clipsToBounds = false
            for card in cards { card.isHidden = true }
            showTiles(message.media.prefix(1).map { $0 }, frames: layout.tiles, pictures: pictures, radius: MessagesDesign.bubbleRadius, place: place)
        case .grid:
            backgroundColor = .clear
            layer.borderWidth = 0
            for card in cards { card.isHidden = true }
            showTiles(message.media, frames: layout.tiles, pictures: pictures, radius: 6, place: place)
            // The grid's outer corners are the bubble's: its view rounds the whole block.
            layer.cornerRadius = MessagesDesign.bubbleRadius
            if place { clipsToBounds = true }
            collapseButton.frame = layout.collapse ?? .zero
            collapseGlyph.frame = collapseButton.bounds
            if let previous, previous.style == .stack { spread(from: previous, count: message.media.count) }
        case .stack:
            backgroundColor = .clear
            layer.borderWidth = 0
            clipsToBounds = false
            showStack(message, layout: layout, pictures: pictures, animated: false, place: place)
            if let previous, previous.style == .grid, place, !Motion.prefersCrossfade, window != nil {
                gather(count: message.media.count)
            } else if place {
                for tile in tiles { tile.isHidden = true }
            }
        }
        setTransfer(transfer)
    }

    // MARK: Pictures

    private func tile(_ index: Int, in pool: inout [ChatMediaTile]) -> ChatMediaTile {
        while pool.count <= index {
            let tile = ChatMediaTile()
            insertSubview(tile, belowSubview: ring)
            pool.append(tile)
        }
        return pool[index]
    }

    private func showTiles(_ items: [ChatMedia], frames: [CGRect], pictures: ChatMediaPictures, radius: CGFloat, place: Bool = true) {
        for (index, item) in items.enumerated() where index < frames.count {
            let view = tile(index, in: &tiles)
            view.isHidden = false
            if place {
                view.transform = .identity
                view.frame = frames[index]
            }
            view.show(item, pictures: pictures, radius: place ? radius : view.layer.cornerRadius)
        }
        for index in items.count..<max(items.count, tiles.count) { tiles[index].isHidden = true }
    }

    /// The stack: the top card straight, the two under it turned a little either way.
    private func showStack(_ message: ChatMessage, layout: ChatMediaLayout, pictures: ChatMediaPictures, animated: Bool, place: Bool = true) {
        let items = message.media
        let count = min(3, items.count)
        let frame = layout.tiles.first ?? .zero
        guard place else {
            for slot in 0..<min(count, cards.count) {
                cards[slot].show(items[(stackTop + slot) % items.count], pictures: pictures, radius: MessagesDesign.bubbleRadius)
            }
            return
        }
        for slot in 0..<count {
            let view = tile(slot, in: &cards)
            view.isHidden = false
            view.transform = .identity
            view.bounds = CGRect(origin: .zero, size: frame.size)
            view.center = CGPoint(x: frame.midX, y: frame.midY)
            view.show(items[(stackTop + slot) % items.count], pictures: pictures, radius: MessagesDesign.bubbleRadius)
            view.transform = Self.stackTransform(slot: slot)
        }
        for slot in count..<max(count, cards.count) { cards[slot].isHidden = true }
        // Top card on top.
        for slot in (0..<count).reversed() { insertSubview(cards[slot], belowSubview: ring) }
        countBadge.text = MessagesWording.itemOf(stackTop + 1, items.count)
        countBadge.sizeToFit()
        countBadge.frame.origin = CGPoint(x: frame.maxX - countBadge.bounds.width - 8, y: frame.minY + 8)
        countBadge.layer.cornerRadius = countBadge.bounds.height / 2
        bringSubviewToFront(countBadge)
        bringSubviewToFront(ring)
        bringSubviewToFront(cancelDisc)
    }

    /// The pile opening: each tile leaves the pile's place (its card's turn) for its own in the
    /// grid, on the content spring (ui-motion §3, `content`), the cards under the top arriving.
    private func spread(from stack: ChatMediaLayout, count: Int) {
        guard !Motion.prefersCrossfade, window != nil, let card = stack.tiles.first else { return }
        let targets = tiles.prefix(count).map(\.frame)
        // The view clips to the grid's corners: let the pile show while it opens.
        clipsToBounds = false
        for (index, tile) in tiles.prefix(count).enumerated() {
            let slot = (index - stackTop + count) % count
            tile.frame = card
            tile.transform = Self.stackTransform(slot: min(slot, 2))
            tile.layer.cornerRadius = MessagesDesign.bubbleRadius
            tile.alpha = slot < 3 ? 1 : 0
            if slot == 0 { bringSubviewToFront(tile) }
            // A tile made for this grid has had no layout yet: its picture would grow from a
            // zero frame inside the spring, a blank card for the first frames (media-polish).
            tile.layoutIfNeeded()
        }
        // The × stays over the card it cancels.
        bringSubviewToFront(cancelDisc)
        bringSubviewToFront(collapseButton)
        collapseButton.alpha = 0
        Motion.animate(Motion.content, changes: {
            for (index, tile) in self.tiles.prefix(count).enumerated() {
                tile.transform = .identity
                tile.frame = targets[index]
                tile.layer.cornerRadius = 6
                tile.alpha = 1
            }
            self.collapseButton.alpha = 1
        }, completion: Motion.ensured(Motion.contentSpring) {
            self.clipsToBounds = self.layout?.style == .grid
        })
    }

    /// The grid closing back into its pile: every tile, with its own crop, moves to its card's
    /// place and turn (the ones under the top three to the bottom of the pile); the cards take
    /// over in the same frame once it rests, so nothing vanishes or changes crop on the way.
    private func gather(count: Int) {
        guard let card = layout?.tiles.first else { return }
        let shown = cards.prefix(3).filter { !$0.isHidden }
        for view in shown { view.alpha = 0 }
        clipsToBounds = false
        // The top card's tile on top, the rest in the pile's order under it.
        for slot in (0..<count).reversed() {
            let index = (stackTop + slot) % count
            guard index < tiles.count else { continue }
            insertSubview(tiles[index], belowSubview: countBadge)
        }
        countBadge.alpha = 0
        Motion.animate(Motion.content, changes: {
            for (index, tile) in self.tiles.prefix(count).enumerated() {
                let slot = (index - self.stackTop + count) % count
                tile.transform = .identity
                tile.frame = card
                tile.transform = Self.stackTransform(slot: min(slot, 2))
                tile.layer.cornerRadius = MessagesDesign.bubbleRadius
            }
            self.countBadge.alpha = 1
        }, completion: Motion.ensured(Motion.contentSpring) {
            guard self.layout?.style == .stack else { return }
            for view in shown { view.alpha = 1 }
            for tile in self.tiles {
                tile.isHidden = true
                tile.transform = .identity
            }
        })
    }

    nonisolated static func stackTransform(slot: Int) -> CGAffineTransform {
        let turn = CGFloat(FixedChoices.messagesStackTurn) * .pi / 180
        switch slot {
        case 0: return .identity
        case 1: return CGAffineTransform(translationX: 7, y: -2).rotated(by: turn)
        default: return CGAffineTransform(translationX: -7, y: -1).rotated(by: -turn * 0.8)
        }
    }

    /// The top card follows a finger sideways (`dx` points), the next card rising toward the top.
    func setStackDrag(_ dx: CGFloat) {
        guard layout?.style == .stack, let top = cards.first else { return }
        let width = max(1, bounds.width)
        let progress = min(1, abs(dx) / width)
        top.transform = CGAffineTransform(translationX: dx, y: abs(dx) * 0.05).rotated(by: dx / width * 0.16)
        if cards.count > 1 {
            let back = Self.stackTransform(slot: 1)
            cards[1].transform = CGAffineTransform(
                a: back.a + (1 - back.a) * progress, b: back.b * (1 - progress), c: back.c * (1 - progress), d: back.d + (1 - back.d) * progress,
                tx: back.tx * (1 - progress), ty: back.ty * (1 - progress)
            )
        }
        countBadge.alpha = 1 - progress
    }

    /// The swipe ended: past the line the top card goes behind the others and the next one is
    /// on top; short of it the stack settles back. Both leave at the finger's pace (`velocity`,
    /// points per second along x).
    func endStackDrag(commit direction: Int?, velocity: CGFloat = 0, pictures: ChatMediaPictures, onChange: @escaping (Int) -> Void) {
        guard layout?.style == .stack, let message, let layout else { return }
        let dx = cards.first?.transform.tx ?? 0
        guard let direction, cards.count > 1 else {
            let back = Motion.releaseVelocity(speed: dx < 0 ? velocity : -velocity, distance: abs(dx), spring: Motion.zoomReturnSpring)
            Motion.animate(Motion.even(Motion.zoomReturnSpring, velocity: back), crossfading: self, changes: {
                for (slot, card) in self.cards.enumerated() where !card.isHidden { card.transform = Self.stackTransform(slot: slot) }
                self.countBadge.alpha = 1
            })
            return
        }
        let count = message.media.count
        let next = (stackTop + (direction > 0 ? count - 1 : 1)) % count
        let top = cards[0]
        let away = CGFloat(direction) * bounds.width * 0.75
        let reduce = Motion.prefersCrossfade
        // Out to the side, then behind the others into the back slot.
        if reduce {
            // Reduce Motion: the next card takes the top in a crossfade, nothing slides.
            Motion.crossfade(self) {
                self.stackTop = next
                onChange(next)
                self.showStack(message, layout: layout, pictures: pictures, animated: false)
            }
            return
        }
        // Thrown aside on `quick`, a spring that keeps going from where it is if another swipe
        // comes (it was a 0.16 s ease: docs/ui-motion.md §3).
        let left = away - dx
        let pace = Motion.releaseVelocity(speed: left < 0 ? -velocity : velocity, distance: abs(left), spring: Motion.quickSpring)
        Motion.animate(Motion.even(Motion.quickSpring, velocity: pace), changes: {
            top.transform = CGAffineTransform(translationX: away, y: 6).rotated(by: CGFloat(direction) * 0.2)
        }, completion: Motion.ensured(Motion.quickSpring) {
            // The cell was given another message meanwhile (reused): this throw is no longer its.
            guard self.message?.id == message.id else { return }
            self.stackTop = next
            onChange(next)
            self.showStack(message, layout: layout, pictures: pictures, animated: true)
            guard !reduce else { return }
            // The new layout is in place; the cards glide from where they were drawn.
            let landing = self.cards.prefix(3).map(\.transform)
            if self.cards.count > 1 { self.cards[0].transform = Self.stackTransform(slot: 1) }
            if let last = self.cards.prefix(3).last { last.transform = CGAffineTransform(translationX: away * 0.5, y: 6) }
            self.countBadge.alpha = 0
            Motion.animate(Motion.even(Motion.zoomReturnSpring), changes: {
                for (slot, card) in self.cards.prefix(3).enumerated() { card.transform = landing[slot] }
                self.countBadge.alpha = 1
            })
        })
    }

    // MARK: File

    private func configureFile(_ message: ChatMessage, layout: ChatMediaLayout, fonts: ChatFonts) {
        guard let file = message.file else { return }
        let own = message.isOwn
        fileIcon.frame = layout.fileIcon
        // On the user's own bubble the plate is the bubble's text color, faint, under that color's
        // glyph: it reads in both appearances (the own bubble is ink in light, paper in dark).
        fileIcon.backgroundColor = own ? MessagesDesign.ownText.withAlphaComponent(0.16) : Palette.accentOnPaper
        fileGlyph.tintColor = own ? MessagesDesign.ownText : .white
        fileGlyph.frame = fileIcon.bounds
        fileGlyph.image = fileCancels ? UIImage(glyph: .close) : UIImage(systemName: Self.symbol(for: file))
        fileGlyph.preferredSymbolConfiguration = GlyphSize.plate(diameter: Double(layout.fileIcon.width)).configuration
        fileName.frame = layout.fileName
        fileName.font = fonts.cardAuthor
        fileName.textColor = own ? fonts.ownText : fonts.theirText
        fileName.text = layout.nameText
        fileDetail.frame = layout.fileDetail
        fileDetail.font = fonts.cardMeta
        fileDetail.textColor = own ? MessagesDesign.ownTextSecondary : Palette.inkSecondary
        switch file.state {
        case .unavailable: fileDetail.text = MessagesWording.noLongerAvailable
        case .remote: fileDetail.text = "↓ " + layout.detailText
        default: fileDetail.text = layout.detailText
        }
    }

    /// The file's symbol, from its MIME type and its name's extension.
    nonisolated static func symbol(for file: ChatFile) -> String {
        let type = UTType(mimeType: file.mimeType) ?? UTType(filenameExtension: (file.name as NSString).pathExtension)
        guard let type else { return "doc" }
        if type.conforms(to: .pdf) { return "doc.richtext" }
        if type.conforms(to: .image) { return "photo" }
        if type.conforms(to: .movie) || type.conforms(to: .video) { return "film" }
        if type.conforms(to: .audio) { return "waveform" }
        if type.conforms(to: .archive) { return "doc.zipper" }
        if type.conforms(to: .spreadsheet) { return "tablecells" }
        if type.conforms(to: .presentation) { return "rectangle.on.rectangle" }
        if type.conforms(to: .text) || type.conforms(to: .plainText) { return "doc.text" }
        return "doc"
    }

    // MARK: Transfers

    /// A file, or the user's own photo loading again on this phone, shows the ring with its
    /// fraction (nil hides it). What moves under a bar has none: the user's own message on its way,
    /// which shows the × that cancels it, and someone's photos and videos
    /// (`ChatMessageCell.showSendingBar`).
    func setTransfer(_ fraction: Double?) {
        guard let message, let layout else { return }
        let uploading = message.isOwn && message.delivery == .sending
        let loading = message.media.contains { $0.state == .loading } || message.file?.state == .loading
        let isFile = layout.style == .file
        let shows = loading && !uploading && fraction != nil && (isFile || message.isOwn)
        showCancel(uploading ? isFile ? .null : cancelPlace : nil, file: isFile)
        ring.isHidden = isFile || !shows
        fileRing.isHidden = !isFile || !shows
        fileGlyph.isHidden = isFile && shows
        guard shows else { return }
        if isFile {
            fileRing.frame = layout.fileIcon
            return fileRing.set(fraction)
        }
        let side: CGFloat = 44
        let anchor = layout.style == .stack ? (layout.tiles.first ?? bounds) : CGRect(origin: .zero, size: layout.size)
        ring.frame = CGRect(x: anchor.midX - side / 2, y: anchor.midY - side / 2, width: side, height: side)
        ring.set(fraction)
        bringSubviewToFront(ring)
    }

    /// - Parameter disc: where the × goes, null on a picture too small for it (the menu cancels)
    ///   and for a file, whose icon is the ×; nil when there is nothing to cancel.
    private func showCancel(_ disc: CGRect?, file: Bool) {
        if fileCancels != (file && disc != nil) {
            fileCancels.toggle()
            if let shown = message?.file { fileGlyph.image = fileCancels ? UIImage(glyph: .close) : UIImage(systemName: Self.symbol(for: shown)) }
        }
        let place = disc.flatMap { $0.isNull ? nil : $0 }
        if let place { cancelDisc.center = CGPoint(x: place.midX, y: place.midY) }
        if cancelDisc.isHidden != (place == nil) { cancelDisc.isHidden = place == nil }
        // Every time: tiles and cards are put in front as they change places.
        if place != nil { bringSubviewToFront(cancelDisc) }
    }

    /// The × keeps to the top of the part of its picture that is in sight: stopping an upload stays
    /// one tap where the header covers the picture's top (owner's lead, 2026-12-23).
    /// - Parameter top: the header's lower edge, in this view.
    func keepCancelInSight(below top: CGFloat) {
        let top = max(0, top)
        guard sightTop != top else { return }
        sightTop = top
        guard !cancelDisc.isHidden else { return }
        showCancel(cancelPlace, file: false)
    }

    /// The picture whose corner has the ×: the top card, or the first of a grid.
    private var cancelAnchor: CGRect { layout?.tiles.first ?? CGRect(origin: .zero, size: layout?.size ?? .zero) }

    private var cancelPlace: CGRect {
        // A grid's pictures are cancelled together: the × goes down past the first of them.
        let block = layout?.style == .grid ? CGRect(origin: .zero, size: layout?.size ?? .zero) : cancelAnchor
        return Self.cancelDisc(in: cancelAnchor, within: block, sightTop: sightTop)
    }

    /// The ×'s disc in the top left corner of `picture`; null where its 44 pt target would reach the
    /// middle, where a tap plays.
    /// Its picture's top out of sight (`sightTop`), it stands as far under that edge instead, down
    /// to the foot of `block`: never over the play sign, which is beside its way down on any picture
    /// of `messagesMediaMinWidth`.
    nonisolated static func cancelDisc(in picture: CGRect, within block: CGRect? = nil, sightTop: CGFloat = 0) -> CGRect {
        let side = CGFloat(FixedChoices.messagesSendingCancel), inset = CGFloat(8)
        var disc = CGRect(x: picture.minX + inset, y: picture.minY + inset, width: side, height: side)
        let middle = CGRect(x: picture.midX - 22, y: picture.midY - 22, width: 44, height: 44)
        if target(of: disc).intersects(middle) { return .null }
        disc.origin.y = max(disc.minY, min(sightTop + inset, (block ?? picture).maxY - inset - side))
        return disc
    }

    #if DEBUG
    var cancelForTest: CGRect { cancelDisc.isHidden ? .null : cancelDisc.frame }
    /// No picture stands over the ×.
    var cancelIsOnTopForTest: Bool {
        guard !cancelDisc.isHidden, let disc = subviews.firstIndex(of: cancelDisc) else { return false }
        return (cards + tiles).allSatisfy { subviews.firstIndex(of: $0).map { $0 < disc } ?? true }
    }
    #endif

    private nonisolated static func target(of disc: CGRect) -> CGRect {
        disc.insetBy(dx: min(0, (disc.width - 44) / 2), dy: min(0, (disc.height - 44) / 2))
    }

    // MARK: Hit testing

    enum Part: Equatable { case item(Int), cancel, collapse, file, none }

    func part(at point: CGPoint) -> Part {
        guard let layout, let message else { return .none }
        if !cancelDisc.isHidden, Self.target(of: cancelDisc.frame).contains(point) { return .cancel }
        if fileCancels, layout.fileIcon.insetBy(dx: -10, dy: -10).contains(point) { return .cancel }
        switch layout.style {
        case .file:
            return bounds.contains(point) ? .file : .none
        case .single:
            return bounds.contains(point) ? .item(0) : .none
        case .stack:
            return bounds.contains(point) ? .item(stackTop) : .none
        case .grid:
            if let collapse = layout.collapse, collapse.insetBy(dx: -8, dy: -8).contains(point) { return .collapse }
            if let index = layout.tiles.firstIndex(where: { $0.contains(point) }), index < message.media.count { return .item(index) }
            return .none
        }
    }

    /// The view showing item `index` now (the viewer zooms from and back to it), nil when it is
    /// not the one on top of a stack.
    func view(forItem index: Int) -> UIView? {
        guard let layout else { return nil }
        switch layout.style {
        case .single: return tiles.first
        case .grid: return index < tiles.count ? tiles[index] : nil
        case .stack: return index == stackTop ? cards.first : nil
        case .file: return nil
        }
    }

    func setItemHidden(_ index: Int?) {
        for tile in tiles + cards { tile.imageView.alpha = 1 }
        guard let index, let view = view(forItem: index) as? ChatMediaTile else { return }
        view.imageView.alpha = 0
    }

    /// What VoiceOver reads for the block.
    var spokenDescription: String {
        guard let message else { return "" }
        if let file = message.file { return "\(MessagesWording.file), \(file.name), \(fileDetail.text ?? "")" }
        let videos = message.media.filter { $0.kind == .video }.count
        var line = MessagesWording.mediaLine(photos: message.media.count - videos, videos: videos)
        if layout?.style == .stack { line += ", " + MessagesWording.itemOf(stackTop + 1, message.media.count) }
        return line
    }
}
#endif
