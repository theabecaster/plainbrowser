import Foundation

/// One event from a calendar file (`.ics`, RFC 5545) a page sent, for the system's Add to Calendar
/// sheet (docs/decisions.md, "Calendar, contact and AR files"). Plain fills the sheet with it; the
/// person checks it and taps Add, or Cancel. Nothing is added without that tap.
public struct CalendarEventDraft: Sendable, Equatable {
    public enum Frequency: Int, Sendable, Equatable {
        // EventKit's `EKRecurrenceFrequency` values.
        case daily = 0, weekly, monthly, yearly
    }

    public enum RecurrenceEnd: Sendable, Equatable {
        case count(Int)
        case until(Date)
    }

    public struct Recurrence: Sendable, Equatable {
        public var frequency: Frequency
        public var interval: Int
        public var end: RecurrenceEnd?
        /// Weekly only: EventKit's `EKWeekday` values (1 Sunday ... 7 Saturday), in the file's order.
        public var weekdays: [Int]
    }

    public var title: String
    public var start: Date
    /// For an all-day event, the last moment of its last day (EventKit's inclusive end).
    public var end: Date
    public var isAllDay: Bool
    /// The zone the times were written in; nil for an all-day or a floating event (the device's).
    public var timeZone: TimeZone?
    public var location: String?
    public var notes: String?
    public var url: URL?
    public var recurrence: Recurrence?
    /// Alerts, in seconds from the start (negative: before it): with a repeat, before each one.
    public var alarmOffsets: [TimeInterval]
    /// Alerts at a set moment: once, even when the event repeats (RFC 5545 3.8.6.3).
    public var alarmDates: [Date] = []
}

/// Reads a calendar file into one `CalendarEventDraft`. Pure and Foundation-only, so it tests on
/// the Mac; the engine runs it off the main thread.
///
/// Nil for anything the sheet could not show faithfully, so the file goes to Downloads whole
/// instead of being added wrong: no event or more than one, a cancellation, a repeat EventKit's
/// simple rules can't say (exceptions, extra dates, "the second Tuesday"), a time zone Plain can't
/// name. Downloads opens it in Quick Look, which shows every event.
public enum CalendarFile {
    public static func event(from data: Data) -> CalendarEventDraft? {
        guard data.count <= FixedChoices.calendarFileMaxBytes, var text = decode(data) else { return nil }
        if text.hasPrefix("\u{FEFF}") { text.removeFirst() }
        let lines = unfold(text)
        guard lines.first.map({ $0.uppercased() == "BEGIN:VCALENDAR" }) == true else { return nil }

        var stack: [String] = []
        var events = 0
        var event: [Property] = []
        var alarms: [[Property]] = []
        for line in lines {
            guard let property = Property(line: line) else { continue }
            switch property.name {
            case "BEGIN":
                let component = property.value.uppercased()
                stack.append(component)
                if component == "VEVENT" { events += 1 }
                if component == "VALARM", stack.dropLast().last == "VEVENT" { alarms.append([]) }
            case "END":
                _ = stack.popLast()
            default:
                if stack.count == 1, stack.last == "VCALENDAR", property.name == "METHOD",
                   property.value.uppercased() == "CANCEL" { return nil }
                guard stack.last == "VEVENT" || (stack.last == "VALARM" && stack.dropLast().last == "VEVENT") else { continue }
                if stack.last == "VEVENT" { event.append(property) } else { alarms[alarms.count - 1].append(property) }
            }
        }
        guard events == 1 else { return nil }
        return draft(from: event, alarms: alarms)
    }

    // MARK: Building the draft

