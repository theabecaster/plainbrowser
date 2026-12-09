// Plain Team (docs/research/team-friend-design.md §6.3): every user-visible step it takes.
extension Signposts {
    /// A question to its answer on screen; the metadata says which layer answered (`1` the help on
    /// the phone, `2` the cloud).
    public static let teamAnswer: StaticString = "team.answer"
    /// A tap on a place card to the place marked.
    public static let teamPlaceOpen: StaticString = "team.place.open"
    /// Send to Abe: the tap to the report taken by the server.
    public static let teamReportSend: StaticString = "team.report.send"
}
