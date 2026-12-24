import BrowserCore
import Foundation
import PlainSQLite
import Synchronization

/// Choices remembered per site, never configured (AGENTS.md, "Opinionated and simple"): the
/// answer to each permission prompt, the desktop or mobile choice from the page menu, and the
/// sites where content blocking is off, and each site's page appearance.
///
/// Values are plain strings: the engine's types (`SitePermission`, `ContentMode`) live above
/// Storage, and adapters in the shell map them. A site is whatever key the caller uses (an origin
/// for permissions, a host without `www.` for the others).
extension AppDatabase {
    // MARK: Permissions

    /// The remembered answer for `permission` on `site`, or nil when the user was never asked.
    public func sitePermission(_ permission: String, forSite site: String) async throws -> Bool? {
        try await writer.read { db in
            try Bool.fetchOne(
                db, sql: "SELECT allowed FROM \(Schema.sitePermission) WHERE site = ? AND permission = ?",
                arguments: [site, permission]
            )
        }
    }

    /// Every remembered answer for `site`, permission to answer (Site Settings' rows).
    public func sitePermissions(forSite site: String) async throws -> [String: Bool] {
        try await writer.read { db in
            let rows = try Row.fetchAll(
                db, sql: "SELECT permission, allowed FROM \(Schema.sitePermission) WHERE site = ?", arguments: [site]
            )
            var answers: [String: Bool] = [:]
            for row in rows {
                let permission: String = row["permission"]
                let allowed: Bool = row["allowed"]
                answers[permission] = allowed
            }
            return answers
        }
    }

    public func setSitePermission(_ allowed: Bool, _ permission: String, forSite site: String) async throws {
        try await setSitePermissions(allowed, [permission], forSite: site)
    }

    /// Remembers one answer for `permissions` on `site`, in one transaction. `ifNotClearedSince`:
    /// the `sitePermissionClears` count read as the prompt went up. Checked inside the write, so
    /// an answer given before Clear History and Data deleted the rows is dropped even when its
    /// write reaches the database after the delete (it is never remembered past the clear).
    public func setSitePermissions(
        _ allowed: Bool, _ permissions: [String], forSite site: String, ifNotClearedSince clears: Int? = nil
    ) async throws {
        try await writer.write { [self] db in
            if let clears, self.permissionClears.withLock({ $0 }) != clears { return }
            let insert = try db.cachedStatement(sql: """
                INSERT INTO \(Schema.sitePermission) (site, permission, allowed) VALUES (?, ?, ?)
                ON CONFLICT(site, permission) DO UPDATE SET allowed = excluded.allowed
                """)
            for permission in permissions {
                try insert.execute(arguments: [site, permission, allowed])
            }
        }
    }

    /// How many times the stored permission answers were cleared since the database opened. Read
    /// as a permission prompt goes up, and handed to `setSitePermissions(_:_:forSite:ifNotClearedSince:)`.
    public var sitePermissionClears: Int { permissionClears.withLock { $0 } }

    // MARK: Desktop or mobile site

    /// Every remembered choice, site to mode. Read once at launch: the engine asks on every
    /// navigation start, so the shell answers from memory.
    public func siteContentModes() async throws -> [String: String] {
        try await writer.read { db in
            var modes: [String: String] = [:]
            for row in try Row.fetchAll(db, sql: "SELECT site, mode FROM \(Schema.siteContentMode)") {
                modes[row["site"]] = row["mode"]
            }
            return modes
        }
    }

    /// Remembers `mode` for `site`; nil forgets it (the site follows the automatic choice again).
    public func setSiteContentMode(_ mode: String?, forSite site: String) async throws {
        try await writer.write { db in
            if let mode {
                try db.execute(
                    sql: """
                    INSERT INTO \(Schema.siteContentMode) (site, mode) VALUES (?, ?)
                    ON CONFLICT(site) DO UPDATE SET mode = excluded.mode
                    """,
                    arguments: [site, mode]
                )
            } else {
                try db.execute(sql: "DELETE FROM \(Schema.siteContentMode) WHERE site = ?", arguments: [site])
            }
        }
    }

    // MARK: Page zoom

    /// Every remembered page zoom, site to zoom (1 is 100%). Read once at launch: the engine applies
    /// it at every page commit, so the shell answers from memory.
    public func sitePageZooms() async throws -> [String: Double] {
        try await writer.read { db in
            var zooms: [String: Double] = [:]
            for row in try Row.fetchAll(db, sql: "SELECT site, zoom FROM \(Schema.sitePageZoom)") {
                zooms[row["site"]] = row["zoom"]
            }
            return zooms
        }
    }

