import Foundation

/// The one rule for a person's name in Messages: the name they set, else their handle without
/// Plain's own `plain.` namespace. Handles that start with `plain` are reserved for Plain's
/// accounts (messages-auth.md §6.4 rule 6).
public enum ShownName {
    static let namespace = "plain."
    /// Plain's help account. Named here because a device that joins the account later may never get
    /// its profile.
    static let team = (handle: "plain.team", name: "Plain Team")
    /// The same set in Swift and SQL.
    static let blank = CharacterSet(charactersIn: " \t\n\r")

    public static func of(name: String?, handle: String) -> String {
        given(name) ?? (handle.lowercased() == team.handle ? team.name : bare(handle))
    }

    /// The name the person set, trimmed; nil when blank.
    public static func given(_ name: String?) -> String? {
        guard let name = name?.trimmingCharacters(in: blank), !name.isEmpty else { return nil }
        return name
    }

    /// The handle without the `plain.` namespace (the whole handle when stripping leaves nothing).
    public static func bare(_ handle: String) -> String {
        guard handle.count > namespace.count, handle.lowercased().hasPrefix(namespace) else { return handle }
        return String(handle.dropFirst(namespace.count))
    }

    /// The same rule as SQL. Keep it in step with `of(name:handle:)`.
    public static func sql(name: String, handle: String) -> String {
        """
        coalesce(nullif(trim(\(name), ' ' || char(9, 10, 13)), ''), CASE WHEN lower(\(handle)) = '\(team.handle)' THEN '\(team.name)' WHEN length(\(handle)) > \(namespace.count) AND lower(substr(\(handle), 1, \(namespace.count))) = '\(namespace)' \
        THEN substr(\(handle), \(namespace.count + 1)) ELSE \(handle) END)
        """
    }
}
