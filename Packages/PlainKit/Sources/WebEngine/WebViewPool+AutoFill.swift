#if canImport(UIKit)
import BrowserCore
import os
import PerfSignposts
import WebKit

// AutoFill for addresses and cards: the engine's side (docs/decisions.md, "AutoFill";
// docs/research/autofill.md). The page's script describes and fills (`AutoFillScripts`); every
// decision is made here, natively, from what WebKit itself says about the frame:
//
// - an offer exists only while the user has a recognized field focused;
// - a card is offered only on an HTTPS page, in an HTTPS frame;
// - a frame of another site than the page's is offered a card only, and the offer names that site;
// - values reach the page only in `fill`, as the arguments of one call into the one frame (and
//   the frames of its own origin), for the document and the form the offer was made for;
// - a private tab is never asked for what a form sent.

/// What the shell may offer over the keyboard while a recognized field is focused.
public struct AutoFillOffer: Sendable, Equatable {
    /// Which focus this is: a fill for an older one is refused.
    public let id: Int
    public let group: AutoFillGroup
    /// The field is in a frame of another site (a payment provider's): its host, shown with the
    /// suggestion so the user knows where the card goes. Nil for the page's own fields.
    public let frameSite: String?
}

public struct AutoFillOutcome: Sendable, Equatable {
    /// Fields that took a value.
    public let filled: Int
    /// After a card: the keyboard is on the security code field now.
    public let movedToSecurityCode: Bool

    public static let nothing = AutoFillOutcome(filled: 0, movedToSecurityCode: false)
}

/// What the shell does for AutoFill. Every requirement has a default, so a shell without it keeps
/// compiling.
public protocol AutoFillPresenter: AnyObject {
    /// A recognized field of `tab` took the keyboard (`offer`), or no longer wants a suggestion
    /// (nil: it lost focus, the user typed in it, the page went away).
    func tab(_ tab: Tab, offersAutoFill offer: AutoFillOffer?)
    /// A form the user filled by hand was sent and its page moved on. Never for a private tab.
    func tab(_ tab: Tab, sent captures: [AutoFillCapture])
}

extension AutoFillPresenter {
    public func tab(_ tab: Tab, offersAutoFill offer: AutoFillOffer?) {}
    public func tab(_ tab: Tab, sent captures: [AutoFillCapture]) {}
}

extension Tab {
    /// The suggestion its focused field can take now, nil for none.
    public var autoFillOffer: AutoFillOffer? { pool?.autoFillOffer(in: self) }

    /// Fills the form `offer` was made for. Call it from the user's tap on the suggestion only,
    /// and for a card only after the Keychain released it. Fills nothing when the focus, the
    /// page or the frame changed since the offer.
    public func fill(_ source: AutoFillSource, for offer: AutoFillOffer) async -> AutoFillOutcome {
        await pool?.fillAutoFill(source, offer: offer, in: self) ?? .nothing
    }

    /// Keeps `offer`'s form for a fill that comes after the system asked who holds the phone: the
    /// ask can take the keyboard, and with it the focus the offer stood on. The fill still goes
    /// only to the same document and form, and a new page drops it. False when `offer` is no
    /// longer the current one.
    public func holdAutoFill(_ offer: AutoFillOffer) -> Bool {
        pool?.holdAutoFill(offer, in: self) ?? false
    }

    /// Where the page must scroll (`contentOffset.y`) so the focused field, the control after
    /// it and the form's submit button are clear of the bar over the keyboard (`band`, in the
    /// page's scroll view's content coordinates): where it is when nothing needs to move, nil
    /// when the focus changed meanwhile.
    public func autoFillRevealOffset(for offer: AutoFillOffer, band: AutoFillRevealBand) async -> CGFloat? {
        await pool?.autoFillRevealOffset(in: self, for: offer, band: band)
    }
}

/// Where the AutoFill bar sits over the page, in the page's scroll view's content coordinates:
/// a small gap above the bar, and the keyboard's top.
public struct AutoFillRevealBand: Sendable, Equatable {
    public var bottom: CGFloat
    public var keyboard: CGFloat

