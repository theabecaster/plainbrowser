@testable import BrowserCore
import Foundation
import Testing

/// Calendar files for the Add to Calendar sheet (docs/decisions.md, "Calendar, contact and AR files").
@Suite struct CalendarFileTests {
    private func file(_ event: String, header: String = "") -> Data {
        Data("BEGIN:VCALENDAR\r\nVERSION:2.0\r\nPRODID:-//Plain//Test//EN\r\n\(header)BEGIN:VEVENT\r\n\(event)END:VEVENT\r\nEND:VCALENDAR\r\n".utf8)
    }

    private func date(_ string: String) -> Date {
        ISO8601DateFormatter().date(from: string)!
    }

    /// A repeat rule for an event on Tuesday, December 8, 2026 at 10:00 UTC.
    private func rule(_ raw: String) -> CalendarEventDraft.Recurrence? {
        CalendarFile.recurrence(raw, start: date("2026-12-08T10:00:00Z"), isAllDay: false, zone: TimeZone(identifier: "UTC"))
    }

    private func alarms(_ count: Int, _ body: String = "TRIGGER:-PT1M\r\n") -> String {
        String(repeating: "BEGIN:VALARM\r\nACTION:DISPLAY\r\n\(body)END:VALARM\r\n", count: count)
    }

    private let start = "DTSTART:20261210T150000Z\r\n"

    @Test func aTimedEventInAZone() throws {
        let data = file("""
            UID:1@plain\r
            SUMMARY:Design review\\, round 2\r
            DTSTART;TZID=America/New_York:20261210T100000\r
            DTEND;TZID=America/New_York:20261210T113000\r
            LOCATION:1 Infinite Loop\\nCupertino\r
            DESCRIPTION:Bring the\r
              sheets\r
            URL:https://example.com/review\r

            """)
        let event = try #require(CalendarFile.event(from: data))
        #expect(event.title == "Design review, round 2")
        #expect(event.start == date("2026-12-10T15:00:00Z"))
        #expect(event.end == date("2026-12-10T16:30:00Z"))
        #expect(!event.isAllDay)
        #expect(event.timeZone?.identifier == "America/New_York")
        #expect(event.location == "1 Infinite Loop\nCupertino")
        // A folded line continues after its one space.
        #expect(event.notes == "Bring the sheets")
        #expect(event.url == URL(string: "https://example.com/review"))
        #expect(event.recurrence == nil)
        #expect(event.alarmOffsets.isEmpty)
    }

    @Test func utcTimesShowInTheDevicesZone() throws {
        let event = try #require(CalendarFile.event(from: file("DTSTART:20261210T150000Z\r\nDURATION:PT45M\r\nSUMMARY:Call\r\n")))
        #expect(event.start == date("2026-12-10T15:00:00Z"))
        #expect(event.end == date("2026-12-10T15:45:00Z"))
        #expect(event.timeZone == nil)
        // A repeating one keeps UTC: every repeat is the moment the file means.
        let daily = try #require(CalendarFile.event(from: file("DTSTART:20261210T150000Z\r\nRRULE:FREQ=DAILY\r\nSUMMARY:Call\r\n")))
        #expect(daily.timeZone?.secondsFromGMT() == 0)
    }

    /// A day is a calendar day in the event's zone: across the spring change it is 23 hours.
    @Test func aDayLongDurationCrossesDaylightSaving() throws {
        let event = try #require(CalendarFile.event(from: file("DTSTART;TZID=America/New_York:20270313T120000\r\nDURATION:P1D\r\nSUMMARY:Trip\r\n")))
        #expect(event.end == date("2027-03-14T16:00:00Z"))
        #expect(event.end.timeIntervalSince(event.start) == 23 * 3_600)
    }

