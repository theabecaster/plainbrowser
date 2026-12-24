// Plain Team (docs/research/team-friend-design.md §6.3): every user-visible step it takes.
extension Signposts {
    /// A question to its answer on screen; the metadata says which layer answered (`1` the help on
    /// the phone, `2` the cloud).
    public static let teamAnswer: StaticString = "team.answer"
    /// A tap on a place card to the place marked.
    public static let teamPlaceOpen: StaticString = "team.place.open"
    /// Send to Abe: the tap to the report taken by the server.
    public static let teamReportSend: StaticString = "team.report.send"
    /// A tap on the AI card's Privacy Policy link (an event: the tab it opens has its own).
    public static let teamPrivacyOpen: StaticString = "team.privacy.open"
    /// Allow or Not Now on the AI card (an event; the answers that follow have `teamAnswer`).
    public static let teamAIChoice: StaticString = "team.ai.choice"
    /// Share or Not Now on a device card to the answer that follows it on screen; the metadata
    /// says which layer answered (`1` the phone, `2` the cloud).
    public static let teamDevice: StaticString = "team.device"
}
