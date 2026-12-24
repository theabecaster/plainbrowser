import Foundation

/// One cookie as it is kept on disk: the fields `HTTPCookie` needs to make it again, nothing else.
public struct SavedCookie: Codable, Sendable, Hashable {
    public var name: String
    public var value: String
    /// As `HTTPCookie.domain` gives it: a leading dot for a domain cookie, none for a host-only one.
    public var domain: String
    public var path: String
    public var isSecure: Bool
    public var isHTTPOnly: Bool
    /// `HTTPCookie.sameSitePolicy`'s raw value ("lax", "strict"), nil when the cookie has none.
    public var sameSite: String?
    /// Nil for a session cookie (no expiry).
    public var expires: Date?

    public init(
        name: String, value: String, domain: String, path: String, isSecure: Bool, isHTTPOnly: Bool, sameSite: String?,
        expires: Date? = nil
    ) {
        self.name = name
        self.value = value
        self.domain = domain
        self.path = path
        self.isSecure = isSecure
        self.isHTTPOnly = isHTTPOnly
        self.sameSite = sameSite
        self.expires = expires
    }

    /// The cookie as saved; nil for one that has expired.
    public init?(_ cookie: HTTPCookie, now: Date = Date()) {
        let expires = cookie.isSessionOnly ? nil : cookie.expiresDate
        if let expires, expires <= now { return nil }
        self.init(
            name: cookie.name, value: cookie.value, domain: cookie.domain, path: cookie.path,
            isSecure: cookie.isSecure, isHTTPOnly: cookie.isHTTPOnly, sameSite: cookie.sameSitePolicy?.rawValue,
            expires: expires
        )
    }

    public func hasExpired(at now: Date = Date()) -> Bool {
        guard let expires else { return false }
        return expires <= now
    }

    /// The cookie again: a session cookie, or one with its expiry. Nil when Foundation refuses it.
    public var cookie: HTTPCookie? {
        var properties: [HTTPCookiePropertyKey: Any] = [.name: name, .value: value, .domain: domain, .path: path]
        if let expires {
            properties[.expires] = expires
        } else {
            properties[.discard] = "TRUE"
        }
        if isSecure { properties[.secure] = "TRUE" }
        // No public constant; Foundation reads this key (the `HttpOnly` attribute's name).
        if isHTTPOnly { properties[HTTPCookiePropertyKey("HttpOnly")] = "TRUE" }
        if let sameSite { properties[.sameSitePolicy] = sameSite }
        return HTTPCookie(properties: properties)
    }

    /// What makes a cookie the same cookie: a later one with this key replaces it.
    public var key: String { "\(name)\u{1}\(domain)\u{1}\(path)" }
}

/// The cookies of one website data store, kept so a login survives iOS ending Plain in the
/// background or WebKit's network process, which holds session cookies (no expiry) in memory only
/// and writes the others to disk only now and then (docs/decisions.md, "Logins survive the app
/// being ended").
///
/// One file per store, written with `NSFileProtectionCompleteUnlessOpen`: it can be written after
/// the device locks (the save runs as the app leaves), but it is read only while the device is
/// unlocked, and a backup restored elsewhere can't read it. It is excluded from backups too.
/// Private tabs' cookies never come here.
///
/// All file work runs on this actor, never on the caller's (the main thread). `remove()` bumps
/// `epoch`, so a save that read the cookies before a Clear History and Data never writes them back.
public actor SessionCookieVault {
    public enum ReadResult: Sendable, Equatable {
        case cookies([SavedCookie])
        /// The file exists but the device is locked: read again once protected data is available.
        case unavailable
    }

    nonisolated public let fileURL: URL
    /// Bumped by `remove()`: writes that began before it are dropped.
    public private(set) var epoch = 0

    public init(fileURL: URL) {
        self.fileURL = fileURL
    }

    /// The saved cookies (none without a file or with one that does not decode).
    public func read() -> ReadResult {
        let data: Data
        do {
            data = try Data(contentsOf: fileURL)
        } catch CocoaError.fileReadNoSuchFile {
            return .cookies([])
        } catch {
            // The device is locked: the file is there, its key is not.
            if FileManager.default.fileExists(atPath: fileURL.path) { return .unavailable }
            return .cookies([])
        }
        return .cookies((try? PropertyListDecoder().decode([SavedCookie].self, from: data)) ?? [])
    }

    /// Replaces the saved cookies, unless `remove()` came after `epoch` was read; none deletes
    /// the file. False when the write failed.
    @discardableResult
    public func write(_ cookies: [SavedCookie], epoch: Int) -> Bool {
        guard epoch == self.epoch else { return false }
        guard !cookies.isEmpty else { return deleteFile() }
        do {
            let encoder = PropertyListEncoder()
            encoder.outputFormat = .binary
            let data = try encoder.encode(cookies)
            var folder = fileURL.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try folder.setResourceValues(values)
            #if os(iOS)
            try data.write(to: fileURL, options: [.atomic, .completeFileProtectionUnlessOpen])
            #else
            try data.write(to: fileURL, options: .atomic)
            #endif
            var url = fileURL
            do {
                try url.setResourceValues(values)
            } catch {
                // Never a file of cookies a backup could carry.
                _ = deleteFile()
                return false
            }
            return true
        } catch {
            return false
        }
    }

    /// Clear History and Data, or the store's profile deleted: the file goes, and any save
    /// already on its way is dropped. A file that can't be deleted is emptied instead, so no
    /// cookie in it can come back; false when neither worked.
    @discardableResult
    public func remove() -> Bool {
        epoch += 1
        if deleteFile() { return true }
        return (try? Data().write(to: fileURL, options: .atomic)) != nil
    }

    private func deleteFile() -> Bool {
        do {
            try FileManager.default.removeItem(at: fileURL)
        } catch CocoaError.fileNoSuchFile {
        } catch {
            return false
        }
        return true
    }
}
