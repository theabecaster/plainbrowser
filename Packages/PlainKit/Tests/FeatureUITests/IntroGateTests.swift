import BrowserCore
import Foundation
import Testing
@testable import FeatureUI

@Suite struct IntroGateTests {
    private func freshDefaults() -> UserDefaults {
        let name = "IntroGateTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        // The later asks wait for the setup update intro.
        UpdateIntroGate.markSeen(.setup, defaults: defaults)
        return defaults
    }

    @Test func showsOnceUntilSeen() {
        let defaults = freshDefaults()
        #expect(IntroGate.shouldShow(arguments: [], defaults: defaults))
        IntroGate.markSeen(defaults: defaults)
        #expect(!IntroGate.shouldShow(arguments: [], defaults: defaults))
        #expect(IntroGate.wasSeenThisLaunch)
    }

    /// Isolated runs (any build, Release perf runs included) skip the intro.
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
        #expect(DefaultBrowserPrompts.laterAsk(arguments: [], defaults: defaults, introSeenThisLaunch: false, entitled: true) == nil)
        DefaultBrowserStatus.record(.notDefault, defaults: defaults)
        #expect(DefaultBrowserPrompts.laterAsk(arguments: [], defaults: defaults, introSeenThisLaunch: false, entitled: true) == .first)
        #expect(DefaultBrowserPrompts.laterAsk(arguments: ["-PlainInMemoryStore"], defaults: defaults, introSeenThisLaunch: false, entitled: true) == nil)
        #expect(WebBrowserEntitlement.isGranted(bundleID: "dev.abrahamgonzalez.plainbrowser"))
        #expect(!WebBrowserEntitlement.isGranted(bundleID: "dev.abrahamgonzalez.plainbrowser.dev"))
        #expect(DefaultBrowserPrompts.laterAsk(arguments: forced, defaults: defaults, introSeenThisLaunch: false) == .first)
        // Not in the launch whose intro ended on the same offer.
        #expect(DefaultBrowserPrompts.laterAsk(arguments: forced, defaults: defaults, introSeenThisLaunch: true) == nil)
        DefaultBrowserPrompts.endAsk(.first, defaults: defaults)
        #expect(DefaultBrowserPrompts.laterAsk(arguments: forced, defaults: defaults, introSeenThisLaunch: false) == nil)
    }

    /// The prompts' tests force them on and never ask the system (the simulator's answer would decide).
    @Test func forcedPromptsNeverAskTheSystem() {
        let defaults = freshDefaults()
        #expect(!DefaultBrowserPrompts.asksSystem(arguments: ["-PlainForceDefaultBrowserPrompts"], defaults: defaults, entitled: true))
        #expect(DefaultBrowserPrompts.laterAsk(
            arguments: ["-PlainForceDefaultBrowserPrompts"], defaults: defaults, introSeenThisLaunch: false, entitled: true
        ) == .first)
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

    /// The icon picker shows only where the system lets the icon change, and never for an iPhone
    /// app on a Mac (its Dock icon can't change), whatever `supportsAlternateIcons` says there.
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
    /// Without the icon step the intro goes from "What's inside" straight to the blocking demo.
    @Test @MainActor func introLeavesOutTheIconStepWhereTheIconCannotChange() {
        #expect(IntroModel.initialSteps(defaultBrowserStep: false, iconStep: true) == [.promise, .inside, .icon, .blocking])
        #expect(IntroModel.initialSteps(defaultBrowserStep: false, iconStep: false) == [.promise, .inside, .blocking])
        #expect(IntroModel.initialSteps(defaultBrowserStep: true, iconStep: false) == [.promise, .inside, .blocking, .defaultBrowser])
        // Messages left out here: this test is about the icon step (Messages ships in every build).
        let model = IntroModel(defaultBrowserStep: false, iconStep: false, icon: .dawn, messagesStep: false)
        model.setAIAvailability(.available)
        #expect(model.steps == [.promise, .inside, .blocking, .browseForMe])
    }

    /// Back from Settings with Apple Intelligence on, a tap on Browse for Me's main button as the
    /// step turns ready goes on: Settings never opens again (a tap that reached the fading Turn On
    /// button did, intro-mac2-run4, 2026-12-16).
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
