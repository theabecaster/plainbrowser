import Foundation
import PlainShared
import Testing

/// The countdown card's colors per app icon (countdown-card-colors): every icon on every ground,
/// the App Group word, and the WCAG contrast of every text and graphic on its ground.
@Suite struct CountdownCardThemeTests {
    /// The values the card draws, icon by icon (docs/decisions.md, "Countdown card in the icon's
    /// colors"). A change here is a design change: the lead reads the sheet again.
    @Test func everyIconHasItsGradientOnEveryGround() {
        let dawnDay = CountdownCardTheme.colors(.dawn, on: .day)
        // Dawn's outline is the address bar's focus rim, Shallows Mint to Lagoon Blue.
        #expect(dawnDay.outline == [0x33DBC7, 0x2973FF])
        #expect(CountdownCardTheme.colors(.dawn, on: .night).outline == [0x33DBC7, 0x2973FF])
        #expect(CountdownCardTheme.colors(.coral, on: .night).outline == [0xFF9E80, 0xFF6E5E, 0xAC4AAB])
        #expect(CountdownCardTheme.colors(.night, on: .night).outline == [0x1FB5A0, 0x7A6BE8])
        #expect(CountdownCardTheme.colors(.paper, on: .day).outline.last == 0xFF6E5E)
        for icon in CountdownCardIcon.allCases {
            // The island is the night form (black is darker than the night card).
            #expect(CountdownCardTheme.colors(icon, on: .island) == CountdownCardTheme.colors(icon, on: .night))
            for ground in CountdownCardGround.allCases {
                let c = CountdownCardTheme.colors(icon, on: ground)
                #expect(c.outline.count >= 2 && c.ring.count >= 2 && c.chosen.count >= 2, "\(icon) \(ground)")
                // Now is apart from the running ring: never one of its stops.
                #expect(!c.ring.contains(c.now), "\(icon) \(ground)")
            }
        }
        // Coral's Now is its Lagoon fold, not a warm color.
        #expect(CountdownCardTheme.colors(.coral, on: .day).now == 0x2973FF)
        #expect(CountdownCardTheme.colors(.coral, on: .night).now == 0xA9C8FF)
    }

