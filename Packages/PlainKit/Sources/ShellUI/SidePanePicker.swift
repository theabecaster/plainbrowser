#if canImport(UIKit)
import BrowserCore
import DesignSystem
import os
import PerfSignposts
import UIKit

/// The side pane's section picker: Reader, Find, History and Messages as glyphs in one capsule
/// track, the selected one wrapped in a pill with its word beside its glyph (owner, 2026-12-07:
/// "the tab switcher titles looks squished"; docs/decisions.md, "The side pane's picker").
///
/// The system's segmented control fit the selected word into a glyph-sized segment by squeezing
/// it, and drew its thumb around the glyph alone. Here every frame comes from
/// `SidePanePickerLayout`: the selected segment grows to hold its glyph and word, the others keep
/// their glyph, the word is left out (never squeezed) when the room is short, and a change of
/// section moves the pill and the segments on one spring (`Motion.selection`) while the old
/// word fades and the new one arrives. A tap mid-flight retargets from where everything is.
final class SidePanePicker: UIControl {
    private(set) var sections: [SidePaneSection]
    private(set) var selectedIndex = 0
    /// A segment was tapped (not called for `select(_:animated:)`).
    var onSelect: (Int) -> Void = { _ in }

    private let track = UIView()
    private let pill = UIView()
    private var segments: [SidePanePickerSegment] = []
    /// What was last applied, so a layout pass with nothing new leaves a running spring alone.
    private var applied: SidePanePickerLayout?
    private var appliedHeight: CGFloat = 0
    private var unread = MessagesUnread.none

