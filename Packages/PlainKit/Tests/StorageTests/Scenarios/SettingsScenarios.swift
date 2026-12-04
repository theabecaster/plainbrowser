import BrowserCore
import Foundation
@testable import Storage
import Testing

/// Settings: defaults, saves, updates and the custom search engine.
@Suite struct SettingsScenarios {
    @Test func settings() async throws {
        let run = try ScenarioRun("Settings")
        let db = run.database, i = run.inputs
        try await run.step("settings() defaults") { try await db.settings() }
        try await run.step("savedCustomSearchEngine() none") { try await db.savedCustomSearchEngine() }
        var changed = BrowserSettings.defaults
        changed.appearance = .dark
        changed.pageAppearance = .light
        try await run.step("saveSettings(dark, light pages)") { try await db.saveSettings(changed) }
        try await run.step("settings()") { try await db.settings() }
        let custom = try SearchEngine.custom(name: i.text("Mine \"q\""), template: i.text("https://search.example/?q=%s&x=é"))
        try await run.step("updateSettings(custom engine)") {
            try await db.updateSettings { $0.searchEngine = custom }
        }
        try await run.step("savedCustomSearchEngine()") { try await db.savedCustomSearchEngine() }
        try await run.step("updateSettings(built-in engine, page appearance nil)") {
            try await db.updateSettings {
                $0.searchEngine = BrowserSettings.defaults.searchEngine
                $0.pageAppearance = nil
            }
        }
        try await run.step("savedCustomSearchEngine() kept") { try await db.savedCustomSearchEngine() }
        try run.finish()
    }
}
