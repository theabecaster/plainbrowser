#if canImport(UIKit)
import BrowserCore
import DesignSystem
import PerfSignposts
import UIKit
import WebEngine

/// The top bar's constraints, made once in `layOut` and switched as a set.
final class TopBarLayout {
    /// 48 pt on the bottom row, `FixedChoices.topBarHeight` in the top bar.
    var pillHeight: NSLayoutConstraint!
    /// The toast just above the pill (bottom row), or low on the page (top bar).
    var toastOverPill: NSLayoutConstraint!
    var toastCenter: NSLayoutConstraint!
    /// Low on the page, over the keyboard. Active only while a toast shows there: a constraint to the root
    /// view's keyboard guide binds the whole root view's layout to keyboard animations.
    var toastLow: NSLayoutConstraint?
    /// At the safe area's bottom: at rest and while the AutoFill bar holds the place over the keyboard.
    var toastLowRest: NSLayoutConstraint!
    /// While the search is open over the bottom row: over the keyboard, never lower than above the resting
    /// pill, so nothing moves as the search closes under it.
    var toastOverRestingPill: NSLayoutConstraint?
    var toastUnderBar: NSLayoutConstraint?
    /// Where the Page Appearance card centers: the pill over the bottom row, the chrome's lane under a top
    /// bar, where the pill stands left of the middle.
    let overlayCenter = UILayoutGuide()
    var overlayOnPill: NSLayoutConstraint!
    var overlayOnLane: NSLayoutConstraint!
    /// For a width that follows the pill's: under every priority that sizes or places the pill. A
    /// constraint pulls both ways, so at the pill's own priority a capped card may narrow the pill.
    static let followsPill = UILayoutPriority(700)
    /// The pull indicator's top: under the top bar when it shows.
    var pullIndicatorTop: NSLayoutConstraint!
    var pill: [NSLayoutConstraint] = []
    var pillBetweenButtons: [NSLayoutConstraint] = []
    /// The pill as the open search sheet's field: room kept beside it for Cancel, clear of the lane's end
    /// and of the status corner.
    var pillOpen: [NSLayoutConstraint] = []
    var bar: [NSLayoutConstraint] = []
    var stripTop: NSLayoutConstraint?
    var pillTop: NSLayoutConstraint!
    var barTop: NSLayoutConstraint!
    /// The row keeps clear of the status items' corner: its distance from each edge.
    var leadingClearance: [NSLayoutConstraint] = []
    var trailingClearance: [NSLayoutConstraint] = []
    var stripEnds: [NSLayoutConstraint] = []
    /// The pill on its page's middle rather than the room between the buttons: beside a status corner it
    /// beats filling the row, down to a least width.
    var pillCentered: NSLayoutConstraint!
    var pillLeastWidth: NSLayoutConstraint!
    /// Where the pill rests between the buttons, also while the open field has their room: the pair by the
    /// pill (`ButtonBar.pairSide`) hangs on it, so editing moves no button.
    let pillRest = UILayoutGuide()
    var pillRestPlace: [NSLayoutConstraint] = []
    var pairLeading: NSLayoutConstraint!
    var pairTrailing: NSLayoutConstraint!
    /// Beside the pair the resting pill ends right before the group on its other side, whatever the page's
    /// width: a side pane never leaves a hole there. The leading and the trailing end.
    var pillRestEnd: [NSLayoutConstraint] = []
    /// The room before and inside the pair, kept while the pill has its least width. The leading and the
    /// trailing side.
    var pillRestAir: [NSLayoutConstraint] = []
    var pillOnRest: [NSLayoutConstraint] = []
    /// The side of the row the status items' corner is on, in the layout's direction; nil under a
    /// full-width status bar.
    var cornerSide: ButtonBar.PairSide?
    var isPillOnTop = false
    var isBarOnTop = false
    /// The glass band behind the row and the strip, and the host while reading.
    let band = TopBand()
    var bandHeight: NSLayoutConstraint!
    /// The band's share of the gallery's fade (1 with no gallery).
    var galleryFade: CGFloat = 1
    var isHiddenForFind = false
    /// The strip's share the page's scroll position allows, last applied.
    var stripReveal: CGFloat = 1
    var tuck = StripTuck()
    var stripProgress: CGFloat = 0
    /// Upward travel of the finger on the page in the current drag. 0 when the finger is off or moves down.
    var dragUpTravel: CGFloat = 0
    /// While the finger brings the strip out: the band's bottom at the join plus the finger's travel since.
    var fingerBandBottom: CGFloat?
    /// The page the finger brought the strip out on: another page's scroll ends the finger's part.
    weak var fingerScrollView: UIScrollView?
    /// The strip's share of the band last pushed for (`pushPagesUnderGrowingStrip`), as drawn. Nil before
    /// the first, like `pushReading`.
    var pushStrip: CGFloat?
    /// The release's spring: the strip's progress from where it was to 0, `tuck.releaseCarry`.
    let stripReleaseDriver = SpringDriver(spring: Motion.stripRelease, restDistance: 0.001)
    var stripWell: StripWell?
    var stripWellTop: NSLayoutConstraint?
    var stripWellBottom: NSLayoutConstraint?
    var statusItemsHidden = false
    var statusReading: CGFloat = 0
    /// The collapse's progress the pages were last pushed for; nil before the first, so a new bar never
    /// pushes for a change it did not draw.
    var pushReading: CGFloat?
    /// The pages' scroll callbacks are the bar's push, not a page's own move.
    var isPushingPages = false
    /// As last set; nil before the band was first placed.
    var pageObscuredTop: CGFloat?
    /// How far frameless has taken the bar off the top, 0 in place to 1 gone (`+Frameless`).
    var away: CGFloat = 0
    /// The status items were asked back and their region may not have returned yet: the bar keeps the
    /// latched corner and does not hide them again until it has.
    var statusRestoring = false
    var isChangingStatusItems = false
    /// What the bar was laid out from while the status items showed. Kept while they are hidden, so the
    /// hidden status bar (a shorter safe area, no status region) moves nothing.
    var statusLatch: (safeTop: CGFloat, corner: CGRect?)?
}

/// The strip's parent: a plain rectangle that clips at the row band's bottom, so a strip that rises with
/// the band goes under the band's line instead of fading. Its empty area takes no touches.
final class StripWell: UIView {
    override init(frame: CGRect) {
        super.init(frame: frame)
        clipsToBounds = true
        backgroundColor = .clear
        accessibilityIdentifier = "stripWell"
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        let hit = super.hitTest(point, with: event)
        return hit === self ? nil : hit
    }
}

// MARK: - The top bar (wide screens)

/// On a wide screen (both size classes regular) the chrome is a top bar over the page: Back and Forward
/// leading, the address in the middle, the other buttons trailing, the tab strip under it. It shrinks to
/// the address while reading; to edit, the pill widens in its row and the search sheet grows down from it.
extension BrowserViewController {
    var chromeOnTop: Bool { duo.layout?.chromeOnTop ?? false }

    /// The system's vertical bar stays off where Plain shows a top bar. It changes only with the window's
    /// size classes, never with the page's state.
    var wantsHorizontalBars: Bool {
        traitCollection.horizontalSizeClass == .regular && traitCollection.verticalSizeClass == .regular
    }

    func makeTopBarConstraints() {
        let top = duo.top
        let lane = duo.chromeLane
        let margin = TopChromeGeometry.edgeMargin
        let gap = ChromeGeometry.gap
        top.pillHeight = pill.heightAnchor.constraint(equalToConstant: ChromeGeometry.pillHeight)
        top.toastOverPill = tabsUI.toast.bottomAnchor.constraint(equalTo: pill.topAnchor, constant: -Spacing.s)
        // Do not touch `view.keyboardLayoutGuide` here: see `toastLow`.
        top.toastLowRest = tabsUI.toast.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -Spacing.s)
        top.pullIndicatorTop = pullIndicator.topAnchor.constraint(equalTo: panes.view.topAnchor, constant: Spacing.s)

        view.addLayoutGuide(top.overlayCenter)
        top.overlayOnPill = top.overlayCenter.centerXAnchor.constraint(equalTo: pill.centerXAnchor)
        top.overlayOnLane = top.overlayCenter.centerXAnchor.constraint(equalTo: lane.centerXAnchor)
        NSLayoutConstraint.activate([
            top.overlayCenter.widthAnchor.constraint(equalToConstant: 0),
            top.overlayCenter.topAnchor.constraint(equalTo: view.topAnchor),
            top.overlayCenter.heightAnchor.constraint(equalToConstant: 0),
            top.overlayOnPill,
        ])

