#if os(iOS)
@preconcurrency import AVFoundation
import BrowserCore
import DesignSystem
import Messages
import os
import PerfSignposts
import SwiftUI
import UIKit

/// The scanner's viewfinder (docs/research/messages-share-profile.md §6.3): a square, sized and
/// placed from the scanner's own bounds.
enum ScannerLayout {
    static func viewfinder(in size: CGSize) -> CGRect {
        // A compact height (a phone on its side): the square is centered and takes more of it.
        let isShort = size.height < 500
        let side = isShort ? min(size.height * 0.6, 300) : min(size.width - 96, size.height * 0.42, 300)
        let center = CGPoint(x: size.width / 2, y: size.height * (isShort ? 0.5 : 0.42))
        return CGRect(x: center.x - side / 2, y: center.y - side / 2, width: side, height: side).integral
    }
}

/// The camera under the scanner: the back camera, QR codes only, read in the viewfinder only.
/// The session is configured, started and stopped on its own queue; the metadata delegate runs
/// and filters there and hops to the main thread only with a string to handle.
final class ScannerCameraView: UIView {
    /// A code to handle, with its corners in this view. Called on the main thread, once while the
    /// code stays in view.
    var onCode: ((String, CGRect?) -> Void)?
    /// The camera stopped for a reason of the system's (nil: it runs again).
    var onInterruption: ((String?) -> Void)?

    private let session = AVCaptureSession()
    private let queue = DispatchQueue(label: "Plain.Passport.scanner", qos: .userInitiated)
    private let output = AVCaptureMetadataOutput()
    private let reader = Reader()
    private let preview: AVCaptureVideoPreviewLayer
    private let dim = CAShapeLayer()
    private let outline = CAShapeLayer()
    private var rotation: AVCaptureDevice.RotationCoordinator?
    private var rotationObservation: NSKeyValueObservation?
    private var observers: [any NSObjectProtocol] = []
    private var isConfigured = false
    private var didRestart = false
    private var wantsRunning = false
    private var openInterval: OSSignpostIntervalState?
    private var fixtureTask: Task<Void, Never>?
    private var isFullyDimmed = false
    /// The outline sits on a found code instead of the viewfinder.
    private var foundRect: CGRect?

    var viewfinder = CGRect.zero {
        didSet { if viewfinder != oldValue { setNeedsLayout() } }
    }

