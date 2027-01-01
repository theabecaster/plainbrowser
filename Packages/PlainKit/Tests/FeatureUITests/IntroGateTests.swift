import BrowserCore
import Foundation
import Testing
@testable import FeatureUI

@Suite struct IntroGateTests {
    private func freshDefaults() -> UserDefaults {
        let name = "IntroGateTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        return defaults
    }

    @Test func showsOnceUntilSeen() {
        let defaults = freshDefaults()
        #expect(IntroGate.shouldShow(arguments: [], defaults: defaults))
        IntroGate.markSeen(defaults: defaults)
        #expect(!IntroGate.shouldShow(arguments: [], defaults: defaults))
        #expect(IntroGate.wasSeenThisLaunch)
    }

    /// In any build, Release perf runs included.
    @Test func isolatedRunsSkipIt() {
        let defaults = freshDefaults()
        #expect(!IntroGate.shouldShow(arguments: ["-PlainInMemoryStore"], defaults: defaults))
        #expect(!IntroGate.shouldShow(arguments: ["-PlainTestStore"], defaults: defaults))
    }

    #if DEBUG
    @Test func browserUITestsSkipItUnlessAsked() {
        let defaults = freshDefaults()
        #expect(IntroGate.shouldShow(arguments: ["-PlainInMemoryStore", "-PlainShowIntro"], defaults: defaults))
        #expect(IntroGate.shouldShow(arguments: ["-PlainTestStore", "-PlainRespectIntroSeen"], defaults: defaults))
        IntroGate.markSeen(defaults: defaults)
        #expect(IntroGate.shouldShow(arguments: ["-PlainShowIntro"], defaults: defaults))
        #expect(!IntroGate.shouldShow(arguments: ["-PlainTestStore", "-PlainRespectIntroSeen"], defaults: defaults))
    }

    @Test func defaultBrowserPromptsAreOnExceptInTestRuns() {
        let defaults = freshDefaults()
        #expect(DefaultBrowserPrompts.isEnabled(arguments: [], entitled: true))
        // Plain Dev signs without the entitlement and can't be the default.
        #expect(!DefaultBrowserPrompts.isEnabled(arguments: [], entitled: false))
        #expect(!DefaultBrowserPrompts.isEnabled(arguments: ["-PlainInMemoryStore"], entitled: true))
        #expect(!DefaultBrowserPrompts.isEnabled(arguments: ["-PlainTestStore"], entitled: true))
        #expect(DefaultBrowserPrompts.isEnabled(arguments: ["-PlainInMemoryStore", "-PlainForceDefaultBrowserPrompts"], entitled: false))
        let forced = ["-PlainForceDefaultBrowserPrompts"]
        // The card waits for the system's first answer, then shows while Plain isn't the default.
        #expect(DefaultBrowserPrompts.laterAsk(arguments: [], defaults: defaults, entitled: true) == .unanswered)
        DefaultBrowserStatus.record(.notDefault, defaults: defaults)
        #expect(DefaultBrowserPrompts.laterAsk(arguments: [], defaults: defaults, entitled: true) == .shows)
        #expect(DefaultBrowserPrompts.laterAsk(arguments: ["-PlainInMemoryStore"], defaults: defaults, entitled: true) == .off)
        #expect(WebBrowserEntitlement.isGranted(bundleID: "dev.abrahamgonzalez.plainbrowser"))
        #expect(!WebBrowserEntitlement.isGranted(bundleID: "dev.abrahamgonzalez.plainbrowser.dev"))
        #expect(DefaultBrowserPrompts.laterAsk(arguments: forced, defaults: defaults) == .shows)
        DefaultBrowserPrompts.endAsk(defaults: defaults)
        #expect(DefaultBrowserPrompts.laterAsk(arguments: forced, defaults: defaults) != .shows)
        // Not on the day an intro ended on the same offer.
        let onboarded = freshDefaults()
        IntroGate.markSeen(defaults: onboarded)
        #expect(DefaultBrowserPrompts.laterAsk(arguments: forced, defaults: onboarded) == .introDay)
    }

