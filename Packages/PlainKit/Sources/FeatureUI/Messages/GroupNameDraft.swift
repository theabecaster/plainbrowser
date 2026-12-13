import Foundation

/// Tracks the group name draft in the info sheet. Untouched, it follows the group's current title;
/// a rename is sent only after the user edited the field.
struct GroupNameDraft: Equatable {
    private(set) var text = ""
    private(set) var edited = false
    private(set) var sent: String?

    mutating func follow(_ title: String) {
        if !edited { text = title }
    }

    mutating func edit(_ new: String) {
        text = new
        edited = true
    }

    mutating func refocus() {
        sent = nil
    }

    mutating func outgoing(title: String, isGroup: Bool) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard isGroup, edited, !trimmed.isEmpty, trimmed != title, trimmed != sent else {
            return nil
        }
        sent = trimmed
        return trimmed
    }
}