    init(sections: [SidePaneSection]) {
        self.sections = sections
        super.init(frame: .zero)
        accessibilityIdentifier = "sidePane.picker"
        accessibilityContainerType = .semanticGroup
        maximumContentSizeCategory = .extraExtraExtraLarge
        track.backgroundColor = .tertiarySystemFill
        track.isUserInteractionEnabled = false
        addSubview(track)
        pill.backgroundColor = Self.pillColor
        pill.isUserInteractionEnabled = false
        pill.layer.shadowColor = UIColor.black.cgColor
        pill.layer.shadowOffset = CGSize(width: 0, height: 1)
        pill.layer.shadowRadius = 3
        track.addSubview(pill)
        segments = sections.map(makeSegment)
        accessibilityElements = segments
        registerForTraitChanges([UITraitPreferredContentSizeCategory.self, UITraitUserInterfaceStyle.self, PrivateLook.self]) {
            (picker: SidePanePicker, _) in picker.restyle()
        }
        restyle()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    private func makeSegment(_ section: SidePaneSection) -> SidePanePickerSegment {
        let segment = SidePanePickerSegment(section: section)
        segment.addAction(UIAction { [weak self, weak segment] _ in
            guard let self, let segment, let index = segments.firstIndex(of: segment) else { return }
            tapped(index)
        }, for: .primaryActionTriggered)
        Pointer.highlight(segment)
        track.addSubview(segment)
        return segment
    }

    /// The sections change (Messages arrives after the picker was built): segments kept for the
    /// sections that stay, new ones made, `selected` the one on screen. Animated (on screen), the
    /// segments and the pill move to their new places on the picker's spring (`Motion.selection`)
    /// while a new segment fades in where it lands; Reduce Motion: a crossfade. Never a jump.
    func setSections(_ sections: [SidePaneSection], selected: Int, animated: Bool) {
        guard sections != self.sections else { return select(selected, animated: animated) }
        let kept = Dictionary(uniqueKeysWithValues: segments.map { ($0.section, $0) })
        for segment in segments where !sections.contains(segment.section) { segment.removeFromSuperview() }
        var arriving: [SidePanePickerSegment] = []
        segments = sections.map { section in
            if let segment = kept[section] { return segment }
            let segment = makeSegment(section)
            segment.restyle(traits: traitCollection)
            arriving.append(segment)
            return segment
        }
        self.sections = sections
        accessibilityElements = segments
        selectedIndex = sections.indices.contains(selected) ? selected : 0
        for (i, segment) in segments.enumerated() { segment.isSelected = i == selectedIndex }
        applyDots()
        let layout = makeLayout()
        guard animated, window != nil, !bounds.isEmpty else {
            UIView.performWithoutAnimation { apply(layout, labels: true) }
            return
        }
        // The new segments start where they land, unseen, so only the others and the pill travel.
        UIView.performWithoutAnimation {
            for (i, span) in layout.spans.enumerated() where arriving.contains(segments[i]) {
                let rtl = effectiveUserInterfaceLayoutDirection == .rightToLeft
                segments[i].frame = CGRect(
                    x: rtl ? layout.trackWidth - span.maxX : span.x, y: 0, width: span.width, height: track.bounds.height
                )
                segments[i].place(labelled: layout.showsLabel && i == selectedIndex)
                segments[i].alpha = 0
            }
        }
        let signposter = Signposts.signposter
        let interval = signposter.beginInterval(Signposts.sidePanePicker, id: signposter.makeSignpostID(), "sections")
        let changes = {
            self.apply(layout, labels: true)
            for segment in arriving { segment.alpha = 1 }
        }
        if Motion.prefersCrossfade {
            Motion.crossfade(self, changes: changes) { signposter.endInterval(Signposts.sidePanePicker, interval) }
            return
        }
        // cosmetic completion: ends a signpost interval only; nothing the user sees or waits on depends on it.
        UIView.animate(Motion.selection, changes: changes, completion: {
            signposter.endInterval(Signposts.sidePanePicker, interval)
        })
    }

    /// The paper card in light, a lifted white in dark: the thumb the system's control draws.
    private static let pillColor = UIColor { traits in
        traits.userInterfaceStyle == .dark ? UIColor(white: 1, alpha: 0.2) : .white
    }

    /// The section on screen. Animated: the spring; at once without a window or `animated`.
    func select(_ index: Int, animated: Bool) {
        guard sections.indices.contains(index) else { return }
        let changed = index != selectedIndex
        selectedIndex = index
        for (i, segment) in segments.enumerated() { segment.isSelected = i == index }
        applyDots()
        guard changed else { return }
        relayout(animated: animated)
    }

    /// Messages' unread count: a red dot on its segment while it is not the one on screen, and
    /// its count for VoiceOver.
    func setUnread(_ unread: MessagesUnread) {
        guard unread != self.unread else { return }
        self.unread = unread
        applyDots()
    }

    /// Dims `section`'s segment while it cannot work here (`SidePanePickerSegment.isEnabled`).
    func setUsable(_ usable: Bool, for section: SidePaneSection) {
        segments.first { $0.section == section }?.isEnabled = usable
    }

    #if DEBUG
    func isUsableForTest(_ section: SidePaneSection) -> Bool? { segments.first { $0.section == section }?.isEnabled }
    #endif

    private func tapped(_ index: Int) {
        guard index != selectedIndex, segments.indices.contains(index), segments[index].isEnabled else { return }
        select(index, animated: true)
        sendActions(for: .valueChanged)
        onSelect(index)
    }

    #if DEBUG
    /// A tap on `section`'s segment, for `-PlainPaneWalk`.
    func debugTap(_ section: SidePaneSection) {
        if let index = sections.firstIndex(of: section) { tapped(index) }
    }
    #endif

    private func applyDots() {
        for (i, segment) in segments.enumerated() where segment.section == .messages {
            segment.setDot(unread.showsDot && i != selectedIndex)
            segment.accessibilityValue = unread.spoken
        }
    }

    // MARK: Layout

    /// The track's width with every glyph at its full slot and no word (`glyphsWidth`).
    var glyphsWidth: CGFloat {
        SidePanePickerLayout.glyphsWidth(count: segments.count, glyph: segments.map(\.glyphWidth).max() ?? 0)
    }

    private func makeLayout() -> SidePanePickerLayout {
        let glyph = segments.map(\.glyphWidth).max() ?? 0
        return SidePanePickerLayout(
            available: bounds.width, glyph: glyph, labels: segments.map(\.labelWidth), selected: selectedIndex
        )
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let layout = makeLayout()
        // A pass with nothing new (the header's own layout mid-spring) changes nothing.
        guard layout != applied || bounds.height != appliedHeight else { return }
        // The word comes or goes as the pane's width crosses its room (the divider moving, a
        // rotation): a quick fade and resize, never a snap. Any other width change follows at once.
        if let applied, applied.showsLabel != layout.showsLabel, window != nil, !Motion.prefersCrossfade {
            UIView.animate(Motion.quick) { self.apply(layout, labels: true) }
            return
        }
        UIView.performWithoutAnimation { apply(layout, labels: true) }
    }

    private func relayout(animated: Bool) {
        let layout = makeLayout()
        guard animated, window != nil, !bounds.isEmpty else {
            UIView.performWithoutAnimation { apply(layout, labels: true) }
            return
        }
        let signposter = Signposts.signposter
        let interval = signposter.beginInterval(Signposts.sidePanePicker, id: signposter.makeSignpostID())
        #if DEBUG
        let meter = SidePanePickerMeter.start()
        #endif
        if Motion.prefersCrossfade {
            Motion.crossfade(self, changes: { self.apply(layout, labels: true) }) {
                signposter.endInterval(Signposts.sidePanePicker, interval)
            }
            return
        }
        // A change mid-flight: the words' fades still running (a delayed fade-in above all) stop
        // where they are, so a word whose segment is now shrinking never comes back.
        for segment in segments {
            let shown = CGFloat(segment.label.layer.presentation()?.opacity ?? Float(segment.label.alpha))
            segment.label.layer.removeAllAnimations()
            segment.label.alpha = shown
        }
        // The leaving word goes first and fast, so it is never seen cut by its shrinking segment.
        UIView.animate(withDuration: Motion.selectionLabelOut, delay: 0, options: [.beginFromCurrentState, .allowUserInteraction]) {
            self.applyLabels(layout, arriving: false)
        }
        // cosmetic completion: ends a signpost interval and a Debug meter's report only.
        UIView.animate(Motion.selection, changes: {
            self.apply(layout, labels: false)
        }, completion: {
            signposter.endInterval(Signposts.sidePanePicker, interval)
            #if DEBUG
            meter?.report()
            #endif
        })
        // The arriving word fades in once the pill is most of the way to it.
        UIView.animate(
            withDuration: Motion.selectionLabelIn, delay: Motion.selectionLabelInDelay,
            options: [.curveEaseOut, .beginFromCurrentState, .allowUserInteraction]
        ) {
            self.applyLabels(layout, arriving: true)
        }
    }

    /// Every frame from `layout`: the track around the segments, the pill on the selected one,
    /// each segment's glyph and word inside it. `labels`: the words' opacity too.
    private func apply(_ layout: SidePanePickerLayout, labels: Bool) {
        applied = layout
        appliedHeight = bounds.height
        defer { applyTouchAreas(layout) }
        let height = min(bounds.height, SidePaneMetrics.fieldHeight)
        let top = ((bounds.height - height) / 2).rounded()
        let rtl = effectiveUserInterfaceLayoutDirection == .rightToLeft
        track.frame = CGRect(x: rtl ? bounds.width - layout.trackWidth : 0, y: top, width: layout.trackWidth, height: height)
        track.layer.cornerRadius = height / 2
        let inset = SidePanePickerLayout.inset
        for (i, span) in layout.spans.enumerated() {
            let x = rtl ? layout.trackWidth - span.maxX : span.x
            // Each segment takes the whole track height (its touches the header's: 44 pt).
            segments[i].frame = CGRect(x: x, y: 0, width: span.width, height: height)
            segments[i].place(labelled: layout.showsLabel && i == selectedIndex)
        }
        if layout.spans.indices.contains(selectedIndex) {
            pill.frame = segments[selectedIndex].frame.insetBy(dx: 0, dy: inset)
            pill.layer.cornerRadius = pill.frame.height / 2
        }
        if labels { applyLabels(layout, arriving: true); applyLabels(layout, arriving: false) }
    }

    /// The words' opacity: the selected one's when it shows (`arriving`), the others' gone.
    private func applyLabels(_ layout: SidePanePickerLayout, arriving: Bool) {
        for (i, segment) in segments.enumerated() {
            let shown = layout.showsLabel && i == selectedIndex
            if shown == arriving { segment.label.alpha = shown ? 1 : 0 }
        }
    }

    private func restyle() {
        for segment in segments { segment.restyle(traits: traitCollection) }
        pill.layer.shadowOpacity = traitCollection.userInterfaceStyle == .dark ? 0 : 0.12
        applied = nil
        setNeedsLayout()
    }

    /// Touches anywhere in the header's height reach the segment under them (the track is drawn
    /// 36 pt tall inside a 44 pt row), and the segments' areas meet edge to edge across the whole
    /// track, its end insets included (`SidePanePickerLayout.touchSpans`). The pointer's hover
    /// follows the same test.
    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        guard isUserInteractionEnabled, !isHidden, alpha > 0.01, self.point(inside: point, with: event) else { return nil }
        for segment in segments where segment.touchRect.minX <= point.x && point.x < segment.touchRect.maxX {
            return segment
        }
        return nil
    }

