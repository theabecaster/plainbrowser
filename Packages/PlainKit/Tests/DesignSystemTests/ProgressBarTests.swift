#if canImport(UIKit)
import DesignSystem
import Testing
import UIKit

/// A transfer's bar (a video on its way): the track from the start, only forward, and never a
/// step nobody reported.
@MainActor
@Suite(.serialized) struct ProgressBarTests {
    private func shown(_ bar: ProgressBar) -> UIWindow {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 100))
        bar.frame = CGRect(x: 0, y: 40, width: 200, height: 3)
        window.addSubview(bar)
        window.isHidden = false
        bar.layoutIfNeeded()
        return window
    }

    private func fill(_ bar: ProgressBar) throws -> CALayer { try #require(bar.subviews.first?.layer) }

    @Test func aTrackShowsEmptyFromTheStart() throws {
        let bar = ProgressBar(track: .gray)
        let window = shown(bar)
        defer { withExtendedLifetime(window) {} }
        #expect(bar.alpha == 0, "nothing before a transfer begins")
        bar.begin()
        #expect(bar.alpha == 1)
        #expect(bar.progress == 0)
        #expect(try fill(bar).affineTransform().tx == -200, "the fill waits outside the bar")
    }

    @Test func withoutATrackItWaitsForTheFirstProgress() {
        let bar = ProgressBar()
        let window = shown(bar)
        defer { withExtendedLifetime(window) {} }
        bar.begin()
        #expect(bar.alpha == 0)
        bar.setProgress(0.1)
        #expect(bar.alpha == 1)
    }

    @Test func itNeverGoesBack() throws {
        let bar = ProgressBar(track: .gray)
        let window = shown(bar)
        defer { withExtendedLifetime(window) {} }
        bar.begin()
        bar.setProgress(0.6)
        bar.setProgress(0.2)
        #expect(bar.progress == 0.6)
        #expect(abs(try fill(bar).affineTransform().tx + 80) < 0.01)
    }

    @Test func aRowThatComesBackStandsWhereItWas() throws {
        let bar = ProgressBar(track: .gray)
        let window = shown(bar)
        defer { withExtendedLifetime(window) {} }
        bar.begin()
        bar.setProgress(0.7, animated: false)
        #expect(bar.progress == 0.7)
        #expect(try fill(bar).animationKeys()?.isEmpty ?? true, "put there, not run there")
    }

    /// With the page's creep, but fast: the same wait moves a bar that has one and leaves the other.
    @Test func onlyABarWithACreepMovesByItself() async throws {
        let still = ProgressBar(track: .gray)
        let creeping = ProgressBar(creep: .init(interval: 0.02, quiet: 0, ceiling: 0.35, step: 0.12))
        let windows = [shown(still), shown(creeping)]
        defer { withExtendedLifetime(windows) {} }
        for bar in [still, creeping] {
            bar.begin()
            bar.setProgress(0.1)
        }
        for _ in 0..<200 where creeping.progress == 0.1 { try await Task.sleep(for: .milliseconds(20)) }
        #expect(creeping.progress > 0.1)
        #expect(still.progress == 0.1, "a transfer shows only what happened")
        creeping.reset()
    }
}
#endif
