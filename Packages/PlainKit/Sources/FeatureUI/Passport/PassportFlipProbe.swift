#if os(iOS)
import Darwin
import QuartzCore
import SwiftUI

/// What a Passport card turn costs the main thread, for the passport-flip-mesh lane's before and
/// after (`-PlainFlipProbe`, Debug builds only). From the touch's handler to the landing: the main
/// thread's busy time and retired instructions per display frame (a run-loop observer and a display
/// link on the main thread), the frames it missed, and the time from the handler to the first frame
/// that shows the card moved. The summary is the label of a hidden element, `flipProbe`, for a UI
/// test to read once the turn has landed.
@MainActor
@Observable
final class PassportFlipProbe {
    static let shared = PassportFlipProbe()

    #if DEBUG
    static let isEnabled = ProcessInfo.processInfo.arguments.contains("-PlainFlipProbe")
    #else
    static let isEnabled = false
    #endif

    enum Kind: String { case tap, drag }

    /// One line per turn, newest last.
    private(set) var summary = ""

    @ObservationIgnored private var kind: Kind?
    @ObservationIgnored private var start: CFTimeInterval = 0
    @ObservationIgnored private var movedAt: CFTimeInterval?
    @ObservationIgnored private var firstFrame: CFTimeInterval?
    @ObservationIgnored private var link: CADisplayLink?
    @ObservationIgnored private var observer: CFRunLoopObserver?
    @ObservationIgnored private var busySince: CFTimeInterval?
    @ObservationIgnored private var instructionsSince: Double?
    @ObservationIgnored private var busy: CFTimeInterval = 0
    @ObservationIgnored private var instructions: Double = 0
    @ObservationIgnored private var frameBusy: [Double] = []
    @ObservationIgnored private var frameInstructions: [Double] = []
    @ObservationIgnored private var gaps: [Double] = []
    @ObservationIgnored private var lastTimestamp: CFTimeInterval?
    @ObservationIgnored private var nominal: CFTimeInterval = 1.0 / 60
    @ObservationIgnored private var lines: [String] = []

    /// The touch's handler ran: a turn starts measuring (a second call inside a turn is ignored).
    func begin(_ kind: Kind) {
        guard Self.isEnabled, self.kind == nil else { return }
        self.kind = kind
        start = CACurrentMediaTime()
        movedAt = nil
        firstFrame = nil
        frameBusy = []
        frameInstructions = []
        gaps = []
        lastTimestamp = nil
        busy = 0
        instructions = 0
        busySince = start
        instructionsSince = Self.threadInstructions()
        let link = CADisplayLink(target: LinkTarget(self), selector: #selector(LinkTarget.tick(_:)))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
        link.add(to: .main, forMode: .common)
        self.link = link
        let observer = CFRunLoopObserverCreateWithHandler(nil, CFRunLoopActivity.afterWaiting.rawValue | CFRunLoopActivity.beforeWaiting.rawValue, true, 0) { _, activity in
            MainActor.assumeIsolated { PassportFlipProbe.shared.observe(activity) }
        }
        CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
        self.observer = observer
    }

    /// The card's first moved state was handed to the screen in this run-loop turn.
    func moved() {
        guard kind != nil, movedAt == nil else { return }
        movedAt = CACurrentMediaTime()
    }

    /// The turn landed.
    func end() {
        guard let kind else { return }
        closeBusy()
        link?.invalidate()
        link = nil
        if let observer { CFRunLoopRemoveObserver(CFRunLoopGetMain(), observer, .commonModes) }
        observer = nil
        self.kind = nil
        func ms(_ v: Double) -> String { String(format: "%.2f", v * 1000) }
        func pct(_ a: [Double], _ q: Double) -> Double {
            guard !a.isEmpty else { return 0 }
            let s = a.sorted()
            return s[min(s.count - 1, Int((Double(s.count - 1) * q).rounded()))]
        }
        let missed = gaps.reduce(0) { $0 + max(0, Int(($1 / nominal).rounded()) - 1) }
        let hitch = gaps.reduce(0) { $0 + max(0, $1 - nominal * 1.5) }
        let span = max(CACurrentMediaTime() - start, 1e-3)
        let touch = firstFrame.map { ms($0 - start) } ?? "n/a"
        let line = "FLIP kind=\(kind.rawValue) frames=\(frameBusy.count) mainMs p50=\(ms(pct(frameBusy, 0.5))) p95=\(ms(pct(frameBusy, 0.95))) max=\(ms(frameBusy.max() ?? 0))"
            + " mainMI p50=\(String(format: "%.3f", pct(frameInstructions, 0.5))) max=\(String(format: "%.3f", frameInstructions.max() ?? 0))"
            + " totalMs=\(ms(frameBusy.reduce(0, +))) missed=\(missed) hitchMsPerS=\(String(format: "%.1f", hitch * 1000 / span)) touchToFrameMs=\(touch)"
        lines.append(line)
        let text = lines.joined(separator: "\n")
        // Shown a little later, so updating the label is no part of the turn.
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(400))
            self.summary = text
        }
    }

    fileprivate func tick(_ link: CADisplayLink) {
        nominal = link.targetTimestamp - link.timestamp > 0 ? link.targetTimestamp - link.timestamp : nominal
        if let last = lastTimestamp { gaps.append(link.timestamp - last) }
        lastTimestamp = link.timestamp
        if movedAt != nil, firstFrame == nil { firstFrame = link.targetTimestamp }
        // The frame before this callback: what the main thread did for it.
        closeBusy()
        frameBusy.append(busy)
        frameInstructions.append(instructions)
        busy = 0
        instructions = 0
        busySince = CACurrentMediaTime()
        instructionsSince = Self.threadInstructions()
    }

    private func observe(_ activity: CFRunLoopActivity) {
        if activity.contains(.afterWaiting) {
            busySince = CACurrentMediaTime()
            instructionsSince = Self.threadInstructions()
        } else {
            closeBusy()
        }
    }

    private func closeBusy() {
        if let since = busySince { busy += CACurrentMediaTime() - since }
        if let since = instructionsSince, let now = Self.threadInstructions() { instructions += now - since }
        busySince = nil
        instructionsSince = nil
    }

    private typealias SelfCounts = @convention(c) (Int32, UnsafeMutableRawPointer, Int) -> Int32
    nonisolated(unsafe) private static let selfCounts: SelfCounts? = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "thread_selfcounts")
        .map { unsafeBitCast($0, to: SelfCounts.self) }

    /// Millions of instructions the calling thread has retired; nil where the host does not count them.
    private static func threadInstructions() -> Double? {
        guard let selfCounts else { return nil }
        var counts: (instructions: UInt64, cycles: UInt64) = (0, 0)
        let status = withUnsafeMutableBytes(of: &counts) { selfCounts(1, $0.baseAddress!, $0.count) }
        return status == 0 ? Double(counts.instructions) / 1e6 : nil
    }
}

private final class LinkTarget: NSObject {
    weak var probe: PassportFlipProbe?
    init(_ probe: PassportFlipProbe) { self.probe = probe }
    @MainActor @objc func tick(_ link: CADisplayLink) { probe?.tick(link) }
}

/// The probe's summary as a hidden element's label (`-PlainFlipProbe` only).
struct PassportFlipProbeLabel: View {
    private var probe = PassportFlipProbe.shared

    var body: some View {
        Color.clear.frame(width: 1, height: 1)
            .accessibilityElement()
            .accessibilityLabel(probe.summary.isEmpty ? "none" : probe.summary)
            .accessibilityIdentifier("flipProbe")
    }
}
#endif