    /// "1 day before" a single event is the same clock time the day before, across daylight saving.
    @Test func aDayBeforeAlertKeepsTheClockTime() throws {
        let data = file("DTSTART;TZID=America/New_York:20270314T120000\r\nDURATION:PT1H\r\nBEGIN:VALARM\r\nTRIGGER:-P1D\r\nEND:VALARM\r\n")
        let event = try #require(CalendarFile.event(from: data))
        // March 13 at noon EST is 23 hours before March 14 at noon EDT.
        #expect(event.alarmOffsets == [-23 * 3_600])
    }

    /// An alert that repeats is each of its alerts; one that repeats without end is not shown.
    @Test func aRepeatedAlertIsEachOfItsAlerts() throws {
        let alarm = "BEGIN:VALARM\r\nTRIGGER:-PT15M\r\nREPEAT:2\r\nDURATION:PT5M\r\nEND:VALARM\r\n"
        let event = try #require(CalendarFile.event(from: file("DTSTART:20261210T150000Z\r\n" + alarm)))
        #expect(event.alarmOffsets == [-900, -600, -300])
        let many = "BEGIN:VALARM\r\nTRIGGER:-PT15M\r\nREPEAT:500\r\nDURATION:PT1M\r\nEND:VALARM\r\n"
        #expect(CalendarFile.event(from: file("DTSTART:20261210T150000Z\r\n" + many)) == nil)
        let noStep = "BEGIN:VALARM\r\nTRIGGER:-PT15M\r\nREPEAT:2\r\nEND:VALARM\r\n"
        #expect(CalendarFile.event(from: file("DTSTART:20261210T150000Z\r\n" + noStep)) == nil)
    }

    /// An alert at a set moment stays one alert at that moment, also on a repeating event.
    @Test func anAlertAtAMomentStaysAtThatMoment() throws {
        let data = file("DTSTART:20261210T150000Z\r\nRRULE:FREQ=DAILY\r\nBEGIN:VALARM\r\nTRIGGER;VALUE=DATE-TIME:20261210T140000Z\r\nEND:VALARM\r\n")
        let event = try #require(CalendarFile.event(from: data))
        #expect(event.alarmOffsets.isEmpty)
        #expect(event.alarmDates == [date("2026-12-10T14:00:00Z")])
    }

    /// Every second week on two days: the week's first day decides the dates, and EventKit's
    /// rule can't be given one, so the file is not shown.
    @Test func aFortnightlyRuleOnTwoDaysIsNotGuessed() {
        #expect(rule("FREQ=WEEKLY;INTERVAL=2;BYDAY=TU,SU;WKST=SU") == nil)
        #expect(rule("FREQ=WEEKLY;INTERVAL=2;BYDAY=TU") != nil)
        // Every second Monday from a Tuesday: which Monday first depends on the week's start.
        #expect(rule("FREQ=WEEKLY;INTERVAL=2;BYDAY=MO;WKST=MO") == nil)
        #expect(rule("FREQ=WEEKLY;BYDAY=TU,SU;WKST=SU") != nil)
        // A day named again and again is one day: the sheet never builds more than seven.
        let repeated = "FREQ=WEEKLY;BYDAY=" + Array(repeating: "TU", count: 100_000).joined(separator: ",")
        #expect(rule(repeated)?.weekdays == [3])
    }

    @Test func anAllDayEventEndsOnItsLastDay() throws {
        let event = try #require(CalendarFile.event(from: file("DTSTART;VALUE=DATE:20261224\r\nDTEND;VALUE=DATE:20261226\r\nSUMMARY:Holidays\r\n")))
        #expect(event.isAllDay)
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        #expect(calendar.dateComponents([.year, .month, .day], from: event.start) == DateComponents(year: 2026, month: 12, day: 24))
        #expect(calendar.dateComponents([.year, .month, .day], from: event.end) == DateComponents(year: 2026, month: 12, day: 25))
        // A date with no end lasts the day.
        let one = try #require(CalendarFile.event(from: file("DTSTART;VALUE=DATE:20261224\r\n")))
        #expect(calendar.isDate(one.start, inSameDayAs: one.end))
    }

