#if canImport(UIKit)
import BrowserCore
import Foundation
import os
import SwiftUI
import Translation
import UIKit
import WebEngine

/// Translate Page's engine: Apple's Translation framework, on the device
/// (`FixedChoices.translationOnDevice`; docs/research/translate.md). The web engine finds the
/// text and puts translations back; this only answers which language to use and translates.
///
/// Sessions are made without a view (`TranslationSession(installedSource:target:)`, iOS 26), so
/// translating needs no SwiftUI. Only a language that isn't downloaded yet needs the system's
/// download sheet, which the framework shows only from a SwiftUI `translationTask`: a 1-point
/// invisible host is added to the browser for that one question and removed after it.
///
/// The framework doesn't run in the simulator; UI tests use `TestPageTranslator`.
final class AppleTranslator: PageTranslator {
    /// Where the download sheet is shown from (the browser).
    weak var presenter: UIViewController?
    private let logger = Logger(subsystem: "dev.abrahamgonzalez.plainbrowser", category: "translate")
    /// Each page language's answer, for this launch: the check runs on every page load.
    private var targets: [String: Locale.Language?] = [:]
    /// One session per pair, reused for every batch.
    private var sessions: [String: SessionBox] = [:]
    /// The last batch asked of each session: batches run one after another, never two at once on
    /// one session (the framework's session is not `Sendable`).
    private var lastBatch: [String: Task<Void, Never>] = [:]

    func target(for language: Locale.Language) async -> Locale.Language? {
        let key = language.maximalIdentifier
        if let known = targets[key] { return known }
        let preferred = Locale.preferredLanguages
        var answer: Locale.Language?
        if !PageLanguage.isRead(key, preferred: preferred) {
            let availability = LanguageAvailability()
            for identifier in preferred {
                let candidate = Locale.Language(identifier: identifier)
                if await availability.status(from: language, to: candidate) != .unsupported {
                    answer = candidate
                    break
                }
            }
        }
        targets[key] = answer
        return answer
    }

    func prepare(from source: Locale.Language, to target: Locale.Language) async -> Bool {
        switch await LanguageAvailability().status(from: source, to: target) {
        case .installed: return true
        case .supported: return await askToDownload(source, target)
        case .unsupported: return false
        @unknown default: return false
        }
    }

    func translate(_ texts: [String], from source: Locale.Language, to target: Locale.Language) async throws -> [String] {
        try await run(from: source, to: target, retry: true) { try await $0.translate(texts) }
    }

    /// A block's runs go as one `AttributedString`, each run marked, so the sentence is
    /// translated with its context and each part comes back to its node. A unit whose marks
    /// don't all come back (the framework merged or dropped one) is translated run by run.
    func translate(units: [[String]], from source: Locale.Language, to target: Locale.Language) async throws -> [[String]] {
        let answers = try await run(from: source, to: target, retry: true) { try await $0.translate(units: units) }
        let lost = answers.indices.filter { answers[$0] == nil }
        guard !lost.isEmpty else { return answers.map { $0! } }
        logger.notice("translate: \(lost.count, privacy: .public) of \(units.count, privacy: .public) blocks lost their runs; translated run by run")
        let alone = try await PageTranslationRuns.eachRunAlone(lost.map { units[$0] }) {
            try await self.translate($0, from: source, to: target)
        }
        var out = answers
        for (index, runs) in zip(lost, alone) { out[index] = runs }
        return out.map { $0! }
    }

    /// Runs `work` on the pair's session, one batch after another on that session.
    private func run<T: Sendable>(
        from source: Locale.Language, to target: Locale.Language, retry: Bool,
        _ work: @escaping @Sendable (SessionBox) async throws -> T
    ) async throws -> T {
        let key = "\(source.maximalIdentifier)>\(target.maximalIdentifier)"
        let box = sessions[key] ?? SessionBox(source: source, target: target)
        sessions[key] = box
        let previous = lastBatch[key]
        let batch = Task { () -> Result<T, any Error> in
            await previous?.value
            do { return .success(try await work(box)) } catch { return .failure(error) }
        }
        lastBatch[key] = Task { _ = await batch.value }
        do {
            return try await batch.value.get()
        } catch {
            // A language deleted in Settings since the page was checked: ask again, once.
            logger.notice("translation failed: \(String(describing: error), privacy: .public)")
            if sessions[key] === box { sessions[key] = nil }
            guard retry, await askToDownload(source, target) else { throw error }
            // Through the chain again, with a new session.
            return try await run(from: source, to: target, retry: false, work)
        }
    }

