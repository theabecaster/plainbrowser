#if canImport(UIKit)
@testable import DesignSystem
import SwiftUI
import Testing
import UIKit

/// One line where it fits, else the file's name on the first line and the outcome on the second; a
/// name too long for its line is cut in its middle, keeping its extension.
@MainActor
struct ToastLinesTests {
    private let width: (String) -> CGFloat = { CGFloat($0.count * 10) }

    @Test func fitsOnOneLine() {
        #expect(Toast.lines(name: "flaky.zip", sentence: "flaky.zip didn't download", room: 400, width: width) == ["flaky.zip didn't download"])
    }

    @Test func breaksBetweenTheNameAndTheOutcome() {
        // 25 characters do not fit in 200 pt; the name (9) does.
        #expect(Toast.lines(name: "flaky.zip", sentence: "flaky.zip didn't download", room: 200, width: width) == ["flaky.zip", "didn't download"])
    }

    @Test func keepsTheWordsBeforeTheNameOnTheirOwnLine() {
        // A language that puts the name last (Spanish: "No se descargó flaky.zip").
        #expect(Toast.lines(name: "flaky.zip", sentence: "No se descargó flaky.zip", room: 200, width: width) == ["No se descargó", "flaky.zip"])
    }

    @Test func cutsALongNameInItsMiddle() {
        let lines = Toast.lines(
            name: "a-very-long-file-name-report.pdf", sentence: "a-very-long-file-name-report.pdf downloaded", room: 150, width: width
        )
        #expect(lines.count == 2)
        #expect(lines[1] == "downloaded")
        #expect(lines[0].contains("…"))
        #expect(lines[0].hasPrefix("a-very"))
        #expect(lines[0].hasSuffix(".pdf"))
        #expect(width(lines[0]) <= 150)
        #expect(width(lines[0]) > 140, "as much of the name as fits")
    }

    @Test func noRoomYetIsOneLine() {
        #expect(Toast.lines(name: "a.txt", sentence: "a.txt downloaded", room: 0, width: width) == ["a.txt downloaded"])
    }
}

@MainActor
@Suite(.serialized)
struct ToastViewTests {
    @MainActor private struct Host {
        let window: UIWindow
        let toast = ToastView()

        init(width: CGFloat = 402) {
            window = UIWindow(frame: CGRect(x: 0, y: 0, width: width, height: 800))
            window.rootViewController = UIViewController()
            window.isHidden = false
            let root = window.rootViewController!.view!
            toast.place(in: root, above: root.safeAreaLayoutGuide.bottomAnchor)
            root.layoutIfNeeded()
        }

        var paper: CGRect { toast.subviews[0].frame }
        var words: UIView { toast.subviews[0].subviews[0] }
    }

