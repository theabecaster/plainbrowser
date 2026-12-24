import Foundation

// When Messages asks for notifications (docs/research/notification-permission.md). In a file of
// its own so the Messages lanes never meet in FixedChoices.swift.
extension FixedChoices {
    /// Messages asks for full notifications, never provisional ones: a provisional grant delivers
    /// quietly to Notification Center with no banner, sound or Lock Screen alert, so a friend's
    /// message would sit unseen. That fits an app whose notifications can wait; a message cannot.
    public static let notificationsProvisional = false
    /// Plain's own Turn On card shows at most once per device, after a sign-up or a sign-in: the
    /// moment Messages becomes real. Not Now is an answer and is never asked again on a timer.
    public static let notificationsStepOffers = 1
    /// The quiet line in a conversation (the second chance) shows at most once per device, after
    /// a message the person sent has left, while iOS has not asked yet.
    public static let notificationsLineOffers = 1
    /// The preview banner on the Turn On card drops in this long after the card appears: the card
    /// is read first, then the banner shows what Turn On gives.
    public static let notificationsBannerDelay: TimeInterval = 0.35
}
