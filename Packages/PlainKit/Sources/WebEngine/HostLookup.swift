import Darwin
import Dispatch
import Foundation
import Synchronization

/// Asks the system's resolver whether names have an address, before Plain offers them as the
/// site a typed address meant (`HostCorrection`). One `getaddrinfo` per name on a utility queue,
/// never the main thread or Swift's cooperative pool (it blocks its thread); all of them at
/// once, each answer or the time limit, whichever comes first.
nonisolated public enum HostLookup {
    /// The names among `hosts` that resolved within `timeout`. A name that answers late counts
    /// as not there; its lookup finishes on its queue and is dropped.
    public static func resolving(_ hosts: [String], timeout: Duration) async -> Set<String> {
        await withTaskGroup(of: (String, Bool).self) { group in
            for host in Set(hosts) {
                group.addTask { (host, await resolves(host, timeout: timeout)) }
            }
            var found = Set<String>()
            for await (host, resolved) in group where resolved { found.insert(host) }
            return found
        }
    }

    /// Whether `host` has an address, false when there is none or no answer within `timeout`.
    public static func resolves(_ host: String, timeout: Duration) async -> Bool {
        let once = Once()
        return await withCheckedContinuation { continuation in
            once.set(continuation)
            queue.async {
                once.resume(lookup(host))
            }
            queue.asyncAfter(deadline: .now() + timeout.timeInterval) {
                once.resume(false)
            }
        }
    }

    private static let queue = DispatchQueue(label: "Plain.HostLookup", qos: .utility, attributes: .concurrent)

    /// `getaddrinfo` for a TCP address of any family the device can reach now (`AI_ADDRCONFIG`).
    private static func lookup(_ host: String) -> Bool {
        var hints = addrinfo()
        hints.ai_family = AF_UNSPEC
        hints.ai_socktype = SOCK_STREAM
        hints.ai_flags = AI_ADDRCONFIG
        var result: UnsafeMutablePointer<addrinfo>?
        let status = getaddrinfo(host, "443", &hints, &result)
        if let result { freeaddrinfo(result) }
        return status == 0
    }

    /// Resumes its continuation once: the first of the answer and the time limit wins.
    private final class Once: Sendable {
        private let state = Mutex<CheckedContinuation<Bool, Never>?>(nil)

        func set(_ continuation: CheckedContinuation<Bool, Never>) {
            state.withLock { $0 = continuation }
        }

        func resume(_ value: Bool) {
            let continuation = state.withLock { state -> CheckedContinuation<Bool, Never>? in
                defer { state = nil }
                return state
            }
            continuation?.resume(returning: value)
        }
    }
}

nonisolated extension Duration {
    fileprivate var timeInterval: TimeInterval {
        let (seconds, attoseconds) = components
        return TimeInterval(seconds) + TimeInterval(attoseconds) / 1e18
    }
}
