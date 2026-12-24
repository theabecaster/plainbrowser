#if canImport(UIKit)
import BrowserCore
import Foundation
import ObjectiveC
import PerfSignposts
import UIKit

/// Files a page sends that belong in another part of iOS, as Safari hands them over
/// (docs/decisions.md, "Calendar, contact and AR files"): a calendar event (`.ics`) to the
/// system's Add to Calendar sheet, a contact card (`.vcf`) to its New Contact sheet, and a 3D model
/// (`.usdz`, `.reality`) to AR Quick Look. Like a Wallet pass (`WalletPassRules`), it downloads in
/// the page's own session, never shows in Downloads, and the person confirms in the system's sheet:
/// Plain adds nothing by itself.
nonisolated public enum SystemFileKind: String, Sendable, Equatable {
    case calendar, contact, arModel
}

nonisolated enum SystemFileRules {
    static let types: [String: SystemFileKind] = [
        "text/calendar": .calendar, "application/ics": .calendar, "text/x-calendar": .calendar,
        "text/vcard": .contact, "text/x-vcard": .contact, "text/directory": .contact,
        "model/vnd.usdz+zip": .arModel, "model/usd": .arModel, "model/vnd.pixar.usd": .arModel,
        "model/vnd.reality": .arModel,
    ]
    static let extensions: [String: SystemFileKind] = [
        "ics": .calendar, "vcf": .contact, "vcard": .contact, "usdz": .arModel, "reality": .arModel,
    ]
    /// Servers send calendar files and cards as plain text too; a name then says what it is.
    static let genericTypes = WalletPassRules.genericTypes.union(["text/plain"])

    /// The kind by its type, or by its name (`Content-Disposition`'s, then the address's) when the
    /// type says only "a file". A page of another type at such an address (an HTML error page at
    /// an `.ics` address) is never one.
    static func kind(mimeType: String?, filename: String?, url: URL?) -> SystemFileKind? {
        let type = WalletPassRules.essence(of: mimeType)
        if let kind = types[type] { return kind }
        guard genericTypes.contains(type) else { return nil }
        if let filename, !filename.isEmpty {
            return extensions[(filename as NSString).pathExtension.lowercased()]
        }
        guard let url, ["http", "https", "blob", "data"].contains(url.scheme?.lowercased() ?? "") else { return nil }
        return extensions[url.pathExtension.lowercased()]
    }

    /// `name` with its kind's extension when it has none, so a saved file opens in Quick Look.
    static func filename(_ raw: String, kind: SystemFileKind, mimeType: String?) -> String {
        // Whatever the server sent, a single safe name: it is joined to a fresh folder of its own.
        let name = NavigationRules.sanitizedFilename(raw)
        let ext = (name as NSString).pathExtension.lowercased()
        if extensions[ext] == kind { return name }
        switch kind {
        case .calendar: return name + ".ics"
        case .contact: return name + ".vcf"
        case .arModel: return name + (WalletPassRules.essence(of: mimeType) == "model/vnd.reality" ? ".reality" : ".usdz")
        }
    }

    static func maxBytes(_ kind: SystemFileKind) -> Int {
        switch kind {
        case .calendar: FixedChoices.calendarFileMaxBytes
        case .contact: FixedChoices.contactFileMaxBytes
        case .arModel: FixedChoices.arModelMaxBytes
        }
    }

    /// A model AR Quick Look can open: a zip whose first file is a USD scene (Apple's usdz rule:
    /// the scene is the archive's first file), or for a `.reality` file any zip. Reads the first
    /// file's header and name only (`modelHeaderBytes`).
    /// A zip's local header (30 bytes) and its first file's name, up to 1 KB.
    static let modelHeaderBytes = 30 + 1_024

    static func isModel(header: Data, isReality: Bool) -> Bool {
        let bytes = [UInt8](header)
        guard bytes.count >= 30, bytes.starts(with: [0x50, 0x4B, 0x03, 0x04]) else { return false }
        if isReality { return true }
        let nameLength = Int(bytes[26]) | Int(bytes[27]) << 8
        guard nameLength > 0, bytes.count >= 30 + nameLength else { return false }
        let name = String(decoding: bytes[30..<(30 + nameLength)], as: UTF8.self).lowercased()
        return ["usd", "usda", "usdc"].contains((name as NSString).pathExtension)
    }
}

/// What a system file read into: what the system's sheet shows.
nonisolated public enum SystemFileContent: @unchecked Sendable {
    /// One event, for EventKit's Add sheet.
    case calendarEvent(CalendarEventDraft)
    /// One contact (a `CNContact`, held as `NSObject`: Contacts is not linked, `ContactsKit`), for
    /// the New Contact sheet. Read once off the main thread and never changed after.
    case contact(NSObject)
    /// A model on disk, for AR Quick Look. The file is deleted once the viewer closes.
    case arModel(URL)

    public var kind: SystemFileKind {
        switch self {
        case .calendarEvent: .calendar
        case .contact: .contact
        case .arModel: .arModel
        }
    }
}