    public init(bottom: CGFloat, keyboard: CGFloat) {
        self.bottom = bottom
        self.keyboard = keyboard
    }
}

/// One tab's AutoFill state, kept on its slot.
struct SlotAutoFill {
    struct Origin: Equatable {
        let scheme: String
        let host: String
        let port: Int

        init(_ origin: WKSecurityOrigin) {
            scheme = origin.protocol.lowercased()
            host = origin.host.lowercased()
            port = origin.port
        }

        init?(_ url: URL?) {
            guard let url, let scheme = url.scheme?.lowercased(), let host = url.host()?.lowercased() else { return nil }
            self.scheme = scheme
            self.host = host
            let port = url.port ?? 0
            // WebKit reports a scheme's own port as 0.
            self.port = (scheme == "https" && port == 443) || (scheme == "http" && port == 80) ? 0 : port
        }

        /// As `location.origin` writes it.
        var text: String { port == 0 ? "\(scheme)://\(host)" : "\(scheme)://\(host):\(port)" }

        var isLoopback: Bool { host == "127.0.0.1" || host == "localhost" || host == "[::1]" }
    }

    /// A form the script described, as the engine read it.
    struct Known {
        let form: AutoFillForm
        let frame: WKFrameInfo
        let origin: Origin
        /// Cards may be offered to it and kept from it.
        let isSecure: Bool
        let isPageOrigin: Bool
        let document: String
        let key: String
    }

    /// Bumped by every focus, blur and new page: an answer for an older one is dropped.
    var serial = 0
    /// Main-frame documents committed so far, and when the last one did: a sent form whose page
    /// has already moved on by the time it is read needs no more waiting.
    var commits = 0
    var lastCommit: ContinuousClock.Instant?
    /// The origin of the main frame's committed document: what a frame's origin is compared
    /// with. Taken when the document commits and from the main frame's own messages, never from
    /// `WKWebView.url` later, which names a page that is still only loading.
    var pageOrigin: Origin?
    /// The forms described lately, by document and key, oldest first.
    var known: [(id: String, form: Known)] = []
    /// The focused field's form and the offer made for it.
    var active: (known: Known, focused: Int, offer: AutoFillOffer?, isShown: Bool)?
    /// The form of an offer the user tapped, kept while the system asks who holds the phone
    /// (`Tab.holdAutoFill`), until `until`.
    var held: (known: Known, focused: Int, offer: AutoFillOffer, siblings: [Known], until: ContinuousClock.Instant)?
    /// Frames of other documents that announced their fields, by document.
    var frames: [String: Known] = [:]
    /// What a sent form held, waiting for its page to move on.
    var pending: [(id: String, captures: [AutoFillCapture], fromMainFrame: Bool, needsFormNavigation: Bool, expiry: Task<Void, Never>)] = []

    static let knownLimit = 24

    mutating func remember(_ form: Known) {
        let id = form.document + "/" + form.key
        known.removeAll { $0.id == id }
        known.append((id, form))
        if known.count > Self.knownLimit { known.removeFirst(known.count - Self.knownLimit) }
    }

    func form(document: String, key: String) -> Known? {
        known.last { $0.id == document + "/" + key }?.form
    }
}

/// Receives the AutoFill script's messages. The controller keeps it strongly, so it holds the
/// slot weakly.
final class AutoFillMessageHandler: NSObject, WKScriptMessageHandler {
    private weak var slot: WebViewPool.Slot?

    init(slot: WebViewPool.Slot) {
        self.slot = slot
    }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let slot, let tab = slot.tab, let pool = tab.pool else { return }
        pool.receiveAutoFill(message, in: slot)
    }
}

extension WebViewPool {
    private static let autoFillLog = Logger(subsystem: Signposts.subsystem, category: "autoFill")

