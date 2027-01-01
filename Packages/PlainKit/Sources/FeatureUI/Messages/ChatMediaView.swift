#if os(iOS)
import AVFoundation
import BrowserCore
import DesignSystem
import ImageIO
import os
import PerfSignposts
import UIKit
import UniformTypeIdentifiers

/// A decode's revocable permission, checked off the main thread at decoder entry and before a
/// result: invalidated on the main thread when the item is covered or leaves the list, so nothing
/// covered is decoded.
nonisolated final class DecodeTicket: Sendable {
    private let valid = OSAllocatedUnfairLock(initialState: true)
    init() {}
    var isValid: Bool { valid.withLock { $0 } }
    func invalidate() { valid.withLock { $0 = false } }
    func cancel() { invalidate() }
    var isCancelled: Bool { !isValid }
}

/// A conversation's decoded media pictures, decoded off the main thread once however many cells
/// ask. The message's tiny stand-in shows until the picture lands.
final class ChatMediaPictures {
    private let cache = NSCache<NSString, UIImage>()
    /// By key (a stand-in's: "t|" and the item).
    private var tickets: [String: DecodeTicket] = [:]
    private var outstandingTickets: [String: [DecodeTicket]] = [:]
    private var thumbWaiting: [String: [(UIImage?) -> Void]] = [:]
    /// The soft pictures of a preview, softest first (`PhotoSoftness`).
    private final class Soft {
        let steps: [UIImage]
        init(_ steps: [UIImage]) { self.steps = steps }
    }
    private let thumbs = NSCache<NSString, Soft>()
    /// By item, until its picture is here.
    private var waits: [String: PhotoWait] = [:]
    private var waiting: [String: [(UIImage?) -> Void]] = [:]
    /// In pixels, the largest side.
    private let maxPixels: Int
    /// Decodes at once (the gallery's fling); nil: no limit (the chat's).
    private let limit: Int?
    private var running = 0
    /// Oldest first, while `limit` is reached.
    private var queued: [(key: String, mediaID: String, start: () -> Void)] = []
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

    /// Decodes by stage, by media id and kind, for tests.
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

    /// While true, accepted decodes pause before the decoder checks their ticket, so a test can revoke
    /// them there. With `heldMediaIDForTest`, only that media id's.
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

    /// Whatever `mayStart` says: nothing may be stored for a covered item.
    func hasRawCachedForTest(_ item: ChatMedia) -> Bool {
        (item.shown != nil && cache.object(forKey: Self.key(item) as NSString) != nil)
            || thumbs.object(forKey: item.id as NSString) != nil
    }
    #endif

    /// The chat's, or the gallery's.
    private let decodeSignpost: StaticString

    init(
        maxPixels: Int = FixedChoices.messagesMediaBubblePixels, limit: Int? = nil, cacheBytes: Int = FixedChoices.messagesMediaCacheBytes,
        decodeSignpost: StaticString = Signposts.messagesMediaDecode
    ) {
        self.decodeSignpost = decodeSignpost
        self.maxPixels = maxPixels
        self.limit = limit
        cache.totalCostLimit = cacheBytes
        thumbs.totalCostLimit = FixedChoices.messagesSoftCacheBytes
    }

    /// By the item, not its file: an upload moves from the picked copy to the prepared one, and both
    /// show the same picture.
    nonisolated static func key(_ item: ChatMedia) -> String { item.id + (item.file == nil && item.smaller != nil ? "|s" : "|") }

    /// The item as asked for again while its picture was made: the picked copy may go from under the
    /// decode once the prepared one is there.
    private var asked: [String: ChatMedia] = [:]

    /// Until the item's own picture is made.
    func keepStandIn(_ image: UIImage, for mediaID: String) { thumbs.setObject(Soft([image]), forKey: mediaID as NSString) }

    /// Empty until `thumb` has answered, for an item no longer allowed, and for a picture that is no preview.
    func softSteps(_ item: ChatMedia) -> [UIImage] {
        guard mayStart?(item.id) ?? true, let steps = thumbs.object(forKey: item.id as NSString)?.steps, steps.count > 1 else { return [] }
        return steps
    }

