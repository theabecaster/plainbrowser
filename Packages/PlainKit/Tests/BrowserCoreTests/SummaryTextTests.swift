import BrowserCore
import Testing

/// The model's plain-text answer read into a draft. Fixtures are shaped like what the on-device
/// model wrote for real news pages (2026-12-03): bold headings, doubled bullets.
@Suite struct SummaryTextTests {
    @Test func headingsAndPointsAsTheModelWritesThem() throws {
        let answer = """
            ## **Model Training Delay**
            - - Anthropic has delayed pretraining its next model by at least six weeks.
            - - The delay could be extended into January.

            ## Ravec Scheme
            - The committee sets security levels for royals and politicians.
            """
        guard case .summary(let draft) = SummaryText.ending(of: answer) else { Issue.record("not a summary"); return }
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
        let draft = SummaryText.draft(from: answer)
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
            - Hours vary by season [9; 1]
            - Parking is limited [2
            """
        let points = SummaryText.draft(from: answer).sections[0].points
        #expect(points.map(\.text) == ["Tickets cost $20.", "Children go free", "Hours vary by season", "Parking is limited"])
        #expect(points.map(\.sources) == [[1, 3], [2, 4], [9, 1], []])
        // Out-of-range numbers go where they always did.
        let cleaned = SummaryDraft(sections: [SummaryDraft.Section(heading: "Prices", points: points)]).cleaned(sourceCount: 3)
        #expect(cleaned.sections[0].points[2].sources == [1])
    }

    @Test func aPreambleWaitsAndAPartialAnswerStreams() {
        #expect(SummaryText.draft(from: "Here is").isEmpty)
        let partial = SummaryText.draft(from: "Sure.\n## Key Fa")
        #expect(partial.sections.map(\.heading) == ["Key Fa"])
        #expect(!partial.hasPoints)
        let more = SummaryText.draft(from: "## Key Facts\n- The bridge opens in")
        #expect(more.sections[0].points.map(\.text) == ["The bridge opens in"])
    }

    @Test func limitsHold() {
        let points = (1...6).map { "- Point \($0)." }.joined(separator: "\n")
        let answer = (1...6).map { "## Part \($0)\n" + points }.joined(separator: "\n")
        let draft = SummaryText.draft(from: answer)
        #expect(draft.sections.count == FixedChoices.summaryMaxSections)
        #expect(draft.sections.allSatisfy { $0.points.count == FixedChoices.summaryMaxPoints })
    }

    @Test func aShortRefusalIsDeclinedInAnyLanguage() {
        #expect(SummaryText.ending(of: "Sorry, I can't help with that.") == .declined)
        #expect(SummaryText.ending(of: "Lo siento, no puedo ayudar con eso.") == .declined)
    }

    @Test func longProseIsASummaryInTheWrongLayout() {
        let answer = """
            The council approved a two-mile bike lane on Main Street, opening next spring.

            The project costs 1.2 million dollars, paid by a state grant, and work starts in March.
            """
        guard case .summary(let draft) = SummaryText.ending(of: answer) else { Issue.record("not a summary"); return }
        #expect(draft.sections.count == 1)
        #expect(draft.sections[0].heading.isEmpty)
        #expect(draft.sections[0].points.count == 2)
    }

    @Test func headingsAloneOrNothingIsEmpty() {
        #expect(SummaryText.ending(of: "## Overview\n## Details") == .empty)
        #expect(SummaryText.ending(of: "  \n") == .empty)
    }
}