    #if DEBUG
    /// The phone check's proof that the camera delivers (`HardwareProbe.cameraFrames`), under
    /// `-PlainHardwareProbe` only: every frame counted on the scanner's queue.
    private nonisolated final class FrameCounter: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate, @unchecked Sendable {
        func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
            HardwareProbe.cameraFrames.add(1, ordering: .relaxed)
        }
    }
    private let frameCounter = FrameCounter()
    #endif

    /// The metadata delegate's state, touched only on the scanner's queue.
    private nonisolated final class Reader: NSObject, AVCaptureMetadataOutputObjectsDelegate, @unchecked Sendable {
        var lastString: String?
        var lastSeen = Date.distantPast
        var handler: (@Sendable (String, AVMetadataMachineReadableCodeObject) -> Void)?

        func metadataOutput(_ output: AVCaptureMetadataOutput, didOutput objects: [AVMetadataObject], from connection: AVCaptureConnection) {
            // Two codes in view: the first decoded wins.
            guard let object = objects.compactMap({ $0 as? AVMetadataMachineReadableCodeObject }).first(where: { $0.type == .qr }),
                  let string = object.stringValue else { return }
            let now = Date()
            // A string is handled once while it stays in view, and again only after it has been
            // out of the viewfinder for a moment.
            let isNew = string != lastString || now.timeIntervalSince(lastSeen) > FixedChoices.scanRearmDelay
            lastString = string
            lastSeen = now
            if isNew { handler?(string, object) }
        }
    }

    override init(frame: CGRect) {
        preview = AVCaptureVideoPreviewLayer(session: session)
        super.init(frame: frame)
        backgroundColor = .black
        preview.videoGravity = .resizeAspectFill
        // Black until the first frame, then the camera fades in.
        preview.opacity = 0
        layer.addSublayer(preview)
        dim.fillRule = .evenOdd
        dim.fillColor = Palette.galleryDim.cgColor
        layer.addSublayer(dim)
        outline.fillColor = nil
        outline.strokeColor = BrandArt.paperField.cgColor
        layer.addSublayer(outline)
        openInterval = Signposts.signposter.beginInterval(Signposts.scannerOpen)
        reader.handler = { [weak self] string, object in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self else { return }
                    let bounds = (self.preview.transformedMetadataObject(for: object) as? AVMetadataMachineReadableCodeObject)?.bounds
                    self.onCode?(string, bounds)
                }
            }
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    isolated deinit {
        fixtureTask?.cancel()
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
        let session = session
        queue.async { if session.isRunning { session.stopRunning() } }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        preview.frame = bounds
        dim.frame = bounds
        outline.frame = bounds
        let path = UIBezierPath(rect: bounds)
        if !isFullyDimmed { path.append(UIBezierPath(roundedRect: viewfinder, cornerRadius: PassportCardMetrics.radius)) }
        dim.path = path.cgPath
        outline.lineWidth = UIAccessibility.isDarkerSystemColorsEnabled ? 2 : 1.5
        if foundRect == nil { outline.path = UIBezierPath(roundedRect: viewfinder, cornerRadius: PassportCardMetrics.radius).cgPath }
        CATransaction.commit()
        updateRectOfInterest()
    }

    private func updateRectOfInterest() {
        guard isConfigured, !viewfinder.isEmpty else { return }
        let rect = preview.metadataOutputRectConverted(fromLayerRect: viewfinder)
        let output = output
        queue.async { output.rectOfInterest = rect }
    }

    // MARK: Running

    /// Starts the camera (the scanner showed, a sheet over it closed). With `-PlainScanFixture`
    /// there is no camera: the fixture's string is read a moment later.
    func start() {
        wantsRunning = true
        foundRect = nil
        outline.strokeColor = BrandArt.paperField.cgColor
        setNeedsLayout()
        if let fixture = PassportCamera.fixture {
            endOpenInterval()
            fixtureTask?.cancel()
            fixtureTask = Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(800))
                guard !Task.isCancelled, let self, self.wantsRunning else { return }
                self.onCode?(fixture, self.viewfinder.insetBy(dx: 40, dy: 40))
            }
            return
        }
        let session = session
        let reader = reader
        if !isConfigured {
            isConfigured = true
            configure()
        }
        queue.async {
            // A code that stayed in view under a sheet is not read again until it has left.
            reader.lastSeen = Date()
            if !session.isRunning { session.startRunning() }
        }
    }

    /// Stops the camera: the scanner is covered (the found card, My Code), the app left the
    /// foreground, or the scanner closed.
    func stop() {
        wantsRunning = false
        fixtureTask?.cancel()
        let session = session
        queue.async { if session.isRunning { session.stopRunning() } }
    }

    private func endOpenInterval() {
        if let openInterval { Signposts.signposter.endInterval(Signposts.scannerOpen, openInterval) }
        openInterval = nil
    }

    private func configure() {
        guard let device = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back) else {
            onInterruption?(String(localized: "The camera isn't available right now."))
            return
        }
        let session = session
        let output = output
        let reader = reader
        let queue = queue
        #if DEBUG
        let counter: FrameCounter? = HardwareProbe.isOn ? frameCounter : nil
        #endif
        queue.async {
            session.beginConfiguration()
            session.sessionPreset = .hd1280x720
            // Split View keeps the camera on the iPads that can.
            if session.isMultitaskingCameraAccessSupported { session.isMultitaskingCameraAccessEnabled = true }
            if let input = try? AVCaptureDeviceInput(device: device), session.canAddInput(input) { session.addInput(input) }
            if session.canAddOutput(output) {
                session.addOutput(output)
                output.setMetadataObjectsDelegate(reader, queue: queue)
                if output.availableMetadataObjectTypes.contains(.qr) { output.metadataObjectTypes = [.qr] }
            }
            #if DEBUG
            if let counter {
                let frames = AVCaptureVideoDataOutput()
                frames.alwaysDiscardsLateVideoFrames = true
                frames.setSampleBufferDelegate(counter, queue: queue)
                if session.canAddOutput(frames) { session.addOutput(frames) }
            }
            #endif
            session.commitConfiguration()
        }
        // The preview turns with the interface through the rotation coordinator, never the
        // device's orientation.
        let coordinator = AVCaptureDevice.RotationCoordinator(device: device, previewLayer: preview)
        rotation = coordinator
        applyRotation(coordinator.videoRotationAngleForHorizonLevelPreview)
        rotationObservation = coordinator.observe(\.videoRotationAngleForHorizonLevelPreview, options: [.new]) { [weak self] coordinator, _ in
            let angle = coordinator.videoRotationAngleForHorizonLevelPreview
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.applyRotation(angle) } }
        }
        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: AVCaptureSession.didStartRunningNotification, object: session, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.endOpenInterval()
                self.updateRectOfInterest()
                let fade = CABasicAnimation(keyPath: "opacity")
                fade.fromValue = self.preview.opacity
                fade.toValue = 1
                fade.duration = Motion.crossfadeDuration
                self.preview.opacity = 1
                self.preview.add(fade, forKey: "fade")
            }
        })
        observers.append(center.addObserver(forName: AVCaptureSession.wasInterruptedNotification, object: session, queue: .main) { [weak self] note in
            let raw = note.userInfo?[AVCaptureSessionInterruptionReasonKey] as? Int
            MainActor.assumeIsolated { self?.interrupted(raw.flatMap(AVCaptureSession.InterruptionReason.init(rawValue:))) }
        })
        observers.append(center.addObserver(forName: AVCaptureSession.interruptionEndedNotification, object: session, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.setInterruption(nil) }
        })
        observers.append(center.addObserver(forName: AVCaptureSession.runtimeErrorNotification, object: session, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.runtimeError() }
        })
    }

    private func applyRotation(_ angle: CGFloat) {
        guard let connection = preview.connection, connection.isVideoRotationAngleSupported(angle) else { return }
        connection.videoRotationAngle = angle
    }

    private func interrupted(_ reason: AVCaptureSession.InterruptionReason?) {
        switch reason {
        case .videoDeviceNotAvailableWithMultipleForegroundApps?: setInterruption(String(localized: "Open Plain full screen to scan."))
        case .videoDeviceInUseByAnotherClient?: setInterruption(String(localized: "The camera is in use by another app."))
        // The app going to the background stops the camera too; nothing to say then.
        case .videoDeviceNotAvailableInBackground?: break
        default: setInterruption(String(localized: "The camera isn't available right now."))
        }
    }

    private func setInterruption(_ line: String?) {
        isFullyDimmed = line != nil
        setNeedsLayout()
        onInterruption?(line)
    }

    /// One restart on the session's queue; a second failure says so.
    private func runtimeError() {
        guard wantsRunning else { return }
        guard !didRestart else {
            setInterruption(String(localized: "The camera isn't available right now."))
            return
        }
        didRestart = true
        let session = session
        queue.async { if !session.isRunning { session.startRunning() } }
    }

    // MARK: Found

    /// The outline settles on the code that was read. Reduce Motion: it stays and takes the accent.
    func settle(on rect: CGRect?) {
        guard let rect, !rect.isEmpty else { return }
        if Motion.prefersCrossfade {
            let color = Palette.accentOnGlass.resolvedColor(with: traitCollection).cgColor
            let fade = CABasicAnimation(keyPath: "strokeColor")
            fade.fromValue = outline.strokeColor
            fade.toValue = color
            fade.duration = Motion.crossfadeDuration
            outline.strokeColor = color
            outline.add(fade, forKey: "color")
            return
        }
        let target = rect.insetBy(dx: -8, dy: -8)
        foundRect = target
        let path = UIBezierPath(roundedRect: target, cornerRadius: 12).cgPath
        let move = CASpringAnimation(keyPath: "path")
        move.fromValue = outline.path
        move.toValue = path
        move.duration = 0.15
        move.damping = 30
        outline.path = path
        outline.add(move, forKey: "path")
    }
}