    /// Remembers `zoom` for `site`; nil forgets it (the site is back at 100%).
    public func setSitePageZoom(_ zoom: Double?, forSite site: String) async throws {
        try await writer.write { db in
            if let zoom {
                try db.execute(
                    sql: """
                    INSERT INTO \(Schema.sitePageZoom) (site, zoom) VALUES (?, ?)
                    ON CONFLICT(site) DO UPDATE SET zoom = excluded.zoom
                    """,
                    arguments: [site, zoom]
                )
            } else {
                try db.execute(sql: "DELETE FROM \(Schema.sitePageZoom) WHERE site = ?", arguments: [site])
            }
        }
    }

    // MARK: Blocking off per site

    public func blockingAllowList() async throws -> Set<String> {
        try await writer.read { db in
            try Set(String.fetchAll(db, sql: "SELECT site FROM \(Schema.blockingAllowList)"))
        }
    }

    /// Replaces the whole list in one transaction. The list is small (sites the user turned
    /// blocking off on), and the content blocker saves it whole after each change.
    public func saveBlockingAllowList(_ sites: Set<String>) async throws {
        try await writer.write { db in
            try db.execute(sql: "DELETE FROM \(Schema.blockingAllowList)")
            let insert = try db.cachedStatement(sql: "INSERT INTO \(Schema.blockingAllowList) (site) VALUES (?)")
            for site in sites {
                try insert.execute(arguments: [site])
            }
        }
    }

    // MARK: Pages opened anyway

    /// The sites where the user chose Open Anyway on a page Plain's lists blocked. A small set
    /// (one line per site in the settings table, so no new table), read once at launch.
    public func openedBlockedPages() async throws -> Set<String> {
        try await writer.read { db in
            let raw = try String.fetchOne(
                db, sql: "SELECT value FROM \(Schema.setting) WHERE key = ?",
                arguments: [SettingKey.openedBlockedPages.rawValue]
            )
            return Set((raw ?? "").split(separator: "\n").map(String.init))
        }
    }

    /// Replaces the whole set; the content blocker saves it whole after each change.
    public func saveOpenedBlockedPages(_ sites: Set<String>) async throws {
        try await writer.write { db in
            try db.execute(
                sql: "INSERT INTO \(Schema.setting) (key, value) VALUES (?, ?) ON CONFLICT(key) DO UPDATE SET value = excluded.value",
                arguments: [SettingKey.openedBlockedPages.rawValue, sites.sorted().joined(separator: "\n")]
            )
        }
    }

    // MARK: Pop-ups allowed per site

    /// The sites the user let open pop-ups by themselves (Site Settings' Pop-ups). A small set,
    /// one line per site in the settings table like the pages opened anyway, read once at launch.
    public func popupsAllowedSites() async throws -> Set<String> {
        try await writer.read { db in
            let raw = try String.fetchOne(
                db, sql: "SELECT value FROM \(Schema.setting) WHERE key = ?",
                arguments: [SettingKey.popupsAllowedSites.rawValue]
            )
            return Set((raw ?? "").split(separator: "\n").map(String.init))
        }
    }

    /// Replaces the whole set (empty after Clear History and Data).
    public func savePopupsAllowedSites(_ sites: Set<String>) async throws {
        try await writer.write { db in
            try db.execute(
                sql: "INSERT INTO \(Schema.setting) (key, value) VALUES (?, ?) ON CONFLICT(key) DO UPDATE SET value = excluded.value",
                arguments: [SettingKey.popupsAllowedSites.rawValue, sites.sorted().joined(separator: "\n")]
            )
        }
    }

    // MARK: Page appearance per site

    /// Each site's own page appearance. Read once at launch: the engine builds each page's script
    /// from them, so the shell answers from memory.
    public func sitePageAppearances() async throws -> [String: PageAppearance] {
        try await writer.read { db in
            var sites: [String: PageAppearance] = [:]
            for row in try Row.fetchAll(db, sql: "SELECT site, appearance FROM \(Schema.sitePageAppearance)") {
                if let appearance = PageAppearance(rawValue: row["appearance"]) { sites[row["site"]] = appearance }
            }
            return sites
        }
    }