    /// The simulator's own answer would decide.
    @Test func forcedPromptsNeverAskTheSystem() {
        let defaults = freshDefaults()
        #expect(!DefaultBrowserPrompts.asksSystem(arguments: ["-PlainForceDefaultBrowserPrompts"], entitled: true))
        #expect(DefaultBrowserPrompts.laterAsk(
            arguments: ["-PlainForceDefaultBrowserPrompts"], defaults: defaults, entitled: true
        ) == .shows)
    }
    #endif

    @Test func iconChoicesMatchTheAlternateIconNames() {
        #expect(AppIconChoice.dawn.alternateIconName == nil)
        #expect(AppIconChoice.allCases.compactMap(\.alternateIconName) == ["AppIcon-Night", "AppIcon-Coral", "AppIcon-Paper"])
        for choice in AppIconChoice.allCases {
            #expect(AppIconChoice(alternateIconName: choice.alternateIconName) == choice)
            #expect(choice.previewURL != nil, "missing preview for \(choice.rawValue)")
        }
        #expect(AppIconChoice(alternateIconName: "Unknown") == .dawn)
    }

    /// The Dock icon of an iPhone app on a Mac can't change, whatever `supportsAlternateIcons` says
    /// there.
    @Test func iconPickerOnlyWhereTheIconCanChange() {
        #expect(AppIconSupport.isSupported(systemSupports: true, isiOSAppOnMac: false, arguments: []))
        #expect(!AppIconSupport.isSupported(systemSupports: false, isiOSAppOnMac: false, arguments: []))
        #expect(!AppIconSupport.isSupported(systemSupports: true, isiOSAppOnMac: true, arguments: []))
        #expect(!AppIconSupport.isSupported(systemSupports: false, isiOSAppOnMac: true, arguments: []))
        // The override needs an isolated run: a real launch can't be talked out of the system's answer.
        #expect(AppIconSupport.isSupported(systemSupports: true, isiOSAppOnMac: false, arguments: ["-PlainAlternateIcons", "off"]))
        #expect(!AppIconSupport.isSupported(systemSupports: false, isiOSAppOnMac: true, arguments: ["-PlainAlternateIcons", "on"]))
    }

    #if DEBUG
    @Test func iconPickerOverrideInIsolatedRuns() {
        let off = ["-PlainInMemoryStore", "-PlainAlternateIcons", "off"]
        #expect(!AppIconSupport.isSupported(systemSupports: true, isiOSAppOnMac: false, arguments: off))
        let on = ["-PlainTestStore", "-PlainAlternateIcons", "on"]
        #expect(AppIconSupport.isSupported(systemSupports: false, isiOSAppOnMac: true, arguments: on))
        // A missing or unknown value leaves the system's answer.
        #expect(AppIconSupport.isSupported(systemSupports: true, isiOSAppOnMac: false, arguments: ["-PlainInMemoryStore", "-PlainAlternateIcons"]))
        #expect(!AppIconSupport.isSupported(systemSupports: true, isiOSAppOnMac: true, arguments: ["-PlainInMemoryStore", "-PlainAlternateIcons", "maybe"]))
    }
    #endif

    #if os(iOS)
    @Test @MainActor func introLeavesOutTheIconStepWhereTheIconCannotChange() {
        #expect(IntroModel.initialSteps(defaultBrowserStep: false, iconStep: true) == [.promise, .inside, .icon, .blocking])
        #expect(IntroModel.initialSteps(defaultBrowserStep: false, iconStep: false) == [.promise, .inside, .blocking])
        #expect(IntroModel.initialSteps(defaultBrowserStep: true, iconStep: false) == [.promise, .inside, .blocking, .defaultBrowser])
        // Messages ships in every build; left out here because this test is about the icon step.
        let model = IntroModel(defaultBrowserStep: false, iconStep: false, icon: .dawn, messagesStep: false)
        model.setAIAvailability(.available)
        #expect(model.steps == [.promise, .inside, .blocking, .browseForMe])
    }

    /// The tap may reach the fading Turn On button as the step turns ready: Settings must not open
    /// again.
    @Test @MainActor func aTapAsBrowseForMeTurnsReadyNeverOpensSettings() {
        let model = IntroModel(defaultBrowserStep: false, iconStep: false, icon: .dawn, messagesStep: false)
        model.setAIAvailability(.appleIntelligenceOff)
        model.start()
        for _ in 0..<6 where model.step != .browseForMe { model.next() }
        #expect(model.step == .browseForMe)
        #expect(model.browseForMe == .turnOn)
        var opened = 0
        model.openAppleIntelligenceSettings = { opened += 1 }
        model.browseForMeMainTapped()
        #expect(opened == 1, "off: the tap opens Settings")
        model.setAIAvailability(.available)
        #expect(model.browseForMe == .ready)
        model.browseForMeMainTapped()
        #expect(opened == 1, "ready: the tap goes on and Settings does not open again")
        #expect(model.step != .browseForMe, "ready: the tap goes on")
    }
    #endif
}
