// swift-tools-version: 6.2
import PackageDescription

// Every module of Plain except the app target itself. The target graph enforces the layering in
// AGENTS.md ("Architecture rules"): a lower layer never lists a higher one, so an illegal import
// does not compile.
//
//   App -> ShellUI / TabGalleryUI / FeatureUI -> WebEngine / ContentBlocking / Reader -> Storage -> BrowserCore
//
// DesignSystem and PerfSignposts are leaves that any layer above BrowserCore may use.
// BrowserCore and Storage never import UIKit or WebKit, so `swift test` runs their tests on macOS.
// The UI-side targets are iOS-only; on macOS their UIKit files compile to nothing (`#if canImport(UIKit)`),
// which keeps `swift test` working without a second package.

let mainActorByDefault: [SwiftSetting] = [.defaultIsolation(MainActor.self)]

let package = Package(
    name: "PlainKit",
    platforms: [.iOS("27.2"), .macOS(.v15)],
    products: [
        .library(name: "ShellUI", targets: ["ShellUI"]),
        .library(name: "TabGalleryUI", targets: ["TabGalleryUI"]),
        .library(name: "FeatureUI", targets: ["FeatureUI"]),
        .library(name: "PerfSignposts", targets: ["PerfSignposts"]),
        // The app opens the database at launch (off the main thread) and hands it to the shell.
        .library(name: "Storage", targets: ["Storage"]),
        // System integration (v0.2): links, commands and the shared favorites (app, intents and
        // the widget extension), the widget sync (app), the widgets' views (extension).
        .library(name: "PlainShared", targets: ["PlainShared"]),
        .library(name: "SystemSync", targets: ["SystemSync"]),
        .library(name: "CloudSync", targets: ["CloudSync"]),
        .library(name: "WidgetUI", targets: ["WidgetUI"]),
        // Messages' engine, for the app target (push registration) and the Messages extensions
        // (PlainNotifications, PlainShare); DesignSystem for the Share extension's views.
        .library(name: "Messages", targets: ["Messages"]),
        .library(name: "DesignSystem", targets: ["DesignSystem"]),
    ],
    targets: [
        // Layer 0: pure models and rules. Foundation only, nonisolated.
        .target(name: "BrowserCore"),

        // Layer 1: persistence. Nonisolated, async API.
        // PlainSQLite (docs/research/own-sqlite-design.md): Plain's own SQLite layer, below Storage.
        // Foundation and SQLite only. Frontend/ holds values, rows, fetching, records and the
        // migrator; Backend/ is the frozen contract over the SQLite C API.
        // Everything in it is `package` access, so nothing leaks into Storage's API.
        .target(
            name: "PlainSQLite",
            dependencies: ["PlainSQLiteShim"],
            exclude: ["Backend/Shim"],
            swiftSettings: [.enableUpcomingFeature("MemberImportVisibility")]
        ),
        // Backend-private C shim: sqlite3_db_config is variadic, so Swift cannot call it.
        .target(
            name: "PlainSQLiteShim",
            path: "Sources/PlainSQLite/Backend/Shim",
            linkerSettings: [.linkedLibrary("sqlite3")]
        ),
        .target(
            name: "Storage",
            // PerfSignposts: maintenance and compaction intervals show up in Instruments.
            // PlainSQLite: Plain's own SQLite layer, the only way Storage reaches SQLite.
            // MemberImportVisibility: a file sees only the members of modules it imports itself.
            dependencies: ["BrowserCore", "PerfSignposts", "PlainSQLite"],
            swiftSettings: [.enableUpcomingFeature("MemberImportVisibility")]
        ),

        // Leaves.
        .target(name: "PerfSignposts"),
        // Foundation only, so the widget extension links it without the rest: Plain's links and
        // commands, the App Group and the favorites file the app shares with the widgets.
        // BrowserCore (Foundation only too): TestIsolation, so an isolated run never uses the
        // owner's App Group.
        .target(name: "PlainShared", dependencies: ["BrowserCore"]),
        // PerfSignposts: the paper tile's generation shows up in Instruments. BrowserCore: how long
        // and how wide a toast is (`FixedChoices`).
        // Resources: Plain's own symbols, the private mark (Brand/tools/gen_private_symbol.swift).
        .target(
            name: "DesignSystem", dependencies: ["BrowserCore", "PerfSignposts"],
            resources: [.process("Resources/Symbols.xcassets")], swiftSettings: mainActorByDefault
        ),

        // The intro's music (docs/research/intro-sound.md): AVFAudio only, off the main thread. A
        // leaf the UI calls. Resources: the rendered clips, their manifest and notes (score.json)
        // and the soundfont's notice, written by scripts/make-soundtrack.sh.
        .target(
            name: "Soundtrack",
            dependencies: ["BrowserCore", "PerfSignposts"],
            resources: [.copy("Resources/Soundtrack")]
        ),

        // Listen to Page (docs/decisions.md, "Listen to Page"): the system's voice, the spoken-audio
        // session and the lock screen's Now Playing. A leaf the shell calls, like Soundtrack:
        // AVFAudio, MediaPlayer and NaturalLanguage, made on the first Listen.
        .target(name: "Listen", dependencies: ["BrowserCore", "PerfSignposts"]),

        // Layer 2: the web engine and what plugs into it.
        .target(
            name: "WebEngine",
            // DesignSystem: the link menu's private symbol is Plain's own.
            dependencies: ["Storage", "BrowserCore", "PerfSignposts", "DesignSystem"],
            swiftSettings: mainActorByDefault
        ),
        .target(
            name: "ContentBlocking",
            dependencies: ["Storage", "BrowserCore", "PerfSignposts"],
            // Generated by tools/blocklists: the WebKit rule lists, manifest.json and NOTICE.txt.
            // A folder named Resources at the bundle root breaks iOS signing, hence the subfolder.
            // CookieBanners: DuckDuckGo autoconsent (MPL-2.0) and its rules, built by tools/autoconsent.
            resources: [.copy("Resources/BlockLists"), .copy("Resources/CookieBanners")]
        ),
        .target(
            name: "Reader",
            // DesignSystem: the paper tile under the reader page (PaperTexture, no UIKit).
            dependencies: ["Storage", "BrowserCore", "PerfSignposts", "DesignSystem"],
            // Mozilla Readability 0.6.0 (Apache-2.0), the reader page template and its stylesheet.
            resources: [.copy("Resources/Reader")]
        ),

        // Import from another browser (docs/research/import.md): reads Safari's export, bookmark
        // files and history files (zip by hand with Apple's Compression), and merges them into a
        // profile's database. Engine layer: Foundation only, so `swift test` runs it on macOS.
        .target(name: "BrowserImport", dependencies: ["Storage", "BrowserCore", "PerfSignposts"]),

        // On-device AI (docs/research/browse-for-me.md): Browse for Me and Summarize Page. Apple's
        // Foundation Models write; Reader reads the pages, which load in the pool's hidden views.
        .target(
            name: "Intelligence",
            dependencies: ["Reader", "WebEngine", "BrowserCore", "PerfSignposts"],
            swiftSettings: mainActorByDefault
        ),

        // The system's copies of the favorites (the App Group file, widget timelines), the one-time
        // Spotlight clear, and the activities the system hands back. Engine layer: it reads Storage, never the UI.
        .target(name: "SystemSync", dependencies: ["Storage", "PlainShared", "BrowserCore"]),
        // iCloud sync (docs/decisions.md, "iCloud sync"): CKSyncEngine over the app's databases.
        // Engine layer: it reads and writes Storage, never the UI; the app wires it to the shell.
        .target(name: "CloudSync", dependencies: ["Storage", "BrowserCore", "PerfSignposts"]),
        // Messages' engine (docs/research/messages.md §8, "The app"): the engine and its store, link
        // cards, Site Comments, summary reports, and the code the notification and share extensions
        // run. Engine layer: Foundation and ImageIO, no UIKit, no WebKit.
        .target(name: "Messages", dependencies: ["BrowserCore", "PerfSignposts", "MessagesCore", "PlainSQLite", "PlainShared"]),
        // Messages' protocol core (docs/messages-protocol.md, docs/messages-api.md): keys, canonical
        // bytes, seal and open, device lists, membership and the wire models, as pure code.
        // Foundation, CryptoKit and BrowserCore (TestIsolation): no UIKit, no WebKit, no Storage. Networking and storage
        // plug in later through protocols.
        .target(name: "MessagesCore", dependencies: ["BrowserCore"]),
        // People Nearby (docs/research/nearby.md): the people around you with Add Friends open
        // too. Bonjour over Wi-Fi behind a transport protocol (tests and captures
        // script it), the server's token directory over Messages' session, and the session's rules.
        // Engine layer: no UIKit.
        .target(name: "Nearby", dependencies: ["Messages", "MessagesCore", "BrowserCore", "PerfSignposts"]),

        // Layer 3: UI.
        .target(
            name: "ShellUI",
            dependencies: [
                "WebEngine", "ContentBlocking", "Reader", "Storage", "BrowserCore", "DesignSystem", "PerfSignposts",
                // Browse for Me and Summarize Page.
                "Intelligence",
                // The shell presents Settings, History, the favorites editor, Downloads and the
                // archive as sheets.
                "FeatureUI",
                // The tab gallery: the shell implements its data source over TabStore and runs its
                // open and close transitions.
                "TabGalleryUI",
                // The commands App Intents, widgets and Handoff send to the browser.
                "PlainShared",
                // Import from another browser: the system's import sheet and its stream.
                "BrowserImport",
                // Messages: the Messages screens, Site Comments and the post viewer.
                "Messages",
                // Comment mentions: the stored card's target a mention's tap opens.
                "MessagesCore",
                // Listen to Page: the voice the page sheet starts and the pill's glyph controls.
                "Listen",
            ],
            swiftSettings: mainActorByDefault
        ),
        .target(
            name: "TabGalleryUI",
            dependencies: ["WebEngine", "BrowserCore", "DesignSystem", "PerfSignposts"],
            swiftSettings: mainActorByDefault
        ),
        .target(
            name: "FeatureUI",
            // BrowserImport: the import screen reads the picked files and runs the import.
            // Soundtrack: the intro's music.
            // Messages: the engine seam (`MessagesService`) the Messages screens and their safety read.
            // Nearby: People Nearby in Add Friends.
            // MessagesCore: `ShownName`, the one rule for the name a person shows by.
            dependencies: ["Storage", "BrowserCore", "DesignSystem", "PerfSignposts", "BrowserImport", "Soundtrack", "Messages", "MessagesCore", "Nearby"],
            // The app icon colorways' previews for the icon picker (Brand/tools/icon_previews.sh).
            // Read only when the intro or Settings > App Icon shows them.
            // help.json: Plain Team's help, compiled from docs/help by scripts/help-build.sh
            // (docs/research/team-friend-design.md §18). Read off the main thread when the chat opens.
            // SplashImprint: the mark's relief for the opening, made by scripts/make-splash-imprint.sh.
            resources: [.copy("Resources/AppIcons"), .copy("Resources/help.json"), .copy("Resources/SplashImprint")],
            swiftSettings: mainActorByDefault
        ),

        // The widget extension's views (iOS only; empty on macOS). DesignSystem: the brand colors.
        .target(name: "WidgetUI", dependencies: ["PlainShared", "DesignSystem"]),

        // Test-only helpers shared by the test targets (Foundation only, never linked by the app):
        // `SlowTests`, the PLAIN_SLOW_TESTS switch for long sweeps, stress, benchmarks and budgets.
        .target(name: "PlainTestSupport", path: "Tests/PlainTestSupport"),

        // Fixtures/PostPreviews: saved page heads and oEmbed answers per platform, read from the
        // source tree (docs/research/post-previews.md); MessagesTests reads them too.
        .testTarget(name: "BrowserCoreTests", dependencies: ["BrowserCore", "PlainTestSupport"], exclude: ["Fixtures"]),
        // Fixtures/: store files written by earlier builds, read from the source tree (upgrade tests).
        .testTarget(name: "MessagesTests", dependencies: ["Messages", "MessagesCore", "BrowserCore", "PlainSQLite", "PlainShared", "PlainTestSupport"], exclude: ["Fixtures"]),
        // The protocol vectors and wire fixtures of docs/messages-fixtures as golden tests, read
        // from the repo; state and property tests of the protocol's rules. macOS.
        .testTarget(name: "MessagesCoreTests", dependencies: ["MessagesCore", "BrowserCore"]),
        // The countdown's state machine (docs/research/chat-timer-plan.md §13) as a pure model, its
        // invariants, and an explorer that checks them over every interleaving to a bounded depth.
        // Pure Swift, macOS; it later becomes the production reducer's oracle. Optimized even in
        // debug: the explorer visits millions of states.
        .testTarget(name: "CountdownModelTests", dependencies: ["Messages", "PlainTestSupport"], swiftSettings: [.unsafeFlags(["-O"])]),
        // People Nearby's session against a scripted radio and server, on macOS.
        .testTarget(name: "NearbyTests", dependencies: ["Nearby", "MessagesCore", "BrowserCore"]),
        // Record mapping and every sync rule against a fake transport (no iCloud), on macOS.
        .testTarget(
            name: "CloudSyncTests",
            dependencies: ["CloudSync", "Storage", "BrowserCore", "PlainSQLite"],
            swiftSettings: [.enableUpcomingFeature("MemberImportVisibility")]
        ),
        // Links, the shared favorites file, the sync and its Spotlight clear with a fake index
        // (macOS), and the widget's timeline and rendered faces (iOS simulator, xcodebuild).
        .testTarget(name: "SystemIntegrationTests", dependencies: ["PlainShared", "SystemSync", "Storage", "WidgetUI", "PlainTestSupport"]),
        // The paper texture's generator, haptics, colors and menus (macOS); ink contrast (WCAG) and
        // the paper layer (iOS simulator, xcodebuild).
        .testTarget(name: "DesignSystemTests", dependencies: ["DesignSystem", "PlainTestSupport"]),
        // The rules, the scheduler's math, and the real graph rendered offline from the shipped clips.
        // Fixtures: the haptic music's golden AHAP files, read from the source tree.
        // Listen to Page's player with a scripted voice, session and lock screen (macOS).
        .testTarget(name: "ListenTests", dependencies: ["Listen", "BrowserCore"]),
        .testTarget(name: "SoundtrackTests", dependencies: ["Soundtrack", "BrowserCore"], exclude: ["Fixtures"]),
        .testTarget(name: "FeatureUITests", dependencies: ["FeatureUI", "Storage", "BrowserCore", "DesignSystem", "BrowserImport", "Messages", "Soundtrack", "PlainTestSupport"]),
        // Import: zip, bookmark and history files (synthetic fixtures built in the tests), and the
        // merge into a database.
        .testTarget(name: "BrowserImportTests", dependencies: ["BrowserImport", "Storage", "BrowserCore", "PlainTestSupport"]),
        // Goldens and Fixtures: what is left of the step-0 oracle of the GRDB removal
        // (docs/research/own-sqlite-design.md, section 8), recorded on GRDB 7.12 and frozen: the
        // upgrade guards (schema and migration checkpoints, database files GRDB wrote) and the
        // query plans. The SQL transcripts and typed bindings retired once parity was proven.
        .testTarget(
            name: "StorageTests",
            dependencies: ["Storage", "PlainSQLite", "PlainTestSupport"],
            resources: [.copy("Goldens"), .copy("Fixtures")],
            swiftSettings: [.enableUpcomingFeature("MemberImportVisibility")]
        ),
        // The PlainSQLite contract: the backend, values, rows, records, migrator, observation,
        // concurrency stress and the fuzz findings' reproducers.
        .testTarget(
            name: "PlainSQLiteTests",
            dependencies: ["PlainSQLite", "PlainTestSupport"],
            // Values: the value and date-parser goldens GRDB 7.12 recorded in step 0, frozen.
            resources: [.copy("Values")],
            swiftSettings: [.enableUpcomingFeature("MemberImportVisibility")]
        ),
        // The bundled lists' invariants and the cookie banner rules run on macOS; the WebKit tests
        // (compiled lists, pages) run on an iOS simulator (xcodebuild).
        .testTarget(name: "ContentBlockingTests", dependencies: ["ContentBlocking", "PlainTestSupport"]),
        // The shell's chrome rules (collapse, pull to refresh, geometry) and the address bar's
        // data seam run on macOS; the UIKit pieces (address pill, toasts, popovers, per-site
        // settings clear) run on an iOS simulator (xcodebuild).
        // Messages: the Messages adapter (`MessagesServiceModel`) on the engine's in-memory preview.
        .testTarget(
            name: "ShellUITests",
            // PlainSQLite: AppTabsLoadTests puts a row the session read can't decode.
            dependencies: ["ShellUI", "FeatureUI", "BrowserCore", "DesignSystem", "Storage", "TabGalleryUI", "Messages", "MessagesCore", "PlainSQLite", "PlainShared", "WebEngine", "ContentBlocking"]
        ),
        // The gallery's geometry and flick rules run on macOS; its UIKit behavior and the 100-tab
        // scroll perf test run on an iOS simulator (xcodebuild), like the WebKit tests.
        .testTarget(name: "TabGalleryUITests", dependencies: ["TabGalleryUI", "WebEngine", "DesignSystem", "PerfSignposts", "PlainTestSupport"]),
        // The summary pipeline with a scripted model and pages (macOS); the hidden views reading
        // saved results pages and articles from a local server (iOS simulator, xcodebuild).
        .testTarget(
            name: "IntelligenceTests", dependencies: ["Intelligence", "Reader", "WebEngine", "BrowserCore"],
            resources: [.copy("Fixtures")]
        ),
        // The reader page's template and escaping (macOS); extraction and rendering on saved
        // article pages (iOS simulator, xcodebuild).
        .testTarget(name: "ReaderTests", dependencies: ["Reader", "PlainTestSupport"], resources: [.copy("Fixtures")]),
        // WebKit tests against a local HTTP server; they run on an iOS simulator (xcodebuild).
        // On macOS only the pure navigation rules run. Fixtures: the dark pages test sites.
        // ContentBlocking: the site keys of every per-site choice agree (SiteKeyAgreementTests).
        .testTarget(
            name: "WebEngineTests", dependencies: ["WebEngine", "Storage", "BrowserCore", "ContentBlocking", "PlainTestSupport"],
            resources: [.copy("Fixtures")]
        ),
    ]
)