    func autoFillOffer(in tab: Tab) -> AutoFillOffer? {
        guard let active = slot(for: tab)?.autoFill.active, active.isShown else { return nil }
        return active.offer
    }

    /// A new main-frame document: the old page's offer and frames are gone, and a form it sent
    /// has been taken somewhere, which is the sign the shell waits for before it offers to save.
    func autoFillPageDidCommit(_ slot: Slot, isFormResult: Bool) {
        slot.autoFill.serial += 1
        slot.autoFill.commits += 1
        slot.autoFill.lastCommit = .now
        slot.autoFill.pageOrigin = SlotAutoFill.Origin(slot.webView.url)
        slot.autoFill.frames = [:]
        slot.autoFill.held = nil
        if slot.autoFill.active != nil {
            slot.autoFill.active = nil
            if let tab = slot.tab { host?.tab(tab, offersAutoFill: nil) }
        }
        let waiting = slot.autoFill.pending
        slot.autoFill.pending = []
        for entry in waiting {
            entry.expiry.cancel()
            // A page that only went away with typed fields in it was not sent: the navigation
            // must be the form's own.
            if entry.needsFormNavigation, !isFormResult { continue }
            deliverAutoFill(entry.captures, in: slot)
        }
    }

    /// The tab's web view is going away.
    func autoFillDidDiscard(_ slot: Slot) {
        slot.autoFill.pending.forEach { $0.expiry.cancel() }
        let hadOffer = slot.autoFill.active?.offer != nil
        slot.autoFill = SlotAutoFill()
        if hadOffer, let tab = slot.tab { host?.tab(tab, offersAutoFill: nil) }
    }

    /// The main frame's document, as far as AutoFill knows it (tests).
    func autoFillPageOrigin(in tab: Tab) -> String? {
        slot(for: tab)?.autoFill.pageOrigin?.text
    }

    private func deliverAutoFill(_ captures: [AutoFillCapture], in slot: Slot) {
        guard let tab = slot.tab, !tab.isPrivate, !captures.isEmpty else { return }
        Signposts.signposter.emitEvent(Signposts.autoFillSent, "\(captures.count)")
        host?.tab(tab, sent: captures)
    }

    // MARK: - Messages from the page

