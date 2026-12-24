@testable import BrowserCore
import Testing

/// Hide Distracting Items' stored lists stay small: per site, per selector and in all.
@Suite struct HiddenItemsChoicesTests {
    @Test func keepsTheOrderAndDropsDuplicatesAndEmptyLists() {
        var choices = HiddenItemsChoices()
        choices.set(["#a", " #b ", "#a", ""], forSite: "x.example")
        #expect(choices.sites["x.example"] == ["#a", "#b"])
        #expect(choices.count(for: "x.example") == 2)
        choices.set([], forSite: "x.example")
        #expect(choices.sites.isEmpty)
        #expect(choices.order.isEmpty)
    }

    @Test func theScrollMarkIsNotAnItemAndGoesWithThem() {
        var choices = HiddenItemsChoices()
        choices.set(["#a", HiddenItemsChoices.unlockScroll], forSite: "x.example")
        #expect(choices.count(for: "x.example") == 1)
        choices.set([HiddenItemsChoices.unlockScroll], forSite: "x.example")
        #expect(choices.sites["x.example"] == nil, "no items, no mark")
    }

    @Test func capsPerSiteAndSelectorLength() {
        var choices = HiddenItemsChoices()
        let many = (0..<(FixedChoices.hiddenItemsPerSite + 5)).map { "#item\($0)" }
        choices.set(many + [String(repeating: "x", count: FixedChoices.hiddenItemSelectorLimit + 1)], forSite: "x.example")
        #expect(choices.count(for: "x.example") == FixedChoices.hiddenItemsPerSite)
        #expect(choices.sites["x.example"]?.first == "#item5", "the oldest go first")
    }

    @Test func theSiteChangedLongestAgoGoesPastTheTotal() {
        var choices = HiddenItemsChoices()
        let big = (0..<FixedChoices.hiddenItemsPerSite).map { "#" + String(repeating: "a", count: 200) + "\($0)" }
        var site = 0
        while choices.bytes < FixedChoices.hiddenItemsTotalLimit - 2000 {
            choices.set(big, forSite: "s\(site).example")
            site += 1
        }
        choices.set(big, forSite: "new.example")
        #expect(choices.bytes <= FixedChoices.hiddenItemsTotalLimit)
        #expect(choices.sites["new.example"] != nil, "the one just changed stays")
        #expect(choices.sites["s0.example"] == nil, "the oldest went")
        #expect(choices.order.last == "new.example")
    }

    @Test func rebuildsFromStoredOrder() {
        let choices = HiddenItemsChoices(sites: ["b.example": ["#b"], "a.example": ["#a"]], order: ["b.example", "a.example"])
        #expect(choices.order == ["b.example", "a.example"])
    }
}