    /// The wait begins with the first tile that shows it.
    func wait(for mediaID: String) -> PhotoWait {
        if let wait = waits[mediaID] { return wait }
        let wait = PhotoWait(since: CACurrentMediaTime())
        waits[mediaID] = wait
        return wait
    }

    /// Nil: no more than before.
    func report(_ fraction: Double, for mediaID: String) -> TimeInterval? {
        var wait = wait(for: mediaID)
        defer { waits[mediaID] = wait }
        return wait.report(fraction, at: CACurrentMediaTime())
    }

    /// By message, until all of it is here.
    var comings: [UUID: PhotoComing] = [:]
    /// When bytes last came for any of them.
    var heardAt: TimeInterval = 0

    func endWait(for mediaID: String) { waits[mediaID] = nil }

    /// Made beside the photo's decode, for one that was waited for. Empty: it was covered meanwhile.
    func clearSteps(of image: UIImage, for mediaID: String, then done: @escaping ([UIImage]) -> Void) {
        guard let picture = image.cgImage, let ticket = authorize(mediaID) else { return done([]) }
        Task { [weak self] in
            let steps = await Task.detached(priority: .userInitiated) {
                ticket.isValid ? PhotoSoftness.clearing(picture).map { UIImage(cgImage: $0) } : []
            }.value
            guard let self else { return }
            self.releaseTicket(ticket, for: mediaID)
            done(ticket.isValid && self.mayStart?(mediaID) ?? true ? steps : [])
        }
    }

    func cached(_ item: ChatMedia) -> UIImage? {
        guard item.shown != nil, mayStart?(item.id) ?? true else { return nil }
        return cache.object(forKey: Self.key(item) as NSString)
    }

    /// Nil when `mayStart` refuses. Tracked until `releaseTicket(_:for:)` or revocation.
    func authorize(_ mediaID: String) -> DecodeTicket? {
        guard mayStart?(mediaID) ?? true else { return nil }
        let ticket = DecodeTicket()
        outstandingTickets[mediaID, default: []].append(ticket)
        return ticket
    }

    func releaseTicket(_ ticket: DecodeTicket, for mediaID: String) {
        guard var list = outstandingTickets[mediaID] else { return }
        list.removeAll { $0 === ticket }
        if list.isEmpty {
            outstandingTickets.removeValue(forKey: mediaID)
        } else {
            outstandingTickets[mediaID] = list
        }
    }

