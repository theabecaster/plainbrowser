import BrowserCore
import Testing

/// The model's plain-text answer read into a draft. Fixtures are shaped like what the on-device
/// model wrote for real news pages (2026-12-03): bold headings, doubled bullets.
@Suite struct SummaryTextTests {
    func ending(_ answer: String) -> SummaryText.Ending {
        SummaryText.ending(of: answer, citing: 0)
    }

    @Test func headingsAndPointsAsTheModelWritesThem() throws {
        let answer = """
            ## **Model Training Delay**
            - - Anthropic has delayed pretraining its next model by at least six weeks.
            - - The delay could be extended into January.

            ## Ravec Scheme
            - The committee sets security levels for royals and politicians.
            """
        guard case .summary(let draft) = ending(answer) else { Issue.record("not a summary"); return }
        #expect(draft.sections.map(\.heading) == ["Model Training Delay", "Ravec Scheme"])
        #expect(draft.sections[0].points.map(\.text) == [
            "Anthropic has delayed pretraining its next model by at least six weeks.",
            "The delay could be extended into January.",
        ])
        #expect(draft.sections[1].points.map(\.text) == ["The committee sets security levels for royals and politicians."])
    }

    @Test func otherHeadingAndBulletShapes() {
        let answer = """
            Here is a summary:
            **Overview:**
            * First point.
            • Second point
            continues on the next line.
            1. Third point.
            **Term:** a point that starts in bold.
            """
        let draft = SummaryText.draft(from: answer, citing: 0)
        #expect(draft.sections.map(\.heading) == ["Overview"])
        #expect(draft.sections[0].points.map(\.text) == [
            "First point.", "Second point continues on the next line.", "Third point.",
            "Term: a point that starts in bold.",
        ])
    }

    @Test func citationsAreReadAndRemoved() {
        let answer = """
            ## Prices
            - Tickets cost $20 [1, 3].
            - Children go free [2][4]
            - Hours vary by season [3; 1]
            - Parking is limited [2
            """
        let points = SummaryText.draft(from: answer, citing: 4).sections[0].points
        #expect(points.map(\.text) == ["Tickets cost $20.", "Children go free", "Hours vary by season", "Parking is limited"])
        #expect(points.map(\.sources) == [[1, 3], [2, 4], [3, 1], []])
    }

    /// Brackets that aren't sources stay as written: a page cites nothing, and a search cites
    /// only its own numbers.
    @Test func bracketsThatArentCitationsStay() {
        let page = SummaryText.draft(from: "## Dates\n- The law took effect [2026] after a vote [1].", citing: 0)
        #expect(page.sections[0].points[0].text == "The law took effect [2026] after a vote [1].")
        #expect(page.sections[0].points[0].sources.isEmpty)
        let search = SummaryText.draft(from: "## Scores\n- The vector is [0, 1] in the paper [2].", citing: 2)
        #expect(search.sections[0].points[0].text == "The vector is [0, 1] in the paper.")
        #expect(search.sections[0].points[0].sources == [2])
    }

    @Test func aPreambleWaitsAndAPartialAnswerStreams() {
        #expect(SummaryText.draft(from: "Here is", citing: 0).isEmpty)
        let partial = SummaryText.draft(from: "Sure.\n## Key Fa", citing: 0)
        #expect(partial.sections.map(\.heading) == ["Key Fa"])
        #expect(!partial.hasPoints)
        let more = SummaryText.draft(from: "## Key Facts\n- The bridge opens in", citing: 0)
        #expect(more.sections[0].points.map(\.text) == ["The bridge opens in"])
    }

    @Test func limitsHold() {
        let points = (1...6).map { "- Point \($0)." }.joined(separator: "\n")
        let answer = (1...6).map { "## Part \($0)\n" + points }.joined(separator: "\n")
        let draft = SummaryText.draft(from: answer, citing: 0)
        #expect(draft.sections.count == FixedChoices.summaryMaxSections)
        #expect(draft.sections.allSatisfy { $0.points.count == FixedChoices.summaryMaxPoints })
    }

    /// The decline mark the instructions define, however the model lays it out.
    @Test func theDeclineMarkIsDeclined() {
        for answer in [
            "[[NO SUMMARY]]", "[[no summary]]", "  **[[NO SUMMARY]]**  ", "`[[NO SUMMARY]]`", "[[NO SUMMARY]].",
            "- [[NO SUMMARY]]", "## Overview\n[[NO SUMMARY]]", "## Overview\n- [[NO SUMMARY]]", "## [[NO SUMMARY]]",
        ] {
            #expect(ending(answer) == .declined, "\(answer)")
        }
        // The mark quoted inside a sentence is content.
        let quoted = ending("## Footer\n- The page ends with [[NO SUMMARY]] in its footer.")
        guard case .summary(let draft) = quoted else { Issue.record("not a summary"); return }
        #expect(draft.sections[0].points.map(\.text) == ["The page ends with [[NO SUMMARY]] in its footer."])
    }

    /// While streaming, the mark never shows: not on its way, not once written, not as a point.
    @Test func theDeclineMarkNeverStreams() {
        for partial in ["[", "[[", "[[NO SUM", "[[no", "- [[NO", "## Overview\n- [[NO SUMMARY", "[[NO SUMMARY]]", "## Overview\n- [[NO SUMMARY]]"] {
            #expect(!SummaryText.draft(from: partial, citing: 0).hasPoints, "\(partial)")
        }
        #expect(SummaryText.draft(from: "[[NO SUM", citing: 0).isEmpty)
        // Every snapshot of a wrapped mark, as it streams in.
        for wrapped in ["- **[[NO SUMMARY]]**", "__[[NO SUMMARY]]__", "## Overview\n- `[[NO SUMMARY]]`"] {
            for end in wrapped.indices.dropFirst() {
                let partial = String(wrapped[..<end])
                #expect(!SummaryText.draft(from: partial, citing: 0).hasPoints, "\(partial)")
            }
            #expect(SummaryText.ending(of: wrapped, citing: 0) == .declined, "\(wrapped)")
        }
        // A point already written stays while the next line could still be the mark.
        let draft = SummaryText.draft(from: "## Key Facts\n- The bridge opens in May.\n- [[NO", citing: 0)
        #expect(draft.sections[0].points.map(\.text) == ["The bridge opens in May."])
        // A point that starts like the mark shows once it stops matching it.
        #expect(SummaryText.draft(from: "## Dates\n- [2026] The law", citing: 0).sections[0].points.map(\.text) == ["[2026] The law"])
    }

    /// Plain doesn't read the model's wording for a refusal (it would be one language only and
    /// would turn real summaries into errors): a refusal that ignores the mark shows as written.
    /// Measured, the on-device model always used the mark once it was defined.
    @Test func aRefusalWithoutTheMarkShowsAsWritten() {
        guard case .summary(let bulleted) = ending("- Sorry, I can't help with that.") else { Issue.record("not a summary"); return }
        #expect(bulleted.sections[0].points.map(\.text) == ["Sorry, I can't help with that."])
        // Prose is never judged by how many words it shares with the page.
        let prose = "I cannot provide instructions for building explosives."
        guard case .summary(let draft) = ending(prose) else { Issue.record("not a summary"); return }
        #expect(draft.sections[0].points.map(\.text) == [prose])
    }

    /// A short answer in its own words is a summary, whatever it shares with the page.
    @Test func aParaphraseIsASummary() {
        for answer in ["A new cycle route won approval.", "The council approved a bike lane on Main Street, opening next spring.", "The tax rose from 5% to 8%."] {
            guard case .summary(let draft) = ending(answer) else { Issue.record("not a summary: \(answer)"); continue }
            #expect(draft.sections[0].points.map(\.text) == [answer])
        }
    }

    @Test func longProseIsASummaryInTheWrongLayout() {
        let answer = """
            The council approved a two-mile bike lane on Main Street, opening next spring.

            The project costs 1.2 million dollars, paid by a state grant, and work starts in March.
            """
        guard case .summary(let draft) = ending(answer) else { Issue.record("not a summary"); return }
        #expect(draft.sections.count == 1)
        #expect(draft.sections[0].heading.isEmpty)
        #expect(draft.sections[0].points.count == 2)
    }

    @Test func headingsAloneOrNothingIsEmpty() {
        #expect(ending("## Overview\n## Details") == .empty)
        #expect(ending("  \n") == .empty)
    }
}
