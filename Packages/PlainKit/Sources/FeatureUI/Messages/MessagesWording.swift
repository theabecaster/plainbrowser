import Foundation
import os

/// Every string of the Messages interface (`messages-placement.md` §9, "String inventory").
nonisolated enum MessagesWording {
    static let title = String(localized: "Messages")
    static let done = String(localized: "Done")
    static let back = String(localized: "Back")
    static let newMessage = String(localized: "New Message")
    static let newGroup = String(localized: "New Group")
    /// New Group's line until two people are picked.
    static let pickTwo = String(localized: "Pick 2 or more people.")
    /// New Group's line once there are enough: the same place, so the list never moves.
    static func picked(_ count: Int) -> String { String(localized: "\(count) people") }
    /// New Message's rows, spoken: a tap opens the conversation.
    static let opensConversation = String(localized: "Opens your conversation.")
    static let search = String(localized: "Search")
    static let emptyList = String(localized: "Messages from friends show up here.")

    // Setting up a phone (review N4), in the words a first-time person follows: what is
    // happening, and what to do. The Passport's setup rows and the intro say the same.
    static func setupTitle(_ setup: ChatSetup) -> String {
        switch setup {
        case .publishing: String(localized: "Setting up Messages")
        case .waitingForKey: String(localized: "Setting up Messages")
        case .keyMissing: String(localized: "Looking for your messages")
        case .tooManyDevices: String(localized: "Messages is on too many devices")
        }
    }

    /// The card's one line (key-recovery-design §0.1, the tightened words): none while setup
    /// works, the one fact that decides what to do otherwise.
    static func setupDetail(_ setup: ChatSetup) -> String? {
        switch setup {
        case .publishing, .waitingForKey: nil
        case .keyMissing: String(localized: "They arrive on their own with iCloud Keychain.")
        case .tooManyDevices: String(localized: "Sign out on one you don't use.")
        }
    }


    /// The list's way to the Passport's setup rows with too many devices (Try Again).
    static let setupOptions = String(localized: "Open Passport")
    // Start Fresh (docs/research/new-device-keys.md §3.3): the one action of a phone without the
    // account key, the same words wherever it is offered, and one honest line before it runs.
    static let startFresh = String(localized: "Start Fresh")
    static func startFreshTitle(isPad: Bool) -> String {
        isPad ? String(localized: "Start fresh on this iPad?") : String(localized: "Start fresh on this iPhone?")
    }
    static func startFreshWarning(isPad: Bool) -> String {
        String(localized: "Earlier messages stay on your other devices, which are signed out. Friends see a new key.")
    }
    static let startFreshFailed = String(localized: "Couldn't set up Messages. Try again.")
    /// The intro's Start Fresh met a sign-in too old to prove itself there.
    static let startFreshLater = String(localized: "Continue, then tap Start Fresh in Messages.")
    static let tryAgain = String(localized: "Try Again")
    static let addFriend = String(localized: "Add Friends")
    static let passport = String(localized: "Passport")
    static let noMatches = String(localized: "No conversations match.")
    static let messagePlaceholder = String(localized: "Message")
    static let send = String(localized: "Send")
    static let sentALink = String(localized: "Sent a link")
    static let youName = String(localized: "You")
    static let draft = String(localized: "Draft")
    /// A row's line while someone writes there, in place of the last message. A DM names nobody
    /// (the row is the person); a group says who, by first name, up to two.
    static func typing(_ people: [ChatPerson], isGroup: Bool) -> String? {
        guard !people.isEmpty else { return nil }
        guard isGroup else { return String(localized: "Typing…") }
        let names = people.map { $0.name.split(separator: " ").first.map(String.init) ?? $0.name }
        switch names.count {
        case 1: return String(localized: "\(names[0]) is typing…")
        case 2: return String(localized: "\(names[0]) and \(names[1]) are typing…")
        default: return String(localized: "\(names.count) people are typing…")
        }
    }
    /// VoiceOver's words for the typing bubble: who, also in a DM.
    static func typingSpoken(_ people: [ChatPerson]) -> String? {
        typing(people, isGroup: true)
    }
    /// A group's faces under a message (group-seen): the menu's title, and what VoiceOver hears,
    /// every name (the faces show four).
    static let seenByTitle = String(localized: "Seen by")
    static func seenBy(_ people: [ChatPerson]) -> String? {
        guard !people.isEmpty else { return nil }
        return String(localized: "Seen by \(people.map(\.name).formatted(.list(type: .and)))")
    }
    /// The faces' count past the pile: "+3".
    /// VoiceOver's "Seen by" action: each name with its handle, one person after another.
    static func seenByList(_ people: [ChatPerson]) -> String {
        people.map { [$0.name, $0.handleLine].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: ", ") }.joined(separator: "; ")
    }

    static func seenMore(_ count: Int) -> String { "+\(count)" }
    static let waitingToSend = String(localized: "Waiting to send")
    /// Under a message held until the other person accepts the request. It goes by itself then:
    /// nothing failed and nothing is asked (owner 2026-12-07). Without a name: a held message
    /// whose conversation has none to show.
    static func sendsWhenAccepted(by name: String?) -> String {
        name.map { String(localized: "Sends when \($0) accepts") } ?? String(localized: "Sends when they accept")
    }
    /// Under the person's name in a conversation's header while they have not accepted the
    /// user's request: once, in place of nothing, gone at the accept.
    static let hasNotAccepted = String(localized: "Hasn't accepted yet")
    static let notSent = String(localized: "Not sent")
    /// Retry tapped: the message is going again (owner 2026-12-07: Retry "feels stuck").
    static let sendingAgain = String(localized: "Sending…")
    /// Retry tapped and the message failed again.
    static let couldNotSend = String(localized: "Couldn't send")
    static let retry = String(localized: "Retry")

    /// Own messages that have not reached someone whose identity change waits for Accept. They go
    /// by themselves after Accept, so the line names who, and asks nothing.
    static func notDelivered(to names: [String]) -> String {
        switch names.count {
        case 0: return notSent
        case 1: return String(localized: "Not delivered to \(names[0])")
        case 2: return String(localized: "Not delivered to \(names[0]) and \(names[1])")
        default: return String(localized: "Not delivered to \(names[0]) and \(names.count - 1) others")
        }
    }
    /// After "Not delivered to …": goes to the key change row whose Accept lets it through (review N6).
    static let review = String(localized: "Review")
    /// Review found no waiting key change: it was accepted meanwhile, on this device or another.
    static let keyChangeSettled = String(localized: "Already accepted. It's on its way.")
    /// Review searched far back without reaching the row: it is further up still.
    static let keyChangeFarBack = String(localized: "The notice is further back. Scroll up to find it.")
    static let delivered = String(localized: "Delivered")
    static let read = String(localized: "Read")
    static let sent = String(localized: "Sent")
    static let sending = String(localized: "Sending")
    static let edited = String(localized: "Edited")
    static let waitingForMessage = String(localized: "This message is still on its way.")
    static let originalGone = String(localized: "Original message not available")
    static let offline = String(localized: "You're offline.")
    static let cellularOff = String(localized: "Cellular data is off for Plain.")
    static let unreachable = String(localized: "Messages can't be reached right now.")
    static let today = String(localized: "Today")
    static let yesterday = String(localized: "Yesterday")
    static let jumpToLatest = String(localized: "Latest message")
    static let reply = String(localized: "Reply")
    /// VoiceOver's actions on a message (review M31): the reaction by its emoji, which VoiceOver
    /// reads by name, and a link by its site.
    static func react(_ emoji: String) -> String { String(localized: "React \(emoji)") }
    static func removeReaction(_ emoji: String) -> String { String(localized: "Remove \(emoji)") }
    /// The quick reactions' last button: the emoji keyboard, to react with any emoji
    /// (any-emoji-reactions). VoiceOver reads it; the button shows a face.
    static let moreEmoji = String(localized: "More Emoji", comment: "The button after the quick reactions that opens the emoji keyboard. es: Más emojis")
    /// VoiceOver's action that opens who reacted.
    static let reactionsTitle = String(localized: "Reactions")
    /// The reactions' card's first filter: every reaction (reaction-details).
    static let reactionsAll = String(localized: "All", comment: "The reactions' card: the filter that shows every reaction")
    /// The reactions' card, for people this phone cannot name: "Someone", "3 people".
    static func reactionsUnnamed(_ count: Int) -> String {
        count == 1 ? String(localized: "Someone") : String(localized: "\(count) people", comment: "The reactions' card: people it cannot name")
    }
    static func openLink(_ host: String) -> String { String(localized: "Open \(host)") }
    static let copy = String(localized: "Copy")
    static let copyLink = String(localized: "Copy Link")
    static let edit = String(localized: "Edit")
    static let editing = String(localized: "Editing")
    /// iMessage's word for it: a message can be taken back for 2 minutes.
    static let unsend = String(localized: "Undo Send")
    static let delete = String(localized: "Delete")
    /// A message that left: gone from this account's phones only; Undo Send is the one that
    /// takes it back from everyone (owner, 2026-12-11).
    static let deleteForMe = String(localized: "Delete for Me")
    static let cancel = String(localized: "Cancel")
    static let open = String(localized: "Open")
    static let pin = String(localized: "Pin")
    static let unpin = String(localized: "Unpin")
    /// VoiceOver's actions on a pinned chat: its place among the pinned, by its neighbour's name.
    static func movePinBefore(_ name: String) -> String { String(localized: "Move Before \(name)") }
    static func movePinAfter(_ name: String) -> String { String(localized: "Move After \(name)") }
    static let mute = String(localized: "Mute")
    static let unmute = String(localized: "Unmute")

    // Hidden messages (docs/ui-reference.md, "Hidden messages"). Never "Lock": a device with no
    // passcode still covers, and the words promise only what it does.
    static let hide = String(localized: "Hide")
    static let unhide = String(localized: "Unhide")
    // Show All: `showAll` below (the same words as a pile's).
    static let hideAgain = String(localized: "Hide Again")
    static let hideMedia = String(localized: "Hide Media")
    /// Show All's subtitle on a cover: it lasts until the chat is left, unlike Unhide.
    static let untilYouLeave = String(localized: "Until you leave")
    /// Unhide's subtitle: the mark goes on every device of the account.
    static let onAllYourDevices = String(localized: "On all your devices")
    /// What Touch ID's and the passcode's sheet say for Unhide, which lasts.
    static let unhideReason = String(localized: "Stop hiding this message.")
    /// What stands for a hidden message: the cover, spoken, and a quote of it.
    static let hiddenMessage = String(localized: "Hidden message")
    /// The cover's VoiceOver hint.
    static let showHint = String(localized: "Double-tap to show.")
    /// What Touch ID's and the passcode's sheet say under the app's name.
    static let showReason = String(localized: "Show hidden messages.")
    static let markUnread = String(localized: "Mark Unread")
    static let markRead = String(localized: "Mark Read")
    static let muted = String(localized: "Muted")
    static let unread = String(localized: "Unread")
    static let members = String(localized: "Members")
    static let addPeople = String(localized: "Add People")
    static let add = String(localized: "Add")
    static let remove = String(localized: "Remove")
    static let leaveGroup = String(localized: "Leave Group")
    static let groupName = String(localized: "Group Name")
    // A group's photo (the profile's own words, `ProfileEditView`).
    static let addGroupPhoto = String(localized: "Add Photo")
    static let changeGroupPhoto = String(localized: "Change Photo")
    static let choosePhoto = String(localized: "Choose Photo")
    static let takePhoto = String(localized: "Take Photo")
    static let removePhoto = String(localized: "Remove Photo")
    static let cameraOff = String(localized: "Camera is off for Plain. Turn it on in Settings.")
    static let cameraRestricted = String(localized: "Camera is restricted")
    /// The photo did not reach the group: nothing changed.
    static func groupPhotoFailed(_ failure: ChatFailure) -> String {
        failure == .offline ? String(localized: "You're offline. The photo didn't change.") : String(localized: "Couldn't change the photo.")
    }
    /// The change is posted or waiting to be: it shows once the group has it.
    static let groupPhotoPending = String(localized: "The photo changes once it's sent.")
    static let groupNameOptional = String(localized: "Group name (optional)")
    static let admin = String(localized: "Admin")
    static let to = String(localized: "To")
    static let start = String(localized: "Start")
    static let create = String(localized: "Create")
    static let noFriends = String(localized: "Friends you add show up here.")
    static let tooLate = String(localized: "That message can't be changed anymore.")
    static let couldNot = String(localized: "That didn't go through. Try again.")
    static let unsendNote = String(localized: "Unsending removes the message for people whose phones get the change.")
    static let mutedGroupNote = String(localized: "A muted group still notifies you of mentions and replies to you.")
    /// VoiceOver, when the suggestions above the composer appear: how many people they offer.
    static func mentionPeople(_ count: Int) -> String {
        count == 1 ? String(localized: "1 person") : String(localized: "\(count) people")
    }
    /// VoiceOver: a mention's action in a message ("Open Ana Martín").
    static func openPerson(_ name: String) -> String { String(localized: "Open \(name)") }
    /// VoiceOver: the list row's mark for an unread mention of the user.
    static let mentionedYou = String(localized: "Mentions you")
    static let addMessage = String(localized: "Add a message")
    /// Send in Plain's note was longer than fits with the link: the link stays whole (review M7).
    static let noteCut = String(localized: "Your note was shortened to fit.")
    static let sendTo = String(localized: "Send To")
    static let webPost = String(localized: "Link")
    static let readOnly = String(localized: "You can't send messages here.")

    // Photos, videos and files (media-ui lane, 2026-12-07).
    static let attach = String(localized: "Add Photos or Files")
    static let photos = String(localized: "Photos")
    static let camera = String(localized: "Camera")
    static let files = String(localized: "Files")
    static let photo = String(localized: "Photo")
    static let video = String(localized: "Video")
    static let file = String(localized: "File")
    static let removeAttachment = String(localized: "Remove")
    static let cancelUpload = String(localized: "Cancel Upload")
    static let noLongerAvailable = String(localized: "No longer available")
    static let tapToLoad = String(localized: "Tap to load")
    static let loading = String(localized: "Loading")
    static let save = String(localized: "Save")
    static let saved = String(localized: "Saved to Photos.")
    static let couldNotSave = String(localized: "Couldn't save. Allow Plain to add photos in Settings.")
    static let share = String(localized: "Share")
    static let close = String(localized: "Close")
    static let showAll = String(localized: "Show All")
    static let stack = String(localized: "Stack")
    static let hideEdits = String(localized: "Hide Edits")
    static let earlierVersion = String(localized: "Earlier version")
    static let fileTooLarge = String(localized: "Files up to 100 MB can be sent.")
    static let couldNotRead = String(localized: "That item couldn't be opened.")
    static let tooMany = String(localized: "Up to 10 photos and videos go in one message.")
    static let playVideo = String(localized: "Play Video")
    static let moreReactions = String(localized: "More Reactions")

    /// "Photo", "Video", "3 Photos", "2 Photos, 1 Video": what a message's photos and videos are.
    static func mediaLine(photos: Int, videos: Int) -> String {
        switch (photos, videos) {
        case (0, 1): return video
        case (1, 0): return photo
        case (0, _): return String(localized: "\(videos) Videos")
        case (_, 0): return String(localized: "\(photos) Photos")
        default:
            let p = photos == 1 ? String(localized: "1 Photo") : String(localized: "\(photos) Photos")
            let v = videos == 1 ? String(localized: "1 Video") : String(localized: "\(videos) Videos")
            return "\(p), \(v)"
        }
    }

    /// "3 of 4": the stack's top card, for VoiceOver.
    static func itemOf(_ index: Int, _ count: Int) -> String { String(localized: "\(index) of \(count)") }

    /// A video's length, "0:34", "1:02:05".
    static func duration(_ seconds: Double) -> String {
        let total = Int(seconds.rounded())
        let h = total / 3600, m = (total % 3600) / 60, s = total % 60
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, s) : String(format: "%d:%02d", m, s)
    }

    /// "2.4 MB".
    static func size(_ bytes: Int64) -> String { ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file) }

    /// "PDF · 2.4 MB": a file bubble's second line.
    static func fileDetail(name: String, mimeType: String, bytes: Int64) -> String {
        let ext = (name as NSString).pathExtension.uppercased()
        let kind = ext.isEmpty ? file : ext
        return bytes > 0 ? "\(kind) · \(size(bytes))" : kind
    }

    // A chat's gallery in Info (chat-gallery lane, docs/research/chat-gallery-design.md §10).
    static let more = String(localized: "More")
    static let galleryMedia = String(localized: "Media")
    static let galleryLinks = String(localized: "Links")
    static let galleryFiles = String(localized: "Files")
    static let pinned = String(localized: "Pinned")
    static let showInChat = String(localized: "Show in Chat")
    static let noMedia = String(localized: "No photos or videos")
    static let noLinks = String(localized: "No links")
    static let noFiles = String(localized: "No files")

    static func galleryTab(_ tab: ChatGalleryTab) -> String {
        switch tab {
        case .media: galleryMedia
        case .links: galleryLinks
        case .files: galleryFiles
        }
    }

    static func galleryEmpty(_ tab: ChatGalleryTab) -> String {
        switch tab {
        case .media: noMedia
        case .links: noLinks
        case .files: noFiles
        }
    }

    /// VoiceOver for a tile: "Photo from Ana, December 3", "Video from Ana, December 3, 0:34".
    static func galleryPhoto(from sender: String, date: String) -> String { String(localized: "Photo from \(sender), \(date)") }
    static func galleryVideo(from sender: String, date: String, length: String) -> String {
        String(localized: "Video from \(sender), \(date), \(length)")
    }

    /// "Edited · 2 earlier versions" for VoiceOver's footer.
    static func earlierVersions(_ count: Int) -> String {
        count == 1 ? String(localized: "1 earlier version") : String(localized: "\(count) earlier versions")
    }
    static let readOnlyLeft = String(localized: "You left this group.")
    static let readOnlyRemoved = String(localized: "You were removed from this group.")
    /// With its next step (review §4): nothing brings this group back (protocol §10 rule 9), a
    /// new group with the same people does.
    static let readOnlyUnverifiable = String(localized: "Can't verify this group. Start a new one.")
    static let groupFull = String(localized: "A group holds up to 32 people.")

    static func readOnly(_ reason: ChatReadOnlyReason?) -> String {
        switch reason {
        case .left?: readOnlyLeft
        case .removed?: readOnlyRemoved
        case .unverifiable?: readOnlyUnverifiable
        case nil: readOnly
        }
    }

    // A friend's key change (docs/research/messages-key-change.md): calm, one plain reason,
    // and what Accept does.
    static let acceptKey = String(localized: "Accept")
    static let checkCode = String(localized: "Check Code")
    static let checkCodeHint = String(localized: "Scan their code to make sure it's them.")

    static func keyChanged(_ name: String, devicesOnly: Bool) -> String {
        devicesOnly ? String(localized: "\(name)'s devices changed.") : String(localized: "\(name)'s identity changed.")
    }

    static func keyChangeReason(devicesOnly: Bool) -> String {
        devicesOnly
            ? String(localized: "Usually a restored phone. Accept, and waiting messages go through.")
            : String(localized: "Usually a new phone or a reinstall. Accept, and waiting messages go through.")
    }

    /// The quiet notice: an unverified friend's new key, taken by itself ("hold only verified
    /// friends"). Nothing waits, so it says only what happened and how to be sure.
    static func keyChangedQuiet(_ name: String, devicesOnly: Bool) -> String {
        devicesOnly ? String(localized: "\(name)'s devices changed.") : String(localized: "\(name)'s key changed.")
    }

    static func keyChangeQuietReason(devicesOnly: Bool) -> String {
        devicesOnly
            ? String(localized: "Usually a restored phone.")
            : String(localized: "Usually a new phone. Check their code if you want to be sure.")
    }

    static func keyAccepted(_ name: String, devicesOnly: Bool) -> String {
        devicesOnly ? String(localized: "You accepted \(name)'s devices.") : String(localized: "You accepted \(name)'s new key.")
    }

    /// The DM composer while the change waits: sending waits too, and this says for what.
    static func waitingForKey(_ name: String) -> String { String(localized: "Waiting for you to accept \(name)'s new key") }
    /// The same, where the whole line does not fit (a narrow pane, the largest text sizes).
    static let acceptToSend = String(localized: "Accept to send")

    /// The list row's mark, spoken.
    static func keyChangedMark(_ people: [ChatPerson]) -> String {
        people.count == 1 ? keyChanged(people[0].name, devicesOnly: false) : String(localized: "Identities changed.")
    }

    static func you(_ text: String) -> String { String(localized: "You: \(text)") }
    /// The frame's header says the same ("Open in Instagram"): one name for one action.
    static func openOn(_ platform: String) -> String { String(localized: "Open in \(platform)") }
    static func requests(_ count: Int) -> String {
        count == 1 ? String(localized: "1 friend request") : String(localized: "\(count) friend requests")
    }
    static func waiting(_ count: Int) -> String { String(localized: "\(count) waiting to send") }
    static func newBelow(_ count: Int) -> String {
        count == 1 ? String(localized: "1 new message") : String(localized: "\(count) new messages")
    }
    static func leaveConfirm(_ name: String) -> String {
        String(localized: "You'll stop getting messages from \(name). Its messages stay on this device until you delete the conversation.")
    }
    static func deleteConfirm(_ name: String) -> String {
        String(localized: "The conversation with \(name) is deleted from your devices. Others keep their copies.")
    }
    static func removeConfirm(_ name: String) -> String { String(localized: "Remove \(name) from the group?") }
    static func memberCount(_ count: Int) -> String {
        count == 1 ? String(localized: "1 member") : String(localized: "\(count) members")
    }
    static func sendToName(_ name: String) -> String { String(localized: "Send to \(name)") }
    static func sentTo(_ name: String) -> String { String(localized: "Sent to \(name)") }

    static func connection(_ connection: ChatConnection) -> String? {
        switch connection {
        case .online: nil
        case .offline: offline
        case .cellularOff: cellularOff
        case .unreachable: unreachable
        }
    }

    static func delivery(_ delivery: ChatDelivery) -> String {
        switch delivery {
        case .sending: sending
        case .waitingForAccept: sendsWhenAccepted(by: nil)
        case .sent: sent
        case .delivered: delivered
        case .read: read
        case .failed: notSent
        }
    }

    static func mute(_ mute: ChatMute) -> String {
        switch mute {
        case .hour: String(localized: "For 1 Hour")
        case .eightHours: String(localized: "For 8 Hours")
        case .week: String(localized: "For 1 Week")
        case .always: String(localized: "Always")
        }
    }
}