    @Test func alertsAndSimpleRepeats() throws {
        let data = file("""
            DTSTART;TZID=Europe/Paris:20261207T090000\r
            DTEND;TZID=Europe/Paris:20261207T100000\r
            RRULE:FREQ=WEEKLY;INTERVAL=2;BYDAY=MO;UNTIL=20270301T000000Z;WKST=MO\r
            BEGIN:VALARM\r
            ACTION:DISPLAY\r
            TRIGGER:-PT15M\r
            END:VALARM\r
            BEGIN:VALARM\r
            TRIGGER;RELATED=END:PT0S\r
            END:VALARM\r

            """)
        let event = try #require(CalendarFile.event(from: data))
        let rule = try #require(event.recurrence)
        #expect(rule.frequency == .weekly)
        #expect(rule.interval == 2)
        #expect(rule.weekdays == [2])
        #expect(rule.end == .until(date("2027-03-01T00:00:00Z")))
        #expect(event.alarmOffsets == [-900, 3600])
    }

    @Test func outlooksZoneNamesAndMozillasPaths() {
        #expect(CalendarFile.timeZone(named: "Pacific Standard Time")?.identifier == "America/Los_Angeles")
        #expect(CalendarFile.timeZone(named: "\"W. Europe Standard Time\"")?.identifier == "Europe/Berlin")
        #expect(CalendarFile.timeZone(named: "/mozilla.org/20050126_1/America/New_York")?.identifier == "America/New_York")
        #expect(CalendarFile.timeZone(named: "Somewhere Standard Time") == nil)
    }

    @Test func durations() {
        #expect(CalendarFile.duration("PT1H30M") == 5400)
        #expect(CalendarFile.duration("-P1D") == -86_400)
        #expect(CalendarFile.duration("P2W") == 1_209_600)
        #expect(CalendarFile.duration("P1DT2H") == 93_600)
        #expect(CalendarFile.duration("PT") == nil)
        #expect(CalendarFile.duration("1H") == nil)
        // A number no duration has is refused, never overflowed.
        #expect(CalendarFile.duration("P9223372036854775807W") == nil)
        #expect(CalendarFile.duration("P36600D") != nil)
        #expect(CalendarFile.duration("P1H") == nil)
    }

    /// Anything the sheet could not show faithfully goes to Downloads whole instead.
    @Test func filesTheSheetCannotShowWholeAreRefused() {
        let event = "DTSTART:20261210T150000Z\r\n"
        // No event, two events.
        #expect(CalendarFile.event(from: Data("BEGIN:VCALENDAR\r\nEND:VCALENDAR\r\n".utf8)) == nil)
        let two = "BEGIN:VCALENDAR\r\nBEGIN:VEVENT\r\n\(event)END:VEVENT\r\nBEGIN:VEVENT\r\n\(event)END:VEVENT\r\nEND:VCALENDAR\r\n"
        #expect(CalendarFile.event(from: Data(two.utf8)) == nil)
        // A cancellation, a cancelled event.
        #expect(CalendarFile.event(from: file(event, header: "METHOD:CANCEL\r\n")) == nil)
        #expect(CalendarFile.event(from: file(event + "STATUS:CANCELLED\r\n")) == nil)
        // Repeats EventKit's simple rules can't say, exceptions and extra dates.
        #expect(CalendarFile.event(from: file(event + "RRULE:FREQ=MONTHLY;BYDAY=2TU\r\n")) == nil)
        #expect(CalendarFile.event(from: file(event + "RRULE:FREQ=MONTHLY;BYMONTHDAY=-1\r\n")) == nil)
        #expect(CalendarFile.event(from: file(event + "RRULE:FREQ=WEEKLY\r\nEXDATE:20261217T150000Z\r\n")) == nil)
        #expect(CalendarFile.event(from: file(event + "RDATE:20261217T150000Z\r\n")) == nil)
        // A zone Plain can't name, a start that isn't a date, no start.
        #expect(CalendarFile.event(from: file("DTSTART;TZID=Mars/Olympus:20261210T100000\r\n")) == nil)
        #expect(CalendarFile.event(from: file("DTSTART:tomorrow\r\n")) == nil)
        #expect(CalendarFile.event(from: file("SUMMARY:No start\r\n")) == nil)
        // Not a calendar at all.
        #expect(CalendarFile.event(from: Data("<html>Not found</html>".utf8)) == nil)
        // Bigger than any one event's file.
        #expect(CalendarFile.event(from: Data(count: FixedChoices.calendarFileMaxBytes + 1)) == nil)
    }

