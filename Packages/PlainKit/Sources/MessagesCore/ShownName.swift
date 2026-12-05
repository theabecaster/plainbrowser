import Foundation

/// The one rule for the name Messages shows for a person: the name they set (their profile), and
/// only when none came, their handle without Plain's own `plain.` namespace. Handles that start
/// with `plain` are reserved for Plain's accounts (messages-auth.md §6.4 rule 6), so the prefix is
/// never part of a person's name and never gives an avatar its initial.
public enum ShownName {
    /// The reserved namespace a Plain-assigned handle starts with.
    static let namespace = "plain."

    public static func of(name: String?, handle: String) -> String {
        if let name = name?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty { return name }
        return bare(handle)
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
        coalesce(nullif(trim(\(name)), ''), CASE WHEN length(\(handle)) > \(namespace.count) AND lower(substr(\(handle), 1, \(namespace.count))) = '\(namespace)' \
        THEN substr(\(handle), \(namespace.count + 1)) ELSE \(handle) END)
        """
    }
}
