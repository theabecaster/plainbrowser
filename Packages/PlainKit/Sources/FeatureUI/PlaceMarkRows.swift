#if os(iOS)
import BrowserCore
import DesignSystem
import Observation
import SwiftUI

/// A Plain Team card's mark on a SwiftUI screen (Settings, the Passport): the row named `target`
/// scrolls into view, then pulses once (docs/research/team-friend-design.md §6.3; the UIKit form
/// is `PlaceMark`). The shell makes it with the screen and calls `fire()` once the sheet has
/// settled, so the pulse never plays under a sheet still rising.
@MainActor
@Observable
public final class PlaceMarkRequest {
    /// The row's mark id: the place's id (`HelpPlace.id`).
    public let target: String
    /// Runs once, as the pulse begins (the mark is on screen), or with `false` when the screen
    /// has no such row (`missing`).
    @ObservationIgnored public var onMarked: ((Bool) -> Void)?
    /// Whether the mark is still wanted where it would play: still this Open's, and its sheet not
    /// on its way out. Asked before the scroll and again before the pulse; false ends the request
    /// as missing, so a departing screen never pulses or takes VoiceOver's focus.
    @ObservationIgnored public var stillWanted: () -> Bool = { true }
    fileprivate(set) var scrollToken = 0
    fileprivate(set) var pulseToken = 0
    /// The row that pulsed, for the debug probe.
    fileprivate(set) var marked: String?
    /// How it looked ("tint+scale" or "tint") and whether it came back to rest, for the probe.
    fileprivate(set) var look = ""
    fileprivate(set) var rested = false
    @ObservationIgnored fileprivate var hasReported = false

    /// The row the list scrolls to: the target, or a row next to it when the target is not a
    /// row of its own (a footer's words, made only once in view: scrolled to with the row's top
    /// at the list's top).
    public let scrollTarget: String?

    public init(target: String, scrollTo row: String? = nil) {
        self.target = target
        self.scrollTarget = row
    }

    /// What the screen's triggers follow: the request itself and its token, so a new request
    /// (a second card on a screen already showing) fires even when its token equals the last one's.
    fileprivate struct Trigger: Equatable {
        let request: ObjectIdentifier
        let token: Int
    }

    fileprivate var scrollTrigger: Trigger { Trigger(request: ObjectIdentifier(self), token: scrollToken) }
    fileprivate var pulseTrigger: Trigger { Trigger(request: ObjectIdentifier(self), token: pulseToken) }

    /// The screen is up: the row comes into view, then pulses.
    public func fire() {
        guard !hasReported else { return }
        scrollToken += 1
    }

    /// The Open this request served has ended another way (a newer Open, the sheet gone, its
    /// deadline): nothing scrolls, pulses or reports for it from now on.
    public func cancel() {
        hasReported = true
    }

    /// Ended: marked, missing or cancelled.
    public var isEnded: Bool { hasReported }

    fileprivate func report(_ found: Bool) {
        guard !hasReported else { return }
        hasReported = true
        onMarked?(found)
    }
}

extension EnvironmentValues {
    @Entry var placeMark: PlaceMarkRequest?
    /// The width of the list the marked rows sit in (its sheet's, its popover's): a row wider
    /// than `FixedChoices.helpPlaceMarkScalesBelow` of it keeps the tint and does not scale, as
    /// its card would grow past its margins. 0 until measured.
    @Entry var placeMarkListWidth: CGFloat = 0
    /// The list's frame on screen: a row is marked only while it lies in it.
    @Entry var placeMarkViewport: CGRect = .zero
}

extension View {
    /// The screen that can take a mark: wrap its scrolling list. Without a request it changes
    /// nothing.
    func placeMarkScrolling(_ request: PlaceMarkRequest?) -> some View {
        modifier(PlaceMarkScrolling(request: request))
    }

    /// A list row that can take the mark, by the place's id. It draws the row's paper ground
    /// itself (the same as `paperRows`) so the tint can lie on it: put it in place of
    /// `paperRows`, never under it (the ground set around a row wins over the row's own).
    func placeMarkRow(_ id: String) -> some View {
        modifier(PlaceMarkRow(id: id, isRow: true))
    }

