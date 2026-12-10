import Foundation
import Soundtrack

/// What Settings > About shows: the version, where the source lives, and the license texts.
public nonisolated struct AboutInfo: Sendable {
    /// A license or notice text shipped with the app, read from disk only when opened.
    public struct Document: Sendable, Hashable, Identifiable {
        /// Where the text is. Found only when the document is opened, off the main thread.
        public enum Source: Sendable, Hashable {
            case file(URL)
            /// The intro music's credits: `introMusicCredits`, shown as rows. The same list ships
            /// as text with the clips (the Soundtrack module's NOTICE.txt).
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

    /// One source of the intro's recording: what it is in the music, where it comes from, its
    /// license, and the page that says so.
    public struct Credit: Sendable, Hashable, Identifiable {
        public var part: String
        public var source: String
        public var license: String
        public var url: URL
        public var id: String { part }
    }

    /// Everything the intro's music was recorded from, and nothing else: every instrument's
    /// sample library (CC0 ones too, as a courtesy), the room, and the measurements that time
    /// the guitar. jRhodes3d and GuitarSet are CC BY 4.0 and ask for this credit.
    /// `docs/research/intro-sound.md` §9.
    public static let introMusicCredits: [Credit] = [
        Credit(part: String(localized: "Guitar"), source: "Spanish Classical Guitar, FreePats", license: "CC0 1.0",
               url: URL(string: "https://freepats.zenvoid.org/Guitar/acoustic-guitar.html")!),
        Credit(part: String(localized: "Guitar Hand Noises"), source: "Shinyguitar, Karoryfer Samples", license: "CC0 1.0",
               url: URL(string: "https://github.com/sfzinstruments/karoryfer.shinyguitar")!),
        Credit(part: String(localized: "Bass"), source: "Sneakybass, Karoryfer Samples", license: "CC0 1.0",
               url: URL(string: "https://github.com/sfzinstruments/karoryfer.sneakybass")!),
        Credit(part: String(localized: "Brushes", comment: "Drum brushes, an instrument in the music"), source: "Swirly Drums, Karoryfer Samples", license: "CC0 1.0",
               url: URL(string: "https://github.com/sfzinstruments/karoryfer.swirly-drums")!),
        Credit(part: String(localized: "Shaker and Vibraphone"), source: "VCSL, Versilian Studios", license: "CC0 1.0",
               url: URL(string: "https://github.com/sgossner/VCSL")!),
        Credit(part: "Rhodes", source: String(localized: "\("jRhodes3d") by \("Jeff Learman")", comment: "A sample library and its authors"), license: "CC BY 4.0",
               url: URL(string: "https://github.com/sfzinstruments/jlearman.jRhodes3d")!),
        Credit(part: String(localized: "Room", comment: "The recording room's sound (reverb) in the music"), source: "IM Reverbs, Voxengo",
               license: String(localized: "free to use", comment: "A license: the sounds are free to use"),
               url: URL(string: "https://www.voxengo.com/impulses/")!),
        Credit(part: String(localized: "Timing", comment: "The music's timing, measured from a data set"),
               source: String(localized: "\("GuitarSet") by \(["Xi", "Bittner", "Pauwels", "Ye", "Bello"].formatted(.list(type: .and)))", comment: "A sample library and its authors"),
               license: "CC BY 4.0",
               url: URL(string: "https://zenodo.org/records/3371780")!),
    ]

    public var name: String
    public var version: String
    public var build: String
    public var sourceURL: URL
    /// The privacy policy, the terms of use and the support page on this build's web host
    /// (App Store guidelines 5.1.1(i) and 1.2: the policy and a way to reach Plain, in the app).
    public var privacyPolicyURL: URL
    public var termsURL: URL
    public var supportURL: URL
    public var documents: [Document]

    public init(
        name: String, version: String, build: String, sourceURL: URL = AboutInfo.sourceURL,
        environment: PassportEnvironment = .current(), documents: [Document]
    ) {
        self.name = name
        self.version = version
        self.build = build
        self.sourceURL = sourceURL
        privacyPolicyURL = environment.privacyPolicyURL
        termsURL = environment.termsURL
        supportURL = environment.supportURL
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

    /// Credits for what Plain bundles: the sources of the intro's music (`introMusicCredits`).
    static var credits: [Document] {
        [Document(title: String(localized: "Intro Music"), source: .introMusic)]
    }

    /// "Version 1.0 (1)".
    public var versionLine: String { String(localized: "Version \(version) (\(build))") }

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