    func receiveAutoFill(_ message: WKScriptMessage, in slot: Slot) {
        guard let tab = slot.tab, let body = message.body as? [String: Any], let kind = body["t"] as? String,
              let document = body["doc"] as? String, document.utf16.count <= 64 else { return }
        switch kind {
        case "focus", "frame":
            guard let key = body["key"] as? String, key.utf16.count <= 16, let reports = body["fields"] as? [[String: Any]],
                  reports.count <= FixedChoices.autoFillFieldsRead else { return }
            let fields = reports.enumerated().compactMap { AutoFillField(report: $1, index: $0) }
            // A field the script described that the engine can't read: the snapshot's numbers
            // would no longer be the script's.
            guard fields.count == reports.count else { return }
            let isFocus = kind == "focus"
            let focused = body["focused"] as? Int ?? -1
            if isFocus {
                guard fields.indices.contains(focused) else { return }
                slot.autoFill.serial += 1
            } else if message.frameInfo.isMainFrame {
                return
            }
            let serial = slot.autoFill.serial
            let frame = message.frameInfo
            let origin = SlotAutoFill.Origin(frame.securityOrigin)
            if frame.isMainFrame { slot.autoFill.pageOrigin = origin }
            let page = slot.autoFill.pageOrigin
            Task { [weak self, weak slot, weak tab] in
                // The classifier's word lists run off the main thread.
                let form = await Task.detached(priority: .userInitiated) { AutoFillForm(fields: fields) }.value
                guard let self, let slot, let tab, slot.tab === tab else { return }
                let known = SlotAutoFill.Known(
                    form: form, frame: frame, origin: origin,
                    isSecure: self.isSecureForCards(frame: origin, page: page),
                    isPageOrigin: frame.isMainFrame || origin == page, document: document, key: key
                )
                if isFocus {
                    // A blur, a newer focus or a new page came meanwhile.
                    guard slot.autoFill.serial == serial else { return }
                    // A field inside a frame: the page's own document says whether that frame is
                    // something a person can see. Nothing is offered into one that is not.
                    var isShown = true
                    if !frame.isMainFrame {
                        isShown = await self.frameIsShown(in: slot)
                        guard slot.autoFill.serial == serial, slot.tab === tab else { return }
                    }
                    self.autoFillFocused(known, at: focused, in: slot, tab: tab, frameIsShown: isShown)
                } else {
                    slot.autoFill.remember(known)
                    slot.autoFill.frames[document] = known
                }
            }
        case "blur":
            guard slot.autoFill.active?.known.document == document else { return }
            slot.autoFill.serial += 1
            slot.autoFill.active = nil
            host?.tab(tab, offersAutoFill: nil)
        case "edit":
            guard var active = slot.autoFill.active, active.known.document == document, active.offer != nil else { return }
            let shows = body["empty"] as? Bool ?? false
            guard shows != active.isShown else { return }
            active.isShown = shows
            slot.autoFill.active = active
            host?.tab(tab, offersAutoFill: shows ? active.offer : nil)
        case "sent":
            guard !tab.isPrivate, let key = body["key"] as? String, let values = body["vals"] as? [String: Any],
                  let known = slot.autoFill.form(document: document, key: key) else { return }
            receiveSentForm(known, values: values, how: body["how"] as? String ?? "", in: slot)
        case "gone":
            guard let key = body["key"] as? String else { return }
            let id = document + "/" + key
            guard let at = slot.autoFill.pending.firstIndex(where: { $0.id == id }) else { return }
            let entry = slot.autoFill.pending.remove(at: at)
            entry.expiry.cancel()
            deliverAutoFill(entry.captures, in: slot)
        default:
            return
        }
    }

    /// Cards need HTTPS in the frame and in the page around it (`FixedChoices.autoFillCardsNeedHTTPS`).
    /// A test run's local server counts when the run says so (`autoFillTrustsLoopback`).
    private func isSecureForCards(frame: SlotAutoFill.Origin, page: SlotAutoFill.Origin?) -> Bool {
        guard let page else { return false }
        func secure(_ origin: SlotAutoFill.Origin) -> Bool {
            origin.scheme == "https" || (autoFillTrustsLoopback && origin.scheme == "http" && origin.isLoopback)
        }
        return secure(frame) && secure(page)
    }

    /// Whether the frame that holds the keyboard's field is visible in the page's own document:
    /// laid out, not transparent, not tiny, not covered (`AutoFillScripts`, `frameShown`). Asked
    /// of the main frame's script, which a frame's own script can't answer for.
    private func frameIsShown(in slot: Slot, again: Bool = false) async -> Bool {
        let answer = try? await slot.webView.callAsyncJavaScript(
            "return globalThis.__plainAutoFill ? __plainAutoFill.frameShown(again) : false", arguments: ["again": again],
            in: nil, contentWorld: AutoFillScripts.world
        )
        return answer as? Bool ?? false
    }

    private func autoFillFocused(
        _ known: SlotAutoFill.Known, at focused: Int, in slot: Slot, tab: Tab, frameIsShown: Bool
    ) {
        slot.autoFill.remember(known)
        let field = known.form.fields[focused]
        var group = field.isVisible && field.isEditable && frameIsShown ? known.form.group(at: focused) : nil
        if group == .card, !known.isSecure { group = nil }
        // Another site's frame gets a card and nothing else.
        if group == .address, FixedChoices.autoFillOtherSiteFramesGetCardsOnly, !known.isPageOrigin { group = nil }
        if !["http", "https"].contains(known.origin.scheme) { group = nil }
        let offer = group.map {
            AutoFillOffer(id: slot.autoFill.serial, group: $0, frameSite: known.isPageOrigin ? nil : known.origin.host)
        }
        let hadOffer = slot.autoFill.active?.offer != nil
        slot.autoFill.active = (known, focused, offer, offer != nil)
        if offer != nil || hadOffer {
            if let offer {
                Signposts.signposter.emitEvent(Signposts.autoFillOffer, "\(offer.group.rawValue, privacy: .public)")
            }
            host?.tab(tab, offersAutoFill: offer)
        }
        markCapturedFields(of: known, in: slot, tab: tab)
    }