    /// Each segment's touch area in the picker, the header's full height: also its VoiceOver
    /// frame, so the cursor outlines what a tap reaches.
    private func applyTouchAreas(_ layout: SidePanePickerLayout) {
        let rtl = effectiveUserInterfaceLayoutDirection == .rightToLeft
        for (i, span) in layout.touchSpans.enumerated() where segments.indices.contains(i) {
            let x = track.frame.minX + (rtl ? layout.trackWidth - span.maxX : span.x)
            segments[i].touchRect = CGRect(x: x, y: 0, width: span.width, height: bounds.height)
            segments[i].picker = self
        }
    }
}

/// One segment: its glyph, and its word beside it when selected. Laid out by frames only; the
/// segment clips, so a word is cut by its shrinking segment, never narrowed. A button with no
/// title or image of its own: its tap and VoiceOver's activation send the primary action.
final class SidePanePickerSegment: UIButton {
    let section: SidePaneSection
    private let glyph = UIImageView()
    let label = UILabel()
    private var dot: UnreadDot?
    /// What a tap on this segment covers, in the picker (`SidePanePicker.applyTouchAreas`).
    var touchRect: CGRect = .zero
    weak var picker: UIView?

    init(section: SidePaneSection) {
        self.section = section
        super.init(frame: .zero)
        clipsToBounds = true
        isPointerInteractionEnabled = false
        glyph.contentMode = .center
        glyph.tintColor = .label
        label.text = section.title
        label.textColor = .label
        label.alpha = 0
        label.numberOfLines = 1
        addSubview(glyph)
        addSubview(label)
        isAccessibilityElement = true
        accessibilityLabel = section.title
        accessibilityIdentifier = "sidePane.section.\(section.rawValue)"
        // A long press shows the segment large at the biggest text sizes, as a toolbar does.
        showsLargeContentViewer = true
        largeContentTitle = section.title
        addInteraction(UILargeContentViewerInteraction())
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    /// A touch that began in this segment's area stays inside while it is in the area, the
    /// header's full height: UIKit's tracking (inside or outside on release) follows the same
    /// area the picker's hit test gives this segment.
    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
        guard let picker, !touchRect.isEmpty else { return super.point(inside: point, with: event) }
        return touchRect.contains(convert(point, to: picker))
    }

