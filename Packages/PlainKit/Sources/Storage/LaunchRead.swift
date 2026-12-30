import BrowserCore
import Foundation
import PerfSignposts
import os

/// A store's read, at launch, of what the person keeps in Storage (per-site choices, settings, the
/// Downloads list). A read that fails never stands for "nothing there": the store stays unloaded,
/// answers from what this launch did and keeps that for when the read works. The read goes again after
/// `FixedChoices.storeReadRetryDelay`, at the store's next load, or at `finished()`.
@MainActor
public final class LaunchRead {
    static let log = Logger(subsystem: Signposts.subsystem, category: "readFailure")

    private let site: StaticString
    private let retryDelay: Duration
    private var body: (() async throws -> Void)?
    private var failed = false
    private var retryScheduled = false
    private var reading: Task<Void, Never>?

    /// `site` names the store in the log (a constant, never a value). `retryDelay`: tests only.
    public init(_ site: StaticString, retryDelay: Duration = FixedChoices.storeReadRetryDelay) {
        self.site = site
        self.retryDelay = retryDelay
    }

    /// Runs `body`, the store's read. `body` throws when the read failed (it must then leave the store
    /// unloaded) and returns when the store is loaded or has nothing to read.
    public func run(_ body: @escaping () async throws -> Void) async {
        self.body = body
        await attempt()
    }

    /// Tests: runs a failed read again now.
    public func finished() async {
        if let reading { await reading.value }
        guard failed else { return }
        await attempt()
    }

    private func attempt() async {
        if let reading { return await reading.value }
        guard let body else { return }
        // The task clears this itself as it ends, so a retry it schedules never finds it set. It starts
        // only after this method's next suspension, so the assignment comes first.
        let task = Task {
            do {
                try await body()
                self.failed = false
                self.reading = nil
            } catch {
                self.failed = true
                self.reading = nil
                let nsError = error as NSError
                let domain = nsError.domain, code = nsError.code, site = self.site
                Self.log.error("read failed at \(site, privacy: .public): \(domain, privacy: .public) \(code, privacy: .public)")
                self.retryLater()
            }
        }
        reading = task
        await task.value
    }

    private func retryLater() {
        guard !retryScheduled else { return }
        retryScheduled = true
        Task {
            try? await Task.sleep(for: self.retryDelay)
            self.retryScheduled = false
            if self.failed { await self.attempt() }
        }
    }
}
