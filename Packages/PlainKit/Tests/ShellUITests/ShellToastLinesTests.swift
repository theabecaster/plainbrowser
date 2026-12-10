#if canImport(UIKit)
@testable import ShellUI
import Testing
import UIKit

/// The download toasts (downloads lane design review, 2026-12-01): one line where it fits, else
/// the file's name on the first line and the outcome on the second, never a break inside "didn't
/// download"; a name too long for its line is cut in its middle, keeping its extension.
@MainActor
struct ShellToastLinesTests {
    /// 10 pt per character: easy to reason about.
    private let width: (String) -> CGFloat = { CGFloat($0.count * 10) }

    @Test func fitsOnOneLine() {
        #expect(ShellToast.lines(name: "flaky.zip", sentence: "flaky.zip didn't download", room: 400, width: width) == ["flaky.zip didn't download"])
    }

    @Test func breaksBetweenTheNameAndTheOutcome() {
        // 25 characters do not fit in 200 pt; the name (9) does.
        #expect(ShellToast.lines(name: "flaky.zip", sentence: "flaky.zip didn't download", room: 200, width: width) == ["flaky.zip", "didn't download"])
    }

    @Test func keepsTheWordsBeforeTheNameOnTheirOwnLine() {
        // A language that puts the name last (Spanish: "No se descargó flaky.zip").
        #expect(ShellToast.lines(name: "flaky.zip", sentence: "No se descargó flaky.zip", room: 200, width: width) == ["No se descargó", "flaky.zip"])
    }

    @Test func cutsALongNameInItsMiddle() {
        let lines = ShellToast.lines(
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
        #expect(ShellToast.lines(name: "a.txt", sentence: "a.txt downloaded", room: 0, width: width) == ["a.txt downloaded"])
    }
}
#endif