    /// VoiceOver outlines the whole area a tap reaches, the header's full height.
    override var accessibilityFrame: CGRect {
        get {
            guard let picker, !touchRect.isEmpty else { return super.accessibilityFrame }
            return UIAccessibility.convertToScreenCoordinates(touchRect, in: picker)
        }
        set { super.accessibilityFrame = newValue }
    }

    override var accessibilityTraits: UIAccessibilityTraits {
        get {
            var traits: UIAccessibilityTraits = isSelected ? [.button, .selected] : .button
            if !isEnabled { traits.insert(.notEnabled) }
            return traits
        }
        set {}
    }

    /// Dimmed where it cannot work for the page (Reader on a page with no article): its state
    /// says so, never an empty screen behind it.
    override var isEnabled: Bool {
        didSet {
            guard isEnabled != oldValue else { return }
            glyph.tintColor = isEnabled ? .label : .tertiaryLabel
            label.textColor = isEnabled ? .label : .tertiaryLabel
        }
    }

    var glyphWidth: CGFloat { glyph.image?.size.width ?? 0 }
    var labelWidth: CGFloat { ceil(label.intrinsicContentSize.width) }

    /// The glyph and the word at the text size: the word as the system's control sets its titles
    /// (footnote, semibold), both stopping at the largest standard size.
    func restyle(traits: UITraitCollection) {
        let size = min(traits.preferredContentSizeCategory, .extraExtraExtraLarge)
        let capped = UITraitCollection(preferredContentSizeCategory: size)
        label.font = UIFontMetrics(forTextStyle: .footnote).scaledFont(for: .systemFont(ofSize: 13, weight: .semibold), compatibleWith: capped)
        let point = UIFontMetrics(forTextStyle: .body).scaledValue(for: 17, compatibleWith: capped)
        let image = UIImage(systemName: section.symbol, withConfiguration: UIImage.SymbolConfiguration(pointSize: point, weight: .regular))
        glyph.image = image
        largeContentImage = image
        setNeedsLayout()
    }