    /// Tells the script which fields a sent form reports: the classified ones a person can see,
    /// never the security code, a card's only from a secure frame, and from another site's frame
    /// only a card's. Not in a private tab, whose script has no such part anyway.
    private func markCapturedFields(of known: SlotAutoFill.Known, in slot: Slot, tab: Tab) {
        guard FixedChoices.autoFillSavesInPrivate || !tab.isPrivate else { return }
        let indexes = known.form.fields.map(\.index).filter { index in
            guard let kind = known.form.matches[index]?.kind, kind != .cardCode else { return false }
            return kind.isCard ? known.isSecure : known.isPageOrigin
        }
        guard !indexes.isEmpty else { return }
        slot.webView.callAsyncJavaScript(
            "__plainAutoFill.mark(key, indexes)", arguments: ["key": known.key, "indexes": indexes],
            in: known.frame, in: AutoFillScripts.world
        ) { _ in }
    }

    private func receiveSentForm(_ known: SlotAutoFill.Known, values: [String: Any], how: String, in slot: Slot) {
        var form = known.form
        for (place, field) in form.fields.enumerated() {
            guard let kind = form.matches[field.index]?.kind, kind != .cardCode,
                  let value = values[String(field.index)] as? String else { continue }
            if kind.isCard, !known.isSecure { continue }
            form.fields[place].value = String(value.prefix(FixedChoices.autoFillTextLimit))
        }
        let frame = known.frame
        let id = known.document + "/" + known.key
        let sent = form
        // The page may move on before the values are read (a fast server), or have moved on
        // just before its last words arrived (a cross-site navigation speaks from another process).
        let commits = slot.autoFill.commits
        let justCommitted = slot.autoFill.lastCommit.map { ContinuousClock.now - $0 < .seconds(2) } ?? false
        Task { [weak self, weak slot] in
            let captures = await Task.detached(priority: .utility) { AutoFillCapture.captures(from: sent) }.value
            guard let self, let slot, !captures.isEmpty else { return }
            let movedOn = frame.isMainFrame && (justCommitted || slot.autoFill.commits != commits)
            switch how {
            case "gone":
                self.deliverAutoFill(captures, in: slot)
            case "hide" where !frame.isMainFrame:
                // A provider's frame going away: its page took the payment or took the frame down.
                self.deliverAutoFill(captures, in: slot)
            case "submit" where movedOn:
                self.deliverAutoFill(captures, in: slot)
            case "hide" where movedOn:
                // The page left with typed fields in it: only a form's own navigation is a send.
                if slot.tab?.isFormResult == true { self.deliverAutoFill(captures, in: slot) }
            default:
                slot.autoFill.pending.removeAll { entry in
                    if entry.id == id { entry.expiry.cancel() }
                    return entry.id == id
                }
                let expiry = Task { [weak slot] in
                    try? await Task.sleep(for: FixedChoices.autoFillSubmitWait)
                    guard !Task.isCancelled else { return }
                    slot?.autoFill.pending.removeAll { $0.id == id }
                }
                slot.autoFill.pending.append((id, captures, frame.isMainFrame, how == "hide", expiry))
            }
        }
    }

    // MARK: - Fill

    /// The other frames of `known`'s own origin that announced fields: a provider's
    /// field-per-frame card form. Never a frame of another origin.
    private func autoFillSiblings(of known: SlotAutoFill.Known, group: AutoFillGroup, in slot: Slot) -> [SlotAutoFill.Known] {
        slot.autoFill.frames.values.filter {
            $0.document != known.document && $0.origin == known.origin && (group == .address || $0.isSecure)
        }
    }