    @Test func aWeeklyRuleNamesItsDaysOnlyWhenWeekly() {
        #expect(rule("FREQ=DAILY;BYDAY=MO") == nil)
        #expect(rule("FREQ=DAILY;COUNT=5")?.end == .count(5))
        #expect(rule("FREQ=YEARLY;COUNT=2;UNTIL=20270101") == nil)
        #expect(rule("FREQ=HOURLY") == nil)
    }

    // MARK: Files that are not shown (they go to Downloads)

    /// Too many alerts, even within the size limit: never built on the main thread.
    @Test func tooManyAlertsAreNotShown() {
        #expect(CalendarFile.event(from: file(start + alarms(FixedChoices.calendarAlarmsMax))) != nil)
        #expect(CalendarFile.event(from: file(start + alarms(FixedChoices.calendarAlarmsMax + 1))) == nil)
        // Repeats count too: 10 alerts that repeat twice each are 30.
        #expect(CalendarFile.event(from: file(start + alarms(10, "TRIGGER:-PT15M\r\nREPEAT:2\r\nDURATION:PT1M\r\n"))) == nil)
        // The case a reviewer built: thousands of repeating alerts in one file.
        #expect(CalendarFile.event(from: file(start + alarms(10_000, "TRIGGER:-PT1M\r\nREPEAT:10\r\nDURATION:PT1S\r\n"))) == nil)
    }

    /// A date that doesn't exist never rolls over into one that does.
    @Test func invalidDatesAreNotShown() {
        #expect(CalendarFile.event(from: file("DTSTART;VALUE=DATE:20260230\r\n")) == nil)
        #expect(CalendarFile.event(from: file("DTSTART:20261210T250000Z\r\n")) == nil)
        #expect(CalendarFile.event(from: file("DTSTART:20261345T120000Z\r\n")) == nil)
        #expect(CalendarFile.event(from: file("DTSTART:20261210T126100Z\r\n")) == nil)
        // A time daylight saving skips (2:30 on March 14, 2027 in New York).
        #expect(CalendarFile.event(from: file("DTSTART;TZID=America/New_York:20270314T023000\r\n")) == nil)
        #expect(CalendarFile.event(from: file("DTSTART;VALUE=DATE:20280229\r\n")) != nil)
    }

    /// An end before the start is a broken file, not a shorter event.
    @Test func anEndBeforeTheStartIsNotShown() {
        #expect(CalendarFile.event(from: file(start + "DTEND:20261209T120000Z\r\n")) == nil)
        #expect(CalendarFile.event(from: file(start + "DURATION:-PT1H\r\n")) == nil)
        #expect(CalendarFile.event(from: file(start + "DTEND:20261210T150000Z\r\n")) != nil)
    }