    @Test(arguments: CountdownCardIcon.allCases) func everyTextAndGraphicReadsOnItsGround(_ icon: CountdownCardIcon) {
        for ground in CountdownCardGround.allCases {
            let c = CountdownCardTheme.colors(icon, on: ground)
            let g = ground.color
            for stop in c.ring {
                #expect(CountdownCardTheme.contrast(stop, g) >= 3, "ring \(icon) \(ground) \(String(stop, radix: 16))")
            }
            // "Now": large text on the Lock Screen (3:1), small on the island (4.5:1).
            #expect(CountdownCardTheme.contrast(c.now, g) >= (ground == .island ? 4.5 : 3), "now \(icon) \(ground)")
            for stop in c.chosen {
                #expect(CountdownCardTheme.contrast(c.chosenText, stop) >= 4.5, "answer \(icon) \(ground) \(String(stop, radix: 16))")
            }
            // Increase Contrast draws the ring in the answer's stops: 4.5:1 on the ground.
            for stop in c.chosen {
                #expect(CountdownCardTheme.contrast(stop, g) >= 4.5, "contrast ring \(icon) \(ground) \(String(stop, radix: 16))")
            }
            // The island's compact time is small text in the ring's stops.
            if ground == .island {
                for stop in c.ring { #expect(CountdownCardTheme.contrast(stop, g) >= 4.5, "island time \(icon)") }
            }
        }
        // The keyline reads on the island's black.
        #expect(CountdownCardTheme.contrast(CountdownCardTheme.keyline(icon), 0x000000) >= 3)
    }

    /// A pressed chosen answer deepens away from its words (the widget's overlay: 18% black by day,
    /// 20% white on the dark grounds): its words stay at least 4.5:1, never less than at rest.
    @Test(arguments: CountdownCardIcon.allCases) func aPressedAnswerKeepsItsWordsReadable(_ icon: CountdownCardIcon) {
        for ground in CountdownCardGround.allCases {
            let c = CountdownCardTheme.colors(icon, on: ground)
            for stop in c.chosen {
                let pressed = ground == .day ? CountdownCardTheme.mix(stop, 0x000000, 0.18) : CountdownCardTheme.mix(stop, 0xFFFFFF, 0.2)
                let rest = CountdownCardTheme.contrast(c.chosenText, stop)
                let down = CountdownCardTheme.contrast(c.chosenText, pressed)
                #expect(down >= 4.5 && down >= rest, "pressed \(icon) \(ground) \(String(stop, radix: 16))")
            }
        }
    }

    @Test func theInkOnBothCardsIsAAA() {
        #expect(CountdownCardTheme.contrast(CountdownCardStyle.inkDay, CountdownCardStyle.paper) >= 7)
        #expect(CountdownCardTheme.contrast(CountdownCardStyle.inkNight, CountdownCardStyle.night) >= 7)
    }

    @Test func mutedStaysTheIconsHueAndStepsBack() {
        for icon in CountdownCardIcon.allCases {
            for ground in [CountdownCardGround.day, .night] {
                for stop in CountdownCardTheme.colors(icon, on: ground).ring {
                    let muted = CountdownCardTheme.muted(stop, on: ground)
                    #expect(CountdownCardTheme.contrast(muted, ground.color) < CountdownCardTheme.contrast(stop, ground.color))
                }
            }
        }
        // A muted outline stays closed: every stop keeps its line apart from the card.
        for icon in CountdownCardIcon.allCases {
            for ground in [CountdownCardGround.day, .night] {
                for stop in CountdownCardTheme.colors(icon, on: ground).outline {
                    let muted = CountdownCardTheme.muted(stop, on: ground, mix: CountdownCardTheme.mutedOutlineMix)
                    #expect(CountdownCardTheme.contrast(muted, ground.color) >= 1.45, "outline \(icon) \(ground)")
                }
            }
        }
        // A muted ring (running or at zero) keeps 3:1 on every ground, the island included.
        for icon in CountdownCardIcon.allCases {
            for ground in CountdownCardGround.allCases {
                let c = CountdownCardTheme.colors(icon, on: ground)
                for stop in c.ring + [c.now] {
                    let muted = CountdownCardTheme.mutedGraphic(stop, on: ground)
                    #expect(CountdownCardTheme.contrast(muted, ground.color) >= 3, "muted ring \(icon) \(ground)")
                    #expect(CountdownCardTheme.contrast(muted, ground.color) <= CountdownCardTheme.contrast(stop, ground.color))
                }
            }
        }
        #expect(CountdownCardTheme.mix(0x000000, 0xFFFFFF, 0.5) == 0x808080)
    }

    @Test func aMissingOrUnknownWordIsDawn() {
        #expect(CountdownCardIcon(storedValue: nil) == .dawn)
        #expect(CountdownCardIcon(storedValue: "") == .dawn)
        #expect(CountdownCardIcon(storedValue: "Sunset") == .dawn)
        #expect(CountdownCardIcon(storedValue: "coral") == .dawn)
        #expect(CountdownCardIcon(storedValue: "Coral\n") == .coral)
        for icon in CountdownCardIcon.allCases { #expect(CountdownCardIcon(storedValue: icon.rawValue) == icon) }
        #expect(CountdownCardIconFile.read(from: nil) == .dawn)
    }

    /// The app writes the word at launch and after a change; only a real change says "redraw".
    @Test func theWordIsWrittenOnceAndAChangeAsksForARedraw() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "card-icon-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appending(path: CountdownCardIconFile.name)
        #expect(CountdownCardIconFile.read(from: url) == .dawn)
        // Launch: the first write changes the file (a card up from before redraws once).
        #expect(CountdownCardIconFile.write(.dawn, to: url))
        #expect(CountdownCardIconFile.read(from: url) == .dawn)
        // The next launch with the same icon: nothing to redraw.
        #expect(!CountdownCardIconFile.write(.dawn, to: url))
        // The person picks Coral: written, redraw.
        #expect(CountdownCardIconFile.write(.coral, to: url))
        #expect(CountdownCardIconFile.read(from: url) == .coral)
        #expect(try String(contentsOf: url, encoding: .utf8) == "Coral")
        // Only the first 16 bytes are read: a long file is junk, Dawn.
        try Data(("Coral" + String(repeating: "x", count: 100_000)).utf8).write(to: url)
        #expect(CountdownCardIconFile.read(from: url) == .dawn)
        // A file of junk reads as Dawn.
        try Data("Mauve".utf8).write(to: url)
        #expect(CountdownCardIconFile.read(from: url) == .dawn)
    }

    /// The card's first-time headline (countdown-answers-clear): an account not in the file has not
    /// had the moment; adding its tag changes the file once (then the cards redraw); other accounts
    /// stay; a card with no tag never says it.
    @Test func theTaughtFileAddsATagOnce() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "countdown-taught-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appending(path: CountdownIntroFile.name)
        #expect(!CountdownIntroFile.isTaught("tag-a", from: url), "missing file: not had")
        #expect(CountdownIntroFile.isTaught(nil, from: url) && CountdownIntroFile.isTaught("", from: url))
        #expect(CountdownIntroFile.add("tag-a", to: url))
        #expect(!CountdownIntroFile.add("tag-a", to: url), "the same tag: no redraw")
        #expect(CountdownIntroFile.add("tag-b", to: url))
        #expect(CountdownIntroFile.isTaught("tag-a", from: url) && CountdownIntroFile.isTaught("tag-b", from: url))
        #expect(!CountdownIntroFile.isTaught("tag-c", from: url))
        #expect(CountdownIntroFile.tags(from: url) == ["tag-a", "tag-b"])
    }

