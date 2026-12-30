#if os(iOS)
import CallKit
import Foundation

/// Says whether a call is going on (it rings, is dialled, talks or is held), in the phone, FaceTime or
/// another app that tells iOS about its calls. Never who, and it needs no permission. An interruption's
/// own notices can't say it: Plain can be in front again with the call still going, and the end of an
/// interruption is not always reported.
final class CallWatch: NSObject, CXCallObserverDelegate, @unchecked Sendable {
    /// The first look can wait for iOS, so never on the main thread or the soundtrack's own queue.
    private let queue = DispatchQueue(label: "plain.soundtrack.calls", qos: .userInitiated)
    private let changed: @Sendable (Bool) -> Void
    private var observer: CXCallObserver?
    private var isCalling = false

    /// `changed` runs on the watch's queue: with true for a call already going, then on each change.
    init(changed: @escaping @Sendable (Bool) -> Void) {
        self.changed = changed
        super.init()
        queue.async { [weak self] in
            guard let self else { return }
            let observer = CXCallObserver()
            observer.setDelegate(self, queue: queue)
            self.observer = observer
            look(at: observer)
        }
    }

    func callObserver(_ callObserver: CXCallObserver, callChanged call: CXCall) {
        look(at: callObserver)
    }

    private func look(at observer: CXCallObserver) {
        let now = observer.calls.contains { !$0.hasEnded }
        guard now != isCalling else { return }
        isCalling = now
        changed(now)
    }
}
#endif
