import Foundation

// Calendar, contact and AR files a page sends (docs/decisions.md, "Calendar, contact and AR
// files"). A file past a limit here is saved as a normal download.
extension FixedChoices {
    /// The largest calendar file (`.ics`) Plain reads for the Add to Calendar sheet: one event is a
    /// few KB, and a hostile server can't make Plain read a huge file.
    public static let calendarFileMaxBytes = 1_024 * 1_024
    /// The largest contact card (`.vcf`) Plain reads for the New Contact sheet: a card with a photo
    /// is tens to hundreds of KB.
    public static let contactFileMaxBytes = 5 * 1_024 * 1_024
    /// The largest 3D model (`.usdz`) Plain opens in AR Quick Look straight from the page; most are
    /// 1 to 30 MB. Quick Look still opens a bigger one from Downloads.
    public static let arModelMaxBytes = 200 * 1_024 * 1_024
    /// The most repeats of one alert in a calendar file (VALARM REPEAT), each added as an alert of
    /// its own. Real invitations use 0 to 3.
    public static let calendarAlarmRepeatsMax = 10
    /// The most alerts one calendar file may give its event, repeats included: each is built on the
    /// main thread with the Add to Calendar sheet. Real invitations have one to three.
    public static let calendarAlarmsMax = 20
}