private struct ScannerCamera: UIViewRepresentable {
    var viewfinder: CGRect
    var isRunning: Bool
    var foundRect: CGRect?
    var onCode: (String, CGRect?) -> Void
    var onInterruption: (String?) -> Void

    func makeUIView(context: Context) -> ScannerCameraView {
        let view = ScannerCameraView()
        view.accessibilityIdentifier = "scannerCamera"
        return view
    }

    func updateUIView(_ view: ScannerCameraView, context: Context) {
        view.onCode = onCode
        view.onInterruption = onInterruption
        view.viewfinder = viewfinder
        if isRunning != context.coordinator.isRunning {
            context.coordinator.isRunning = isRunning
            if isRunning { view.start() } else { view.stop() }
        }
        if foundRect != context.coordinator.foundRect {
            context.coordinator.foundRect = foundRect
            view.settle(on: foundRect)
        }
    }

    static func dismantleUIView(_ view: ScannerCameraView, coordinator: Coordinator) { view.stop() }

    final class Coordinator {
        var isRunning = false
        var foundRect: CGRect?
    }

    func makeCoordinator() -> Coordinator { Coordinator() }
}

/// Scan a Code (share-profile §5.2, §6.3): the camera under the gallery's dim, a square
/// viewfinder, glass Done and My Code capsules. A Plain code raises the found card; anything
/// else gets one short line. No torch and no zoom: the codes are on lit screens.
struct PassportScannerView: View {
    @Bindable var coordinator: PassportCoordinator
    /// Verify for one person (person info): another person's code only gets a line.
    var boundHandle: String?