/// Reads a finished download into what its sheet shows, off the main thread. A value so tests can
/// stand in for the system's frameworks.
nonisolated public struct SystemFileReader: Sendable {
    /// The file's content, or nil when it is not one the sheet can show whole (the download is
    /// then saved to Downloads instead).
    public var read: @Sendable (SystemFileKind, URL) async -> SystemFileContent?

    public init(read: @escaping @Sendable (SystemFileKind, URL) async -> SystemFileContent?) {
        self.read = read
    }

    public static let system = SystemFileReader { kind, file in await SystemFileReader.readSystem(kind, file: file) }

    @concurrent
    nonisolated static func readSystem(_ kind: SystemFileKind, file: URL) async -> SystemFileContent? {
        let state = Signposts.signposter.beginInterval(Signposts.systemFileRead)
        let content = await decode(kind, file: file)
        Signposts.signposter.endInterval(
            Signposts.systemFileRead, state, "\(kind.rawValue, privacy: .public) \(content == nil ? "unreadable" : "read", privacy: .public)"
        )
        return content
    }

    @concurrent
    nonisolated private static func decode(_ kind: SystemFileKind, file: URL) async -> SystemFileContent? {
        switch kind {
        case .calendar:
            guard await CalendarKit.load(), let data = contents(of: file, limit: SystemFileRules.maxBytes(kind)) else { return nil }
            return CalendarFile.event(from: data).map(SystemFileContent.calendarEvent)
        case .contact:
            guard await ContactsKit.load(), let data = contents(of: file, limit: SystemFileRules.maxBytes(kind)),
                  let contacts = ContactsKit.contacts(data), contacts.count == 1
            else { return nil }
            return .contact(contacts[0])
        case .arModel:
            guard size(of: file) <= SystemFileRules.maxBytes(kind), let handle = try? FileHandle(forReadingFrom: file) else { return nil }
            defer { try? handle.close() }
            guard let header = try? handle.read(upToCount: SystemFileRules.modelHeaderBytes),
                  SystemFileRules.isModel(header: header, isReality: file.pathExtension.lowercased() == "reality")
            else { return nil }
            return .arModel(file)
        }
    }

    /// The file's size; when it can't be read, too big for any limit (never read on a guess).
    nonisolated static func size(of file: URL) -> Int {
        (try? FileManager.default.attributesOfItem(atPath: file.path)[.size] as? NSNumber)?.intValue ?? .max
    }

    /// The file's bytes when it is at most `limit`. Disk work: callers are off the main thread.
    nonisolated static func contents(of file: URL, limit: Int) -> Data? {
        // Read at most one byte past the limit, whatever the file's size says (or fails to).
        guard let handle = try? FileHandle(forReadingFrom: file) else { return nil }
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: limit + 1), data.count <= limit else { return nil }
        return data
    }
}

// MARK: - Frameworks by name

/// Objective-C objects made by class name, for frameworks the app loads on first use and never
/// links (`WalletPassKit` has the reason: a linked framework loads before `main` on every launch).
nonisolated enum RuntimeObjects {
    /// `[[Class alloc] init]`, owned.
    static func new(_ className: String) -> NSObject? {
        typealias Init = @convention(c) (UnsafeMutableRawPointer, Selector) -> UnsafeMutableRawPointer?
        return make(className, "init") { memory, implementation, selector in
            unsafeBitCast(implementation, to: Init.self)(memory, selector)
        }
    }

    /// `[Class selector:argument]` for a class method that takes one object and returns one
    /// (autoreleased, so not owned).
    static func classCall(_ className: String, _ selector: String, _ argument: AnyObject?) -> NSObject? {
        guard let made = NSClassFromString(className), class_respondsToSelector(object_getClass(made), NSSelectorFromString(selector))
        else { return nil }
        return (made as AnyObject).perform(NSSelectorFromString(selector), with: argument)?.takeUnretainedValue() as? NSObject
    }

    /// A class method's implementation, to call through a C function type.
    static func classMethod(_ className: String, _ selector: String) -> (AnyClass, Selector, IMP)? {
        let name = NSSelectorFromString(selector)
        guard let made = NSClassFromString(className), let method = class_getClassMethod(made, name) else { return nil }
        return (made, name, method_getImplementation(method))
    }

    /// `[[Class alloc] init...]` by name (`WalletPassKit.make` has why the pointers are raw).
    static func make(
        _ className: String, _ initializer: String,
        _ initialize: (UnsafeMutableRawPointer, IMP, Selector) -> UnsafeMutableRawPointer?
    ) -> NSObject? {
        typealias Alloc = @convention(c) (AnyClass, Selector) -> UnsafeMutableRawPointer?
        let alloc = NSSelectorFromString("alloc")
        let selector = NSSelectorFromString(initializer)
        guard let made = NSClassFromString(className), class_respondsToSelector(made, selector),
              let allocMethod = class_getClassMethod(made, alloc),
              let implementation = class_getMethodImplementation(made, selector),
              let memory = unsafeBitCast(method_getImplementation(allocMethod), to: Alloc.self)(made, alloc),
              let object = initialize(memory, implementation, selector)
        else { return nil }
        return Unmanaged<NSObject>.fromOpaque(object).takeRetainedValue()
    }

    /// Loads a system framework once per process, off the main thread.
    static func load(_ path: String) -> Bool {
        dlopen(path, RTLD_NOW) != nil
    }
}

