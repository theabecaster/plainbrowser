#if os(iOS)
import BrowserCore
import DesignSystem
import Observation
import SwiftUI

/// A Plain Team card's mark on a SwiftUI screen (the UIKit form is `PlaceMark`): the row named
/// `target` scrolls into view, then pulses once. The shell makes it with the screen and calls
/// `fire()` once the sheet has settled, so the pulse never plays under a sheet still rising.
@MainActor
@Observable
public final class PlaceMarkRequest {
    /// The row's mark id: the place's id (`HelpPlace.id`).
    public let target: String
    /// Runs once, as the pulse begins, or with `false` when the screen has no such row.
    @ObservationIgnored public var onMarked: ((Bool) -> Void)?
    /// Whether the mark is still wanted: still this Open's, and its sheet not on its way out. Asked
    /// before the scroll and again before the pulse, so a departing screen never pulses or takes
    /// VoiceOver's focus; false ends the request as missing.
    @ObservationIgnored public var stillWanted: () -> Bool = { true }
    fileprivate(set) var scrollToken = 0
    fileprivate(set) var pulseToken = 0
    /// The row that pulsed, for the debug probe.
    fileprivate(set) var marked: String?
    /// How it looked ("tint+scale" or "tint"), for the probe.
    fileprivate(set) var look = ""
    fileprivate(set) var rested = false
    @ObservationIgnored fileprivate var hasReported = false

    /// The row the list scrolls to: the target, or a row next to it when the target is not a row of
    /// its own (a footer's words are made only once in view).
    public let scrollTarget: String?

    public init(target: String, scrollTo row: String? = nil) {
        self.target = target
        self.scrollTarget = row
    }

    /// The request and its token, so a new request on a screen already showing fires even when its
    /// token equals the last one's.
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
    /// deadline): it scrolls, pulses and reports nothing from now on.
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
    /// The width of the list the marked rows sit in, 0 until measured. A row wider than
    /// `FixedChoices.helpPlaceMarkScalesBelow` of it does not scale: its card would grow past its
    /// margins.
    @Entry var placeMarkListWidth: CGFloat = 0
    /// The list's frame on screen: a row is marked only while it lies in it.
    @Entry var placeMarkViewport: CGRect = .zero
}

extension View {
    /// Lets a screen take a mark: wrap its scrolling list. Without a request it changes nothing.
    func placeMarkScrolling(_ request: PlaceMarkRequest?) -> some View {
        modifier(PlaceMarkScrolling(request: request))
    }

    /// A list row that can take the mark, by the place's id. It sets the row's paper itself, outside
    /// the mark (inside it, the list never sees the paper), so the row needs no `paperRows`.
    func placeMarkRow(_ id: String) -> some View {
        modifier(PlaceMarkRow(id: id, isRow: true)).paperRows()
    }

    /// A control outside a row (a footer's button) that can take the mark, as a rounded wash.
    func placeMarkInline(_ id: String) -> some View {
        modifier(PlaceMarkRow(id: id, isRow: false))
    }
}

private struct PlaceMarkScrolling: ViewModifier {
    let request: PlaceMarkRequest?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// The row pulses. A screen without it reports so only after `PlaceMarkRow.pulse` has stopped
    /// looking for the row's frame (under a second), so a row made late is never cut short.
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
                    // The least scroll that shows the whole row (nil anchor). The list makes a row below the
                    // fold only as it scrolls in, so the pulse goes out after the scroll, and under Reduce
                    // Motion a moment later.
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
                            // The place, how its mark looked and whether it came to rest, as `PlaceMark`'s probe.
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
                // The wash is behind the row's content, inside its card: a row's own background view does
                // not redraw for a change of state.
                content
                    .background(wash.padding(.horizontal, -Spacing.m).padding(.vertical, -Spacing.s)
                        .clipShape(.rect(cornerRadius: Radius.large)))
                    .scaleEffect(scale)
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
        // On appearing too: a row the list makes only once it scrolls in may come after the pulse
        // was asked for. Once per request.
        .task(id: request?.pulseTrigger) {
            guard let request, request.pulseToken > 0, request.target == id, request.marked == nil, !request.isEnded else { return }
            pulse(request)
        }
    }

    /// Shown by the list, and at least half of it inside the list's frame.
    private var isInView: Bool {
        guard appeared, !frame.isEmpty, !viewport.isEmpty else { return false }
        let inside = frame.intersection(viewport)
        return !inside.isNull && inside.height >= frame.height / 2 && inside.width >= frame.width / 2
    }

    private func pulse(_ request: PlaceMarkRequest, looks: Int = 8) {
        // The sheet may have begun to leave, or a newer Open come, during the scroll.
        guard request.stillWanted() else { return request.report(false) }
        // The last rows get their frame only some frames after the scroll, later on a busy device:
        // look again every 0.1 s for under a second, then report it missing.
        guard isInView else {
            guard looks > 1 else { return request.report(false) }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1 * PlaceMark.debugSlowdown) {
                guard !request.isEnded, request.marked == nil else { return }
                pulse(request, looks: looks - 1)
            }
            return
        }
        // Tint alone for a full-width row, as `PlaceMark.show` does, and for a row or list not
        // measured yet: never a growth past the margins.
        let scales = !(reduceMotion || Motion.prefersCrossfade) && width > 0 && listWidth > 0
            && width < listWidth * FixedChoices.helpPlaceMarkScalesBelow
        request.marked = id
        request.report(true)
        focused = true
        // Held, unmarked, while a debug build's test looks at it.
        if PlaceMark.debugHold > 0 {
            request.look = PlaceMark.heldLook
            DispatchQueue.main.asyncAfter(deadline: .now() + PlaceMark.debugHold) { play(request, scales: scales) }
            return
        }
        play(request, scales: scales)
    }

    /// Out to `pulseScale` on `quick`, back on `zoomReturn`; the tint in on `quick`, fading on
    /// `content`. Reduce Motion: the tint alone.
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