    @State private var isAllowed = false
    @State private var line: String?
    @State private var interruption: String?
    @State private var lineTask: Task<Void, Never>?
    @State private var found: PassportFoundModel?
    @State private var foundRect: CGRect?
    @State private var foundN: String?
    @State private var showsMyCode = false
    @State private var foundInterval: OSSignpostIntervalState?
    @Environment(\.dismiss) private var dismiss
    /// Whether the app is in front. Read from the app's own notifications: a presented cover in a
    /// hosting controller does not get a dependable `scenePhase`.
    @State private var isActive = UIApplication.shared.applicationState != .background
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var isRunning: Bool {
        isAllowed && found == nil && !showsMyCode && isActive
    }

    var body: some View {
        GeometryReader { proxy in
            let viewfinder = ScannerLayout.viewfinder(in: proxy.size)
            let isShort = proxy.size.height < 500
            ZStack(alignment: .topLeading) {
                ScannerCamera(
                    viewfinder: viewfinder, isRunning: isRunning, foundRect: foundRect, onCode: read,
                    onInterruption: { interruption = $0 }
                )
                .ignoresSafeArea()
                .accessibilityElement()
                .accessibilityLabel("Viewfinder")
                .accessibilityHint("Point at a friend's Plain code.")

                if let text = interruption ?? line {
                    Text(text)
                        .font(.footnote)
                        .foregroundStyle(Style.ink)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, Spacing.m)
                        .padding(.vertical, Spacing.s)
                        // Opaque paper, so it reads over any camera image.
                        .background(Style.card, in: .capsule)
                        .frame(maxWidth: proxy.size.width - 2 * Spacing.xl)
                        .position(x: proxy.size.width / 2, y: viewfinder.maxY + Spacing.m + 18)
                        .transition(.opacity)
                        .accessibilityIdentifier("scannerLine")
                }
            }
            .animation(Motion.quick, value: interruption ?? line)
            .overlay(alignment: .topTrailing) {
                capsule("Done", nil, id: "scannerDone") { close() }
                    .padding(.top, Spacing.l)
                    .padding(.trailing, Spacing.l)
            }
            .overlay(alignment: isShort ? .bottomTrailing : .bottom) {
                capsule("My Code", Glyph.myCode.rawValue, id: "scannerMyCode") { showsMyCode = true }
                    .padding(.bottom, Spacing.xl)
                    .padding(.trailing, isShort ? Spacing.l : 0)
            }
        }
        .background(Color.black.ignoresSafeArea())
        .environment(\.colorScheme, .dark)
        .sheet(item: $found, onDismiss: foundClosed) { model in
            FoundCardView(model: model, coordinator: coordinator, n: foundN)
                .onAppear {
                    if let foundInterval { Signposts.signposter.endInterval(Signposts.scannerFound, foundInterval) }
                    foundInterval = nil
                }
        }
        .sheet(isPresented: $showsMyCode) { MyCodeView(coordinator: coordinator) }
        .task { await askForCamera() }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in isActive = true }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.willResignActiveNotification)) { _ in isActive = false }
        .accessibilityIdentifier("scanner")
    }

    private func capsule(_ title: LocalizedStringKey, _ systemImage: String?, id: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: Spacing.s) {
                if let systemImage { Image(systemName: systemImage) }
                Text(title)
            }
            .font(.body.weight(.semibold))
            .foregroundStyle(.white)
            .padding(.horizontal, Spacing.l)
            .frame(minHeight: Metrics.tapTarget)
            .contentShape(.capsule)
        }
        .buttonStyle(.plain)
        .glassEffect(.regular.interactive(), in: .capsule)
        .accessibilityIdentifier(id)
    }

    /// The first tap on Scan a Code: the scanner is up (black, its capsules shown) and iOS asks
    /// over it. Allowed: the camera starts. Denied: the scanner closes and nothing more is said;
    /// the user just chose.
    private func askForCamera() async {
        switch PassportCamera.access {
        case .allowed:
            isAllowed = true
        case .notDetermined:
            let granted = await AVCaptureDevice.requestAccess(for: .video)
            if granted { isAllowed = true } else { dismiss() }
        case .denied, .restricted, .servicesOff:
            dismiss()
        }
    }

    private func close() {
        let interval = Signposts.signposter.beginInterval(Signposts.scannerDismiss)
        dismiss()
        Signposts.signposter.endInterval(Signposts.scannerDismiss, interval)
    }

    /// Done on the found card: back to scanning.
    private func foundClosed() {
        foundRect = nil
        foundN = nil
    }

    private func say(_ text: String) {
        line = text
        Haptic.nothingThere.play()
        UIAccessibility.post(notification: .announcement, argument: text)
        lineTask?.cancel()
        lineTask = Task {
            try? await Task.sleep(for: .seconds(FixedChoices.scanLineDuration))
            guard !Task.isCancelled else { return }
            line = nil
        }
    }

    /// A decoded string, once while it stays in view.
    private func read(_ string: String, _ rect: CGRect?) {
        guard found == nil, !showsMyCode else { return }
        // A new device's code (Use Another Device): its own question, not a person card.
        if string.hasPrefix(DeviceJoinSample.prefix) {
            coordinator.scannedJoin(string)
            return
        }
        guard let code = PassportCode.parse(string, environment: coordinator.environment) else {
            // Plain opens no other links here; the system camera already does that.
            say(String(localized: "Not a Plain code."))
            return
        }
        if code.handle == coordinator.home.handle {
            say(String(localized: "That's your code."))
            return
        }
        if let boundHandle, code.handle != boundHandle {
            say(String(localized: "That's @\(code.handle)'s code."))
            return
        }
        foundInterval = Signposts.signposter.beginInterval(Signposts.scannerFound)
        lineTask?.cancel()
        line = nil
        foundRect = rect
        foundN = code.n
        let model = PassportFoundModel(code: code, source: .scan, service: coordinator.service)
        found = model
        Task { await model.check() }
    }
}
#endif
