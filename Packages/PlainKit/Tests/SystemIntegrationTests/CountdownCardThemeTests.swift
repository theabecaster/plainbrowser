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

    /// The island's time is one color with 4.5:1 on the island's black, the ring stop nearest the
    /// leading edge that reads (b84 to b88: a gradient froze the time at its last render).
    @Test(arguments: CountdownCardIcon.allCases) func theIslandTimeIsOneReadableRingColor(_ icon: CountdownCardIcon) {
        let time = CountdownCardTheme.islandTime(icon)
        #expect(CountdownCardTheme.contrast(time, 0x000000) >= 4.5)
        let ring = CountdownCardTheme.colors(icon, on: .island).ring
        let first = ring.first { CountdownCardTheme.contrast($0, 0x000000) >= 4.5 }
        #expect(time == (first ?? CountdownCardStyle.inkNight))
    }

    /// No timer text in the widget takes a gradient (nor a mask, a drawing group or a compositing
    /// group): iOS draws such a text as a still picture, and the time stops ticking (owner's test
    /// iPhone, 2026-12-16). Checked on the source of every `Text(timerInterval:` and
    /// `Text(…, style: .timer/.relative)`: the statement it starts, to its end.
    @Test func noTimerTextTakesAGradient() throws {
        let repo = URL(filePath: #filePath).deletingLastPathComponent().appending(path: "../../../..").standardizedFileURL
        let folder = repo.appending(path: "PlainWidgets")
        let files = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil).filter { $0.pathExtension == "swift" }
        #expect(!files.isEmpty)
        var offenders: [String] = []
        let banned = ["Gradient", "gradient", ".mask", "drawingGroup", "compositingGroup"]
        for file in files {
            let lines = try String(contentsOf: file, encoding: .utf8).components(separatedBy: "\n")
            for (n, line) in lines.enumerated() where line.contains("Text(timerInterval:") || line.contains("style: .timer") || line.contains("style: .relative") {
                // The statement: this line and the modifier lines that follow it (they start with ".").
                var statement = [line]
                var k = n + 1
                while k < lines.count, lines[k].trimmingCharacters(in: .whitespaces).hasPrefix(".") { statement.append(lines[k]); k += 1 }
                let text = statement.joined(separator: "\n")
                if banned.contains(where: { text.contains($0) }) { offenders.append("\(file.lastPathComponent):\(n + 1)") }
            }
        }
        #expect(offenders.isEmpty, "timer text under a gradient, mask or group: \(offenders)")
    }
}