    /// The deadline only guards against a hang.
    private func until(_ condition: () -> Bool) async {
        let deadline = ContinuousClock.now + .seconds(30)
        // A poll's interval (scripts/lib/test-sleeps.txt).
        while !condition(), ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(10)) }
    }

    @Test func asWideAsItsWordsAndNeverOverTheMargins() {
        let host = Host()
        host.toast.show("Tab closed", button: "Reopen")
        #expect(host.paper.width < 250)
        #expect(host.paper.height == Metrics.tapTarget)
        #expect(abs(host.paper.midX - host.toast.bounds.midX) <= 0.5)
        #expect(host.paper.maxY == host.toast.bounds.maxY)
        host.toast.hide(animated: false)
        host.toast.show(String(repeating: "word ", count: 30))
        #expect(host.paper.width <= 402 - Spacing.l * 2)
        #expect(host.paper.height > Metrics.tapTarget)

        let wide = Host(width: 1000)
        wide.toast.show(String(repeating: "word ", count: 30))
        #expect(wide.paper.width <= 420)
    }

    @Test func oneSentenceHasNoFullStop() {
        #expect(Toast.line("You're offline.") == "You're offline")
        #expect(Toast.line("That didn't go through. Try again.") == "That didn't go through. Try again.")
        #expect(Toast.line("Saving as PDF…") == "Saving as PDF…")
    }

    @Test func aSecondToastWaitsForTheOldWordsToGo() async {
        let host = Host()
        host.toast.show("Tab closed", button: "Reopen")
        let label = host.words.subviews.compactMap { $0 as? UILabel }.first
        host.toast.show("Added to Favorites")
        #expect(host.toast.message == "Added to Favorites")
        #expect(label?.text == "Tab closed", "the old words are still leaving")
        #expect(host.words.alpha == 0)
        await until { label?.text == "Added to Favorites" }
        #expect(label?.text == "Added to Favorites")
        #expect(host.words.alpha == 1)
        // A layout pass meanwhile gave the shadow its last shape at once, beside the paper.
        host.toast.setNeedsLayout()
        host.toast.layoutIfNeeded()
        let shadow = host.toast.subviews[0].layer
        #expect(shadow.shadowPath == nil, "it follows the paper")
        await until { host.toast.layoutIfNeeded(); return shadow.shadowPath != nil }
        #expect(shadow.shadowPath?.boundingBox.width == host.paper.width)
    }

    @Test func theButtonRunsItsActionOnce() throws {
        let host = Host()
        var runs = 0
        let toast = Toast("Tab closed", button: Toast.Button("Reopen")) { runs += 1 }
        #expect(toast.swiped == nil)
        host.toast.show(toast)
        let button = try #require(host.words.subviews.compactMap { $0 as? UIButton }.first)
        button.sendActions(for: .primaryActionTriggered)
        button.sendActions(for: .primaryActionTriggered)
        #expect(runs == 1, "the second press is on a toast that is leaving")
        #expect(!host.toast.isShowing)
    }

    @Test func oneThatStaysComesBackAfterAnother() {
        let host = Host()
        host.toast.show(Toast("Plain closed your account", stay: .untilTouched, id: "notice"))
        #expect(!host.toast.isBusy)
        host.toast.show("Tab closed")
        #expect(host.toast.isBusy)
        host.toast.hide(animated: false)
        host.toast.resume()
        #expect(host.toast.message == "Plain closed your account")
        host.toast.hideOffer()
        #expect(host.toast.isShowing, "it is nobody's offer")
        host.toast.hide(animated: false)
        host.toast.remove("notice")
        host.toast.resume()
        #expect(!host.toast.isShowing)
    }

    @Test func itSpeaksAfterAMessagesCard() async {
        let host = Host()
        let card = ContinuousClock.now + .milliseconds(200)
        ToastView.speaksUntil = card
        host.toast.show("Tab closed")
        #expect(host.toast.isShowing, "only its haptic and its announcement wait")
        #expect(ToastView.speaksUntil == card)
        await until { ToastView.speaksUntil > card }
        #expect(ToastView.speaksUntil > card)
    }

    @Test func takenDownAtOnceItLeavesNoWords() async {
        let host = Host()
        let label = host.words.subviews.compactMap { $0 as? UILabel }.first
        host.toast.show(String(repeating: "word ", count: 30))
        host.toast.show(Toast("secret.pdf downloaded", id: "private"))
        await until { label?.text == "secret.pdf downloaded" }
        // Another takes its place while the paper still follows its words.
        host.toast.show("Tab closed")
        #expect(label?.text == "secret.pdf downloaded", "the old words are still leaving")
        host.toast.remove("private", animated: false)
        #expect(label?.text == "Tab closed" && host.words.alpha == 1)
        #expect(host.paper.width < 250 && host.paper.height == Metrics.tapTarget)
        #expect(host.toast.isShowing)
    }

    /// Even when its time has come before its task could run.
    @Test func takenDownAtOnceItIsNotAnnouncedLater() async throws {
        let host = Host()
        let card = ContinuousClock.now + .milliseconds(50)
        ToastView.speaksUntil = card
        host.toast.show(Toast("secret.pdf downloaded", id: "private"))
        let announcement = try #require(host.toast.speechTask, "it waits for a message's card")
        host.toast.hide(animated: false)
        #expect(!announcement.isCancelled, "a toast that has gone is still read out")
        host.toast.remove("private", animated: false)
        while ContinuousClock.now <= card {}
        await announcement.value
        #expect(host.toast.spokeUntil == nil)
    }

    @Test func theResultTakesTheWorksPlace() {
        let host = Host()
        host.toast.show(Toast("Saving as PDF…", stay: .whileWorking, id: "pdf"))
        host.toast.show(Toast("Couldn't save the PDF", id: "pdf"))
        host.toast.hide(animated: false)
        host.toast.resume()
        #expect(!host.toast.isShowing, "the work is over")
    }

    @Test func onlyThePaperTakesTouches() {
        let host = Host()
        host.toast.show("Tab closed", button: "Reopen")
        let middle = CGPoint(x: host.paper.midX, y: host.paper.midY)
        #expect(host.toast.hitTest(middle, with: nil) != nil)
        #expect(host.toast.hitTest(CGPoint(x: host.paper.minX - 4, y: middle.y), with: nil) == nil)
        host.toast.hide(animated: true)
        #expect(host.toast.hitTest(middle, with: nil) === host.toast, "a late tap stops here, and does nothing")
        host.toast.hide(animated: false)
        #expect(host.toast.hitTest(middle, with: nil) == nil)
    }

    @Test func overASwiftUIScreenTouchesAroundItGoThrough() async throws {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 800))
        let host = UIHostingController(rootView: ScrollView { Color.red.frame(height: 2000) }.toast(.constant(Toast("Couldn't like."))))
        window.rootViewController = host
        window.isHidden = false
        window.layoutIfNeeded()
        func find(_ view: UIView) -> ToastView? { view as? ToastView ?? view.subviews.lazy.compactMap(find).first }
        await until { find(host.view)?.isShowing == true }
        let toast = try #require(find(host.view))
        window.layoutIfNeeded()
        let paper = toast.convert(toast.subviews[0].frame, to: window)
        #expect(paper.maxY <= 800 - Spacing.s + 0.5 && paper.maxY > 700)
        let on = window.hitTest(CGPoint(x: paper.midX, y: paper.midY), with: nil)
        #expect(on === toast)
        for point in [CGPoint(x: paper.minX - 6, y: paper.midY), CGPoint(x: paper.midX, y: paper.minY - 60)] {
            let around = window.hitTest(point, with: nil)
            #expect(around != nil && around !== toast)
        }
    }
}
#endif