    /// A control outside a row (a footer's button) that can take the mark: the tint is a rounded
    /// wash behind it.
    func placeMarkInline(_ id: String) -> some View {
        modifier(PlaceMarkRow(id: id, isRow: false))
    }
}

private struct PlaceMarkScrolling: ViewModifier {
    let request: PlaceMarkRequest?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// The row pulses; a screen without it (a row this device or state leaves out) says so once
    /// the row had its chance: past the row's own looks for its frame (`PlaceMarkRow.pulse`,
    /// under a second), so a row made late is never cut short.
    private static func pulse(_ request: PlaceMarkRequest) {
        guard !request.isEnded else { return }
        guard request.stillWanted() else { return request.report(false) }
        request.pulseToken += 1
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5 * PlaceMark.debugSlowdown) { request.report(false) }
    }

    @State private var listFrame: CGRect = .zero

    func body(content: Content) -> some View {
        ScrollViewReader { proxy in
            content
                .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { listFrame = $0 }
                .environment(\.placeMark, request)
                .environment(\.placeMarkListWidth, listFrame.width)
                .environment(\.placeMarkViewport, listFrame)
                // `initial`: a request fired before this screen's first frame still runs.
                .onChange(of: request?.scrollTrigger, initial: true) { _, trigger in
                    // A request set but not fired yet (token 0) waits for its `fire()`.
                    guard let request, let trigger, trigger.token > 0, request.marked == nil, !request.isEnded else { return }
                    guard request.stillWanted() else { return request.report(false) }
                    // The least scroll that shows the whole row (nil anchor): a row in view stays
                    // put. A row the list had not made yet (below the fold) is made as it scrolls
                    // in, so the pulse goes out after the scroll, and under Reduce Motion a moment
                    // later, once the list has laid it out.
                    let row = request.scrollTarget ?? request.target
                    let anchor: UnitPoint? = request.scrollTarget == nil ? nil : .top
                    if reduceMotion || Motion.prefersCrossfade {
                        proxy.scrollTo(row, anchor: anchor)
                        DispatchQueue.main.async { Self.pulse(request) }
                    } else {
                        withAnimation(PlaceMark.slowed(Motion.content)) {
                            proxy.scrollTo(row, anchor: anchor)
                        } completion: {
                            Self.pulse(request)
                        }
                    }
                }
                #if DEBUG
                .overlay(alignment: .topLeading) {
                    if PlaceMark.leavesProbe, let marked = request?.marked {
                        Color.clear.frame(width: 1, height: 1)
                            .accessibilityElement()
                            .accessibilityIdentifier(PlaceMark.probeIdentifier)
                            .accessibilityLabel(PlaceMark.probeTargetPrefix + marked)
                            // The place, then how its mark looked and whether it came to rest
                            // (`PlaceMark`'s probe says the same for UIKit's marks).
                            .accessibilityValue(marked + "#" + (request?.rested == true ? "rested:" : "") + (request?.look ?? ""))
                    }
                }
                #endif
        }
    }
}

