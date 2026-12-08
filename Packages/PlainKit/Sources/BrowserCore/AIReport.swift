import Foundation

/// Why a summary is reported: the four reasons of `POST /v1/ai-reports`, numbered as sent.
public enum AIReportReason: Int, CaseIterable, Identifiable, Sendable {
    case wrong = 1, offensive, harmful, other

    public var id: Int { rawValue }
}

/// A report of a summary that Summarize Page or Browse for Me wrote, exactly as it is sent: the
/// Report sheet shows these fields, after the rules below, before anything leaves the phone. It
/// carries no account, no device id and no page text (docs/privacy.md, "Reporting a summary").
public struct AIReport: Sendable, Equatable {
    public enum Subject: Sendable, Equatable {
        /// Summarize Page: the page's address after the URL rule, or nil when it can't be sent
        /// (not http or https); then `page_url` is sent empty.
        case page(url: String?)
        /// Browse for Me: the report's copy of the search (cut by the query rule) and the cited
        /// sources' addresses after the URL rule, in citation order, at most five.
        case search(query: String, sources: [String])
    }

    public var subject: Subject
    /// The answer as shown: headings and points, without citation marks.
    public var answer: String

    public init(subject: Subject, answer: String) {
        self.subject = subject
        self.answer = answer
    }

    /// The report for what the summary sheet shows, or nil while there is no finished answer to
    /// report.
    public init?(progress: SummaryProgress) {
        guard progress.stage == .done, progress.draft.hasPoints else { return nil }
        let answer = Self.answerText(progress.draft)
        guard !answer.isEmpty else { return nil }
        switch progress.subject {
        case .page(_, let url):
            subject = .page(url: Self.sanitizedURL(url.absoluteString))
        case .search(let query):
            let copy = Self.queryCopy(query)
            guard !copy.isEmpty else { return nil }
            let sources = progress.citedSources.compactMap { Self.sanitizedURL($0.url.absoluteString) }
            subject = .search(query: copy, sources: Array(sources.prefix(FixedChoices.aiReportSources)))
        }
        self.answer = answer
    }

    public var feature: String {
        switch subject {
        case .page: "summarize"
        case .search: "browse"
        }
    }

    /// The request body: the common members, then the feature's own and nothing else.
    public func body(id: UUID, reason: AIReportReason, model: String, createdAt: Date) -> [String: Any] {
        var body: [String: Any] = [
            "report_id": id.uuidString.lowercased(), "feature": feature, "reason": reason.rawValue, "answer": answer,
            "model": model, "platform": "ios", "created_at": Int64(max(1, createdAt.timeIntervalSince1970.rounded(.down))),
        ]
        switch subject {
        case .page(let url): body["page_url"] = url ?? ""
        case .search(let query, let sources):
            body["query"] = query
            body["sources"] = sources
        }
        return body
    }

    // MARK: The rules (shared with the server and Android: docs/messages-fixtures/ai-reports.json)

    /// The answer as the sheet shows it: each section's heading on its own line, then its points
    /// as "• " lines; sections apart by a blank line. Citation numbers are not part of it. Cut by
    /// the query rule to `aiReportAnswerBytes`.
    public static func answerText(_ draft: SummaryDraft) -> String {
        let sections = draft.sections.compactMap { section -> String? in
            var lines: [String] = []
            let heading = section.heading.trimmingCharacters(in: .whitespacesAndNewlines)
            if !heading.isEmpty { lines.append(heading) }
            for point in section.points {
                let text = point.text.trimmingCharacters(in: .whitespacesAndNewlines)
                if !text.isEmpty { lines.append("• " + text) }
            }
            return lines.isEmpty ? nil : lines.joined(separator: "\n")
        }
        return cut(sections.joined(separator: "\n\n"), limit: FixedChoices.aiReportAnswerBytes)
    }

    /// The query rule: trimmed; at most `aiReportQueryBytes` UTF-8 bytes as it is; a longer one
    /// becomes its longest prefix of whole characters within `aiReportQueryCutBytes` bytes, then
    /// "…". The search itself is never cut.
    public static func queryCopy(_ query: String) -> String {
        cut(query.trimmingCharacters(in: .whitespacesAndNewlines), limit: FixedChoices.aiReportQueryBytes)
    }

    /// `text` as it is when it fits in `limit` UTF-8 bytes, else whole extended grapheme clusters
    /// within `limit - 3` bytes followed by "…": never inside a UTF-8 sequence, a combining mark,
    /// a flag or an emoji sequence.
    public static func cut(_ text: String, limit: Int) -> String {
        guard text.utf8.count > limit else { return text }
        let room = limit - 3
        var used = 0
        var end = text.startIndex
        for index in text.indices {
            let size = text[index].utf8.count
            guard used + size <= room else { break }
            used += size
            end = text.index(after: index)
        }
        return String(text[..<end]) + "…"
    }

    /// The URL rule: http or https only (else nil); user info, query and fragment removed;
    /// scheme and host lowercased; longer than `aiReportURLBytes` after that, cut to the scheme
    /// and host (with its port). A host with anything but letters, digits, "." and "-" (and an
    /// address literal's ":" "[" "]") is nil too: no percent escape, zone or non-ASCII byte, so
    /// the phone and the server write every address alike.
    public static func sanitizedURL(_ string: String) -> String? {
        // A percent escape or a zone in the address's authority is refused as the server does,
        // before Foundation decodes it.
        if let start = string.range(of: "://") {
            let authority = string[start.upperBound...].prefix { !"/?#".contains($0) }
            if authority.contains("%") { return nil }
        }
        guard var parts = URLComponents(string: string), let scheme = parts.scheme?.lowercased(),
              scheme == "http" || scheme == "https", let host = parts.encodedHost, !host.isEmpty,
              host.utf8.allSatisfy(Self.isHostByte)
        else { return nil }
        parts.scheme = scheme
        parts.encodedHost = host.lowercased()
        parts.user = nil
        parts.password = nil
        parts.query = nil
        parts.fragment = nil
        guard let full = parts.string else { return nil }
        guard full.utf8.count > FixedChoices.aiReportURLBytes else { return full }
        parts.percentEncodedPath = ""
        return parts.string
    }

    private static func isHostByte(_ b: UInt8) -> Bool {
        switch b {
        case UInt8(ascii: "a")...UInt8(ascii: "z"), UInt8(ascii: "A")...UInt8(ascii: "Z"), UInt8(ascii: "0")...UInt8(ascii: "9"): true
        case UInt8(ascii: "."), UInt8(ascii: "-"), UInt8(ascii: ":"), UInt8(ascii: "["), UInt8(ascii: "]"): true
        default: false
        }
    }
}