    /// The file's own zone definition must agree with the system's zone of that name.
    @Test func aZoneTheFileDefinesDifferentlyIsNotShown() {
        let newYork = """
            BEGIN:VTIMEZONE\r\nTZID:America/New_York\r\n\
            BEGIN:STANDARD\r\nDTSTART:19701101T020000\r\nRRULE:FREQ=YEARLY;BYMONTH=11;BYDAY=1SU\r\n\
            TZOFFSETFROM:-0400\r\nTZOFFSETTO:-0500\r\nEND:STANDARD\r\n\
            BEGIN:DAYLIGHT\r\nDTSTART:19700308T020000\r\nRRULE:FREQ=YEARLY;BYMONTH=3;BYDAY=2SU\r\n\
            TZOFFSETFROM:-0500\r\nTZOFFSETTO:-0400\r\nEND:DAYLIGHT\r\n\
            END:VTIMEZONE\r\n
            """
        let event = "DTSTART;TZID=America/New_York:20261210T120000\r\n"
        #expect(CalendarFile.event(from: file(event, header: newYork)) != nil)
        // The same name with a fixed +02:00: 10:00 UTC in the file, 17:00 UTC by the system's rules.
        let fixed = "BEGIN:VTIMEZONE\r\nTZID:America/New_York\r\nBEGIN:STANDARD\r\nDTSTART:19700101T000000\r\nTZOFFSETFROM:+0200\r\nTZOFFSETTO:+0200\r\nEND:STANDARD\r\nEND:VTIMEZONE\r\n"
        #expect(CalendarFile.event(from: file(event, header: fixed)) == nil)
        // "EST" with daylight saving in the file; the system's EST has none.
        let est = newYork.replacingOccurrences(of: "TZID:America/New_York", with: "TZID:EST")
        #expect(CalendarFile.event(from: file("DTSTART;TZID=EST:20260715T100000\r\n", header: est)) == nil)
        // A zone without daylight saving, written with a same-offset DAYLIGHT part, as Outlook does.
        let tokyo = "BEGIN:VTIMEZONE\r\nTZID:Tokyo Standard Time\r\nBEGIN:STANDARD\r\nDTSTART:16010101T000000\r\nTZOFFSETFROM:+0900\r\nTZOFFSETTO:+0900\r\nEND:STANDARD\r\nBEGIN:DAYLIGHT\r\nDTSTART:16010101T000000\r\nTZOFFSETFROM:+0900\r\nTZOFFSETTO:+0900\r\nEND:DAYLIGHT\r\nEND:VTIMEZONE\r\n"
        #expect(CalendarFile.event(from: file("DTSTART;TZID=Tokyo Standard Time:20261210T120000\r\n", header: tokyo)) != nil)
        // Brazil's daylight time ended in 2019: a past DAYLIGHT part doesn't make it one now.
        let saoPaulo = "BEGIN:VTIMEZONE\r\nTZID:America/Sao_Paulo\r\nBEGIN:DAYLIGHT\r\nDTSTART:20181104T000000\r\nTZOFFSETFROM:-0300\r\nTZOFFSETTO:-0200\r\nEND:DAYLIGHT\r\nBEGIN:STANDARD\r\nDTSTART:20190217T000000\r\nTZOFFSETFROM:-0200\r\nTZOFFSETTO:-0300\r\nEND:STANDARD\r\nEND:VTIMEZONE\r\n"
        #expect(CalendarFile.event(from: file("DTSTART;TZID=America/Sao_Paulo:20261210T100000\r\n", header: saoPaulo)) != nil)
        // No definition in the file: the known name is trusted, as before.
        #expect(CalendarFile.event(from: file(event)) != nil)
    }

    /// A quoted parameter value can't smuggle in a second TZID.
    @Test func aQuotedParameterStaysOneParameter() throws {
        let event = try #require(CalendarFile.event(from: file("DTSTART;TZID=America/New_York;X-NOTE=\"a;TZID=UTC\":20261210T090000\r\n")))
        #expect(event.timeZone?.identifier == "America/New_York")
        #expect(CalendarFile.event(from: file("DTSTART;TZID=America/New_York;TZID=UTC:20261210T090000\r\n")) == nil)
    }

