import Foundation

/// The one rule for the name Messages shows for a person: the name they set (their profile), and
/// only when none came, their handle without Plain's own `plain.` namespace. Handles that start
/// with `plain` are reserved for Plain's accounts (messages-auth.md §6.4 rule 6), so the prefix is
/// never part of a person's name and never gives an avatar its initial.
public enum ShownName {
    /// The reserved namespace a Plain-assigned handle starts with.
    static let namespace = "plain."
    /// Plain's help account, by its reserved handle, and its name. Its profile came once, to the
    /// device the account had then: after Start Fresh on another its chat was titled "team"
    /// (team-report, 2026-12-29).
    static let team = (handle: "plain.team", name: "Plain Team")
    /// What counts as blank around a name: space, tab and line breaks (a profile's name keeps no
    /// other controls), the same set in Swift and SQL.
    static let blank = CharacterSet(charactersIn: " \t\n\r")

    public static func of(name: String?, handle: String) -> String {
        given(name) ?? (handle.lowercased() == team.handle ? team.name : bare(handle))
    }

    /// The name the person set, trimmed; nil when they set none (blank counts as none). Screens
    /// that write a missing name as "@username" (Add Friends) ask this, so every screen agrees on
    /// who has a name.
    public static func given(_ name: String?) -> String? {
        guard let name = name?.trimmingCharacters(in: blank), !name.isEmpty else { return nil }
        return name
    }

    /// The handle without the `plain.` namespace (the whole handle when stripping leaves nothing).
    public static func bare(_ handle: String) -> String {
        guard handle.count > namespace.count, handle.lowercased().hasPrefix(namespace) else { return handle }
        return String(handle.dropFirst(namespace.count))
    }

    /// The same rule as SQL, for lists read in one query (`name` and `handle` are column
    /// expressions). Keep it in step with `of(name:handle:)`.
    public static func sql(name: String, handle: String) -> String {
        """
        coalesce(nullif(trim(\(name), ' ' || char(9, 10, 13)), ''), CASE WHEN lower(\(handle)) = '\(team.handle)' THEN '\(team.name)' WHEN length(\(handle)) > \(namespace.count) AND lower(substr(\(handle), 1, \(namespace.count))) = '\(namespace)' \
        THEN substr(\(handle), \(namespace.count + 1)) ELSE \(handle) END)
        """
    }
}