    /// The glyph centered alone; with the word, glyph and word centered together, so the pill's
    /// padding is even at both ends.
    func place(labelled: Bool) {
        let height = bounds.height
        let glyphSize = glyph.image?.size ?? .zero
        let labelSize = CGSize(width: labelWidth, height: ceil(label.intrinsicContentSize.height))
        let rtl = effectiveUserInterfaceLayoutDirection == .rightToLeft
        let gap = SidePanePickerLayout.labelGap
        let group = labelled ? glyphSize.width + gap + labelSize.width : glyphSize.width
        let start = ((bounds.width - group) / 2).rounded()
        var glyphX = start
        // The word always sits right after the glyph, labelled or not (hidden then, and clipped):
        // the two move as one, so the word never slides across the glyph as it fades in.
        var labelX = start + glyphSize.width + gap
        if rtl {
            glyphX = bounds.width - glyphX - glyphSize.width
            labelX = bounds.width - labelX - labelSize.width
        }
        glyph.frame = CGRect(x: glyphX, y: ((height - glyphSize.height) / 2).rounded(), width: glyphSize.width, height: glyphSize.height)
        label.frame = CGRect(x: labelX, y: ((height - labelSize.height) / 2).rounded(), width: labelSize.width, height: labelSize.height)
        if let dot { UnreadDot.place(dot, on: glyph.frame, in: self) }
    }

    func setDot(_ shown: Bool) {
        if shown, dot == nil {
            let made = UnreadDot(diameter: CGFloat(FixedChoices.messagesDotDiameter))
            addSubview(made)
            dot = made
            UnreadDot.place(made, on: glyph.frame, in: self)
        }
        dot?.setShown(shown, animated: true)
    }
}

#if DEBUG
// MARK: - Measuring the motion (Debug builds, `-PlainPaneWalk`)

/// Frame intervals while the picker moves, logged as one `[plain-measure]` line per change, for
/// the motion's proof (as `SidePaneDividerMeter` does for the divider).
@MainActor
final class SidePanePickerMeter {
    private static let isOn = ProcessInfo.processInfo.arguments.contains("-PlainPaneWalk")
    private static let logger = Logger(subsystem: Signposts.subsystem, category: "measure")
    private var link: CADisplayLink?
    private var last: CFTimeInterval = 0
    private var intervals: [CFTimeInterval] = []
    private var nominal: CFTimeInterval = 1 / 60

    static func start() -> SidePanePickerMeter? {
        guard isOn else { return nil }
        let meter = SidePanePickerMeter()
        let link = CADisplayLink(target: Proxy(meter), selector: #selector(Proxy.tick(_:)))
        link.add(to: .main, forMode: .common)
        meter.link = link
        return meter
    }

    fileprivate func tick(_ link: CADisplayLink) {
        nominal = max(link.targetTimestamp - link.timestamp, 1 / 120)
        if last > 0 { intervals.append(link.timestamp - last) }
        last = link.timestamp
    }

    func report() {
        link?.invalidate()
        link = nil
        guard !intervals.isEmpty else { return }
        let long = intervals.filter { $0 > nominal * 1.5 }.count
        let maxFrame = (intervals.max() ?? 0) * 1000
        let total = intervals.reduce(0, +) * 1000
        Self.logger.notice("""
            [plain-measure] picker frames \(self.intervals.count) long \(long) \
            maxFrameMs \(String(format: "%.1f", maxFrame), privacy: .public) \
            totalMs \(String(format: "%.0f", total), privacy: .public) \
            nominalMs \(String(format: "%.1f", self.nominal * 1000), privacy: .public)
            """)
    }

    private final class Proxy: NSObject {
        weak var meter: SidePanePickerMeter?
        init(_ meter: SidePanePickerMeter) { self.meter = meter }
        @objc func tick(_ link: CADisplayLink) { meter?.tick(link) }
    }
}
#endif
#endif