    /// No timer text in the widget takes a gradient STYLE (nor a drawing or compositing group):
    /// iOS draws such a text as a still picture, and the time stops ticking (test iPhone,
    /// 2026-12-16: b84 to b88). A gradient masked BY a timer text ticks (measured), and is allowed
    /// in one place only: `CountdownGradientTime`. Checked on the source of every
    /// `Text(timerInterval:` and `Text(…, style: .timer/.relative)` statement, with its modifiers.
    @Test func noTimerTextTakesAGradient() throws {
        let repo = URL(filePath: #filePath).deletingLastPathComponent().appending(path: "../../../..").standardizedFileURL
        let folder = repo.appending(path: "PlainWidgets")
        let files = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil).filter { $0.pathExtension == "swift" }
        #expect(!files.isEmpty)
        var offenders: [String] = []
        var masks: [String] = []
        let banned = ["Gradient", "gradient", ".mask", "drawingGroup", "compositingGroup"]
        for file in files {
            // Code only: comments (whole-line and trailing) go, so words in them count for nothing.
            let lines = try String(contentsOf: file, encoding: .utf8).components(separatedBy: "\n").map { line -> String in
                guard let r = line.range(of: "//") else { return line }
                return String(line[..<r.lowerBound])
            }
            func isBlank(_ s: String) -> Bool { s.trimmingCharacters(in: .whitespaces).isEmpty }
            var owner = ""
            for (n, line) in lines.enumerated() {
                if line.hasPrefix("struct ") || line.hasPrefix("private struct ") || line.hasPrefix("final class ") {
                    owner = String(line.split(separator: " ").drop { $0 != "struct" && $0 != "class" }.dropFirst().first?.prefix { $0.isLetter || $0.isNumber } ?? "")
                }
                guard line.contains("Text(timerInterval:") || line.contains("style: .timer") || line.contains("style: .relative") else { continue }
                // The statement: from this line to its closing parenthesis, and the modifier lines
                // that follow it (they start with "."), blank lines skipped.
                var statement = [line]
                var depth = line.filter { $0 == "(" }.count - line.filter { $0 == ")" }.count
                var k = n + 1
                while k < lines.count, depth > 0 {
                    statement.append(lines[k]); depth += lines[k].filter { $0 == "(" }.count - lines[k].filter { $0 == ")" }.count; k += 1
                }
                while k < lines.count, isBlank(lines[k]) || lines[k].trimmingCharacters(in: .whitespaces).hasPrefix(".") {
                    statement.append(lines[k]); k += 1
                }
                if banned.contains(where: { statement.joined(separator: "\n").contains($0) }) { offenders.append("\(file.lastPathComponent):\(n + 1)") }
                // A timer text that masks: the code line before it opens a `.mask`.
                var p = n - 1
                while p >= 0, isBlank(lines[p]) { p -= 1 }
                if p >= 0, lines[p].contains(".mask") { masks.append("\(owner) \(file.lastPathComponent):\(n + 1)") }
            }
        }
        #expect(offenders.isEmpty, "timer text with a gradient style or a group: \(offenders)")
        #expect(masks.count == 1 && masks.allSatisfy { $0.hasPrefix("CountdownGradientTime ") }, "timer text masking outside CountdownGradientTime: \(masks)")
    }

    /// The gradient spans the digits shown: its template has as many digits as the time.
    @Test func theGradientTemplateFitsTheDigits() {
        func template(_ seconds: Double, hours: Bool) -> String { CountdownCardTheme.timeTemplate(seconds: seconds, showsHours: hours) }
        #expect(template(18 * 60 + 36, hours: true) == "00:00")   // 18:36
        #expect(template(60 + 54, hours: true) == "0:00")         // 1:54
        #expect(template(9, hours: true) == "0:00")               // 0:09
        #expect(template(3600 + 4 * 60 + 43, hours: true) == "0:00:00") // 1:04:43
        #expect(template(64 * 60 + 56, hours: false) == "00:00")  // narrow 64:56
        #expect(template(240 * 60, hours: false) == "000:00")     // narrow 240:00
    }
}
