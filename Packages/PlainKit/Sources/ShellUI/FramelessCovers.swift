#if canImport(UIKit)
import BrowserCore
import DesignSystem
import UIKit

/// Where the system's vertical bar stands, by the window's size: the screen it was last seen on. A Duo folded
/// while frameless comes to a screen whose bar Plain holds off, and the system does not say then that there is
/// one. Kept on the device, since Plain may have started on the other screen.
@MainActor
enum FramelessColumns {
    private static let key = "framelessColumns"
    private static var known = (TestIsolation.defaults.dictionary(forKey: key) as? [String: String] ?? [:])

    static func frame(in size: CGSize) -> CGRect? { known[NSCoder.string(for: size)].map(NSCoder.cgRect(for:)) }

    /// `frame`: nil where a window of this size has none.
    static func note(_ frame: CGRect?, in size: CGSize) {
        let text = frame.map(NSCoder.string(for:)), place = NSCoder.string(for: size)
        guard known[place] != text else { return }
        known[place] = text
        TestIsolation.defaults.set(known, forKey: key)
    }
}

/// The pictures that make one movement of the vertical bar's column going and coming (the closed
/// Duo). The system draws that bar outside Plain's views and only turns it on or off, and the page
/// takes its new width in one step. So a picture of the column slides out to the window's edge, or in
/// from it, and the page as it was stays over the page until its lines are where the reader had them.
///
/// They take no touch: a finger anywhere on them takes them away before UIKit picks its view, and
/// lands on what is under them.
final class FramelessCovers {
    /// The window's size they were made for.
    let size: CGSize
    /// The page as it was, over the page.
    private let page: Cover?
    /// Over the column, in the window: above the system's bar.
    private let column: Cover
    /// The column's picture, and how far it goes to be off the screen.
    private let bar: UIView
    private let away: CGFloat
    /// What was beside the page before the column came back.
    private let margin: UIView?
    private let entering: Bool
    private var fades = false
    private var isPageReady = false
    private var observer: (any NSObjectProtocol)?
    /// Nothing of it is on screen any more: the owner lets go of the pictures.
    var onGone: (() -> Void)?

    /// Call it before anything changes: it takes what is on screen. Nil where there is nothing to take.
    ///
    /// - Parameters:
    ///   - columnFrame: the column, in `root`; empty where only the page is covered.
    ///   - barPicture: for the way back, the column's picture from the way in, or its empty ground.
    ///   - page: the page's view, where the page stays the same one.
    ///   - pageColor: the page's own ground, for what its picture does not cover.
    ///   - turnsRound: the way in is still under way, its pictures on screen.
    init?(
        entering: Bool, root: UIView, over below: UIView, columnFrame: CGRect, barPicture: @autoclosure () -> UIView, page pageView: UIView?,
        pageColor: UIColor, turnsRound: Bool
    ) {
        guard let window = root.window, columnFrame.width > 0 || !entering && pageView != nil else { return nil }
        let inWindow = root.convert(columnFrame, to: window)
        guard let bar = entering
            ? window.resizableSnapshotView(from: inWindow, afterScreenUpdates: false, withCapInsets: .zero) : barPicture()
        else { return nil }
        self.entering = entering
        self.bar = bar
        size = root.bounds.size
        away = columnFrame.midX > root.bounds.midX ? columnFrame.width : -columnFrame.width
        if let picture = pageView?.snapshotView(afterScreenUpdates: false), let pageView {
            let cover = Cover(frame: root.bounds)
            cover.backgroundColor = pageColor
            picture.frame = pageView.convert(pageView.bounds, to: root)
            cover.addSubview(picture)
            root.insertSubview(cover, aboveSubview: below)
            page = cover
        } else {
            page = nil
        }
        column = Cover(frame: inWindow)
        if entering || columnFrame.isEmpty {
            margin = nil
        } else {
            // Over the system's bar, which is there at once; the paper's top and bottom sides show past it.
            let ground = UIView(frame: column.bounds.insetBy(dx: 0, dy: CGFloat(FixedChoices.framelessFoldWidths.upperBound)))
            ground.clipsToBounds = true
            column.addSubview(ground)
            ground.backgroundColor = pageColor
            // The old lines' ends go with the old page's picture.
            if page != nil, !turnsRound, let ends = window.resizableSnapshotView(from: inWindow, afterScreenUpdates: false, withCapInsets: .zero) {
                ends.frame = ground.convert(column.bounds, from: column)
                ground.addSubview(ends)
            }
            margin = ground
        }
        // The way in may have left it slid or faded.
        bar.layer.removeAllAnimations()
        bar.alpha = 1
        bar.transform = .identity
        bar.frame = column.bounds
        column.addSubview(bar)
        window.addSubview(column)
        for cover in [page, column] { cover?.onTouch = { [weak self] in self?.remove() } }
        observer = NotificationCenter.default.addObserver(
            forName: UIApplication.willResignActiveNotification, object: nil, queue: .main
        ) { [weak self] _ in MainActor.assumeIsolated { self?.remove() } }
        apply(entering ? 0 : 1)
    }

    isolated deinit { takeDown() }

    /// The column at `progress`, 0 the bars, 1 frameless.
    func apply(_ progress: CGFloat) {
        guard !fades else { return }
        bar.transform = CGAffineTransform(translationX: away * progress, y: 0)
    }

    /// Where nothing slides, the column fades in its place.
    func fade() {
        fades = true
        bar.transform = .identity
        bar.alpha = entering ? 1 : 0
        Motion.animate(Motion.crossfadeAnimation) { self.bar.alpha = self.entering ? 0 : 1 }
    }

    /// The page's lines are at their place in its new width: its old picture fades over them.
    func pageIsReady() {
        guard !isPageReady, let page, page.superview != nil else { return }
        isPageReady = true
        Motion.animate(Motion.crossfadeAnimation, changes: {
            page.alpha = 0
            self.margin?.subviews.forEach { $0.alpha = 0 }
        }, completion: Motion.ensured(within: Motion.crossfadeDuration) { [weak self] in self?.leaves(page) })
    }

    /// The way is over: the system's own bar shows where its picture was. A button may have changed
    /// since the picture was taken, so it goes in a fade.
    func columnRests() {
        guard column.superview != nil else { return }
        guard !entering else { return leaves(column) }
        let column = column
        Motion.animate(Motion.crossfadeAnimation, changes: { column.alpha = 0 }, completion: Motion.ensured(within: Motion.crossfadeDuration) { [weak self] in
            self?.leaves(column)
        })
    }

    private func leaves(_ cover: UIView) {
        cover.removeFromSuperview()
        if !isShowing { remove() }
    }

    /// All of it, now.
    func remove() {
        takeDown()
        onGone?()
    }

    private func takeDown() {
        if let observer { NotificationCenter.default.removeObserver(observer) }
        observer = nil
        page?.removeFromSuperview()
        column.removeFromSuperview()
    }

    /// Some of it is on screen.
    var isShowing: Bool { page?.superview != nil || column.superview != nil }

    /// The column as it was on the way in, for the way back.
    var barPicture: UIView { bar }

    private final class Cover: UIView {
        var onTouch: (() -> Void)?

        override init(frame: CGRect) {
            super.init(frame: frame)
            clipsToBounds = true
            accessibilityElementsHidden = true
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError() }

        override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
            if event?.type == .touches, bounds.contains(point) { onTouch?() }
            return nil
        }
    }
}
#endif
