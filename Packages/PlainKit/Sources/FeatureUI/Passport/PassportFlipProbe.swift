#if os(iOS)
import Darwin
import PerfSignposts
import QuartzCore
import SwiftUI
import Synchronization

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

    /// `-PlainProbeNoCard` (Debug): the Passport opens with the card's place empty, so the
    /// opening's cost with and without the card can be compared.
    #if DEBUG
    static let withoutCard = ProcessInfo.processInfo.arguments.contains("-PlainProbeNoCard")
    #else
    static let withoutCard = false
    #endif

    enum Kind: String { case tap, drag, open, tilt, still, print }

    /// One line per turn or window, newest last.
    private(set) var summary = ""
    /// The front's and the back's body evaluations, counted while measuring.
    @ObservationIgnored var bodies = 0
    @ObservationIgnored private var bodiesAtStart = 0
    /// Added to the turn's line (how long it held for the back's code).
    @ObservationIgnored var extra = ""
    /// Where the card's pictures stand (made, failed and why), for the probe's lines and its label.
    var cardState = "none"
    @ObservationIgnored private var framesAtStart = 0
    @ObservationIgnored private var windowEnd: Task<Void, Never>?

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
        bodiesAtStart = bodies
        framesAtStart = PaperCardRenderer.allFrames.load(ordering: .relaxed)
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

    /// Measures `seconds` of whatever happens (the Passport opening, the phone tilting or lying
    /// still) as one line, unless a turn is being measured.
    func window(_ kind: Kind, seconds: Double) {
        guard Self.isEnabled, self.kind == nil else { return }
        begin(kind)
        movedAt = start
        windowEnd = Task { @MainActor in
            try? await Task.sleep(for: .seconds(seconds))
            if self.kind == kind { self.end() }
        }
    }

    /// The card's first moved state was handed to the screen in this run-loop turn.
    func moved() {
        guard kind != nil, movedAt == nil else { return }
        movedAt = CACurrentMediaTime()
    }

    /// The renderer drew the turn's first frame, due on screen at `time`.
    func rendererFirstFrame(at time: CFTimeInterval) {
        // A first frame shown with the main transaction is timed as the live card's is (`moved`).
        guard kind != nil, firstFrame == nil, movedAt == nil else { return }
        firstFrame = time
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
            + " totalMs=\(ms(frameBusy.reduce(0, +))) mainMsPerS=\(String(format: "%.2f", frameBusy.reduce(0, +) * 1000 / span))"
            + " missed=\(missed) hitchMsPerS=\(String(format: "%.1f", hitch * 1000 / span)) touchToFrameMs=\(touch)"
            + " bodies=\(bodies - bodiesAtStart) cardFrames=\(PaperCardRenderer.allFrames.load(ordering: .relaxed) - framesAtStart) footprintMB=\(String(format: "%.1f", Self.footprintMB()))"
        lines.append(line + extra + " motion=\(HardwareProbe.motionSamples.load(ordering: .relaxed)) card=\(cardState)")
        extra = ""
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

    /// The app's physical footprint, as the memory gauge shows it (MB).
    private static func footprintMB() -> Double {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let status = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
        }
        return status == KERN_SUCCESS ? Double(info.phys_footprint) / 1_048_576 : 0
    }

    #if DEBUG
    private typealias SelfCounts = @convention(c) (Int32, UnsafeMutableRawPointer, Int) -> Int32
    nonisolated(unsafe) private static let selfCounts: SelfCounts? = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "thread_selfcounts")
        .map { unsafeBitCast($0, to: SelfCounts.self) }
    #endif

    /// Millions of instructions the calling thread has retired; nil where the host does not count
    /// them, and in a Release build.
    private static func threadInstructions() -> Double? {
        #if DEBUG
        guard let selfCounts else { return nil }
        var counts: (instructions: UInt64, cycles: UInt64) = (0, 0)
        let status = withUnsafeMutableBytes(of: &counts) { selfCounts(1, $0.baseAddress!, $0.count) }
        return status == 0 ? Double(counts.instructions) / 1e6 : nil
        #else
        return nil
        #endif
    }
}