private struct PlaceMarkRow: ViewModifier {
    let id: String
    let isRow: Bool
    @Environment(\.placeMark) private var request
    @Environment(\.placeMarkListWidth) private var listWidth
    @Environment(\.placeMarkViewport) private var viewport
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.sheetIsPrivate) private var isPrivate
    @State private var tint: Double = 0
    @State private var scale: CGFloat = 1
    @State private var frame: CGRect = .zero
    /// The list has the row on screen (made and not pushed under another screen).
    @State private var appeared = false
    private var width: CGFloat { frame.width }
    /// Bumped by each pulse: an earlier pulse's return leaves a later one's growth alone.
    @State private var pulses = 0
    @AccessibilityFocusState private var focused: Bool

    private var wash: Color { Color(uiColor: PlaceMark.tint).opacity(tint) }

    func body(content: Content) -> some View {
        Group {
            if isRow {
                // The wash is a rounded highlight behind the row's content, inside its card (a
                // row's own background view does not redraw for a change of state: the tint never
                // showed there), and it pulses with the content.
                content
                    .background(wash.padding(.horizontal, -Spacing.m).padding(.vertical, -Spacing.s)
                        .clipShape(.rect(cornerRadius: Radius.large)))
                    .scaleEffect(scale)
                    .listRowBackground(isPrivate ? Color(uiColor: Palette.pineLifted) : Style.card)
                    .listRowSeparatorTint(Style.hairline)
                    .listSectionSeparatorTint(Style.hairline)
            } else {
                content
                    .background(wash.padding(-Spacing.s).clipShape(.rect(cornerRadius: Radius.large)))
                    .scaleEffect(scale)
            }
        }
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { frame = $0 }
        .onAppear { appeared = true }
        .onDisappear { appeared = false }
        .accessibilityFocused($focused)
        .id(id)
        // On a change, and on appearing: a row the list makes only once it scrolls in (a footer
        // below the fold) may come after the pulse was asked for. Once per request.
        .task(id: request?.pulseTrigger) {
            guard let request, request.pulseToken > 0, request.target == id, request.marked == nil, !request.isEnded else { return }
            pulse(request)
        }
    }

    /// Out to `pulseScale` on `quick`, back on `zoomReturn`; the tint in on `quick`, fading on
    /// `content`. Reduce Motion: the tint alone.
    /// The row is in view: shown by the list, and at least half of it inside the list's frame.
    private var isInView: Bool {
        guard appeared, !frame.isEmpty, !viewport.isEmpty else { return false }
        let inside = frame.intersection(viewport)
        return !inside.isNull && inside.height >= frame.height / 2 && inside.width >= frame.width / 2
    }

    private func pulse(_ request: PlaceMarkRequest, looks: Int = 8) {
        // The sheet began to leave (or a newer Open came) during the scroll: no pulse, no focus.
        guard request.stillWanted() else { return request.report(false) }
        // Not in view yet: a row the list makes only as it scrolls in (the last rows) has its
        // frame a few frames after the scroll, later on a busy device. Looked at again every
        // 0.1 s for under a second, then missing (scrolled away, a screen pushed over it).
        guard isInView else {
            guard looks > 1 else { return request.report(false) }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1 * PlaceMark.debugSlowdown) {
                guard !request.isEnded, request.marked == nil else { return }
                pulse(request, looks: looks - 1)
            }
            return
        }
        // A full-width row keeps the tint alone, as `PlaceMark.show` does for UIKit's; so does
        // one not measured yet, or in a list not measured yet: never a growth past the margins.
        let scales = !(reduceMotion || Motion.prefersCrossfade) && width > 0 && listWidth > 0
            && width < listWidth * FixedChoices.helpPlaceMarkScalesBelow
        request.marked = id
        request.report(true)
        focused = true
        // Debug builds' drawn-mark tests: held, unmarked, while the test looks at it.
        if PlaceMark.debugHold > 0 {
            request.look = PlaceMark.heldLook
            DispatchQueue.main.asyncAfter(deadline: .now() + PlaceMark.debugHold) { play(request, scales: scales) }
            return
        }
        play(request, scales: scales)
    }

    private func play(_ request: PlaceMarkRequest, scales: Bool) {
        request.look = scales ? "tint+scale" : "tint"
        pulses += 1
        let this = pulses
        withAnimation(PlaceMark.slowed(Motion.quick)) {
            tint = 1
            scale = scales ? Motion.pulseScale : 1
        } completion: {
            guard pulses == this else { return }
            var running = 2
            let settled = {
                running -= 1
                guard running == 0, pulses == this else { return }
                request.rested = scale == 1 && tint == 0
            }
            withAnimation(PlaceMark.slowed(Motion.zoomReturn)) { scale = 1 } completion: { settled() }
            withAnimation(PlaceMark.slowed(Motion.content)) { tint = 0 } completion: { settled() }
        }
    }
}
#endif