    func holdAutoFill(_ offer: AutoFillOffer, in tab: Tab) -> Bool {
        guard let slot = slot(for: tab), let active = slot.autoFill.active, active.offer == offer else { return false }
        // The provider's other frames as they are at the tap: one that turns up while the
        // system asks gets nothing.
        slot.autoFill.held = (
            active.known, active.focused, offer, autoFillSiblings(of: active.known, group: offer.group, in: slot),
            ContinuousClock.now + FixedChoices.autoFillHold
        )
        return true
    }

    func fillAutoFill(_ source: AutoFillSource, offer: AutoFillOffer, in tab: Tab) async -> AutoFillOutcome {
        guard let slot = slot(for: tab), source.group == offer.group else { return .nothing }
        // The focused form, or the one held for this offer while the system asked.
        let target: (known: SlotAutoFill.Known, focused: Int)
        let siblings: [SlotAutoFill.Known]
        if let held = slot.autoFill.held, held.offer == offer, held.until > ContinuousClock.now {
            target = (held.known, held.focused)
            siblings = held.siblings
        } else if let active = slot.autoFill.active, active.offer == offer, offer.id == slot.autoFill.serial {
            // The newest focus's offer: one a newer focus is about to replace fills nothing.
            target = (active.known, active.focused)
            siblings = autoFillSiblings(of: active.known, group: offer.group, in: slot)
        } else {
            return .nothing
        }
        slot.autoFill.held = nil
        let active = target
        let known = active.known
        // Decided again at the fill, from the same facts as the offer.
        if source.group == .card, !known.isSecure { return .nothing }
        if source.group == .address, !known.isPageOrigin { return .nothing }
        // The page as it is now, before anything is awaited: a new page gets nothing.
        let commits = slot.autoFill.commits
        // And the frame is still one a person can see: a page may not hide it after the offer.
        if !known.frame.isMainFrame {
            guard await frameIsShown(in: slot, again: true), slot.tab === tab, slot.autoFill.commits == commits else { return .nothing }
        }
        let interval = Signposts.signposter.beginInterval(Signposts.autoFillFill)
        let instructions = AutoFillPlan.instructions(for: source, in: known.form, focused: active.focused)
        let next = source.group == .card ? known.form.securityCodeField(near: active.focused) : nil
        var outcome = await runFill(instructions, next: next, from: active.focused, in: known, slot: slot)
        // The other frames of the focused frame's own origin (a provider's field-per-frame card
        // form): each gets the kinds of field the fill has not placed yet, so a card's number is
        // written once, and nothing goes to any other origin. Only after the focused form took
        // its fill: a form that refused it speaks for its siblings.
        var placed = Set(instructions.compactMap { known.form.matches[$0.field]?.kind })
        for sibling in siblings where outcome.filled > 0 && slot.autoFill.commits == commits && slot.tab === tab {
            guard let start = sibling.form.fields.first(where: { sibling.form.group(at: $0.index) == source.group })?.index else { continue }
            let more = AutoFillPlan.instructions(for: source, in: sibling.form, focused: start).filter {
                guard let kind = sibling.form.matches[$0.field]?.kind else { return false }
                return !placed.contains(kind)
            }
            guard let from = more.first?.field else { continue }
            // Placed as soon as it is sent: a frame that took the number and wiped it has had it.
            placed.formUnion(more.compactMap { sibling.form.matches[$0.field]?.kind })
            let filled = await runFill(more, next: nil, from: from, in: sibling, slot: slot)
            outcome = AutoFillOutcome(filled: outcome.filled + filled.filled, movedToSecurityCode: outcome.movedToSecurityCode)
        }
        Signposts.signposter.endInterval(
            Signposts.autoFillFill, interval, "\(source.group.rawValue, privacy: .public) \(outcome.filled)"
        )
        return outcome
    }