    /// The system's download sheet for the pair. True once both languages are on the device.
    private func askToDownload(_ source: Locale.Language, _ target: Locale.Language) async -> Bool {
        guard let presenter, presenter.view.window != nil else { return false }
        return await withCheckedContinuation { continuation in
            var host: UIHostingController<DownloadPrompt>?
            let prompt = DownloadPrompt(configuration: .init(source: source, target: target)) { ready in
                guard let shown = host else { return }
                host = nil
                shown.willMove(toParent: nil)
                shown.view.removeFromSuperview()
                shown.removeFromParent()
                continuation.resume(returning: ready)
            }
            let controller = UIHostingController(rootView: prompt)
            controller.view.frame = CGRect(x: 0, y: 0, width: 1, height: 1)
            controller.view.backgroundColor = .clear
            controller.view.isUserInteractionEnabled = false
            host = controller
            presenter.addChild(controller)
            presenter.view.addSubview(controller.view)
            controller.didMove(toParent: presenter)
        }
    }

    /// Asks the framework to make the pair ready; the sheet is the system's.
    private struct DownloadPrompt: View {
        let configuration: TranslationSession.Configuration
        let done: @MainActor (Bool) -> Void

        var body: some View {
            Color.clear
                .frame(width: 1, height: 1)
                .translationTask(configuration) { session in
                    let ready = await SessionBox(session).prepare()
                    done(ready)
                }
        }
    }
}

/// A session and its pair. The framework's session is not `Sendable`: `AppleTranslator` chains the
/// batches so one session never runs two at once, and the framework works off the main thread.
private nonisolated final class SessionBox: @unchecked Sendable {
    let session: TranslationSession

    init(source: Locale.Language, target: Locale.Language) {
        session = TranslationSession(installedSource: source, target: target, preferredStrategy: .lowLatency)
    }

    /// The session SwiftUI's `translationTask` hands over, for the download question.
    init(_ session: TranslationSession) {
        self.session = session
    }

    /// Shows the system's download sheet when needed; true once the pair is ready.
    func prepare() async -> Bool {
        (try? await session.prepareTranslation()) != nil
    }

    func translate(_ texts: [String]) async throws -> [String] {
        let responses = try await session.translations(from: texts.map { TranslationSession.Request(sourceText: $0) })
        return responses.map(\.targetText)
    }

    /// `units` in one batch: a one-run unit as plain text, a longer one as an `AttributedString`
    /// whose runs carry their index (`PageTranslationRuns.attributed(_:)`). Nil for a unit whose
    /// runs didn't all come back.
    func translate(units: [[String]]) async throws -> [[String]?] {
        let requests = units.enumerated().map { index, runs in
            let id = String(index)
            guard runs.count > 1 else { return TranslationSession.Request(sourceText: runs.first ?? "", clientIdentifier: id) }
            return TranslationSession.Request(sourceText: PageTranslationRuns.attributed(runs), clientIdentifier: id)
        }
        let responses = try await session.translations(from: requests)
        guard responses.count == units.count else { throw CancellationError() }
        return zip(units, responses).map { runs, response in
            guard runs.count > 1 else { return [response.targetText] }
            return response.attributedTargetText.flatMap { PageTranslationRuns.runs(of: $0, source: runs) }
        }
    }
}

#if DEBUG
/// A stand-in for UI tests and screenshots in the simulator, where Apple's framework doesn't run
/// (`-PlainTestTranslator`): French reads as English from a small phrase book, anything else is
/// marked, so a translated page is easy to recognize.
final class TestPageTranslator: PageTranslator {
    static let phrases: [String: String] = [
        "Le marché du samedi": "The Saturday market",
        "Chaque samedi matin, la place du village se remplit d'étals colorés.": "Every Saturday morning, the village square fills with colorful stalls.",
        "Les producteurs locaux vendent des fruits, des légumes et du fromage.": "Local farmers sell fruit, vegetables and cheese.",
        "Lire la suite": "Read more",
        "Les horaires": "Opening hours",
        "Le marché ouvre à huit heures et ferme à midi.": "The market opens at eight and closes at noon.",
        "Venez tôt pour trouver le meilleur pain de la région.": "Come early to find the best bread in the region.",
        "Accueil": "Home",
    ]

    func target(for language: Locale.Language) async -> Locale.Language? {
        language.languageCode == "en" ? nil : Locale.Language(identifier: "en")
    }

    func prepare(from source: Locale.Language, to target: Locale.Language) async -> Bool { true }

    func translate(_ texts: [String], from source: Locale.Language, to target: Locale.Language) async throws -> [String] {
        try await Task.sleep(for: .milliseconds(150))
        return texts.map { Self.phrases[$0] ?? "[EN] \($0)" }
    }
}
#endif
#endif