/// Dates as the list and the conversation say them. The formatters are made once: creating one
/// costs about a millisecond.
nonisolated enum MessagesDates {
    /// Time formatting has minute granularity (at most 1,440 strings for one locale and time zone).
    /// Caching by local minute-of-day turns thousands of formatter calls during chat measurement
    /// into lock-guarded array lookups, while resetting whenever locale, 12h/24h, or time zone
    /// changes.
    nonisolated struct TimeCache: @unchecked Sendable {
        var formatter: DateFormatter
        var byMinute: [String?]
        var offsetStart: TimeInterval = .infinity
        var offsetEnd: TimeInterval = -.infinity
        var offsetSeconds = 0
        var timeZoneID: String
        var localeID: String
        var hourCycle: Locale.HourCycle
        let tracksSystemEnvironment: Bool

        init() {
            let tz = TimeZone.autoupdatingCurrent
            let locale = Locale.autoupdatingCurrent
            timeZoneID = tz.identifier
            localeID = locale.identifier
            hourCycle = locale.hourCycle
            tracksSystemEnvironment = true
            formatter = Self.makeSystemFormatter(timeZoneID: timeZoneID)
            byMinute = Array(repeating: nil, count: 1440)
        }

        /// Explicit time zone and locale instance for deterministic DST and 12h/24h tests.
        init(timeZone: TimeZone, locale: Locale) {
            timeZoneID = timeZone.identifier
            localeID = locale.identifier
            hourCycle = locale.hourCycle
            tracksSystemEnvironment = false
            let formatter = DateFormatter()
            formatter.dateStyle = .none
            formatter.timeStyle = .short
            formatter.timeZone = timeZone
            formatter.locale = locale
            self.formatter = formatter
            byMinute = Array(repeating: nil, count: 1440)
        }

        mutating func reset() {
            if tracksSystemEnvironment {
                let tz = TimeZone.autoupdatingCurrent
                let locale = Locale.autoupdatingCurrent
                timeZoneID = tz.identifier
                localeID = locale.identifier
                hourCycle = locale.hourCycle
                formatter = Self.makeSystemFormatter(timeZoneID: timeZoneID)
            }
            byMinute = Array(repeating: nil, count: 1440)
            offsetStart = .infinity
            offsetEnd = -.infinity
            offsetSeconds = 0
        }

        mutating func format(_ date: Date) -> String {
            if tracksSystemEnvironment {
                let currentTZ = TimeZone.autoupdatingCurrent.identifier
                let currentLocale = Locale.autoupdatingCurrent
                if currentTZ != timeZoneID
                    || currentLocale.identifier != localeID
                    || currentLocale.hourCycle != hourCycle {
                    reset()
                }
            }
            let t = date.timeIntervalSinceReferenceDate
            guard t.isFinite, abs(t) < 1e15 else {
                return formatter.string(from: date)
            }
            let offset: Int
            if t >= offsetStart && t < offsetEnd {
                offset = offsetSeconds
            } else {
                let tz = formatter.timeZone ?? .current
                let off = tz.secondsFromGMT(for: date)
                let next = tz.nextDaylightSavingTimeTransition(after: date)?.timeIntervalSinceReferenceDate ?? .infinity
                if next == offsetEnd && off == offsetSeconds {
                    offsetStart = min(offsetStart, t)
                } else {
                    offsetStart = t
                    offsetEnd = next
                    offsetSeconds = off
                }
                offset = off
            }
            let wholeSeconds = Int64(floor(t))
            let localSeconds = wholeSeconds + Int64(offset)
            let secInDay = ((localSeconds % 86400) + 86400) % 86400
            let minute = Int(secInDay / 60)
            if let cached = byMinute[minute] { return cached }
            let formatted = formatter.string(from: date)
            byMinute[minute] = formatted
            return formatted
        }

        private static func makeSystemFormatter(timeZoneID: String) -> DateFormatter {
            let formatter = DateFormatter()
            formatter.dateStyle = .none
            formatter.timeStyle = .short
            if let fixed = TimeZone(identifier: timeZoneID) {
                formatter.timeZone = fixed
            }
            return formatter
        }
    }

    private static let timeCache: OSAllocatedUnfairLock<TimeCache> = {
        let lock = OSAllocatedUnfairLock(initialState: TimeCache())
        let center = NotificationCenter.default
        _ = center.addObserver(forName: NSLocale.currentLocaleDidChangeNotification, object: nil, queue: nil) { _ in
            lock.withLock { $0.reset() }
        }
        _ = center.addObserver(forName: .NSSystemTimeZoneDidChange, object: nil, queue: nil) { _ in
            lock.withLock { $0.reset() }
        }
        return lock
    }()

    nonisolated(unsafe) private static let weekday: DateFormatter = {
        let formatter = DateFormatter()
        formatter.setLocalizedDateFormatFromTemplate("EEEE")
        return formatter
    }()

    nonisolated(unsafe) private static let monthDay: DateFormatter = {
        let formatter = DateFormatter()
        formatter.setLocalizedDateFormatFromTemplate("MMMd")
        return formatter
    }()

    nonisolated(unsafe) private static let full: DateFormatter = {
        let formatter = DateFormatter()
        formatter.setLocalizedDateFormatFromTemplate("yMMMd")
        return formatter
    }()

    /// Thread-safe, minute-bucketed short time formatting (at most 1,440 formatted strings per
    /// locale/time zone).
    static func time(_ date: Date) -> String {
        timeCache.withLock { $0.format(date) }
    }

    static func resetTimeCache() {
        timeCache.withLock { $0.reset() }
    }

    /// The day as a separator says it: Today, Yesterday, the weekday within a week, then the date.
    static func day(_ date: Date, now: Date, calendar: Calendar = .current) -> String {
        day(
            date,
            dayStart: calendar.startOfDay(for: date),
            nowStart: calendar.startOfDay(for: now),
            nowYear: calendar.component(.year, from: now),
            calendar: calendar
        )
    }

    /// Same as `day(_:now:calendar:)`, reusing precomputed `dayStart`, `nowStart`, and `nowYear`
    /// when formatting many separators in one timeline pass.
    static func day(
        _ date: Date, dayStart: Date, nowStart: Date, nowYear: Int, calendar: Calendar = .current
    ) -> String {
        let days = calendar.dateComponents([.day], from: dayStart, to: nowStart).day ?? 0
        switch days {
        case ...0: return MessagesWording.today
        case 1: return MessagesWording.yesterday
        case 2...6: return weekday.string(from: date)
        default:
            return calendar.component(.year, from: date) == nowYear
                ? monthDay.string(from: date) : full.string(from: date)
        }
    }

    /// A list row's time: the time today, then as `day`.
    static func row(_ date: Date, now: Date, calendar: Calendar = .current) -> String {
        calendar.isDate(date, inSameDayAs: now) ? time(date) : day(date, now: now, calendar: calendar)
    }

    /// A separator's line: "Today 9:41 AM".
    static func separator(_ date: Date, now: Date, calendar: Calendar = .current) -> String {
        "\(day(date, now: now, calendar: calendar)) \(time(date))"
    }
}