    private static func draft(from properties: [Property], alarms: [[Property]]) -> CalendarEventDraft? {
        func first(_ name: String) -> Property? { properties.first { $0.name == name } }
        // Exceptions and extra dates can't be given to a new event; a cancelled one is no event.
        if first("EXDATE") != nil || first("RDATE") != nil || first("RECURRENCE-ID") != nil { return nil }
        if first("STATUS")?.value.uppercased() == "CANCELLED" { return nil }
        guard let startProperty = first("DTSTART"), let start = moment(startProperty) else { return nil }
        let isAllDay = start.isDate
        // Days and weeks are calendar days in the event's zone (RFC 5545 3.3.6): across a
        // daylight-saving change a day is 23 or 25 hours, so a one-day event stays one day.
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = start.zone ?? .current
        var end: Date
        if let endProperty = first("DTEND") {
            guard let value = moment(endProperty), value.isDate == isAllDay else { return nil }
            end = value.date
        } else if let duration = first("DURATION") {
            guard let parts = Self.durationParts(duration.value),
                  let days = calendar.date(byAdding: .day, value: parts.days, to: start.date)
            else { return nil }
            end = days.addingTimeInterval(parts.seconds)
        } else {
            // RFC 5545: a date lasts the day; a time, no time.
            end = isAllDay ? calendar.date(byAdding: .day, value: 1, to: start.date) ?? start.date : start.date
        }
        if end < start.date { end = start.date }
        // EventKit's all-day end is the last day itself: one second before the file's
        // exclusive end, never before the start.
        if isAllDay { end = max(start.date, end.addingTimeInterval(-1)) }

        var recurrence: CalendarEventDraft.Recurrence?
        if let rule = first("RRULE") {
            guard let parsed = Self.recurrence(rule.value, zone: start.zone) else { return nil }
            recurrence = parsed
        }
        var offsets: [TimeInterval] = []
        var alarmDates: [Date] = []
        for alarm in alarms {
            guard let trigger = alarm.first(where: { $0.name == "TRIGGER" }) else { continue }
            // REPEAT more times, DURATION apart (RFC 5545 3.8.6.2): each one is an alert of its
            // own. Past `calendarAlarmRepeatsMax` the file is not shown.
            var repeats: [TimeInterval] = []
            if let count = alarm.first(where: { $0.name == "REPEAT" }).map({ Int($0.value.trimmingCharacters(in: .whitespaces)) }) {
                guard let count, count >= 0, count <= FixedChoices.calendarAlarmRepeatsMax,
                      count == 0 || alarm.contains(where: { $0.name == "DURATION" })
                else { return nil }
                if count > 0 {
                    guard let step = alarm.first(where: { $0.name == "DURATION" }).flatMap({ Self.duration($0.value) }), step > 0
                    else { return nil }
                    repeats = (1...count).map { Double($0) * step }
                }
            }
            if trigger.parameters["VALUE"]?.uppercased() == "DATE-TIME" {
                if let when = moment(trigger) { alarmDates += [when.date] + repeats.map { when.date.addingTimeInterval($0) } }
            } else if let parts = Self.durationParts(trigger.value) {
                let fromEnd = trigger.parameters["RELATED"]?.uppercased() == "END"
                let base = fromEnd ? end : start.date
                // One event: its days are calendar days, as for its length ("1 day before" at the
                // same clock time across a daylight-saving change). A repeat's alert is one offset
                // for every repeat, so a day is 24 hours there, as in Calendar's own alerts.
                let shifted = recurrence == nil ? calendar.date(byAdding: .day, value: parts.days, to: base) : nil
                let when = (shifted ?? base.addingTimeInterval(Double(parts.days) * 86_400)).addingTimeInterval(parts.seconds)
                let first = when.timeIntervalSince(start.date)
                offsets += [first] + repeats.map { first + $0 }
            }
        }

        let url = first("URL").flatMap { URL(string: $0.value.trimmingCharacters(in: .whitespaces)) }
            .flatMap { ["http", "https"].contains($0.scheme?.lowercased() ?? "") ? $0 : nil }
        return CalendarEventDraft(
            title: first("SUMMARY").map { unescape($0.value) } ?? "",
            start: start.date, end: end, isAllDay: isAllDay,
            // A UTC time shows in the device's zone, as Calendar shows an invitation; a repeating
            // one keeps UTC, so every repeat is the same moment the file means.
            timeZone: isAllDay || (start.isUTC && recurrence == nil) ? nil : start.zone,
            location: first("LOCATION").map { unescape($0.value) }.flatMap { $0.isEmpty ? nil : $0 },
            notes: first("DESCRIPTION").map { unescape($0.value) }.flatMap { $0.isEmpty ? nil : $0 },
            url: url, recurrence: recurrence, alarmOffsets: offsets, alarmDates: alarmDates
        )
    }

    /// A date or a date-time, and the zone it was written in: UTC for a time ending in `Z`, the
    /// `TZID`'s zone, or nil for a floating time or a whole day (the device's zone).
    private struct Moment {
        var date: Date
        var isDate: Bool
        var zone: TimeZone?
        /// Written in UTC (`Z`): a moment, shown in the device's own zone.
        var isUTC = false
    }

    private static func moment(_ property: Property) -> Moment? {
        let value = property.value.trimmingCharacters(in: .whitespaces)
        let isDate = property.parameters["VALUE"]?.uppercased() == "DATE" || (value.count == 8 && !value.contains("T"))
        if isDate {
            guard let parts = digits(value, [4, 2, 2]) else { return nil }
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = .current
            let date = calendar.date(from: DateComponents(year: parts[0], month: parts[1], day: parts[2]))
            return date.map { Moment(date: $0, isDate: true, zone: nil) }
        }
        let utc = value.hasSuffix("Z") || value.hasSuffix("z")
        let bare = utc ? String(value.dropLast()) : value
        let pieces = bare.split(separator: "T", maxSplits: 1).map(String.init)
        guard pieces.count == 2, let day = digits(pieces[0], [4, 2, 2]), let time = digits(pieces[1], [2, 2, 2]) else { return nil }
        var zone: TimeZone?
        if utc {
            zone = TimeZone(identifier: "UTC")
        } else if let id = property.parameters["TZID"] {
            guard let named = timeZone(named: id) else { return nil }
            zone = named
        }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone ?? .current
        let components = DateComponents(year: day[0], month: day[1], day: day[2], hour: time[0], minute: time[1], second: time[2])
        guard let date = calendar.date(from: components) else { return nil }
        return Moment(date: date, isDate: false, zone: zone, isUTC: utc)
    }

