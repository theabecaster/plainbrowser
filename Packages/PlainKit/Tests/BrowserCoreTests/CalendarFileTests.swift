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
        #expect(CalendarFile.recurrence("FREQ=WEEKLY;INTERVAL=2;BYDAY=TU,SU;WKST=SU", zone: nil) == nil)
        #expect(CalendarFile.recurrence("FREQ=WEEKLY;INTERVAL=2;BYDAY=TU", zone: nil) != nil)
        #expect(CalendarFile.recurrence("FREQ=WEEKLY;BYDAY=TU,SU;WKST=SU", zone: nil) != nil)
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
        #expect(CalendarFile.duration("P999999999D") != nil)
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
        #expect(CalendarFile.recurrence("FREQ=DAILY;BYDAY=MO", zone: nil) == nil)
        #expect(CalendarFile.recurrence("FREQ=DAILY;COUNT=5", zone: nil)?.end == .count(5))
        #expect(CalendarFile.recurrence("FREQ=YEARLY;COUNT=2;UNTIL=20270101", zone: nil) == nil)
        #expect(CalendarFile.recurrence("FREQ=HOURLY", zone: nil) == nil)
    }
}
