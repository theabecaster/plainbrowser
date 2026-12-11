/// A group's photo in its Info (docs/decisions.md, "Messages: group photos").
extension Signposts {
    /// Event: the photo menu's Choose Photo, Take Photo or Remove Photo (message: which).
    public static let messagesGroupPhotoMenu: StaticString = "messages.groupPhoto.menu"
    /// Interval: a photo picked or taken, until it shows in the crop circle (decoded off the
    /// main thread).
    public static let messagesGroupPhotoLoad: StaticString = "messages.groupPhoto.load"
    /// Interval: Choose in the crop circle, until the square is made.
    public static let messagesGroupPhotoCrop: StaticString = "messages.groupPhoto.crop"
    /// Interval: the photo sent (uploaded sealed and stored) or removed, until Info shows it.
    public static let messagesGroupPhotoSet: StaticString = "messages.groupPhoto.set"
}
