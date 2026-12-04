import Foundation
import Soundtrack

/// What Settings > About shows: the version, where the source lives, and the license texts.
public nonisolated struct AboutInfo: Sendable {
    /// A license or notice text shipped with the app, read from disk only when opened.
    public struct Document: Sendable, Hashable, Identifiable {
        /// Where the text is. Found only when the document is opened, off the main thread.
        public enum Source: Sendable, Hashable {
            case file(URL)
            /// The notice that ships with the intro's music (the Soundtrack module's resources).
            case introMusic
        }

        public var title: String
        public var source: Source
        public var id: String { title }

        public init(title: String, fileURL: URL) {
            self.title = title
            source = .file(fileURL)
        }

        public init(title: String, source: Source) {
            self.title = title
            self.source = source
        }
    }

    public var name: String
    public var version: String
    public var build: String
    public var sourceURL: URL
    public var documents: [Document]

    public init(name: String, version: String, build: String, sourceURL: URL = AboutInfo.sourceURL, documents: [Document]) {
        self.name = name
        self.version = version
        self.build = build
        self.sourceURL = sourceURL
        self.documents = documents
    }

    /// Plain is AGPL-3.0, so its source is always one tap away.
    public static let sourceURL = URL(string: "https://github.com/theabecaster/plainbrowser")!

    /// The main bundle's name and version. The app adds its license documents with `documents`.
    public static var current: AboutInfo {
        let info = Bundle.main.infoDictionary ?? [:]
        return AboutInfo(
            name: info["CFBundleDisplayName"] as? String ?? "Plain",
            version: info["CFBundleShortVersionString"] as? String ?? "?",
            build: info["CFBundleVersion"] as? String ?? "?",
            documents: credits
        )
    }

    /// Notices that must ship with what Plain bundles: the intro music's soundfont (MIT) asks
    /// for its acknowledgements with every derivative, and the rendered clips are one.
    static var credits: [Document] {
        [Document(title: "Intro Music", source: .introMusic)]
    }

    /// "Version 0.1.0 (1)".
    public var versionLine: String { "Version \(version) (\(build))" }

    /// Reads a document's text off the main thread. Nil when it can't be read.
    @concurrent
    public static func text(of document: Document) async -> String? {
        let url: URL? = switch document.source {
        case let .file(url): url
        case .introMusic: SoundtrackCredits.noticeURL
        }
        return url.flatMap { try? String(contentsOf: $0, encoding: .utf8) }
    }
}