private final class LinkTarget: NSObject {
    weak var probe: PassportFlipProbe?
    init(_ probe: PassportFlipProbe) { self.probe = probe }
    @MainActor @objc func tick(_ link: CADisplayLink) { probe?.tick(link) }
}

extension PassportFlipProbe {
    /// A face's body ran (Debug builds).
    static func count() {
        if isEnabled { shared.bodies += 1 }
    }
}

#if DEBUG
/// The phone's tilt without a phone (`-PlainTiltReplay`, Debug builds): device attitude samples at
/// device motion's 30 Hz, as the motion manager delivers them, made from a seeded hand's sway with
/// the sensor's noise. From the Passport's opening: 2 s lying still, 3.5 s turning in the hand, then
/// lying still (noise only). With `-PlainFlipProbe` the probe measures the opening (0 to 1.5 s),
/// the tilting (2.5 to 5 s) and lying still (6.5 to 9.5 s). The opening is measured from the
/// present (`-PlainPassportOpenAfter`).
enum PassportTiltReplay {
    static let isEnabled = ProcessInfo.processInfo.arguments.contains("-PlainTiltReplay")
    static let rate = 30.0

    /// The attitude (roll, pitch, radians) at `t` seconds, `noise` a seeded generator's next values.
    static func attitude(at t: Double, noise: (Double, Double)) -> (roll: Double, pitch: Double) {
        let moving = t >= 2 && t < 5.5
        let u = t - 2
        let sway = moving ? sin(.pi * min(u, 3.5) / 3.5) : 0
        let roll = sway * 0.42 * sin(2 * .pi * 0.45 * u) + noise.0 * 0.0015
        let pitch = 0.6 + sway * 0.22 * sin(2 * .pi * 0.31 * u + 0.8) + noise.1 * 0.0015
        return (roll, pitch)
    }

    /// The tilt the card reads from an attitude, as `PassportTilt` maps it.
    static func tilt(roll: Double, pitch: Double) -> CGSize {
        CGSize(width: max(-1, min(1, roll / 0.6)), height: max(-1, min(1, (pitch - 0.6) / 0.6)))
    }

    @MainActor
    static func start(_ deliver: @escaping @MainActor (CGSize) -> Void) -> Task<Void, Never> {
        return Task { @MainActor in
            var seed: UInt64 = 0x9E37_79B9_7F4A_7C15
            func next() -> Double {
                seed = seed &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
                return Double(Int64(bitPattern: (seed >> 11) << 11)) / Double(Int64.max)
            }
            let start = CACurrentMediaTime()
            var measuredTilt = false, measuredStill = false
            while !Task.isCancelled {
                let t = CACurrentMediaTime() - start
                let a = attitude(at: t, noise: (next(), next()))
                deliver(tilt(roll: a.roll, pitch: a.pitch))
                if t >= 2.5, !measuredTilt { measuredTilt = true; PassportFlipProbe.shared.window(.tilt, seconds: 2.5) }
                if t >= 6.5, !measuredStill { measuredStill = true; PassportFlipProbe.shared.window(.still, seconds: 3) }
                try? await Task.sleep(for: .seconds(1 / rate))
            }
        }
    }
}
#endif

/// The probe's summary as a hidden element's label (`-PlainFlipProbe` only).
struct PassportFlipProbeLabel: View {
    private var probe = PassportFlipProbe.shared

    var body: some View {
        Color.clear.frame(width: 1, height: 1)
            .accessibilityElement()
            .accessibilityLabel((probe.summary.isEmpty ? "" : probe.summary + "\n") + "STATE card=\(probe.cardState)")
            .accessibilityIdentifier("flipProbe")
    }
}
#endif
