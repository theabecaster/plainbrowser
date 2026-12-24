#if os(iOS)
@preconcurrency import AVFoundation
import BrowserCore
import DesignSystem
import PerfSignposts
import SwiftUI
import UIKit
import VisionKit
import os

/// Scan Card: the camera reads the card's printed number and expiry (docs/research/autofill.md,
/// "Card scan"). iOS has no public card scanner, so this is VisionKit's live text scanner with
/// Plain's reader on its text (`CardScan`). Recognition runs in VisionKit, off the main thread;
/// nothing is photographed or kept, and only a number that passes the card check digit in two
/// looks in a row is taken.
struct CardScannerView: UIViewControllerRepresentable {
    /// A device with a camera that can read text (never the simulator).
    @MainActor static var isSupported: Bool { DataScannerViewController.isSupported }

    let onRead: (CardScan.Reading) -> Void
    /// The camera could not start: the screen closes instead of asking for a card it can't see.
    var onFailed: () -> Void = {}

    func makeCoordinator() -> Coordinator { Coordinator(onRead: onRead) }

    func makeUIViewController(context: Context) -> DataScannerViewController {
        let scanner = DataScannerViewController(
            recognizedDataTypes: [.text()], qualityLevel: .accurate, recognizesMultipleItems: true,
            isHighFrameRateTrackingEnabled: false, isPinchToZoomEnabled: false, isGuidanceEnabled: false,
            isHighlightingEnabled: false
        )
        scanner.delegate = context.coordinator
        do {
            try scanner.startScanning()
        } catch {
            // Bug audit W11: the hint stayed up over a camera that never started. After this
            // view update, not inside it.
            Task { @MainActor [onFailed] in onFailed() }
        }
        return scanner
    }

    func updateUIViewController(_ scanner: DataScannerViewController, context: Context) {}

    static func dismantleUIViewController(_ scanner: DataScannerViewController, coordinator: Coordinator) {
        scanner.stopScanning()
    }

    @MainActor
    final class Coordinator: NSObject, DataScannerViewControllerDelegate {
        private let onRead: (CardScan.Reading) -> Void
        private var last: CardScan.Reading?
        private var didRead = false

        init(onRead: @escaping (CardScan.Reading) -> Void) {
            self.onRead = onRead
        }

        func dataScanner(_ scanner: DataScannerViewController, didAdd added: [RecognizedItem], allItems: [RecognizedItem]) {
            look(at: allItems)
        }

        func dataScanner(_ scanner: DataScannerViewController, didUpdate updated: [RecognizedItem], allItems: [RecognizedItem]) {
            look(at: allItems)
        }

        private func look(at items: [RecognizedItem]) {
            guard !didRead else { return }
            // Top to bottom, as the card reads: a number stacked in rows joins in order.
            let lines = items.sorted { $0.bounds.topLeft.y < $1.bounds.topLeft.y }.compactMap { item -> String? in
                if case .text(let text) = item { return text.transcript } else { return nil }
            }.flatMap { $0.split(whereSeparator: \.isNewline).map(String.init) }
            guard let reading = CardScan.read(lines) else { return }
            // The same number twice: one misread digit rarely passes the check digit, two in a
            // row the same way almost never.
            guard reading.number == last?.number else {
                last = reading
                return
            }
            didRead = true
            // Keep an expiry either look found.
            var best = reading
            if best.expiryMonth == nil { (best.expiryMonth, best.expiryYear) = (last?.expiryMonth, last?.expiryYear) }
            onRead(best)
        }
    }
}

/// The scanner's screen: the camera edge to edge, one line saying what to do, and Cancel.
struct CardScannerScreen: View {
    /// The card read, or nil for Cancel.
    let onDone: (CardScan.Reading?) -> Void
    @State private var interval: OSSignpostIntervalState?
    /// The camera's switch for Plain: nil until iOS answered (its own prompt, the first time).
    @State private var cameraAllowed: Bool?
    @Environment(\.openURL) private var openURL

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            if cameraAllowed == true {
                CardScannerView { reading in
                    // The read is invisible until the form shows it: a success tap as it lands.
                    Haptic.success.play()
                    finish(reading)
                } onFailed: {
                    finish(nil)
                }
                .ignoresSafeArea()
            } else if cameraAllowed == false {
                // The switch is off: one line where it happened, and the way to it
                // (docs/ui-reference.md, "Switched-off features").
                VStack(spacing: Spacing.m) {
                    Text("Camera is off for Plain").foregroundStyle(.white)
                    Button("Open Settings") {
                        if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
                    }
                    .foregroundStyle(Color(uiColor: Palette.accentOnGlass))
                    .accessibilityIdentifier("autoFill.scan.settings")
                }
            }
            VStack {
                HStack {
                    Button("Cancel") { finish(nil) }
                        .font(.body.weight(.medium))
                        .foregroundStyle(.white)
                        .padding(.horizontal, Spacing.l)
                        .frame(minHeight: Metrics.tapTarget)
                        .glassEffect(.regular.interactive(), in: .capsule)
                        .accessibilityIdentifier("autoFill.scan.cancel")
                    Spacer()
                }
                Spacer()
                if cameraAllowed == true {
                    Text("Hold the card’s number in view")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(.white)
                        .padding(.horizontal, Spacing.l)
                        .frame(minHeight: Metrics.tapTarget)
                        .glassEffect(.regular, in: .capsule)
                        .accessibilityIdentifier("autoFill.scan.hint")
                }
            }
            .padding(Spacing.l)
        }
        .onAppear { interval = Signposts.signposter.beginInterval(Signposts.autoFillScan) }
        .task { cameraAllowed = await AVCaptureDevice.requestAccess(for: .video) }
        .onDisappear { end("left") }
    }

    private func finish(_ reading: CardScan.Reading?) {
        end(reading == nil ? "cancel" : "read")
        onDone(reading)
    }

    private func end(_ how: StaticString) {
        guard let interval else { return }
        self.interval = nil
        Signposts.signposter.endInterval(Signposts.autoFillScan, interval, "\(how)")
    }
}
#endif