    /// `America/New_York`; Mozilla's `/mozilla.org/20050126_1/America/New_York`; or one of the
    /// Windows names Outlook writes for the zones most files use.
    static func timeZone(named raw: String) -> TimeZone? {
        let name = raw.trimmingCharacters(in: CharacterSet(charactersIn: "\" "))
        if let zone = TimeZone(identifier: name) { return zone }
        let parts = name.split(separator: "/")
        if parts.count > 2, let zone = TimeZone(identifier: parts.suffix(2).joined(separator: "/")) { return zone }
        return windowsZones[name.lowercased()].flatMap(TimeZone.init(identifier:))
    }

    /// Outlook's names (Windows' zone ids) for the most used zones, from the Unicode CLDR's
    /// windowsZones.xml (the "001" territory of each).
    private static let windowsZones: [String: String] = [
        "eastern standard time": "America/New_York", "central standard time": "America/Chicago",
        "mountain standard time": "America/Denver", "us mountain standard time": "America/Phoenix",
        "pacific standard time": "America/Los_Angeles", "alaskan standard time": "America/Anchorage",
        "hawaiian standard time": "Pacific/Honolulu", "atlantic standard time": "America/Halifax",
        "gmt standard time": "Europe/London", "greenwich standard time": "Atlantic/Reykjavik",
        "w. europe standard time": "Europe/Berlin", "central europe standard time": "Europe/Budapest",
        "central european standard time": "Europe/Warsaw", "romance standard time": "Europe/Paris",
        "e. europe standard time": "Europe/Chisinau", "fle standard time": "Europe/Kiev",
        "russian standard time": "Europe/Moscow", "india standard time": "Asia/Calcutta",
        "china standard time": "Asia/Shanghai", "tokyo standard time": "Asia/Tokyo",
        "korea standard time": "Asia/Seoul", "singapore standard time": "Asia/Singapore",
        "aus eastern standard time": "Australia/Sydney", "new zealand standard time": "Pacific/Auckland",
        "e. south america standard time": "America/Sao_Paulo", "utc": "UTC",
    ]

    /// `P1DT2H`, `-PT15M`, `P2W`: seconds, or nil (days of 24 hours: for alarms).
    static func duration(_ raw: String) -> TimeInterval? {
        durationParts(raw).map { Double($0.days) * 86_400 + $0.seconds }
    }

    /// `P1DT2H`: calendar days (a week is 7) and clock seconds, kept apart; or nil.
    static func durationParts(_ raw: String) -> (days: Int, seconds: TimeInterval)? {
        var text = Substring(raw.trimmingCharacters(in: .whitespaces).uppercased())
        var sign = 1.0
        if text.first == "-" { sign = -1; text = text.dropFirst() } else if text.first == "+" { text = text.dropFirst() }
        guard text.first == "P" else { return nil }
        text = text.dropFirst()
        var days = 0
        var seconds = 0.0
        var number = ""
        var inTime = false
        var any = false
        for character in text {
            if character.isNumber {
                // Nine digits at most: no real duration is longer, and the sums can't overflow.
                guard number.count < 9 else { return nil }
                number.append(character)
                continue
            }
            if character == "T" {
                guard number.isEmpty else { return nil }
                inTime = true
                continue
            }
            guard let value = Int(number) else { return nil }
            number = ""
            any = true
            switch (character, inTime) {
            case ("W", false): days += value * 7
            case ("D", false): days += value
            case ("H", true): seconds += Double(value) * 3_600
            case ("M", true): seconds += Double(value) * 60
            case ("S", true): seconds += Double(value)
            default: return nil
            }
        }
        guard any, number.isEmpty else { return nil }
        return sign < 0 ? (-days, -seconds) : (days, seconds)
    }