    /// Its queued and waiting callbacks go too.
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
        // Gate (a): before delivering a cached stand-in or scheduling a decode.
        guard mayStart?(item.id) ?? true else {
            #if DEBUG
            thumbDecodesRefusedForTest[item.id, default: 0] += 1
            onDecodeEventForTest?()
            #endif
            return done(nil)
        }
        if let cached { return done(cached.steps.last) }
        guard let data = item.thumb else { return done(nil) }
        let ticketKey = "t|" + item.id
        // A second ask waits on the first's ticket.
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
            // Gate (b): right before the detached decode.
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
            let steps = await Task.detached(priority: .userInitiated) { [weak self] () -> [UIImage]? in
                #if DEBUG
                await self?.waitIfHeldOffMainForTest(item.id, kind: .thumb)
                #endif
                guard ticket.isValid else { return nil }
                #if DEBUG
                self?.recordThumbDecoderEntryForTest(item.id)
                #endif
                let decoded = ChatPictures.decodeSmall(data, maxPixels: 64)?.cgImage.map { PhotoSoftness.waiting($0).map { UIImage(cgImage: $0) } }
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
            // Gate (c): before caching or delivering.
            let allowed = ticket.isValid && (self.mayStart?(item.id) ?? true)
            let shown = allowed ? steps?.last : nil
            if shown != nil, let steps {
                let cost = steps.reduce(0) { $0 + ($1.cgImage.map { $0.bytesPerRow * $0.height } ?? 0) }
                self.thumbs.setObject(Soft(steps), forKey: key, cost: cost)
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

    var mayStart: ((String) -> Bool)?

    /// Nil when the item has no file yet or it is no picture.
    func load(_ item: ChatMedia, then done: @escaping (UIImage?) -> Void) {
        guard let file = item.shown else { return done(nil) }
        // Gate (a): before delivering a cached picture or queueing a decode.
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
                // Nobody waits any more, or the item was covered since: none starts.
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
                // Gate (b): right before the detached decode.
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
                    // Revoked between Gate (b) and decoder entry.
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
                // Gate (c): cancelled or covered while it ran.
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
                // The file went from under the decode, and the item has another.
                if allowed, image == nil, let now = self.asked.removeValue(forKey: key), now.shown != file {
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

    /// A queued decode is dropped; one scheduled or running is neither begun nor kept.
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

    /// Nothing queued starts, nothing scheduled begins (a viewer closing).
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

    /// Decodes under way finish into the cache.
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

/// With no fraction yet a short arc turns, only while on screen.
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

    /// `nil` or 0: still starting. Animates the arc forward only.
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
        if window == nil { stopSpinning() } else if arc.strokeEnd <= 0.18, arc.strokeStart == 0, !isHidden { set(nil) }
    }
}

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
    // Made on first need: most tiles are photos that never show them, and making all four costs during
    // a landing.
    private var playPlate: UIView?
    private var playGlyph: UIImageView?
    private var duration: PaddedLabel?
    private var badge: PaddedLabel?
    /// Taken when the tile is made, so both captions always match.
    private let captionFont: UIFont
    private(set) var item: ChatMedia?
    private var shownKey: String?
    /// Over the preview while the photo is on its way.
    private(set) var soft: ChatSoftView?
    private var keptSoft: ChatSoftView?
    private weak var pictures: ChatMediaPictures?
    /// A gallery tile: what waits on it is a glyph, not words.
    var isCompact = false
    /// The last card of a pile, of which only an edge shows: its preview stands still.
    var isAtBack = false {
        didSet { if isAtBack { dropSoft() } }
    }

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

    private func ensurePlayPlate() -> UIView {
        if let playPlate { return playPlate }
        let plate = UIView()
        // The ×'s darkness, which stays in sight on a busy picture.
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

    /// The badge stays on top.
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

    func show(_ item: ChatMedia, pictures: ChatMediaPictures, radius: CGFloat) {
        self.item = item
        self.pictures = pictures
        layer.cornerRadius = radius
        let video = item.kind == .video
        // A video still on the server says how to get it instead, and a gallery tile on its way shows its
        // ring there.
        let hidesPlay = !video || item.state == .unavailable || item.state == .remote
            || (isCompact && (item.durationSeconds != nil || item.state == .loading))
        if hidesPlay { playPlate?.isHidden = true } else { ensurePlayPlate().isHidden = false }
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
            // Its tries are spent: a tap starts a wait of its own.
            pictures.endWait(for: item.id)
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
        let isSame = shownKey?.hasPrefix(item.id + "|") == true
        // Never a stale picture of another item, nor its softness.
        if !isSame || item.state == .unavailable { dropSoft() }
        if let image = pictures.cached(item) {
            shownKey = key
            guard isSame, soft != nil else {
                imageView.image = image
                return
            }
            return arrive(image, key: key, pictures: pictures)
        }
        if !(pictures.mayStart?(item.id) ?? true) {
            pictures.invalidateTickets(for: item.id)
            imageView.image = nil
            dropSoft()
        }
        // Also when nothing is drawn yet: the stand-in's decode was cancelled when the tile scrolled away.
        if shownKey != key || imageView.image == nil {
            if !isSame { imageView.image = nil }
            shownKey = key
            pictures.thumb(item) { [weak self] thumb in
                guard let self, self.shownKey == key, let thumb, self.imageView.image == nil,
                      pictures.mayStart?(item.id) ?? true else { return }
                self.imageView.image = thumb
                self.standSoft()
            }
        } else {
            standSoft()
        }
        pictures.load(item) { [weak self] image in
            guard let self, self.shownKey == key, let image, pictures.mayStart?(item.id) ?? true else { return }
            self.arrive(image, key: key, pictures: pictures)
        }
    }

    // MARK: On its way

    /// Only where a photo or a video's first frame is still to come. Under Reduce Motion the preview stands still.
    private func standSoft() {
        guard soft == nil, !isCompact, !isAtBack, window != nil, !Motion.prefersCrossfade, let item, item.shown == nil, item.state != .unavailable,
              imageView.image != nil, let pictures else { return }
        let steps = pictures.softSteps(item)
        guard !steps.isEmpty else { return }
        let soft = keptSoft ?? ChatSoftView()
        keptSoft = soft
        soft.frame = imageView.bounds
        soft.stand(steps, reached: pictures.wait(for: item.id).reached)
        if soft.superview == nil { imageView.addSubview(soft) }
        self.soft = soft
    }

    private func dropSoft() {
        soft?.rest()
        soft = nil
    }

    /// How much of the item is here, 0 to 1.
    func follow(_ fraction: Double, animated: Bool) {
        guard let item, let pictures, item.shown == nil else { return }
        // Nil: another tile of the same photo has shown it, and this one may be behind.
        let seconds = pictures.report(fraction, for: item.id)
        soft?.follow(pictures.wait(for: item.id).reached, over: animated ? seconds ?? 0 : 0)
    }

    /// One that was waited for clears from the blur it stands in; one here at once only fades in.
    private func arrive(_ image: UIImage, key: String, pictures: ChatMediaPictures) {
        guard let item, imageView.image !== image else { return }
        // A better one while the last still clears: under it, where nobody sees the change.
        if let soft, soft.isClearing { return imageView.image = image }
        let waited = CACurrentMediaTime() - pictures.wait(for: item.id).since
        guard let soft, window != nil, waited >= FixedChoices.messagesUnblurAfter else { return fadeIn(image) }
        let stand = soft.stands
        pictures.clearSteps(of: image, for: item.id) { [weak self, weak soft] steps in
            guard let self, self.shownKey == key, pictures.mayStart?(item.id) ?? true, self.imageView.image !== image else { return }
            guard let soft, self.soft === soft, soft.stands == stand, !soft.isClearing, let preview = self.imageView.image, !steps.isEmpty, self.window != nil else {
                return self.fadeIn(image)
            }
            pictures.endWait(for: item.id)
            soft.clear(through: [preview] + steps) { [weak self, weak soft] in
                guard let self, let soft, self.soft === soft, soft.stands == stand else { return }
                self.dropSoft()
            }
            self.imageView.image = image
        }
    }

    private func fadeIn(_ image: UIImage) {
        if let item { pictures?.endWait(for: item.id) }
        let seconds = Motion.prefersCrossfade ? Motion.crossfadeDuration : Motion.suggestionFade
        UIView.transition(with: imageView, duration: seconds, options: [.transitionCrossDissolve, .allowUserInteraction]) {
            self.imageView.image = image
            self.dropSoft()
        }
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window == nil { dropSoft() } else { standSoft() }
    }

    /// The tray, whose × is at the trailing corner.
    private var lengthLeads = false
    /// Where it is not a share of the tile's (the tray).
    private var plateSide: CGFloat?
    /// A low tile of the tray: play at its leading end, clear of the ×, and no length (VoiceOver still
    /// says it).
    var isLow = false {
        didSet { if isLow != oldValue { setNeedsLayout() } }
    }

    /// Picked and not sent yet, in the composer's tray. One still being read has no play sign and no
    /// length.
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

/// A message's photos, videos or file, as `ChatMediaLayout` placed them. Frames only, no Auto
/// Layout.
final class ChatMediaView: UIView {
    private var tiles: [ChatMediaTile] = []
    private var cards: [ChatMediaTile] = []
    private let collapseButton = UIView()
    private let collapseGlyph = UIImageView(image: UIImage(glyph: .stack))
    private let countBadge = PaddedLabel()
    private let fileIcon = UIView()
    private let fileGlyph = UIImageView()
    private let fileName = UILabel()
    private let fileDetail = UILabel()
    private let fileRing = ChatProgressRing()
    /// Of a photo or video on its way up; a file's is its icon.
    private let cancelDisc = UIView()
    private let cancelGlyph = UIImageView(image: UIImage(glyph: .close))
    private var fileCancels = false
    /// In this view: above 0 where the header covers the picture's top.
    private var sightTop: CGFloat = 0

    private(set) var layout: ChatMediaLayout?
    private(set) var message: ChatMessage?
    private(set) var stackTop = 0
    /// Another card is in front.
    var onFront: (() -> Void)?
    /// The card in front of a pile; side by side, any of them.
    var showsOneThatIsHere: Bool {
        guard let media = message?.media, !media.isEmpty else { return false }
        return layout?.style == .stack ? media[stackTop % media.count].state == .ready : media.contains { $0.state == .ready }
    }
    /// Those on their way show their middle version: the card in front of a pile; side by side, each of them.
    var showsMiddle: Bool {
        guard let media = message?.media, !media.isEmpty else { return false }
        let coming = (layout?.style == .stack ? [media[stackTop % media.count]] : media).filter { $0.state == .loading }
        return !coming.isEmpty && coming.allSatisfy { $0.shown != nil }
    }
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
        for view in [fileIcon, fileName, fileDetail, fileRing, collapseButton, countBadge, cancelDisc] { addSubview(view) }
        isAccessibilityElement = false
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func configure(
        _ message: ChatMessage, layout: ChatMediaLayout, fonts: ChatFonts, pictures: ChatMediaPictures, stackTop: Int, transfer: Double?,
        items: [Int: Double] = [:]
    ) {
        let sameMessage = self.message?.id == message.id
        if !sameMessage { sightTop = 0 }
        let previous = sameMessage ? self.layout : nil
        let newTop = message.media.isEmpty ? 0 : stackTop % message.media.count
        // The same shapes as now: a move under way is never cut short by a reconfigure.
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
        setTransfer(transfer, items: items, animated: sameMessage)
    }

    // MARK: Pictures

    private func tile(_ index: Int, in pool: inout [ChatMediaTile]) -> ChatMediaTile {
        while pool.count <= index {
            let tile = ChatMediaTile()
            insertSubview(tile, belowSubview: collapseButton)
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

    private func showStack(_ message: ChatMessage, layout: ChatMediaLayout, pictures: ChatMediaPictures, animated: Bool, place: Bool = true) {
        let items = message.media
        let count = min(3, items.count)
        let frame = layout.tiles.first ?? .zero
        guard place else {
            for slot in 0..<min(count, cards.count) {
                cards[slot].isAtBack = slot > 1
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
            view.isAtBack = slot > 1
            view.show(items[(stackTop + slot) % items.count], pictures: pictures, radius: MessagesDesign.bubbleRadius)
            view.transform = Self.stackTransform(slot: slot)
        }
        for slot in count..<max(count, cards.count) { cards[slot].isHidden = true }
        for slot in (0..<count).reversed() { insertSubview(cards[slot], belowSubview: collapseButton) }
        countBadge.text = MessagesWording.itemOf(stackTop + 1, items.count)
        countBadge.sizeToFit()
        countBadge.frame.origin = CGPoint(x: frame.maxX - countBadge.bounds.width - 8, y: frame.minY + 8)
        countBadge.layer.cornerRadius = countBadge.bounds.height / 2
        bringSubviewToFront(countBadge)
        bringSubviewToFront(cancelDisc)
    }

    /// The pile opening: each tile leaves its card's place and turn for its own in the grid.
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
            // A new tile has had no layout: its picture would grow from a zero frame inside the spring.
            tile.layoutIfNeeded()
        }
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

    /// The grid closing into its pile. The cards take over in the same frame once it rests, so nothing
    /// vanishes or changes crop on the way.
    private func gather(count: Int) {
        guard let card = layout?.tiles.first else { return }
        let shown = cards.prefix(3).filter { !$0.isHidden }
        for view in shown { view.alpha = 0 }
        clipsToBounds = false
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

    /// `dx` in points; the next card rises toward the top.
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

    /// Past the line the top card goes behind the others; short of it the stack settles back.
    /// `velocity`: points per second along x.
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
        if reduce {
            Motion.crossfade(self) {
                self.stackTop = next
                onChange(next)
                self.showStack(message, layout: layout, pictures: pictures, animated: false)
                self.onFront?()
            }
            return
        }
        // A spring that keeps going from where it is if another swipe comes.
        let left = away - dx
        let pace = Motion.releaseVelocity(speed: left < 0 ? -velocity : velocity, distance: abs(left), spring: Motion.quickSpring)
        Motion.animate(Motion.even(Motion.quickSpring, velocity: pace), changes: {
            top.transform = CGAffineTransform(translationX: away, y: 6).rotated(by: CGFloat(direction) * 0.2)
        }, completion: Motion.ensured(Motion.quickSpring) {
            // The cell was reused for another message meanwhile.
            guard self.message?.id == message.id else { return }
            self.stackTop = next
            onChange(next)
            self.showStack(message, layout: layout, pictures: pictures, animated: true)
            self.onFront?()
            guard !reduce else { return }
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
        // The own bubble is ink in light, paper in dark: its text color, faint, reads in both.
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

    /// A photo or a video on its way here has no mark: its picture clears (`ChatSoftView`). A file has a ring in its
    /// icon; nil hides it.
    /// - Parameter items: each item's own, by index, where it is known.
    func setTransfer(_ fraction: Double?, items: [Int: Double] = [:], animated: Bool = true) {
        guard let message, let layout else { return }
        followItems(fraction, items: items, animated: animated)
        let uploading = message.isOwn && message.delivery == .sending
        let isFile = layout.style == .file
        let shows = isFile && message.file?.state == .loading && !uploading && fraction != nil
        showCancel(uploading ? isFile ? .null : cancelPlace : nil, file: isFile)
        fileRing.isHidden = !shows
        fileGlyph.isHidden = shows
        guard shows else { return }
        fileRing.frame = layout.fileIcon
        fileRing.set(fraction)
    }

    private func followItems(_ fraction: Double?, items: [Int: Double], animated: Bool) {
        guard let message else { return }
        let loading = message.media.filter { $0.state == .loading }
        for tile in tiles + cards where !tile.isHidden {
            guard let item = tile.item, item.state == .loading else { continue }
            // The message's one number is an item's only while no other is on its way: a picture never clears ahead of its bytes.
            guard let own = items[item.index] ?? (items.isEmpty && loading.count == 1 ? fraction : nil) else { continue }
            tile.follow(own, animated: animated)
        }
    }

    /// - Parameter disc: null on a picture too small for it (the menu cancels) and for a file, whose
    ///   icon is the ×; nil when there is nothing to cancel.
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

    /// Stopping an upload stays one tap where the header covers the picture's top.
    /// - Parameter top: the header's lower edge, in this view.
    func keepCancelInSight(below top: CGFloat) {
        let top = max(0, top)
        guard sightTop != top else { return }
        sightTop = top
        guard !cancelDisc.isHidden else { return }
        showCancel(cancelPlace, file: false)
    }

    private var cancelAnchor: CGRect { layout?.tiles.first ?? CGRect(origin: .zero, size: layout?.size ?? .zero) }

    private var cancelPlace: CGRect {
        // A grid's pictures are cancelled together: the × goes down past the first of them.
        let block = layout?.style == .grid ? CGRect(origin: .zero, size: layout?.size ?? .zero) : cancelAnchor
        return Self.cancelDisc(in: cancelAnchor, within: block, sightTop: sightTop)
    }

    /// In the top left corner; null where its 44 pt target would reach the middle, where a tap plays.
    /// With the picture's top out of sight it stands under that edge instead, down to the foot of
    /// `block`: never over the play sign on any picture of `messagesMediaMinWidth`.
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

    /// The viewer zooms from and back to it. Nil when it is not the one on top of a stack.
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

    var spokenDescription: String {
        guard let message else { return "" }
        if let file = message.file { return "\(MessagesWording.file), \(file.name), \(fileDetail.text ?? "")" }
        let videos = message.media.filter { $0.kind == .video }.count
        var line = MessagesWording.mediaLine(photos: message.media.count - videos, videos: videos)
        if layout?.style == .stack { line += ", " + MessagesWording.itemOf(stackTop + 1, message.media.count) }
        if ChatTimeline.receives(message) { line += ", " + MessagesWording.loading }
        return line
    }
}
#endif
