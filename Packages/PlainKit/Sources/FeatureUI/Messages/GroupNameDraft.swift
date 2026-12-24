import Foundation

/// Tracks the group name draft in the info sheet. Untouched—or once a rename is sent or reverted
/// back to the group's current title—it follows remote renames; a rename is sent only while the
/// draft differs from the current title.
struct GroupNameDraft: Equatable {
    private(set) var text = ""
    private(set) var edited = false
    private(set) var sent: String?
    private var title = ""

    mutating func follow(_ title: String) {
        self.title = title
        if text.trimmingCharacters(in: .whitespacesAndNewlines) == title { edited = false }
        if !edited { text = title }
    }

    mutating func edit(_ new: String) {
        text = new
        edited = new.trimmingCharacters(in: .whitespacesAndNewlines) != title
    }

    mutating func refocus() {
        sent = nil
        edited = text.trimmingCharacters(in: .whitespacesAndNewlines) != title
    }

    mutating func outgoing(title: String, isGroup: Bool) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard isGroup, edited, !trimmed.isEmpty, trimmed != title, trimmed != sent else {
            return nil
        }
        sent = trimmed
        edited = false
        return trimmed
    }
}