    private func runFill(
        _ instructions: [AutoFillInstruction], next: Int?, from: Int, in known: SlotAutoFill.Known, slot: Slot
    ) async -> AutoFillOutcome {
        guard !instructions.isEmpty else { return .nothing }
        let arguments: [String: Any] = [
            "key": known.key, "origin": known.origin.text, "next": next ?? -1, "from": from,
            "instructions": instructions.map { ["i": $0.field, "v": $0.values] as [String: Any] },
            "doc": known.document,
        ]
        // The document check comes first: a frame that loaded another page since the offer has
        // another script instance, and gets nothing.
        let body = """
            const api = globalThis.__plainAutoFill;
            if (!api || api.doc !== doc) return { filled: 0, refused: 'document' };
            return api.fill(key, origin, instructions, next, from);
            """
        let result = try? await slot.webView.callAsyncJavaScript(
            body, arguments: arguments, in: known.frame, contentWorld: AutoFillScripts.world
        )
        guard let answer = result as? [String: Any] else { return .nothing }
        if let refused = answer["refused"] as? String {
            Self.autoFillLog.notice("fill refused: \(refused, privacy: .public)")
        }
        return AutoFillOutcome(
            filled: answer["filled"] as? Int ?? 0, movedToSecurityCode: answer["moved"] as? Bool ?? false
        )
    }

    /// Where the page's scroll view must go (its `contentOffset.y`) so the focused field, the
    /// control after it and the form's submit button are clear of the bar over the keyboard.
    /// `band` is in the scroll view's content coordinates, as now: `bottom`, a small gap above
    /// the bar; `keyboard`, the keyboard's top. Where it is when
    /// nothing needs to move; nil when the focus or the page changed while the script measured
    /// (a newer focus measures again). Measures only; the shell moves the page with the bar.
    func autoFillRevealOffset(in tab: Tab, for offer: AutoFillOffer, band: AutoFillRevealBand) async -> CGFloat? {
        // Only for the offer on screen, while it is still the slot's current one.
        func current(_ slot: Slot) -> Bool {
            slot.autoFill.serial == offer.id && slot.autoFill.active?.offer == offer
        }
        guard let slot = slot(for: tab), current(slot) else { return nil }
        let webView = slot.webView
        let scrollView = webView.scrollView
        let measuredAt = scrollView.contentOffset.y
        // Content points to document CSS pixels.
        let zoomAt = scrollView.zoomScale
        let zoom = max(zoomAt, 0.01)
        // The visible page's top: the top bar's edge where one covers the page
        // (`obscuredContentInsets`; the scroll inset under it rests a page lower), else the
        // scroll view's own inset (the status bar).
        let obscured = webView.obscuredContentInsets.top
        let top = scrollView.contentOffset.y + (obscured > 0 ? obscured : scrollView.adjustedContentInset.top)
        let value = try? await webView.callAsyncJavaScript(
            "return globalThis.__plainAutoFill ? __plainAutoFill.reveal(top, bottom, keyboard) : 0",
            arguments: ["top": Double(top / zoom), "bottom": Double(band.bottom / zoom), "keyboard": Double(band.keyboard / zoom)],
            in: nil, contentWorld: AutoFillScripts.world
        )
        // Only for the field it measured, at the scale it measured: another focus, page or zoom
        // since then asks again. The script answers -1 when the page's focus is no longer that
        // field.
        guard slot.webView === webView, current(slot), abs(scrollView.zoomScale - zoomAt) < 0.001,
              let css = (value as? NSNumber)?.doubleValue, css.isFinite, css >= 0 else { return nil }
        guard css > 0 else { return scrollView.contentOffset.y }
        // Never more than the page's visible height, whatever the page reported.
        let lift = min(CGFloat(css) * zoom, max(0, band.keyboard - top))
        // Measured against the page as it was: a scroll since (WebKit's own) counts toward it.
        // Not held to the scroll range's end: the shell gives a short page the room it needs.
        return max(measuredAt + lift, scrollView.contentOffset.y)
    }
}
#endif
