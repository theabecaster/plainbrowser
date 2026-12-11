import BrowserCore
import Testing

@Suite struct PageZoomTests {
    @Test func stepsInAndOutOfActualSize() {
        #expect(PageZoom.zoomedIn(from: 1) == 1.15)
        #expect(PageZoom.zoomedOut(from: 1) == 0.85)
        #expect(PageZoom.zoomedIn(from: 3) == nil)
        #expect(PageZoom.zoomedOut(from: 0.5) == nil)
    }

    @Test func offStepValuesMoveToTheNextStep() {
        #expect(PageZoom.zoomedIn(from: 1.1) == 1.15)
        #expect(PageZoom.zoomedOut(from: 1.1) == 1.0)
        // Off a step, the closer one wins (1.2 sits halfway, where either is right).
        #expect(PageZoom.nearestStep(to: 1.18) == 1.15)
        #expect(PageZoom.nearestStep(to: 1.22) == 1.25)
        #expect(PageZoom.nearestStep(to: 9) == 3)
    }

    @Test func percentIsWhole() {
        #expect(PageZoom.percent(1.15) == 115)
        #expect(PageZoom.percent(0.85) == 85)
        #expect(PageZoom.percent(1) == 100)
    }

    @Test func stepsAreSortedAndIncludeActualSize() {
        #expect(FixedChoices.pageZoomSteps == FixedChoices.pageZoomSteps.sorted())
        #expect(FixedChoices.pageZoomSteps.contains(PageZoom.actualSize))
    }
}