/// EventKit and EventKitUI, loaded the first time a page sends a calendar file, never at launch
/// (docs/decisions.md, "Calendar, contact and AR files"; `scripts/check.sh --lint` keeps them
/// unimported). Since iOS 17 the Add sheet (`EKEventEditViewController`) runs in its own process
/// and needs no calendar access: no prompt, no usage string.
nonisolated public enum CalendarKit {
    private static let isLoaded: Bool = {
        let state = Signposts.signposter.beginInterval(Signposts.systemFileLoad)
        let loaded = RuntimeObjects.load("/System/Library/Frameworks/EventKit.framework/EventKit")
            && RuntimeObjects.load("/System/Library/Frameworks/EventKitUI.framework/EventKitUI")
        Signposts.signposter.endInterval(Signposts.systemFileLoad, state, "calendar \(loaded ? "loaded" : "missing", privacy: .public)")
        return loaded
    }()

    @concurrent
    static func load() async -> Bool { isLoaded }

    /// The system's Add to Calendar sheet with `draft` filled in, or nil. `delegate` hears
    /// `eventEditViewController:didCompleteWithAction:` (Add or Cancel); the sheet holds it weakly.
    @MainActor
    public static func addSheet(for draft: CalendarEventDraft, delegate: NSObject) -> UIViewController? {
        guard isLoaded, let store = RuntimeObjects.new("EKEventStore"),
              let event = RuntimeObjects.classCall("EKEvent", "eventWithEventStore:", store),
              let sheet = RuntimeObjects.new("EKEventEditViewController") as? UIViewController
        else { return nil }
        event.setValue(draft.title, forKey: "title")
        event.setValue(draft.isAllDay, forKey: "allDay")
        event.setValue(draft.start, forKey: "startDate")
        event.setValue(draft.end, forKey: "endDate")
        if let zone = draft.timeZone { event.setValue(zone, forKey: "timeZone") }
        if let location = draft.location { event.setValue(location, forKey: "location") }
        if let notes = draft.notes { event.setValue(notes, forKey: "notes") }
        if let url = draft.url { event.setValue(url, forKey: "URL") }
        for offset in draft.alarmOffsets {
            if let alarm = alarm(offset) { _ = event.perform(NSSelectorFromString("addAlarm:"), with: alarm) }
        }
        for date in draft.alarmDates {
            if let alarm = RuntimeObjects.classCall("EKAlarm", "alarmWithAbsoluteDate:", date as NSDate) {
                _ = event.perform(NSSelectorFromString("addAlarm:"), with: alarm)
            }
        }
        if let recurrence = draft.recurrence {
            guard let rule = rule(recurrence) else { return nil }
            _ = event.perform(NSSelectorFromString("addRecurrenceRule:"), with: rule)
        }
        if let delegates = objc_getProtocol("EKEventEditViewDelegate") { class_addProtocol(type(of: delegate), delegates) }
        sheet.setValue(store, forKey: "eventStore")
        sheet.setValue(event, forKey: "event")
        sheet.setValue(delegate, forKey: "editViewDelegate")
        return sheet
    }

    /// `[EKAlarm alarmWithRelativeOffset:]`.
    @MainActor
    private static func alarm(_ offset: TimeInterval) -> NSObject? {
        typealias Make = @convention(c) (AnyClass, Selector, Double) -> UnsafeMutableRawPointer?
        guard let (made, selector, implementation) = RuntimeObjects.classMethod("EKAlarm", "alarmWithRelativeOffset:"),
              let object = unsafeBitCast(implementation, to: Make.self)(made, selector, offset)
        else { return nil }
        return Unmanaged<NSObject>.fromOpaque(object).takeUnretainedValue()
    }

    /// `EKRecurrenceRule` for `recurrence`, by its designated initializer.
    @MainActor
    private static func rule(_ recurrence: CalendarEventDraft.Recurrence) -> NSObject? {
        var end: NSObject?
        switch recurrence.end {
        case .count(let count):
            typealias Make = @convention(c) (AnyClass, Selector, UInt) -> UnsafeMutableRawPointer?
            guard let (made, selector, implementation) = RuntimeObjects.classMethod("EKRecurrenceEnd", "recurrenceEndWithOccurrenceCount:"),
                  let object = unsafeBitCast(implementation, to: Make.self)(made, selector, UInt(count))
            else { return nil }
            end = Unmanaged<NSObject>.fromOpaque(object).takeUnretainedValue()
        case .until(let date):
            guard let value = RuntimeObjects.classCall("EKRecurrenceEnd", "recurrenceEndWithEndDate:", date as NSDate) else { return nil }
            end = value
        case nil:
            break
        }
        var days: [NSObject]?
        if !recurrence.weekdays.isEmpty {
            typealias Make = @convention(c) (AnyClass, Selector, Int) -> UnsafeMutableRawPointer?
            guard let (made, selector, implementation) = RuntimeObjects.classMethod("EKRecurrenceDayOfWeek", "dayOfWeek:") else { return nil }
            days = recurrence.weekdays.compactMap { day in
                unsafeBitCast(implementation, to: Make.self)(made, selector, day).map { Unmanaged<NSObject>.fromOpaque($0).takeUnretainedValue() }
            }
            guard days?.count == recurrence.weekdays.count else { return nil }
        }
        typealias Init = @convention(c) (
            UnsafeMutableRawPointer, Selector, Int, Int, NSArray?, NSArray?, NSArray?, NSArray?, NSArray?, NSArray?, NSObject?
        ) -> UnsafeMutableRawPointer?
        let initializer = "initRecurrenceWithFrequency:interval:daysOfTheWeek:daysOfTheMonth:monthsOfTheYear:weeksOfTheYear:daysOfTheYear:setPositions:end:"
        return RuntimeObjects.make("EKRecurrenceRule", initializer) { memory, implementation, selector in
            unsafeBitCast(implementation, to: Init.self)(
                memory, selector, recurrence.frequency.rawValue, recurrence.interval, days.map { $0 as NSArray },
                nil, nil, nil, nil, nil, end
            )
        }
    }
}