        // As wide as the room between the capsules allows (up to its cap), then as near the lane's
        // center as that leaves it. Beside a status corner the center comes first.
        let centered = pill.centerXAnchor.constraint(equalTo: lane.centerXAnchor)
        centered.priority = .defaultHigh - 1
        let fill = pill.widthAnchor.constraint(equalTo: lane.widthAnchor)
        fill.priority = .defaultHigh
        top.pillCentered = centered
        top.pillLeastWidth = pill.widthAnchor.constraint(
            greaterThanOrEqualToConstant: CGFloat(FixedChoices.topBarPillCenteredMinWidth)
        )
        top.pillLeastWidth.priority = .defaultHigh + 2
        view.addLayoutGuide(top.pillRest)
        let restCentered = top.pillRest.centerXAnchor.constraint(equalTo: lane.centerXAnchor)
        restCentered.priority = .defaultHigh + 1
        let restLeast = top.pillRest.widthAnchor.constraint(
            greaterThanOrEqualToConstant: CGFloat(FixedChoices.topBarPillCenteredMinWidth)
        )
        restLeast.priority = .defaultHigh + 2
        let restFill = top.pillRest.widthAnchor.constraint(equalTo: lane.widthAnchor)
        restFill.priority = .defaultHigh
        top.pillRestPlace = [
            top.pillRest.leadingAnchor.constraint(greaterThanOrEqualTo: buttonBar.leadingAnchor),
            top.pillRest.trailingAnchor.constraint(lessThanOrEqualTo: buttonBar.trailingAnchor),
            top.pillRest.widthAnchor.constraint(lessThanOrEqualToConstant: CGFloat(FixedChoices.topBarPillMaxWidth)),
            top.pillRest.topAnchor.constraint(equalTo: buttonBar.topAnchor),
            top.pillRest.heightAnchor.constraint(equalToConstant: 0),
            restCentered, restLeast, restFill,
        ]
        top.pillRestEnd = [
            top.pillRest.leadingAnchor.constraint(equalTo: buttonBar.leadingAnchor),
            top.pillRest.trailingAnchor.constraint(equalTo: buttonBar.trailingAnchor),
        ]
        for end in top.pillRestEnd { end.priority = .defaultHigh + 3 }
        top.pillRestAir = [
            top.pillRest.leadingAnchor.constraint(greaterThanOrEqualTo: buttonBar.leadingAnchor),
            top.pillRest.trailingAnchor.constraint(lessThanOrEqualTo: buttonBar.trailingAnchor),
        ]
        // Over the middle and the fill, under the least width.
        for air in top.pillRestAir { air.priority = .defaultHigh + 1.5 }
        top.pillOnRest = [
            pill.leadingAnchor.constraint(equalTo: top.pillRest.leadingAnchor),
            pill.trailingAnchor.constraint(equalTo: top.pillRest.trailingAnchor),
        ]
        for edge in top.pillOnRest { edge.priority = .defaultHigh + 4 }
        top.pairLeading = buttonBar.pairGroup.trailingAnchor.constraint(equalTo: top.pillRest.leadingAnchor, constant: -gap)
        top.pairTrailing = buttonBar.pairGroup.leadingAnchor.constraint(equalTo: top.pillRest.trailingAnchor, constant: gap)
        top.pillTop = pill.topAnchor.constraint(equalTo: view.topAnchor)
        // Left and right, not leading and trailing: the status corner is a place on the screen
        // (`TopChromeGeometry.rowClearance` is in screen x), whatever the layout direction.
        let pillClearLeading = pill.leftAnchor.constraint(greaterThanOrEqualTo: view.leftAnchor)
        let pillClearTrailing = pill.rightAnchor.constraint(lessThanOrEqualTo: view.rightAnchor)
        top.pill = [
            top.pillTop,
            centered,
            fill,
            pill.widthAnchor.constraint(lessThanOrEqualToConstant: CGFloat(FixedChoices.topBarPillMaxWidth)),
            pill.leadingAnchor.constraint(greaterThanOrEqualTo: lane.leadingAnchor, constant: margin),
            pill.trailingAnchor.constraint(lessThanOrEqualTo: lane.trailingAnchor, constant: -margin),
            pillClearLeading,
            pillClearTrailing,
        ]
        top.pillBetweenButtons = [
            pill.leadingAnchor.constraint(
                greaterThanOrEqualTo: buttonBar.leadingAnchor, constant: ButtonBar.splitLeadingWidth + gap
            ),
            pill.trailingAnchor.constraint(
                lessThanOrEqualTo: buttonBar.trailingAnchor, constant: -(ButtonBar.splitTrailingWidth + gap)
            ),
        ]
        // The open field is free of the capsules (they fade), as wide as its cap, with Cancel's room
        // beside it.
        top.pillOpen = [
            pill.trailingAnchor.constraint(lessThanOrEqualTo: lane.trailingAnchor),
            pill.trailingAnchor.constraint(lessThanOrEqualTo: view.trailingAnchor),
        ]
        // At the lane's ends unless the status corner is in the way.
        let barLeading = buttonBar.leadingAnchor.constraint(equalTo: lane.leadingAnchor, constant: margin)
        barLeading.priority = .defaultHigh
        let barTrailing = buttonBar.trailingAnchor.constraint(equalTo: lane.trailingAnchor, constant: -margin)
        barTrailing.priority = .defaultHigh
        let barClearLeading = buttonBar.leftAnchor.constraint(greaterThanOrEqualTo: view.leftAnchor)
        let barClearTrailing = buttonBar.rightAnchor.constraint(lessThanOrEqualTo: view.rightAnchor)
        top.barTop = buttonBar.topAnchor.constraint(equalTo: view.topAnchor)
        top.bar = [
            top.barTop,
            buttonBar.heightAnchor.constraint(equalToConstant: TopChromeGeometry.rowHeight),
            barLeading,
            barTrailing,
            buttonBar.leadingAnchor.constraint(greaterThanOrEqualTo: lane.leadingAnchor, constant: margin),
            buttonBar.trailingAnchor.constraint(lessThanOrEqualTo: lane.trailingAnchor, constant: -margin),
            barClearLeading,
            barClearTrailing,
        ]
        top.leadingClearance = [pillClearLeading, barClearLeading]
        top.trailingClearance = [pillClearTrailing, barClearTrailing]
        installTopBand()
    }

    /// Which buttons stand on which side of the pill, and whether the pill keeps to the middle of its page.
    /// Beside a status corner or a side pane Messages and Tabs pair up by the pill on the side away from it.
    /// Without one the trailing group holds them and the pill fills the room.
    func arrangeTopBar() {
        let top = duo.top
        // The first button update comes before the constraints; `updateBarMode` arranges once they exist.
        guard top.pairLeading != nil else { return }
        let onTop = top.isPillOnTop
        let hasBar = onTop && top.isBarOnTop
        let cornered = onTop && top.cornerSide != nil
        let side: ButtonBar.PairSide? = hasBar ? top.cornerSide.map { $0 == .trailing ? .leading : .trailing } : nil
        buttonBar.setPair(side)
        let pair = buttonBar.pairSide
        let open = sheetUI.isLaidOutOpen
        var wanted: [NSLayoutConstraint] = []
        if let pair {
            let leading = pair == .leading
            wanted = top.pillRestPlace
            wanted.append(leading ? top.pairLeading : top.pairTrailing)
            wanted.append(top.pillRestEnd[leading ? 1 : 0])
            wanted.append(top.pillRestAir[leading ? 0 : 1])
            if !open { wanted += top.pillOnRest }
        }
        // One step at a time: as one sum the compiler gives up on it.
        var all: [NSLayoutConstraint] = [top.pairLeading, top.pairTrailing]
        for group in [top.pillRestPlace, top.pillRestEnd, top.pillRestAir, top.pillOnRest] { all += group }
        let leaving = all.filter { old in old.isActive && !wanted.contains { $0 === old } }
        if !leaving.isEmpty { NSLayoutConstraint.deactivate(leaving) }

        let reserves = buttonBar.splitReserves(skinny: buttonBar.sidebarToggle != nil)
        let gap = ChromeGeometry.gap
        for place in [top.pillBetweenButtons, top.pillRestPlace, top.pillRestEnd] where place.count >= 2 {
            Self.set(place[0], reserves.leading + gap)
            Self.set(place[1], -(reserves.trailing + gap))
        }
        let air = CGFloat(FixedChoices.topBarPairLead + FixedChoices.topBarPairGap)
        Self.set(top.pillRestAir[0], reserves.leading + gap + air)
        Self.set(top.pillRestAir[1], -(reserves.trailing + gap + air))
        let arriving = wanted.filter { !$0.isActive }
        if !arriving.isEmpty { NSLayoutConstraint.activate(arriving) }

        let priority: UILayoutPriority = cornered || open ? .defaultHigh + 1 : .defaultHigh - 1
        if top.pillCentered.priority != priority { top.pillCentered.priority = priority }
        if !open { Self.set(top.pillCentered, 0) } else { setPillOpenRoom() }
        // At the accessibility text sizes the open field wants its full width first, up to the clock,
        // and is in the middle only where that fits: reading comes before centring.
        let isLargeText = traitCollection.preferredContentSizeCategory.isAccessibilityCategory
        Self.set(top.pillLeastWidth, CGFloat(
            !open ? FixedChoices.topBarPillCenteredMinWidth
                : isLargeText ? FixedChoices.topBarPillMaxWidth : FixedChoices.topBarFieldCenteredMinWidth
        ))
        if top.pillLeastWidth.isActive != (cornered || open) {
            top.pillLeastWidth.isActive = cornered || open
        }
        pill.fitsNarrowRow = usesSingleRow || cornered
        pill.shrinksPlaceholder = cornered
    }

    /// The band's opacity from everything that takes the bar away, in one place so neither undoes the other.
    func updateTopBandAlpha() {
        let top = duo.top
        let alpha = top.isHiddenForFind ? 0 : top.galleryFade
        if top.band.alpha != alpha { top.band.alpha = alpha }
    }

    private func installTopBand() {
        let band = duo.top.band
        band.translatesAutoresizingMaskIntoConstraints = false
        band.isHidden = true
        view.insertSubview(band, aboveSubview: panes.view)
        duo.top.bandHeight = band.heightAnchor.constraint(equalToConstant: 0)
        let hostOnPill = band.hostSlot.centerXAnchor.constraint(equalTo: pill.centerXAnchor)
        NSLayoutConstraint.activate([
            band.topAnchor.constraint(equalTo: view.topAnchor),
            band.leadingAnchor.constraint(equalTo: panes.view.leadingAnchor),
            band.trailingAnchor.constraint(equalTo: panes.view.trailingAnchor),
            duo.top.bandHeight,
            hostOnPill,
            pill.widthAnchor.constraint(greaterThanOrEqualToConstant: 2 * TopBand.hostPadding.width),
        ])
        band.onTap = { [weak self] in self?.revealWholeBar(.bandTap) }
        band.onPointer = { [weak self] in self?.revealWholeBar(.pointer) }
        band.onDragArrived = { [weak self] in self?.revealWholeBar(.drag) }
    }

    // MARK: The status zone

    /// The corner the status items keep to (`StatusCorner.read`); nil under a full-width status bar. Never
    /// from the device or the screen.
    func readStatusCorner() -> CGRect? {
        guard wantsHorizontalBars else { return nil }
        // Hidden with the collapse, the status items report no region: the bar keeps the corner it was
        // laid out with until they show again.
        if duo.top.statusItemsHidden || duo.top.statusRestoring, let latch = duo.top.statusLatch { return latch.corner }
        if framelessUI.safeTop != nil { return framelessUI.statusCorner }
        #if DEBUG
        if let forced = Self.debugStatusCorner {
            duo.statusCornerSource = "forced"
            return forced
        }
        #endif
        let safe = view.safeAreaInsets
        let adapted = view.edgeInsets(for: .safeArea(cornerAdaptation: .horizontal))
        let regions = view.reservedRegions(kind: .occlusion, options: .includeInactive)
        var corners = regions.map { StatusCorner.Region(frame: $0.frame, reserved: $0.frame.inset(by: $0.margins)) }
        #if DEBUG
        if let region = Self.debugStatusRegion { corners = [StatusCorner.Region(frame: region)] }
        #endif
        let found = StatusCorner.read(
            width: view.bounds.width, safeTop: safe.top, safeLeft: safe.left, safeRight: safe.right,
            adaptedTop: adapted.top, adaptedLeft: adapted.left, adaptedRight: adapted.right,
            occlusions: corners
        )
        duo.statusCornerSource = found?.source.rawValue ?? "none"
        // The regions arrive after the first layout pass, so they are part of what is compared.
        let reading = StatusZoneReading(size: view.bounds.size, safe: safe, adapted: adapted, occlusions: regions)
        if reading != duo.lastStatusReading {
            duo.lastStatusReading = reading
            logStatusZone(safe: safe, adapted: adapted, regions: regions, corner: found)
        }
        return found?.rect
    }

    func makeTopGeometry(stripHeight: CGFloat) -> TopChromeGeometry {
        TopChromeGeometry(
            width: view.bounds.width, safeTop: layoutSafeTop, corner: duo.statusCorner,
            stripHeight: stripHeight
        )
    }

    /// Constants only, set before the layout pass that uses them.
    func applyTopBarPlacement(_ geometry: TopChromeGeometry?, layout: DuoLayout) {
        let top = duo.top
        placeSidebarRows(geometry, layout: layout)
        if top.band.isHidden != (geometry == nil) { top.band.isHidden = geometry == nil }
        guard let geometry else {
            top.statusReading = 0
            top.pushReading = nil
            top.pushStrip = nil
            reconcileStatusItems()
            return
        }
        Self.set(top.bandHeight, geometry.expandedBandBottom)
        Self.set(top.band.hostCenterY, geometry.hostCenterY)
        Self.set(top.pillTop, geometry.rowTop)
        Self.set(top.barTop, geometry.rowTop)
        Self.set(top.stripTop, geometry.stripTop)
        Self.set(top.stripWellTop, geometry.stripClipTop)
        Self.set(top.stripWellBottom, Self.stripWellBottom(geometry))
        let clearance = geometry.rowClearance
        for constraint in top.leadingClearance { Self.set(constraint, clearance.leading) }
        for constraint in top.trailingClearance { Self.set(constraint, -clearance.trailing) }
        setPillOpenRoom(clearance: clearance)
        let isRTL = view.effectiveUserInterfaceLayoutDirection == .rightToLeft
        let side: ButtonBar.PairSide? = geometry.corner.map { ($0.midX > geometry.width / 2) != isRTL ? .trailing : .leading }
        if side != top.cornerSide {
            top.cornerSide = side
            arrangeTopBar()
        }
    }

    /// The open field leaves room beside it for Cancel, and for Messages where it shows: Cancel is the
    /// visible way out, so it never gives way.
    /// `clearance`: the row's, from the geometry being placed (`duo.topGeometry` is set only after the
    /// placement's layout pass).
    func setPillOpenRoom(clearance given: (leading: CGFloat, trailing: CGFloat)? = nil) {
        let top = duo.top
        guard top.pillOpen.count == 2 else { return }
        let clearance = given ?? duo.topGeometry?.rowClearance ?? (leading: 0, trailing: 0)
        let cancel = sheet.cancelWidth
        let room = cancel + SearchSheet.dropdownMargin
        let isRTL = view.effectiveUserInterfaceLayoutDirection == .rightToLeft
        Self.set(top.pillOpen[0], -(Spacing.m + room))
        Self.set(top.pillOpen[1], -((isRTL ? clearance.leading : clearance.trailing) + room))
        // The field and Cancel stand in the middle as one. In screen x, as a center's constant is.
        if sheetUI.isLaidOutOpen { Self.set(top.pillCentered, (isRTL ? cancel : -cancel) / 2) }
    }

    /// The rail's first row sits on the top bar's row where the status zone beside it is empty; else its rows
    /// start under the safe area, and under an iPad window's controls where those are over it.
    func placeSidebarRows(_ geometry: TopChromeGeometry?, layout: DuoLayout) {
        guard let sidebar = duo.sidebar else { return }
        // On the screen: Left's sidebar is on the right in a right-to-left layout.
        let sidebarOnScreenRight = layout.sidebarOnRight != (view.effectiveUserInterfaceLayoutDirection == .rightToLeft)
        var center: CGFloat?
        if let geometry, let corner = geometry.corner {
            let cornerOnTrailing = corner.midX > geometry.width / 2
            if cornerOnTrailing != sidebarOnScreenRight { center = geometry.rowTop + TopChromeGeometry.rowHeight / 2 }
        }
        let controlsInset = WindowControls.topInset(
            in: view, onRight: sidebarOnScreenRight, limit: CGFloat(FixedChoices.windowControlsInsetLimit)
        )
        sidebar.setFirstRowCenter(center, controlsInset: controlsInset)
    }

    private static func set(_ constraint: NSLayoutConstraint?, _ constant: CGFloat) {
        guard let constraint, constraint.constant != constant else { return }
        constraint.constant = constant
    }

    #if DEBUG
    /// `-PlainStatusCorner x,y,width,height` (Debug builds): a status corner for the simulator, whose status
    /// bar spans the width.
    static var debugStatusCorner: CGRect? = debugRect("-PlainStatusCorner")

    /// `-PlainStatusRegion x,y,width,height` (Debug builds): the status items' occlusion region as an
    /// unfolded Duo reports it (landscape `807,0,144,82`), in place of the simulator's.
    static let debugStatusRegion: CGRect? = debugRect("-PlainStatusRegion")

    private static func debugRect(_ flag: String) -> CGRect? {
        let arguments = ProcessInfo.processInfo.arguments
        guard let index = arguments.firstIndex(of: flag), index + 1 < arguments.count else { return nil }
        let values = arguments[index + 1].split(separator: ",").compactMap { Double($0) }
        guard values.count == 4 else { return nil }
        return CGRect(x: values[0], y: values[1], width: values[2], height: values[3])
    }
    #endif

    /// Logs the safe area, the guides and the occlusion regions when they change (`duo` category, notice
    /// level, so it is kept on the device). Not per layout pass.
    private func logStatusZone(
        safe: UIEdgeInsets, adapted: UIEdgeInsets, regions: [UIView.ReservedRegion],
        corner: (rect: CGRect, source: StatusCorner.Source)?
    ) {
        // The text is made off the main thread: describing the rects and insets reflects on their types,
        // milliseconds inside the launch's first frame (docs/decisions.md, "Launch: the first-frame
        // trims").
        let bounds = view.bounds.size
        let vertical = view.edgeInsets(for: .safeArea(cornerAdaptation: .vertical))
        let margins = view.edgeInsets(for: .margins(cornerAdaptation: .horizontal))
        let occlusions = regions.map { ($0.frame, $0.margins, $0.isActive) }
        let found = corner.map { ($0.rect, $0.source.rawValue) }
        Task.detached(priority: .utility) {
            let occluded = occlusions.map { "\($0.0) margins \($0.1)\($0.2 ? " active" : "")" }.joined(separator: ", ")
            let corner = found.map { "\($0.0) from \($0.1)" } ?? "none"
            DuoUIState.logger.notice("""
                status zone: bounds \(String(describing: bounds), privacy: .public) \
                safe \(String(describing: safe), privacy: .public) horizontal \(String(describing: adapted), privacy: .public) \
                vertical \(String(describing: vertical), privacy: .public) margins \(String(describing: margins), privacy: .public) \
                occlusions [\(occluded, privacy: .public)] corner \(corner, privacy: .public)
                """)
        }
    }

    /// Logs where the top bar's pieces ended up, untransformed, with how far the trailing capsule ends before
    /// the corner (`duo` category, notice level). After a layout pass that changed the geometry, never per
    /// frame.
    func logTopChrome(_ geometry: TopChromeGeometry) {
        func frame(_ view: UIView?) -> CGRect? {
            guard let view, view.superview != nil else { return nil }
            return CGRect(
                x: view.center.x - view.bounds.width / 2, y: view.center.y - view.bounds.height / 2,
                width: view.bounds.width, height: view.bounds.height
            )
        }
        let bar = frame(buttonBar), pillFrame = frame(pill), strip = frame(duo.strip?.view)
        let leading = buttonBar.center.x - buttonBar.bounds.width / 2
        let trailing = leading + buttonBar.bounds.width
        let source = duo.statusCornerSource
        let (width, safeTop, corner) = (geometry.width, geometry.safeTop, geometry.corner)
        let (rowTop, rowBottom, stripTop, pageTop) = (geometry.rowTop, geometry.rowBottom, geometry.stripTop, geometry.expandedInset)
        Task.detached(priority: .utility) {
            func text(_ rect: CGRect?) -> String {
                guard let rect else { return "none" }
                return String(format: "%.1f,%.1f %.1fx%.1f", rect.minX, rect.minY, rect.width, rect.height)
            }
            let toCorner = corner.map { String(format: "%.1f", $0.minX - trailing) } ?? "-"
            DuoUIState.logger.notice("""
                top chrome: width \(width, format: .fixed(precision: 1)) safeTop \(safeTop, format: .fixed(precision: 1)) \
                corner \(String(describing: corner), privacy: .public) from \(source, privacy: .public) \
                row \(rowTop, format: .fixed(precision: 1))-\(rowBottom, format: .fixed(precision: 1)) \
                buttons \(text(bar), privacy: .public) (capsules \(leading, format: .fixed(precision: 1))…\(trailing, format: .fixed(precision: 1)), \
                \(toCorner, privacy: .public) pt before the corner) pill \(text(pillFrame), privacy: .public) \
                strip \(text(strip), privacy: .public) stripTop \(stripTop, format: .fixed(precision: 1)) \
                pageTop \(pageTop, format: .fixed(precision: 1))
                """)
        }
    }

    /// Made on first need, so the root view never creates `view.keyboardLayoutGuide` at rest.
    private func lowToastOverKeyboard() -> NSLayoutConstraint {
        if let existing = duo.top.toastLow { return existing }
        // The guide's top is the safe area's bottom without a keyboard.
        let constraint = tabsUI.toast.bottomAnchor.constraint(equalTo: view.keyboardLayoutGuide.topAnchor, constant: -Spacing.s)
        constraint.priority = .required - 1
        duo.top.toastLow = constraint
        return constraint
    }

    /// Beside the status items the search's panel is not in the page's middle: the toast follows the panel.
    func centerToast() {
        let isOverPanel = duo.top.isPillOnTop && sheetUI.isLaidOutOpen && isEditingAddress
        let shift = isOverPanel ? (sheetUI.panelMidX ?? duo.chromeLane.layoutFrame.midX) - duo.chromeLane.layoutFrame.midX : 0
        if abs(duo.top.toastCenter.constant - shift) > 0.25 { duo.top.toastCenter.constant = shift }
    }

    private func placeToastOverSearch() {
        let top = duo.top
        let isOver = !top.isPillOnTop && sheetUI.isLaidOutOpen && tabsUI.toast.isOnScreen
        guard isOver else {
            guard top.toastOverRestingPill?.isActive == true else { return }
            NSLayoutConstraint.deactivate([top.toastOverRestingPill, top.toastLow].compactMap { $0 })
            if !top.isPillOnTop { top.toastOverPill.isActive = true }
            return
        }
        let limit = top.toastOverRestingPill ?? tabsUI.toast.bottomAnchor.constraint(lessThanOrEqualTo: view.topAnchor)
        top.toastOverRestingPill = limit
        limit.constant = (sheetUI.rest?.minY ?? view.bounds.maxY - view.safeAreaInsets.bottom) - Spacing.s
        top.toastOverPill.isActive = false
        NSLayoutConstraint.activate([limit, lowToastOverKeyboard()])
    }

    /// Under a top bar the toast rides the keyboard only while it shows and the AutoFill bar is not up;
    /// otherwise it rests at the safe area's bottom, with no keyboard tie (`toastLow`).
    func placeLowToast() {
        placeToastOverSearch()
        centerToast()
        let top = duo.top
        guard top.isPillOnTop, let rest = top.toastLowRest else { return }
        if tabsUI.toast.hangsUnderBar {
            let under = top.toastUnderBar ?? tabsUI.toast.topAnchor.constraint(equalTo: view.topAnchor)
            top.toastUnderBar = under
            Self.set(under, topBarBottom + Spacing.s)
            NSLayoutConstraint.deactivate([rest, top.toastLow].compactMap { $0 })
            under.isActive = true
            return
        }
        top.toastUnderBar?.isActive = false
        // Clear of the strip that brings the bars back, which is taller than a low safe area.
        let strip = framelessUI.ownsChrome ? max(0, CGFloat(FixedChoices.framelessEdgeHeight) - view.safeAreaInsets.bottom) : 0
        Self.set(rest, -Spacing.s - strip)
        let overKeyboard = tabsUI.toast.isShowing && autoFillUI.shown == nil
        if overKeyboard {
            let low = lowToastOverKeyboard()
            Self.set(low, -Spacing.s - strip)
            guard !low.isActive || rest.isActive else { return }
            NSLayoutConstraint.deactivate([rest])
            NSLayoutConstraint.activate([low])
        } else {
            let low = top.toastLow
            guard low?.isActive == true || !rest.isActive else { return }
            if let low { NSLayoutConstraint.deactivate([low]) }
            NSLayoutConstraint.activate([rest])
        }
    }

    private var topBarBottom: CGFloat {
        let band = duo.top.band, strip = duo.strip?.view
        return max(
            pill.frame.maxY, duo.top.isBarOnTop ? buttonBar.frame.maxY : 0, band.isHidden ? 0 : band.frame.minY + band.glass.frame.maxY,
            strip.map { $0.isHidden || $0.alpha < 0.01 ? 0 : $0.convert($0.bounds, to: view).maxY } ?? 0
        )
    }

    /// The caller (`updatePillRestConstraint`) owns the bottom row's constraints.
    func setTopBarConstraints(pill pillOnTop: Bool, bar barOnTop: Bool, open: Bool) {
        let top = duo.top
        if top.isPillOnTop != pillOnTop {
            top.isPillOnTop = pillOnTop
            pill.keepsWarning = pillOnTop
            top.toastOverRestingPill?.isActive = false
            if pillOnTop {
                NSLayoutConstraint.deactivate([top.toastOverPill, top.overlayOnPill])
                NSLayoutConstraint.activate(top.pill + [top.overlayOnLane])
                placeLowToast()
            } else {
                NSLayoutConstraint.deactivate(top.pill + [top.overlayOnLane, top.toastLowRest, top.toastLow, top.toastUnderBar].compactMap { $0 })
                NSLayoutConstraint.activate([top.toastOverPill, top.overlayOnPill])
            }
            top.pillHeight.constant = pillOnTop ? TopChromeGeometry.rowHeight : ChromeGeometry.pillHeight
        }
        if top.isBarOnTop != barOnTop {
            top.isBarOnTop = barOnTop
            barOnTop ? NSLayoutConstraint.activate(top.bar) : NSLayoutConstraint.deactivate(top.bar)
        }
        let between = pillOnTop && barOnTop && !open
        if top.pillBetweenButtons.first?.isActive != between {
            between ? NSLayoutConstraint.activate(top.pillBetweenButtons) : NSLayoutConstraint.deactivate(top.pillBetweenButtons)
        }
        let field = pillOnTop && open
        if top.pillOpen.first?.isActive != field {
            field ? NSLayoutConstraint.activate(top.pillOpen) : NSLayoutConstraint.deactivate(top.pillOpen)
        }
    }

    func topBarModeDidChange() {
        setNeedsUpdateOfVerticalBarConfiguration()
        updatePillRestConstraint()
        // The top bar always shows Back and Forward, dimmed when they have nothing to do.
        updateButtons()
        // The geometry stays until the next layout pass compares it (`viewDidLayoutSubviews`), which then
        // places the chrome for the new mode.
        if !chromeOnTop {
            buttonBar.transform = .identity
        }
        pill.setScrimShown(!chromeOnTop)
        buttonBar.setScrimShown(!chromeOnTop)
        settleHiddenChromeForTopBar()
    }

    // MARK: Collapse and insets

    /// Places the top bar for collapse `progress` with transform and alpha only. The band never goes: past
    /// the pill (a hidden rest left from the bottom bar, before the fold) it stays as it is at 1.
    func applyTopBarCollapse(_ progress: CGFloat, geometry: TopChromeGeometry) {
        let editing = isEditingAddress
        let reading = min(progress, ChromeRest.pill.progress)
        let lift = geometry.pageObscuredTop(reading: reading, strip: duo.top.stripProgress) * duo.top.away
        if editing {
            // The sheet owns the band; when it closes the push starts fresh from what is drawn.
            duo.top.pushReading = nil
            duo.top.pushStrip = nil
            pill.transform = .identity
            pill.isCompact = false
            pill.setCollapse(0)
        } else {
            let move = geometry.pillTransform(progress: reading)
            pill.transform = CGAffineTransform(translationX: 0, y: move.translationY - lift).scaledBy(x: move.scale, y: move.scale)
            pill.isCompact = progress > 0
            pill.setCollapse(reading)
            // The band's own driver: under Reduce Motion it follows the bar's rest, not the finger.
            pushPagesUnderGrowingBand(
                to: Motion.prefersCrossfade ? min(chromeRestProgress, ChromeRest.pill.progress) : reading, geometry: geometry
            )
        }
        applyTopBand(geometry, reading: editing ? 0 : reading, reveal: editing ? 1 : currentStripReveal(geometry), editing: editing)
        pill.alpha = editing ? 1 : TopChromeGeometry.pillAlpha(progress: reading)
        let isGone = !editing && reading >= 0.5
        if pill.accessibilityElementsHidden != isGone { pill.accessibilityElementsHidden = isGone }
        let pillOffset = CGPoint(x: pill.center.x - buttonBar.center.x, y: pill.center.y - buttonBar.center.y)
        buttonBar.transform = geometry.buttonsTransform(progress: reading, pillOffset: pillOffset)
            .concatenating(CGAffineTransform(translationX: 0, y: -lift))
        if !editing { buttonBar.alpha = TopChromeGeometry.buttonsAlpha(progress: reading) }
        updateStatusItems(reading: editing ? 0 : reading, geometry: geometry)
    }

    /// The bar coming back mid-page pushes the shown pages down by what its band grows over them, in the same
    /// frame, so the lines the reader was on stay just under the band. Under the finger there is nothing to
    /// push: the page moves with it, faster than the band's edge. Going away the band uncovers lines and pulls
    /// nothing.
    func pushPagesUnderGrowingBand(to reading: CGFloat, geometry: TopChromeGeometry) {
        let top = duo.top
        let last = top.pushReading
        top.pushReading = reading
        guard let last else { return }
        pushPages(by: geometry.bandGrowth(from: last, to: reading))
    }

    /// The strip coming out with the bar mid-page grows the band too: the same push, by the strip's part.
    /// Only an unlatched strip: a latched one rides the page's own top, and pushing the page would move what
    /// it follows. `strip` is its share as drawn.
    func pushPagesUnderGrowingStrip(to strip: CGFloat, latched: Bool, geometry: TopChromeGeometry) {
        let top = duo.top
        let last = top.pushStrip
        top.pushStrip = strip
        guard let last, !latched else { return }
        pushPages(by: geometry.stripGrowth(from: last, to: strip))
    }

    /// Moves the pages on screen that no finger holds, never past their tops.
    private func pushPages(by growth: CGFloat) {
        // Coming back from frameless the lines being read stay (`pushPageTop` has a page at its top).
        guard growth > 0.01, !framelessUI.ownsChrome else { return }
        movePages(down: growth)
    }

    /// Frameless comes or goes with the page at its top: it moves with the band, so its first lines end under
    /// the bar and not behind it. `growth` is the band's this frame.
    private func pushPageTop(by growth: CGFloat) {
        guard framelessUI.movesPageTop, !framelessUI.placesPageTop else { return }
        if growth > 0.01 {
            // The scroll view rounds every step to a pixel, and the steps would end a point short: a page right
            // under the band goes to where the band ends.
            let last = duo.top.pageObscuredTop ?? 0
            guard let page = pageScrollView, abs(page.contentOffset.y + last) <= 1 else { return movePages(down: growth) }
            return movePages(down: page.contentOffset.y + last + growth)
        }
        guard growth < -0.01, framelessUI.isOn, let page = pageScrollView, !page.isTracking else { return }
        duo.top.isPushingPages = true
        defer { duo.top.isPushingPages = false }
        page.contentOffset.y = max(page.contentOffset.y, min(0, page.contentOffset.y - growth))
    }

    /// The same after a push, which had moved the band alone: the page goes all of its way with the paper.
    func placePageTop(at y: CGFloat) {
        guard let page = pageScrollView, !page.isTracking, page.contentOffset.y < y else { return }
        duo.top.isPushingPages = true
        defer { duo.top.isPushingPages = false }
        page.contentOffset.y = y
    }

    private func movePages(down growth: CGFloat) {
        let top = duo.top
        // The bar's move, not the page's: `keepPageTopUnderBar` leaves it alone.
        top.isPushingPages = true
        defer { top.isPushingPages = false }
        for scrollView in pagesUnderTheBar() where !scrollView.isTracking && !scrollView.isZooming {
            let start = -scrollView.adjustedContentInset.top
            let y = TopChromeGeometry.pushedOffset(scrollView.contentOffset.y, start: start, growth: growth)
            if y != scrollView.contentOffset.y { scrollView.contentOffset.y = y }
        }
    }

    /// The focused page (or the reader) and a split's other pane, unless the side pane covers it.
    func pagesUnderTheBar() -> [UIScrollView] {
        var views: [UIScrollView] = pageScrollView.map { [$0] } ?? []
        let panes = session.tabs.panes
        let covered = duo.layout?.sidePaneCoversSecondPane == true
        for index in shownPanes where index != session.tabs.focusedPane && !(covered && index == 1) {
            guard let id = panes[index], let tab = session.tabs.existingTab(id),
                  let scrollView = session.pool.scrollView(for: tab), !views.contains(scrollView) else { continue }
            views.append(scrollView)
        }
        return views
    }

    /// Where the status items keep to a corner of the bar's own row, they fade out as the collapse begins and
    /// come back as it ends (`FixedChoices.topBarStatusItemsHideAt`), so the band can shrink to its slim form.
    /// The layout keeps what it was laid out from (`statusLatch`), so nothing on screen moves.
    func updateStatusItems(reading: CGFloat, geometry: TopChromeGeometry) {
        duo.top.statusReading = reading
        reconcileStatusItems()
    }

    /// The status items' visibility, from everything that decides it.
    func reconcileStatusItems() {
        let top = duo.top
        // The status bar's own update can run a layout pass that comes back here.
        guard !top.isChangingStatusItems else { return }
        let hide = duo.topGeometry?.hidesStatusItemsWhileReading == true && !isShowingGallery
            && !top.statusRestoring && top.statusReading > CGFloat(FixedChoices.topBarStatusItemsHideAt)
        guard hide != top.statusItemsHidden else { return }
        top.isChangingStatusItems = true
        defer { top.isChangingStatusItems = false }
        if hide {
            top.statusLatch = (view.safeAreaInsets.top, duo.statusCorner)
        } else {
            // No layout pass in between sees a bar without its corner.
            top.statusRestoring = true
            DispatchQueue.main.asyncAfter(deadline: .now() + Motion.statusItemsFade * 3) { [weak self] in
                self?.endStatusRestore()
            }
        }
        top.statusItemsHidden = hide
        Signposts.signposter.emitEvent(Signposts.statusItems, "\(hide ? "hidden" : "shown")")
        let update = {
            self.setNeedsStatusBarAppearanceUpdate()
            self.navigationController?.setNeedsStatusBarAppearanceUpdate()
        }
        if Motion.prefersCrossfade || view.window == nil {
            update()
        } else {
            UIView.animate(withDuration: Motion.statusItemsFade, delay: 0, options: [.beginFromCurrentState, .allowUserInteraction], animations: update)
        }
    }

    func endStatusRestore() {
        let top = duo.top
        guard top.statusRestoring, !top.statusItemsHidden else { return }
        top.statusRestoring = false
        top.statusLatch = nil
        view.setNeedsLayout()
    }

    /// The safe area's top the bar and the panes are laid out from: the system's, or, while the status items
    /// are hidden with the collapse, the one from when they showed. A hidden status bar may shorten the
    /// system's safe area; nothing laid out from it moves.
    var layoutSafeTop: CGFloat {
        let top = duo.top
        if top.statusItemsHidden || top.statusRestoring, let latch = top.statusLatch { return latch.safeTop }
        return framelessUI.safeTop ?? view.safeAreaInsets.top
    }

    /// Places the band and the strip for the bar's collapse (`reading`, 0 to 1) and the strip's share the
    /// pages' scroll positions allow (`reveal`). The strip rides up on the band's bottom edge and goes under
    /// the row band's line (`StripWell`'s clip). Transform only; touches nothing the search sheet owns.
    /// `editing`: the search sheet holds the bar; the strip shows and the latch is left as it is.
    private func applyTopBand(_ geometry: TopChromeGeometry, reading: CGFloat, reveal: CGFloat, editing: Bool = false) {
        let top = duo.top
        let holdsStrip = !editing && holdsStripForPush
        if !holdsStrip { top.stripReveal = reveal }
        // Under Reduce Motion nothing slides with the finger: the band's strip part and the strip follow
        // the bar's resting state.
        let driver = Motion.prefersCrossfade && !editing ? min(chromeRestProgress, ChromeRest.pill.progress) : reading
        // Without a strip there is nothing to tuck: the page's scroll view is not asked.
        let pageAlone = duo.strip != nil && isPageAloneUnderExpandedBar
        var strip = editing ? 0 : holdsStrip ? top.stripProgress : top.tuck.update(collapse: driver, reveal: reveal, pageAlone: pageAlone)
        if Motion.prefersCrossfade, !editing, !holdsStrip {
            // Nothing slides: a latched strip is out or tucked, and the change crossfades.
            strip = strip >= 0.5 ? 1 : 0
            if strip != top.stripProgress, let well = top.stripWell {
                Motion.crossfade(well, changes: {})
                Motion.crossfade(top.band, changes: {})
            }
        }
        top.stripProgress = strip
        if !editing { pushPagesUnderGrowingStrip(to: max(strip, driver), latched: top.tuck.isLatched, geometry: geometry) }
        let pillMove = geometry.pillTransform(progress: reading)
        let pillCenter = geometry.rowTop + TopChromeGeometry.rowHeight / 2 + pillMove.translationY
        // Last, once the band and the strip are placed: a change of a page's obscured top can lay the view
        // out at once, and this one's tail would undo that pass.
        let bandBottom = geometry.pageObscuredTop(reading: driver, strip: strip)
        // Frameless takes the band, the host and the strip off the top as one piece.
        let lift = bandBottom * top.away
        let bandLift = lift + CGFloat(FixedChoices.framelessBandClearance) * top.away
        defer {
            pushPageTop(by: bandBottom - lift - (top.pageObscuredTop ?? 0))
            followBandWithPages(bandBottom - lift, geometry: geometry)
        }
        top.band.apply(
            progress: reading, translation: geometry.bandTranslation(reading: driver, strip: strip) - bandLift,
            pillSize: pill.drawnSize, pillCenterOffset: pillCenter - geometry.hostCenterY - bandLift,
            pillText: pill.hostTextOffset
        )
        guard let stripView = duo.strip?.view else { return }
        stripView.transform = CGAffineTransform(translationX: 0, y: geometry.stripTranslation(reading: driver, strip: strip) - lift)
        let visible = geometry.stripVisibleFraction(reading: driver, strip: strip)
        // All of it under the line: hidden, so its glass, plates and fade draw nothing.
        if let well = top.stripWell, well.isHidden != (visible <= 0) { well.isHidden = visible <= 0 }
        // The last third under the line also softens, so the tabs' rings and edges never linger as a
        // hairline along the band.
        stripView.alpha = TopChromeGeometry.stripAlpha(visible: visible)
        // A strip mostly under the line takes no taps meant for the page, and VoiceOver skips it.
        let usable = visible > 0.5
        if stripView.isUserInteractionEnabled != usable { stripView.isUserInteractionEnabled = usable }
        if stripView.accessibilityElementsHidden == usable { stripView.accessibilityElementsHidden = !usable }
    }

    /// The shown pages' obscured top follows the band's visible bottom, in the band's own frame, so WebKit
    /// keeps a fixed or sticky header just under the bar. Only the obscured top changes: the scroll range, the
    /// viewport insets and the layout stay.
    func followBandWithPages(_ obscuredTop: CGFloat, geometry: TopChromeGeometry) {
        let top = duo.top
        if let last = top.pageObscuredTop, abs(last - obscuredTop) < 0.01 { return }
        top.pageObscuredTop = obscuredTop
        // Nothing here may move a page or its scroll range: that would call back into the bar from inside
        // its own frame.
        if let tab = currentTab { session.pool.setObscuredTop(obscuredTop, for: tab) }
        engineUI.reader.setObscuredTop(obscuredTop)
        let panes = session.tabs.panes
        for index in shownPanes where index != session.tabs.focusedPane {
            if let id = panes[index], let tab = session.tabs.existingTab(id) { session.pool.setObscuredTop(obscuredTop, for: tab) }
        }
    }

    /// The bar and the strip back together: the reader asked for the chrome.
    func revealWholeBar(_ reason: ChromeRevealReason) {
        // A post that opens asks for the bar too: nobody used it.
        if reason != .postViewer { framelessControlsUsed() }
        cancelFramelessPush()
        releaseStripTuck()
        revealChrome(reason)
    }

    /// The reader asked for the tabs: a latched strip comes back with the bar's spring, from where it is. With
    /// the field already out there is no spring for it to ride, so it runs its own, as a progress
    /// (`StripTuck.releaseCarry`): a drag or a scroll that starts meanwhile takes over from where it is drawn.
    func releaseStripTuck() {
        let top = duo.top
        let from = top.stripProgress
        top.tuck.release(current: from, collapse: collapseProgress)
        guard collapseProgress <= 0, from > 0, !isEditingAddress, let geometry = duo.topGeometry else {
            endStripRelease()
            return
        }
        Signposts.signposter.emitEvent(Signposts.stripRelease)
        if Motion.prefersCrossfade {
            endStripRelease()
            let apply = { self.applyTopBarCollapse(self.collapseProgress, geometry: geometry) }
            if let well = top.stripWell { Motion.crossfade(well, changes: apply) } else { apply() }
            return
        }
        springStripOut(from: from)
    }

    /// A push is over (`holdsStripForPush`): the strip goes to where the page has it by now.
    func settleStripAfterPush() {
        let top = duo.top
        guard duo.strip != nil, !isEditingAddress, !holdsStripForPush, let geometry = duo.topGeometry else { return }
        let from = top.stripProgress
        var tuck = top.tuck
        let place = tuck.update(
            collapse: min(collapseProgress, ChromeRest.pill.progress), reveal: currentStripReveal(geometry), pageAlone: isPageAloneUnderExpandedBar
        )
        guard place < from - 0.001, !Motion.prefersCrossfade else { return redrawTopBand() }
        springStripOut(from: from)
    }

    private func springStripOut(from: CGFloat) {
        let top = duo.top
        // A release during one already running keeps its velocity.
        let driver = top.stripReleaseDriver
        if !(driver.isRunning && abs(driver.value - from) < 0.001) { driver.jump(to: from) }
        top.tuck.releaseCarry = from
        driver.animate(to: 0, in: view, onFrame: { [weak self] value in
            guard let self else { return }
            let top = self.duo.top
            guard self.duo.strip != nil, !self.isEditingAddress, let geometry = self.duo.topGeometry else {
                self.endStripRelease()
                return
            }
            top.tuck.releaseCarry = value
            self.applyTopBand(geometry, reading: min(self.collapseProgress, ChromeRest.pill.progress), reveal: self.currentStripReveal(geometry))
        })
    }

    /// A finger moving on the page under the top bar (`delta` the offset's change, negative up), fed after the
    /// field's collapse took this step and before the bar is drawn for it, so the bar is drawn once a frame.
    /// Once the finger has come `FixedChoices.stripRevealDragTravel` up in one drag, a strip held tucked
    /// mid-page joins it: the band's bottom then moves exactly with the page under the finger, so the lines it
    /// brings down never slide under the bar. Moving back down takes the strip back under.
    /// Under Reduce Motion the join brings the strip in the bar's crossfade.
    /// Returns true when the band must be drawn again for the strip (the field did not move).
    @discardableResult
    func followUpwardDrag(delta: CGFloat, tracking: Bool, scrollView: UIScrollView) -> Bool {
        let top = duo.top
        guard tracking else {
            // The finger is off (a drag whose end never came): the strip goes on with the field.
            if top.fingerBandBottom != nil { endFingerStrip(expanding: chromeRestProgress == 0) }
            top.dragUpTravel = 0
            return false
        }
        if let bottom = top.fingerBandBottom {
            // Another page under the finger than the one that joined (a lost drag's end), or the field latched
            // the strip again: the finger's part is over.
            if top.fingerScrollView !== scrollView || top.tuck.isLatched || top.tuck.fingerStrip == nil {
                if top.fingerScrollView !== scrollView { endFingerStrip(expanding: chromeRestProgress == 0) }
                top.fingerBandBottom = nil
                top.fingerScrollView = nil
                top.dragUpTravel = 0
                return false
            }
            guard abs(delta) > 0.001, let geometry = duo.topGeometry, duo.strip != nil, !isEditingAddress else { return false }
            let reading = min(collapseProgress, ChromeRest.pill.progress)
            let strip = geometry.strip(forBandBottom: bottom - delta, reading: reading)
            // Travel past either end is not kept, so a turn answers at once.
            top.fingerBandBottom = geometry.expandedBandBottom + geometry.bandTranslation(reading: reading, strip: strip)
            top.tuck.follow(finger: strip)
            return true
        }
        guard delta < 0 else {
            top.dragUpTravel = 0
            return false
        }
        let before = top.dragUpTravel
        top.dragUpTravel -= delta
        let travel = CGFloat(FixedChoices.stripRevealDragTravel)
        guard before < travel, top.dragUpTravel >= travel, duo.strip != nil, top.tuck.isLatched,
              top.stripProgress > 0, !isEditingAddress, let geometry = duo.topGeometry else { return false }
        Signposts.signposter.emitEvent(Signposts.stripScrollReveal, "drag")
        if Motion.prefersCrossfade {
            releaseStripTuck()
            return false
        }
        endStripRelease()
        // Joined where it is drawn.
        let drawn = min(collapseProgress, ChromeRest.pill.progress)
        top.fingerBandBottom = geometry.expandedBandBottom + geometry.bandTranslation(reading: drawn, strip: top.stripProgress)
        top.fingerScrollView = scrollView
        top.tuck.follow(finger: top.stripProgress)
        return true
    }

    /// For when the finger moved the strip alone, the field at rest.
    func redrawTopBand() {
        guard let geometry = duo.topGeometry, !isEditingAddress else { return }
        applyTopBand(geometry, reading: min(collapseProgress, ChromeRest.pill.progress), reveal: currentStripReveal(geometry))
    }

    /// The finger lifted with the strip under it: toward an expanded bar the strip comes the rest of the way
    /// out; toward the collapsed bar it stays until the field passes it and goes under with the field.
    func endFingerStrip(expanding: Bool) {
        let top = duo.top
        top.dragUpTravel = 0
        guard top.fingerBandBottom != nil else { return }
        top.fingerBandBottom = nil
        top.fingerScrollView = nil
        if expanding {
            releaseStripTuck()
        } else {
            tuckFingerStrip()
        }
    }

    /// The finger lifted toward a collapsed bar with the strip part way out: it goes under in its own spring,
    /// beside the field's snap, and latches once both are there.
    func tuckFingerStrip() {
        let top = duo.top
        guard let from = top.tuck.fingerStrip, from < 1, duo.strip != nil, !isEditingAddress else { return }
        let driver = top.stripReleaseDriver
        driver.jump(to: from)
        top.tuck.releaseCarry = 0
        driver.animate(to: 1, in: view, onFrame: { [weak self] value in
            guard let self, self.duo.strip != nil, !self.isEditingAddress, self.duo.top.tuck.fingerStrip != nil else {
                self?.duo.top.stripReleaseDriver.stop()
                return
            }
            self.duo.top.tuck.follow(finger: value)
            self.redrawTopBand()
        })
    }

    /// A drag starts while a strip the last finger held out is still on its way under: this finger takes it
    /// from where it is drawn.
    func resumeFingerStrip(on scrollView: UIScrollView) {
        let top = duo.top
        guard top.fingerBandBottom == nil, top.tuck.fingerStrip != nil, let geometry = duo.topGeometry else { return }
        top.stripReleaseDriver.stop()
        let reading = min(collapseProgress, ChromeRest.pill.progress)
        top.fingerBandBottom = geometry.expandedBandBottom + geometry.bandTranslation(reading: reading, strip: top.stripProgress)
        top.fingerScrollView = scrollView
        top.tuck.follow(finger: top.stripProgress)
    }

    /// The reader moved up the page: a strip held tucked mid-page comes back with the bar.
    func releaseLatchedStrip(_ how: String) {
        let top = duo.top
        guard duo.strip != nil, top.tuck.isLatched, top.stripProgress > 0, !isEditingAddress else { return }
        Signposts.signposter.emitEvent(Signposts.stripScrollReveal, "\(how, privacy: .public)")
        releaseStripTuck()
    }

    func endStripRelease() {
        let top = duo.top
        top.stripReleaseDriver.stop()
        top.tuck.releaseCarry = 0
    }

    /// How much of the strip the pages' scroll positions allow: 1 at a page's top, 0 once it has scrolled the
    /// strip's height. The band spans both panes of a split, so the lower of the two.
    func currentStripReveal(_ geometry: TopChromeGeometry) -> CGFloat {
        guard geometry.stripHeight > 0 else { return 1 }
        // Coming back from frameless a page at its top moves down with the band, so the strip can't wait for it.
        if framelessUI.phase == .leaving, framelessUI.movesPageTop { return 1 }
        var reveal = pageScrollView.map { stripReveal(geometry, for: $0) } ?? 1
        let panes = session.tabs.panes
        // A second pane under the side pane is off screen: its scroll position hides nothing.
        let covered = duo.layout?.sidePaneCoversSecondPane == true
        for index in shownPanes where index != session.tabs.focusedPane && !(covered && index == 1) {
            guard let id = panes[index], let tab = session.tabs.existingTab(id),
                  let scrollView = session.pool.scrollView(for: tab) else { continue }
            reveal = min(reveal, stripReveal(geometry, for: scrollView))
        }
        return reveal
    }

    /// While a resize holds the page at its top, the share it had before (`PageScrollMark.holdsTop`).
    func stripReveal(_ geometry: TopChromeGeometry, for scrollView: UIScrollView) -> CGFloat {
        if let mark = pageMarks.object(forKey: scrollView), mark.holdsTop, let kept = mark.stripReveal { return kept }
        return stripReveal(geometry, for: scrollView, keeping: nil) ?? 1
    }

    /// The strip's share a page allows at its offset. Measured from that scroll view's own rest, not from the
    /// bar's: in a fold the geometry changes a pass before the page's inset. `kept`: the share before a move
    /// WebKit's relayout made while a resize holds the page at its top, which can bring the strip out but never
    /// send it under. Nil without a strip, so a share kept with none is never read later.
    func stripReveal(_ geometry: TopChromeGeometry, for scrollView: UIScrollView, keeping kept: CGFloat?) -> CGFloat? {
        guard geometry.stripHeight > 0 else { return nil }
        let reveal = geometry.stripReveal(offset: scrollView.contentOffset.y, rest: -scrollView.adjustedContentInset.top)
        return max(reveal, kept ?? 0)
    }

    /// The strip follows the pages' tops in and out, frame by frame, whatever the bar's state. Left alone while
    /// the search sheet holds the bar.
    func topBarPageDidScroll(_ geometry: TopChromeGeometry) {
        guard geometry.stripHeight > 0, duo.strip != nil, !isEditingAddress, !sheetUI.isLaidOutOpen, !holdsStripForPush else { return }
        let reveal = currentStripReveal(geometry)
        guard abs(reveal - duo.top.stripReveal) > 0.001 else { return }
        applyTopBand(geometry, reading: min(collapseProgress, ChromeRest.pill.progress), reveal: reveal)
    }

    /// The page's insets under the top bar. The viewport insets span the collapsed band to the expanded bar, so
    /// CSS `svh`/`lvh` stay put. Those and the scroll range change only with the layout.
    func applyTopBarInsets(_ geometry: TopChromeGeometry) {
        defer { topBarPageDidScroll(geometry) }
        duo.top.pageObscuredTop = pageObscuredTop(geometry)
        if let tab = currentTab { applyTopBarInsets(geometry, to: tab) }
        let insets = topBarInsets(geometry)
        engineUI.reader.setInsets(obscured: insets.obscured, minimumViewport: insets.minimum, maximumViewport: insets.maximum)
        setPageTopStart(pageTopStart(geometry), leavesSafeArea: true, for: engineUI.reader.webView?.scrollView)
        engineUI.reader.webView?.scrollView.showStatusEdgeEffect(false)
        engineUI.reader.webView?.scrollView.followObscuredBottom(pageBottomInset)
        duo.top.pullIndicatorTop.constant = pageTopStart(geometry) + Spacing.s
        for slot in self.panes.slots { slot.setRingTopInset(geometry.expandedInset) }
        let panes = session.tabs.panes
        for index in shownPanes where index != session.tabs.focusedPane {
            if let id = panes[index], let tab = session.tabs.existingTab(id) {
                applyTopBarInsets(geometry, to: tab)
            }
        }
    }

    /// The bar spans both panes of a split, so both get the same, and a focus switch relayouts neither.
    func applyTopBarInsets(_ geometry: TopChromeGeometry, to tab: Tab) {
        let insets = topBarInsets(geometry)
        session.pool.setInsets(for: tab, obscured: insets.obscured, minimumViewport: insets.minimum, maximumViewport: insets.maximum)
        let scrollView = session.pool.scrollView(for: tab)
        setPageTopStart(pageTopStart(geometry), leavesSafeArea: true, for: scrollView)
        scrollView?.showStatusEdgeEffect(false)
        scrollView?.followObscuredBottom(pageBottomInset)
    }

    private func topBarInsets(_ geometry: TopChromeGeometry) -> (obscured: UIEdgeInsets, minimum: UIEdgeInsets, maximum: UIEdgeInsets) {
        (UIEdgeInsets(top: pageObscuredTop(geometry), left: 0, bottom: pageBottomInset, right: 0),
         UIEdgeInsets(top: framelessUI.insetsEdge ? 0 : geometry.obscuredInset, left: 0, bottom: pageBottomInset, right: 0),
         UIEdgeInsets(top: geometry.maximumViewportInset, left: 0, bottom: pageBottomInset, right: 0))
    }

    /// The band's visible bottom for this geometry and the bar's state now, never a value kept from another
    /// geometry: a page attached as a strip arrives must get the new bottom, or WebKit puts its top under the
    /// band. While the search sheet holds the bar, the last placed value.
    func pageObscuredTop(_ geometry: TopChromeGeometry) -> CGFloat {
        if isEditingAddress, let top = duo.top.pageObscuredTop {
            return min(max(top, geometry.obscuredInset), geometry.expandedBandBottom)
        }
        let reading = min(collapseProgress, ChromeRest.pill.progress)
        let driver = Motion.prefersCrossfade ? min(chromeRestProgress, ChromeRest.pill.progress) : reading
        return geometry.pageObscuredTop(reading: driver, strip: duo.top.stripProgress) * (1 - duo.top.away)
    }

    private func pageTopStart(_ geometry: TopChromeGeometry) -> CGFloat { framelessUI.insetsEdge ? 0 : geometry.expandedInset }

    /// Where a page's top rests: under the expanded top bar whatever the bar's state, so a collapse or expand
    /// never moves the page. `obscuredContentInsets` leaves the scroll range alone, so this sets the scroll
    /// view's top inset too. A page resting at its top stays at its top. 0 under a bottom pill.
    ///
    /// Under a top bar the scroll view leaves the safe area out of its insets (it would push the page under the
    /// whole status zone): the inset is measured from the top edge, and the bottom follows `pageBottomInset`.
    func setPageTopStart(_ inset: CGFloat, leavesSafeArea: Bool = false, for scrollView: UIScrollView?) {
        guard let scrollView else { return }
        let behavior: UIScrollView.ContentInsetAdjustmentBehavior = leavesSafeArea ? .never : .automatic
        guard scrollView.contentInset.top != inset || scrollView.contentInsetAdjustmentBehavior != behavior else { return }
        let start = scrollView.adjustedContentInset.top
        let offset = scrollView.contentOffset.y
        let wasAtTop = offset <= -start + 0.5
        scrollView.contentInsetAdjustmentBehavior = behavior
        scrollView.contentInset.top = inset
        scrollView.verticalScrollIndicatorInsets.top = inset
        // Only who keeps the top clear changed: the page stays where it is.
        if abs(scrollView.adjustedContentInset.top - start) < 0.01 {
            if scrollView.contentOffset.y != offset { scrollView.contentOffset.y = offset }
            return
        }
        // Coming back from frameless the page's top moves with the bar instead (`pushPageTop`).
        if wasAtTop, !framelessUI.ownsChrome { scrollView.contentOffset.y = -scrollView.adjustedContentInset.top }
    }

    /// Under a top bar the page's end stops above the home indicator; while frameless above the strip that
    /// brings the bars back.
    var pageBottomInset: CGFloat {
        max(view.safeAreaInsets.bottom, framelessUI.insetsEdge ? CGFloat(FixedChoices.framelessEdgeHeight) : 0)
    }

    // MARK: The tab list's tab count

    /// Updates the count the layout reads for the strip and the sidebar, when the tabs or the mode change
    /// rather than on every layout pass. After a change of mode the list comes or goes in place with a fade.
    func updatePageTabCount() {
        let isPrivate = showsPrivateMode
        // A list holding only its fallback has no tab: no list. Until the saved tabs are in, the row keeps
        // its place: most launches bring a tab.
        let isLaunching = !tabsUI.isLaunchDone
        let count = max(isLaunching ? 1 : 0, session.tabs.userTabCount(private: isPrivate))
        let modeChanged = isPrivate != duo.pageTabCountIsPrivate
        let listed = duo.listsTabs
        // The first count of a launch takes its place under the launch, with no motion.
        let isFirstCount = !isLaunching && !duo.hasCountedTabs
        duo.hasCountedTabs = !isLaunching
        duo.pageTabCountIsPrivate = isPrivate
        duo.pageTabCount = count
        let list: UUID? = isPrivate ? nil : session.tabs.activeProfile
        let listChanged = modeChanged || duo.pageTabList != .some(list)
        duo.pageTabList = .some(list)
        // Closing down to one tab never takes the bar away under the finger.
        if count > 1, FixedChoices.tabListStaysOnceShown {
            duo.tabListHeld.insert(list)
        } else if count == 0 {
            duo.tabListHeld.remove(list)
        }
        // A picture of the private tabs' row never outlives private mode.
        let leavesPrivate = modeChanged && !isPrivate
        if leavesPrivate { removeLeavingTabLists() }
        guard let layout = duo.layout, let tabLayout = layout.tabLayout, view.window != nil else { return }
        let rowFromFirst = !tabLayout.isSidebar && FixedChoices.tabRowShowsWithOneTab
        guard rowFromFirst ? layout.showsStrip != (count > 0) : duo.listsTabs != listed else { return }
        if leavesPrivate || isFirstCount {
            UIView.performWithoutAnimation {
                updateDuoLayout()
                view.layoutIfNeeded()
            }
        } else {
            animateTabListPresence(fadeInPlace: listChanged)
        }
    }

    /// At once under the private shield and under private's ink: no title or tap is the mode left's.
    func reloadTabLists() {
        let reload = {
            self.duo.sidebar?.reloadTabs()
            self.duo.strip?.reloadTabs()
        }
        if isUnderPrivateShield || modeFillUI.fills || modeFillUI.ink != nil { UIView.performWithoutAnimation(reload) } else { reload() }
    }

    /// The strip or the sidebar comes in from its edge (or leaves to it) in one spring, and the page takes its
    /// new frame once, inside it. The list is built at its resting frame and only its transform and opacity
    /// move; the one leaving goes as a picture of itself.
    /// `fadeInPlace` (a change of mode): the page takes its new frame at once and the lists only fade.
    private func animateTabListPresence(fadeInPlace: Bool = false) {
        let shows = { self.duo.layout.map { $0.showsStrip || $0.showsSidebar } ?? false }
        guard !isUnderPrivateShield else {
            removeLeavingTabLists()
            view.setNeedsLayout()
            UIView.performWithoutAnimation {
                self.updateDuoLayout()
                self.view.layoutIfNeeded()
            }
            Signposts.signposter.emitEvent(Signposts.tabListPresence, "\(shows() ? "shown" : "hidden")")
            return
        }
        guard !Motion.prefersCrossfade else {
            removeLeavingTabLists()
            view.setNeedsLayout()
            Motion.crossfade(view) {
                self.updateDuoLayout()
                self.view.layoutIfNeeded()
            }
            Signposts.signposter.emitEvent(Signposts.tabListPresence, "\(shows() ? "shown" : "hidden")")
            return
        }
        removeLeavingTabLists()
        let stripBefore = duo.strip?.view
        let sidebarBefore = duo.sidebar?.view
        let onRightBefore = duo.layout?.sidebarOnRight ?? false
        // `outer` is what goes when it is done: the picture, or the clip holding it.
        var leaving: [(view: UIView, outer: UIView, source: UIView, away: CGAffineTransform)] = []
        for (list, away) in [
            (stripBefore, Self.stripAway),
            (sidebarBefore, Self.sidebarAway(width: sidebarBefore?.bounds.width ?? 0, onRight: onRightBefore)),
        ] {
            guard let list, !list.isHidden, let parent = list.superview, !parent.isHidden,
                  let picture = list.snapshotView(afterScreenUpdates: false) else { continue }
            let shown = list.layer.presentation() ?? list.layer
            picture.bounds = list.bounds
            picture.center = list.center
            picture.transform = shown.affineTransform()
            picture.alpha = CGFloat(shown.opacity)
            picture.isUserInteractionEnabled = false
            var outer: UIView = picture
            if parent === view {
                view.insertSubview(picture, aboveSubview: list)
            } else {
                // The picture leaves inside a copy of the strip's clip, so nothing it hid shows.
                let clip = StripWell(frame: parent.frame)
                clip.isUserInteractionEnabled = false
                clip.addSubview(picture)
                view.insertSubview(clip, aboveSubview: parent)
                outer = clip
            }
            leaving.append((picture, outer, list, fadeInPlace ? .identity : away))
        }
        view.setNeedsLayout()
        duo.isChangingTabListPresence = true
        UIView.performWithoutAnimation {
            self.updateDuoLayout()
            guard let layout = self.duo.layout else { return }
            if let strip = self.duo.strip?.view, strip !== stripBefore {
                // The rest frame is the root view's; the strip lives in its clip, which starts at the clip
                // line.
                let clipTop = self.makeTopGeometry(stripHeight: layout.stripHeight).stripClipTop
                strip.frame = self.stripRestFrame(layout).offsetBy(dx: 0, dy: -clipTop)
                strip.layoutIfNeeded()
                strip.alpha = 0
                strip.transform = fadeInPlace ? .identity : Self.stripAway
            }
            if let sidebar = self.duo.sidebar?.view, sidebar !== sidebarBefore {
                let width = layout.sidebar.width
                let safe = self.view.safeAreaInsets
                let bounds = self.view.bounds
                sidebar.frame = CGRect(
                    x: layout.sidebarOnRight ? bounds.width - safe.right - width : safe.left, y: 0,
                    width: width, height: bounds.height
                )
                sidebar.layoutIfNeeded()
                sidebar.alpha = 0
                sidebar.transform = fadeInPlace ? .identity : Self.sidebarAway(width: width, onRight: layout.sidebarOnRight)
            }
        }
        duo.isChangingTabListPresence = false
        // A list that stayed (its layout is not the one that changed) needs no picture.
        leaving = leaving.filter { item in
            if item.source.superview == nil { return true }
            item.outer.removeFromSuperview()
            return false
        }
        let pictures = leaving.map(\.outer)
        duo.leavingTabLists = pictures
        Signposts.signposter.emitEvent(Signposts.tabListPresence, "\(shows() ? "shown" : "hidden")")
        if fadeInPlace { UIView.performWithoutAnimation { self.view.layoutIfNeeded() } }
        Motion.animate(Motion.even(fadeInPlace ? Motion.quickSpring : Motion.sidebarSettleSpring(flicked: false)), changes: {
            // The strip rests at the bar's state (hidden with a collapsed bar).
            if let geometry = self.duo.topGeometry {
                self.applyTopBarCollapse(self.collapseProgress, geometry: geometry)
            } else {
                self.duo.strip?.view.alpha = 1
                self.duo.strip?.view.transform = .identity
            }
            self.duo.sidebar?.view.alpha = 1
            self.duo.sidebar?.view.transform = .identity
            for item in leaving {
                item.view.alpha = 0
                item.view.transform = item.away
            }
            self.view.layoutIfNeeded()
        }, completion: Motion.ensured(Motion.sidebarSettleSpring(flicked: false)) { [weak self] in
            for picture in pictures { picture.removeFromSuperview() }
            self?.duo.leavingTabLists.removeAll { picture in pictures.contains { $0 === picture } }
        })
    }

    /// Ends the pictures of a tab list on its way out: they belong to the layout before.
    func removeLeavingTabLists() {
        guard !duo.leavingTabLists.isEmpty else { return }
        for picture in duo.leavingTabLists { picture.removeFromSuperview() }
        duo.leavingTabLists = []
    }

    /// Where the strip comes from and leaves to: tucked a little up under the bar, slightly small.
    private static let stripAway = CGAffineTransform(translationX: 0, y: -CGFloat(FixedChoices.tabStripHeight) / 2)
        .scaledBy(x: 0.98, y: 0.9)

    /// Where the sidebar comes from and leaves to: off its own edge.
    private static func sidebarAway(width: CGFloat, onRight: Bool) -> CGAffineTransform {
        CGAffineTransform(translationX: onRight ? width : -width, y: 0)
    }
}

/// What the status corner was last read from, to log only changes.
struct StatusZoneReading: Equatable {
    var size: CGSize
    var safe: UIEdgeInsets
    var adapted: UIEdgeInsets
    /// Frames, margins and whether each is active: a change to any can move the corner.
    var occlusions: [UIView.ReservedRegion]
}
#endif