    /// `FREQ=WEEKLY;INTERVAL=2;BYDAY=TU,TH;UNTIL=...`: only what EventKit's simple rules say the
    /// same way. Any other part (a numbered weekday, a month day, a set position) gives nil.
    static func recurrence(_ raw: String, zone: TimeZone?) -> CalendarEventDraft.Recurrence? {
        var parts: [String: String] = [:]
        for piece in raw.split(separator: ";") {
            let pair = piece.split(separator: "=", maxSplits: 1).map(String.init)
            guard pair.count == 2 else { return nil }
            parts[pair[0].uppercased()] = pair[1]
        }
        let frequencies: [String: CalendarEventDraft.Frequency] = ["DAILY": .daily, "WEEKLY": .weekly, "MONTHLY": .monthly, "YEARLY": .yearly]
        guard let frequency = parts.removeValue(forKey: "FREQ").flatMap({ frequencies[$0.uppercased()] }) else { return nil }
        var rule = CalendarEventDraft.Recurrence(frequency: frequency, interval: 1, end: nil, weekdays: [])
        if let interval = parts.removeValue(forKey: "INTERVAL") {
            guard let value = Int(interval), value > 0 else { return nil }
            rule.interval = value
        }
        if let count = parts.removeValue(forKey: "COUNT") {
            guard let value = Int(count), value > 0 else { return nil }
            rule.end = .count(value)
        }
        if let until = parts.removeValue(forKey: "UNTIL") {
            let property = Property(name: "UNTIL", parameters: zone.map { ["TZID": $0.identifier] } ?? [:], value: until)
            guard rule.end == nil, let moment = moment(property) else { return nil }
            rule.end = .until(moment.date)
        }
        if let days = parts.removeValue(forKey: "BYDAY") {
            let names = ["SU": 1, "MO": 2, "TU": 3, "WE": 4, "TH": 5, "FR": 6, "SA": 7]
            guard frequency == .weekly else { return nil }
            for day in days.split(separator: ",") {
                guard let value = names[day.uppercased()] else { return nil }
                rule.weekdays.append(value)
            }
        }
        // Every second week (or more) on two or more days: which days fall in "the same week"
        // depends on the week's first day (WKST), which EventKit's rule can't be given. Saved as
        // a download rather than added with the wrong dates.
        if rule.interval > 1, rule.weekdays.count > 1 { return nil }
        // Otherwise the week's first day changes no date.
        parts.removeValue(forKey: "WKST")
        return parts.isEmpty ? rule : nil
    }

    // MARK: Text

    private static func decode(_ data: Data) -> String? {
        String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1)
    }

    /// Lines with their folds joined (RFC 5545 3.1: a line break then a space or a tab continues).
    static func unfold(_ text: String) -> [String] {
        var lines: [String] = []
        for raw in text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n").split(separator: "\n", omittingEmptySubsequences: false) {
            if let first = raw.first, first == " " || first == "\t", !lines.isEmpty {
                lines[lines.count - 1] += raw.dropFirst()
            } else if !raw.isEmpty {
                lines.append(String(raw))
            }
        }
        return lines
    }

    /// TEXT values: `\n`, `\,`, `\;`, `\\`.
    static func unescape(_ value: String) -> String {
        var result = ""
        var escaped = false
        for character in value {
            if escaped {
                result.append(character == "n" || character == "N" ? "\n" : character)
                escaped = false
            } else if character == "\\" {
                escaped = true
            } else {
                result.append(character)
            }
        }
        return result.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// `20261210` with widths `[4, 2, 2]`: the numbers, or nil when the text isn't exactly that.
    private static func digits(_ text: String, _ widths: [Int]) -> [Int]? {
        guard text.count == widths.reduce(0, +), text.allSatisfy(\.isASCII), text.allSatisfy(\.isNumber) else { return nil }
        var index = text.startIndex
        return widths.map { width in
            let next = text.index(index, offsetBy: width)
            defer { index = next }
            return Int(text[index..<next]) ?? 0
        }
    }

    /// `NAME;PARAM=value;PARAM="v:v":value`.
    struct Property {
        var name: String
        var parameters: [String: String]
        var value: String

        init(name: String, parameters: [String: String], value: String) {
            self.name = name
            self.parameters = parameters
            self.value = value
        }

        init?(line: String) {
            var quoted = false
            var colon: String.Index?
            for index in line.indices {
                if line[index] == "\"" { quoted.toggle() }
                if line[index] == ":" && !quoted {
                    colon = index
                    break
                }
            }
            guard let colon else { return nil }
            let head = line[..<colon].split(separator: ";", omittingEmptySubsequences: true)
            guard let name = head.first, !name.isEmpty else { return nil }
            self.name = name.uppercased()
            var parameters: [String: String] = [:]
            for parameter in head.dropFirst() {
                let pair = parameter.split(separator: "=", maxSplits: 1).map(String.init)
                if pair.count == 2 { parameters[pair[0].uppercased()] = pair[1].trimmingCharacters(in: CharacterSet(charactersIn: "\"")) }
            }
            self.parameters = parameters
            value = String(line[line.index(after: colon)...])
        }
    }
}
