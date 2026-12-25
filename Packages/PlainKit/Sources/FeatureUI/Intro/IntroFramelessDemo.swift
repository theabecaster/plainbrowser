#if os(iOS)
import BrowserCore
import DesignSystem
import SwiftUI
import UIKit

/// The slide's picture: a small page that does what the feature does. The button comes up and is
/// pressed, the paper frame opens and only the page is left; a tap on the bottom edge brings the
/// clock and the bar back, it rests, and begins again.
///
/// The app's own parts: `FrameFoldView` for the frame, its paper and light; the real glyph; the bar's
/// paper. The page is lines, no words. Reduce Motion, Low Power Mode, a window that is not in front
/// or the picture scrolled away: the page alone, still, with nothing kept for the motion.
struct FramelessDemo: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var isInView = true
    @State private var savesPower = ProcessInfo.processInfo.isLowPowerModeEnabled

    var body: some View {
        FramelessDemoPage(isStill: reduceMotion || savesPower || !isInView)
            .aspectRatio(FramelessDemoView.canvas.width / FramelessDemoView.canvas.height, contentMode: .fit)
            // The room the step has over: from what a short screen can give up to what reads as a page.
            .frame(minHeight: 168, idealHeight: 168, maxHeight: 340)
            .accessibilityHidden(true)
            .onScrollVisibilityChange(threshold: 0.1) { isInView = $0 }
            .onReceive(NotificationCenter.default.publisher(for: .NSProcessInfoPowerStateDidChange).receive(on: RunLoop.main)) { _ in
                savesPower = ProcessInfo.processInfo.isLowPowerModeEnabled
            }
    }
}

private struct FramelessDemoPage: UIViewRepresentable {
    let isStill: Bool

    func makeUIView(context: Context) -> FramelessDemoView { FramelessDemoView() }

    func updateUIView(_ view: FramelessDemoView, context: Context) { view.isStill = isStill }

    static func dismantleUIView(_ view: FramelessDemoView, coordinator: ()) { view.stop() }
}

/// Laid out once on `canvas` and scaled to its room as a whole, so the frame's paper keeps its
/// proportion to the page. Only transforms and opacities move; the paper is drawn on its own thread.
final class FramelessDemoView: UIView {
    static let canvas = CGSize(width: 288, height: 400)

    /// How long each moment holds, in seconds: long enough to be read once, short enough that the
    /// whole of it is seen before someone goes on.
    private enum Pace {
        static let begins = 0.9, beforePress = 0.9, press = 0.12, alone = 1.8, edge = 0.18, rests = 2.2
    }

    var isStill = false {
        didSet { playIfSeen() }
    }

