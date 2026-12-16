// Pure state, apart from the view: tested on macOS (FeatureUITests).

/// The Passport's leave rows' confirmations (`PassportHomeView.ask(_:)`).
enum PassportLeaveConfirmation: Equatable { case signOut, delete }

/// Which of Sign Out's and Delete Account's questions is asked, and whether its control is on the
/// screen. The question hangs on its control (on a wide screen a popover pointing at it), and a
/// control the list takes off the screen (scrolled away, the window resized) can take its question
/// down without a word: the question stays asked with nothing to answer. Such a question is not
/// up: it never blocks another (`ask` replaces it; Start Fresh asks past it and `dropStale` lets
/// it go). Nothing here takes a live question down: one whose control comes back, with no other
/// question asked meanwhile, shows again with it.
struct PassportLeaveQuestion: Equatable {
    private(set) var asked: PassportLeaveConfirmation?
    private var gone: Set<PassportLeaveConfirmation> = []

    /// The question up and answerable: asked, its control on the screen.
    var up: PassportLeaveConfirmation? { asked.flatMap { gone.contains($0) ? nil : $0 } }

    /// Asks `confirmation` unless another question is up; one asked whose control left is
    /// replaced. Whether it was asked.
    mutating func ask(_ confirmation: PassportLeaveConfirmation) -> Bool {
        guard up == nil else { return false }
        asked = confirmation
        gone.remove(confirmation)
        return true
    }

    /// Answered or cancelled.
    mutating func answered(_ confirmation: PassportLeaveConfirmation) {
        if asked == confirmation { asked = nil }
    }

    /// Another question came up (Start Fresh's, the code alert): a question whose control left
    /// is let go, so it never shows again beside that one. The one let go, if any.
    @discardableResult
    mutating func dropStale() -> PassportLeaveConfirmation? {
        guard let asked, gone.contains(asked) else { return nil }
        self.asked = nil
        return asked
    }

    mutating func shown(_ confirmation: PassportLeaveConfirmation) { gone.remove(confirmation) }
    mutating func left(_ confirmation: PassportLeaveConfirmation) { gone.insert(confirmation) }
}
