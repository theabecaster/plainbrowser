import Foundation

/// How far a photo, video or file on its way out has come, as one number that only grows.
extension FixedChoices {
    /// The share of a video's bar that making it smaller takes; the rest is sealing and the upload.
    /// A guess between a fast connection (where preparing is most of the wait) and a slow one.
    public static let messagesVideoPreparingShare: Double = 0.35
    /// The same for a photo: it is ready in a moment, its upload is the wait.
    public static let messagesPhotoPreparingShare: Double = 0.1
    /// The share of what follows the preparing that sealing (encrypting to a file) takes.
    public static let messagesSealingShare: Double = 0.05
    /// Where the bar stands once every byte is up: the last step is the server taking the
    /// message, and only then does the bar fill.
    public static let messagesUploadedShare: Double = 0.96
    /// The least part of a message's bar one of its items has, so a small photo beside a large
    /// video still moves it.
    public static let messagesItemLeastShare: Double = 0.05
    /// How long a picked item may take to be read before anything shows for it: a 12 MP photo takes
    /// up to 0.2 s, and a shorter wait makes the bar flicker.
    public static let messagesReadingLookDelay: Duration = .milliseconds(250)
    /// The sending bar's height. As thin as the page's load bar reads, a hair more for its track.
    public static let messagesSendingBarHeight: Double = 3
}