    private let stage = UIView()
    private let page = UIView()
    private let clock = UIStackView()
    private let bar = UIView()
    private let button = UIView()
    private let touch = UIView()
    private let fold = FrameFoldView()
    /// What the bar and the button are made of.
    private var papers: [UIView] = []
    private var run: Task<Void, Never>?

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        stage.bounds.size = Self.canvas
        stage.clipsToBounds = true
        stage.layer.cornerRadius = 34
        stage.layer.cornerCurve = .continuous
        stage.layer.borderWidth = 1
        addSubview(stage)
        makePage()
        fold.frame = stage.bounds
        stage.addSubview(fold)
        makeClock()
        makeBar()
        makeButton()
        touch.bounds.size = CGSize(width: 44, height: 44)
        touch.layer.cornerRadius = 22
        touch.alpha = 0
        stage.addSubview(touch)
        color()
        place(1)
        for name in [UIScene.didActivateNotification, UIScene.willDeactivateNotification] {
            NotificationCenter.default.addObserver(self, selector: #selector(sceneChanged), name: name, object: nil)
        }
        registerForTraitChanges([UITraitUserInterfaceStyle.self, UITraitAccessibilityContrast.self]) { (view: FramelessDemoView, _: UITraitCollection) in
            view.color()
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    // MARK: The parts

    private func makePage() {
        page.frame = stage.bounds
        stage.addSubview(page)
        func line(_ y: CGFloat, _ width: CGFloat, _ height: CGFloat) {
            let line = UIView(frame: CGRect(x: 24, y: y, width: width, height: height))
            line.layer.cornerRadius = height / 2
            line.alpha = height > 10 ? 0.75 : 0.22
            page.addSubview(line)
        }
        line(58, 148, 15)
        let widths: [CGFloat] = [240, 226, 236, 150]
        for row in 0..<16 { line(94 + CGFloat(row) * 17 + CGFloat(row / 4) * 13, widths[row % 4], 7) }
    }

    private func image(_ name: String, _ size: CGFloat, _ weight: UIImage.SymbolWeight = .medium) -> UIImageView {
        let view = UIImageView(image: UIImage(systemName: name, withConfiguration: UIImage.SymbolConfiguration(pointSize: size, weight: weight)))
        view.tintColor = Palette.ink
        view.contentMode = .center
        return view
    }

    private func makeClock() {
        let time = UILabel()
        time.text = Date(timeIntervalSinceReferenceDate: 9.0 * 3600 + 41 * 60).formatted(Self.clockStyle)
        time.font = .systemFont(ofSize: 14, weight: .semibold)
        time.textColor = Palette.ink
        [time, UIView(), image("wifi", 11, .semibold), image("battery.100percent", 13)].forEach(clock.addArrangedSubview)
        clock.spacing = 5
        clock.frame = CGRect(x: 28, y: 16, width: Self.canvas.width - 50, height: 18)
        stage.addSubview(clock)
    }

    /// The hour of Apple's own pictures, as this phone writes it.
    private static let clockStyle: Date.FormatStyle = {
        var style = Date.FormatStyle().hour(.defaultDigits(amPM: .omitted)).minute()
        style.timeZone = .gmt
        return style
    }()

    /// The phone's bar: Back, the address with its grabber, Messages and More, each on its paper.
    private func makeBar() {
        let side = 42.0, margin = 12.0, gap = 5.0, width = Self.canvas.width - margin * 2
        bar.frame = CGRect(x: margin, y: Self.canvas.height - 58, width: width, height: side)
        let group = 74.0
        let back = capsule(CGRect(x: 0, y: 0, width: side, height: side), in: bar)
        let address = capsule(CGRect(x: side + gap, y: 0, width: width - side - group - gap * 2, height: side), in: bar)
        let more = capsule(CGRect(x: width - group, y: 0, width: group, height: side), in: bar)
        for (paper, name, x) in [(back, "chevron.backward", side / 2), (more, "ellipsis", group - 21), (more, Glyph.messages.rawValue, 22)] {
            let glyph = image(name, 14)
            glyph.center = CGPoint(x: x, y: side / 2)
            paper.addSubview(glyph)
        }
        for (size, y, alpha) in [(CGSize(width: 22, height: 2.5), 5.0, 0.35), (CGSize(width: 68, height: 7), side / 2, 0.6)] {
            let line = UIView()
            line.bounds.size = size
            line.center = CGPoint(x: address.bounds.midX, y: y)
            line.layer.cornerRadius = size.height / 2
            line.alpha = alpha
            line.backgroundColor = Palette.ink
            address.addSubview(line)
        }
        stage.addSubview(bar)
    }

    private func capsule(_ frame: CGRect, in host: UIView) -> UIView {
        let paper = UIView(frame: frame)
        paper.layer.cornerRadius = frame.height / 2
        paper.layer.borderWidth = 0.5
        papers.append(paper)
        host.addSubview(paper)
        return paper
    }

    private func makeButton() {
        button.bounds.size = CGSize(width: 46, height: 46)
        button.center = CGPoint(x: Self.canvas.width - 38, y: Self.canvas.height - 96)
        _ = capsule(button.bounds, in: button)
        let glyph = image(Glyph.frameless.rawValue, 18)
        glyph.center = CGPoint(x: 23, y: 23)
        button.addSubview(glyph)
        button.alpha = 0
        stage.addSubview(button)
    }

    private func color() {
        stage.backgroundColor = Palette.surface
        stage.layer.borderColor = Palette.paperHairline.resolvedColor(with: traitCollection).cgColor
        page.subviews.forEach { $0.backgroundColor = Palette.ink }
        touch.backgroundColor = Palette.ink.withAlphaComponent(0.22)
        for paper in papers {
            paper.backgroundColor = Palette.background
            paper.layer.borderColor = Palette.paperHairline.resolvedColor(with: traitCollection).cgColor
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let scale = min(bounds.width / Self.canvas.width, bounds.height / Self.canvas.height)
        stage.center = CGPoint(x: bounds.midX, y: bounds.midY)
        stage.transform = CGAffineTransform(scaleX: scale, y: scale)
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        playIfSeen()
    }

    @objc private func sceneChanged(_ note: Notification) {
        guard let scene = window?.windowScene, note.object as? UIScene === scene else { return }
        // Still active while it says that it is about to leave.
        playIfSeen(isLeaving: note.name == UIScene.willDeactivateNotification)
    }

    // MARK: The motion

    /// The clock and the bar at `progress`: 0 there, 1 away past the edges, as the app's.
    private func place(_ progress: CGFloat) {
        clock.transform = CGAffineTransform(translationX: 0, y: -40 * progress)
        clock.alpha = 1 - progress
        bar.transform = CGAffineTransform(translationX: 0, y: 70 * progress)
    }

    func stop() {
        run?.cancel()
        run = nil
        fold.jump(toFrameless: true)
        fold.discard()
    }

    /// Runs from the beginning while its own window is in front and it may move; else the result, still.
    private func playIfSeen(isLeaving: Bool = false) {
        let plays = !isStill && !isLeaving && window?.windowScene?.activationState == .foregroundActive
        guard plays != (run != nil) else { return }
        stop()
        button.alpha = 0
        touch.alpha = 0
        guard plays else { return place(1) }
        fold.jump(toFrameless: false)
        place(0)
        run = Task { [weak self] in
            guard await Self.pause(Pace.begins) else { return }
            while let self {
                guard await playOnce() else { return }
            }
        }
    }

    /// False once it is stopped.
    private static func pause(_ seconds: Double) async -> Bool {
        try? await Task.sleep(for: .seconds(seconds))
        return !Task.isCancelled
    }

    private func playOnce() async -> Bool {
        fold.prepare(private: false)
        button.transform = Motion.prefersCrossfade ? .identity : CGAffineTransform(translationX: 0, y: 12)
        Motion.animate(Motion.quick) {
            self.button.alpha = 1
            self.button.transform = .identity
        }
        guard await Self.pause(Pace.beforePress) else { return false }
        guard await press(at: button.center) else { return false }
        Motion.animate(Motion.quick) { self.button.transform = CGAffineTransform(scaleX: 0.9, y: 0.9) }
        guard await Self.pause(Pace.press) else { return false }
        release()
        Motion.animate(Motion.quick) {
            self.button.alpha = 0
            self.button.transform = .identity
        }
        move(toFrameless: true)
        guard await Self.pause(Pace.alone) else { return false }
        guard await press(at: CGPoint(x: Self.canvas.width * 0.42, y: Self.canvas.height - 18)) else { return false }
        guard await Self.pause(Pace.edge) else { return false }
        release()
        move(toFrameless: false)
        return await Self.pause(Pace.rests)
    }

    private func move(toFrameless entering: Bool) {
        // Never felt: nobody pressed anything.
        fold.move(toFrameless: entering, felt: false, crossfading: stage, alongside: { [weak self] in self?.place($0) }, completion: {})
    }

    private func press(at point: CGPoint) async -> Bool {
        touch.center = point
        touch.transform = CGAffineTransform(scaleX: 1.35, y: 1.35)
        Motion.animate(Motion.quick) {
            self.touch.alpha = 1
            self.touch.transform = .identity
        }
        return await Self.pause(0.2)
    }

    private func release() {
        Motion.animate(Motion.quick) { self.touch.alpha = 0 }
    }
}
#endif
