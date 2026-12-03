import BrowserCore
import Testing

/// The model's plain-text answer read into a draft. Fixtures are shaped like what the on-device
/// model wrote for real news pages (2026-12-03): bold headings, doubled bullets.
@Suite struct SummaryTextTests {
    static let page = """
        The council approved a two-mile bike lane on Main Street on Tuesday. The lane opens next \
        spring. The project costs 1.2 million dollars, paid by a state grant, and work starts in March.
        """

    func ending(_ answer: String) -> SummaryText.Ending {
        SummaryText.ending(of: answer, citing: 0, sources: [Self.page])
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

    @Test func aRefusalIsDeclinedInAnyLanguage() {
        #expect(ending("Sorry, I can't help with that.") == .declined)
        #expect(ending("Lo siento, no puedo ayudar con eso.") == .declined)
        #expect(ending("I'm unable to summarize this content because it may contain sensitive material.") == .declined)
    }

    /// One factual sentence drawn from the page is a summary, however short.
    @Test func aShortFactualAnswerIsASummary() {
        let answer = "The council approved a bike lane on Main Street, opening next spring."
        guard case .summary(let draft) = ending(answer) else { Issue.record("not a summary"); return }
        #expect(draft.sections[0].points.map(\.text) == [answer])
        // Numbers and short words count when there is nothing longer.
        let tax = "The tax rose from 5% to 8%."
        #expect(SummaryText.ending(of: tax, citing: 0, sources: ["Last year the tax rose from 5% to 8%, the city said."]) != .declined)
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
