#if canImport(UIKit)
import Testing
import UIKit
@testable import DesignSystem

/// One paper figure at a time (`PaperStage`): who goes for whom.
@MainActor @Suite(.serialized) struct PaperStageTests {
    private final class Figure: UIView, PaperFigure {
        var yields = 0
        func yieldPaper() { yields += 1 }
    }

    private final class Mover: PaperMover {
        var isPaperMoving = true
    }

    @Test func aFigureGoesForTheStartScreensPaperAndWaitsForItsEnd() {
        let figure = Figure(), mover = Mover()
        #expect(PaperStage.take(figure))
        PaperStage.take(mover)
        #expect(figure.yields == 1)
        #expect(!PaperStage.take(figure))
        mover.isPaperMoving = false
        #expect(PaperStage.take(figure))
        #expect(figure.yields == 1)
    }

    @Test func noFigureWhilePlainOpens() {
        let figure = Figure()
        var splash: NSObject? = NSObject()
        PaperStage.opening = splash
        #expect(!PaperStage.take(figure))
        // Gone with the splash itself: nobody has to say so.
        splash = nil
        #expect(PaperStage.take(figure))
    }
}
#endif