    @Test func repliesCountersAndBrokenFilesAreNotShown() {
        #expect(CalendarFile.event(from: file(start, header: "METHOD:REPLY\r\n")) == nil)
        #expect(CalendarFile.event(from: file(start, header: "METHOD:REQUEST\r\n")) != nil)
        // Two repeat rules, or a component closed out of order.
        #expect(CalendarFile.event(from: file(start + "RRULE:FREQ=DAILY\r\nRRULE:FREQ=WEEKLY\r\n")) == nil)
        #expect(CalendarFile.event(from: file(start + "BEGIN:VALARM\r\nTRIGGER:-PT1M\r\nEND:VEVENT\r\n")) == nil)
        // An alert whose trigger can't be read.
        #expect(CalendarFile.event(from: file(start + alarms(1, "TRIGGER:soon\r\n"))) == nil)
        // A line that can't be read: it could have been the end or an exception.
        #expect(CalendarFile.event(from: file(start + "DTEND;TZID=Europe/London;TZID=America/New_York:20261210T120000\r\n")) == nil)
        #expect(CalendarFile.event(from: file(start + "garbage without a colon\r\n")) == nil)
        // An UNTIL that is a date on a timed event.
        #expect(CalendarFile.event(from: file(start + "RRULE:FREQ=DAILY;UNTIL=20261215\r\n")) == nil)
    }

    /// A file cut short, a TZID after the zone's parts, an end and a length both.
    @Test func cutShortOrContradictoryFilesAreNotShown() {
        let cut = "BEGIN:VCALENDAR\r\nVERSION:2.0\r\nBEGIN:VEVENT\r\nSUMMARY:Dentist\r\nDTSTART:20261210T140000Z\r\nDTEND:20261210T150000Z\r\n"
        #expect(CalendarFile.event(from: Data(cut.utf8)) == nil)
        let late = "BEGIN:VTIMEZONE\r\nBEGIN:STANDARD\r\nDTSTART:19700101T000000\r\nTZOFFSETFROM:+0900\r\nTZOFFSETTO:+0900\r\nEND:STANDARD\r\nTZID:America/New_York\r\nEND:VTIMEZONE\r\n"
        #expect(CalendarFile.event(from: file("DTSTART;TZID=America/New_York:20261210T100000\r\n", header: late)) == nil)
        #expect(CalendarFile.event(from: file(start + "DTEND:20261210T170000Z\r\nDURATION:PT1H\r\n")) == nil)
        #expect(CalendarFile.event(from: file("DTSTART;VALUE=DATE:20261210\r\nDURATION:P1DT2H\r\n")) == nil)
        #expect(CalendarFile.event(from: file("DTSTART;VALUE=DATE:20261210\r\nDURATION:P2D\r\n")) != nil)
        #expect(rule("FREQ=WEEKLY;BYDAY=") == nil)
    }

    @Test func durationsFollowTheGrammar() {
        #expect(CalendarFile.duration("P1W1W") == nil)
        #expect(CalendarFile.duration("P1WT1H") == nil)
        #expect(CalendarFile.duration("PT1H1D") == nil)
        #expect(CalendarFile.duration("P1D") == 86_400)
        #expect(CalendarFile.duration("P1DT") == nil)
        #expect(CalendarFile.duration("P999999999W") == nil)
    }

    /// An all-day event's "an hour before the end" is 23:00 on its day, not a second earlier.
    @Test func anAllDayEndAlertCountsFromTheFilesEnd() throws {
        let event = try #require(CalendarFile.event(from: file(
            "DTSTART;VALUE=DATE:20261210\r\nDTEND;VALUE=DATE:20261211\r\n" + alarms(1, "TRIGGER;RELATED=END:-PT1H\r\n")
        )))
        #expect(event.alarmOffsets == [23 * 3_600])
    }

    /// An email alert can't be a Calendar alert: it is left out, the event is the same.
    @Test func anEmailAlertIsLeftOut() throws {
        let email = "BEGIN:VALARM\r\nACTION:EMAIL\r\nTRIGGER:-PT1H\r\nATTENDEE:mailto:a@example.com\r\nEND:VALARM\r\n"
        let event = try #require(CalendarFile.event(from: file(start + email + alarms(1))))
        #expect(event.alarmOffsets == [-60])
    }
}