    /// Sets `site`'s own page appearance, or clears it (nil: the site follows the default).
    public func setPageAppearance(_ appearance: PageAppearance?, forSite site: String) async throws {
        try await writer.write { db in
            if let appearance {
                try db.execute(
                    sql: """
                        INSERT INTO \(Schema.sitePageAppearance) (site, appearance) VALUES (?, ?)
                        ON CONFLICT(site) DO UPDATE SET appearance = excluded.appearance
                        """,
                    arguments: [site, appearance.rawValue]
                )
            } else {
                try db.execute(sql: "DELETE FROM \(Schema.sitePageAppearance) WHERE site = ?", arguments: [site])
            }
        }
    }

    // MARK: Cookie banners off per site

    /// The sites where the user turned cookie banner handling off. Read once at launch: every
    /// page's first message is answered from memory.
    public func cookieBannersOffSites() async throws -> Set<String> {
        try await writer.read { db in
            try Set(String.fetchAll(db, sql: "SELECT site FROM \(Schema.cookieBannersOff)"))
        }
    }

    /// Turns cookie banner handling off for `site` (true) or back on (false).
    public func setCookieBannersOff(_ off: Bool, forSite site: String) async throws {
        try await writer.write { db in
            if off {
                try db.execute(
                    sql: "INSERT INTO \(Schema.cookieBannersOff) (site) VALUES (?) ON CONFLICT(site) DO NOTHING",
                    arguments: [site]
                )
            } else {
                try db.execute(sql: "DELETE FROM \(Schema.cookieBannersOff) WHERE site = ?", arguments: [site])
            }
        }
    }

    // MARK: Clearing

    /// Forgets every choice of `kinds` for every site, in one transaction (Clear History and Data
    /// clears them all; docs/privacy.md). The default page appearance is a setting, not a site's
    /// choice, and stays.
    // MARK: Hidden items per site

    /// Every site's hidden items (Hide Distracting Items): its selectors in the order they were
    /// hidden, and when the site's list last changed (seconds since 1970). Read once at launch.
    public func siteHiddenItems() async throws -> [String: (selectors: [String], changed: Double)] {
        try await writer.read { db in
            var sites: [String: (selectors: [String], changed: Double)] = [:]
            for row in try Row.fetchAll(db, sql: "SELECT site, selectors, changed FROM \(Schema.siteHiddenItems)") {
                let text: String = row["selectors"]
                guard let selectors = try? JSONDecoder().decode([String].self, from: Data(text.utf8)) else { continue }
                sites[row["site"]] = (selectors, row["changed"])
            }
            return sites
        }
    }

    /// Replaces `site`'s hidden items; an empty list forgets the site (Show Hidden Items).
    public func setSiteHiddenItems(_ selectors: [String], forSite site: String, changed: Double) async throws {
        try await writer.write { db in
            if selectors.isEmpty {
                try db.execute(sql: "DELETE FROM \(Schema.siteHiddenItems) WHERE site = ?", arguments: [site])
                return
            }
            let text = String(decoding: try JSONEncoder().encode(selectors), as: UTF8.self)
            try db.execute(
                sql: """
                    INSERT INTO \(Schema.siteHiddenItems) (site, selectors, changed) VALUES (?, ?, ?)
                    ON CONFLICT(site) DO UPDATE SET selectors = excluded.selectors, changed = excluded.changed
                    """,
                arguments: [site, text, changed]
            )
        }
    }

    public func clearSiteSettings(_ kinds: [SiteSetting] = SiteSetting.allCases) async throws {
        try await writer.write { [self] db in
            for kind in kinds {
                try db.execute(sql: "DELETE FROM \(kind.table)")
            }
            // Counted as the delete commits, on the writer: every permission write after it in
            // the writer's order sees the new count.
            if kinds.contains(.permissions) {
                db.afterNextTransaction { _ in self.permissionClears.withLock { $0 += 1 } }
            }
        }
    }
}

/// One kind of per-site choice, for clearing (Clear History and Data).
public enum SiteSetting: Sendable, CaseIterable {
    case permissions
    case contentModes
    case pageZooms
    case blockingAllowList
    case pageAppearances
    case cookieBannersOff
    case hiddenItems

    var table: String {
        switch self {
        case .permissions: Schema.sitePermission
        case .contentModes: Schema.siteContentMode
        case .pageZooms: Schema.sitePageZoom
        case .blockingAllowList: Schema.blockingAllowList
        case .pageAppearances: Schema.sitePageAppearance
        case .cookieBannersOff: Schema.cookieBannersOff
        case .hiddenItems: Schema.siteHiddenItems
        }
    }
}