/// Contacts and ContactsUI, loaded the first time a page sends a contact card, never at launch.
/// The New Contact sheet runs in the system's own process: Plain never asks for the person's
/// contacts.
nonisolated public enum ContactsKit {
    private static let isLoaded: Bool = {
        let state = Signposts.signposter.beginInterval(Signposts.systemFileLoad)
        let loaded = RuntimeObjects.load("/System/Library/Frameworks/Contacts.framework/Contacts")
            && RuntimeObjects.load("/System/Library/Frameworks/ContactsUI.framework/ContactsUI")
        Signposts.signposter.endInterval(Signposts.systemFileLoad, state, "contact \(loaded ? "loaded" : "missing", privacy: .public)")
        return loaded
    }()

    @concurrent
    static func load() async -> Bool { isLoaded }

    /// `[CNContactVCardSerialization contactsWithData:error:]`: the cards in a file, or nil.
    static func contacts(_ data: Data) -> [NSObject]? {
        typealias Read = @convention(c) (
            AnyClass, Selector, NSData, AutoreleasingUnsafeMutablePointer<NSError?>?
        ) -> UnsafeMutableRawPointer?
        guard isLoaded, let (made, selector, implementation) = RuntimeObjects.classMethod("CNContactVCardSerialization", "contactsWithData:error:")
        else { return nil }
        var error: NSError?
        guard let pointer = unsafeBitCast(implementation, to: Read.self)(made, selector, data as NSData, &error) else { return nil }
        return Unmanaged<NSArray>.fromOpaque(pointer).takeUnretainedValue() as? [NSObject]
    }

    /// The system's New Contact sheet for `contact`, in its navigation controller (Cancel and
    /// Done), or nil. `delegate` hears `contactViewController:didCompleteWithContact:`.
    @MainActor
    public static func newContactSheet(for contact: NSObject, delegate: NSObject) -> UIViewController? {
        guard isLoaded,
              let controller = RuntimeObjects.classCall("CNContactViewController", "viewControllerForNewContact:", contact) as? UIViewController
        else { return nil }
        if let delegates = objc_getProtocol("CNContactViewControllerDelegate") { class_addProtocol(type(of: delegate), delegates) }
        if let store = RuntimeObjects.new("CNContactStore") { controller.setValue(store, forKey: "contactStore") }
        controller.setValue(delegate, forKey: "delegate")
        return UINavigationController(rootViewController: controller)
    }
}
#endif
