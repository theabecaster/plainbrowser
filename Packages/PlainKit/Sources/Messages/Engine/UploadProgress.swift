import BrowserCore
import Foundation

/// One message's way out as one fraction: its items one after another, each prepared, sealed and
/// uploaded. Pure. That it never goes back is `MessagesEngine.emitTransfer`'s part.
struct UploadProgress: Sendable {
    enum Step: Sendable, Equatable {
        case preparing(Double)
        case sealing
        case uploading(Double)
        case done
    }

    /// Where each item begins, and how much of the message's bar it has.
    private var starts: [Double] = []
    private var shares: [Double] = []

    /// - Parameter sizes: each item's bytes, in the order they go.
    init(sizes: [Int64]) {
        let total = Double(sizes.reduce(0) { $0 + max(0, $1) })
        let least = min(FixedChoices.messagesItemLeastShare, 1 / Double(max(1, sizes.count)))
        let raw = sizes.map { total > 0 ? max(least, Double(max(0, $0)) / total) : least }
        let sum = raw.reduce(0, +)
        var start = 0.0
        for value in raw {
            let share = value / sum * FixedChoices.messagesUploadedShare
            starts.append(start)
            shares.append(share)
            start += share
        }
    }

    /// The share of an item's way that making it smaller takes. A file goes as it is.
    static func preparingShare(_ kind: StoredAttachmentKind) -> Double {
        switch kind {
        case .video: FixedChoices.messagesVideoPreparingShare
        case .file: 0
        default: FixedChoices.messagesPhotoPreparingShare
        }
    }

    /// The message's fraction with item `index` at `step`, every item before it done.
    func fraction(item index: Int, kind: StoredAttachmentKind, _ step: Step) -> Double {
        guard starts.indices.contains(index) else { return 0 }
        return starts[index] + shares[index] * Self.within(kind, step)
    }

    /// An item's own way, 0 to 1. One that was prepared before (a retry) starts after that part:
    /// it is done.
    static func within(_ kind: StoredAttachmentKind, _ step: Step) -> Double {
        let preparing = preparingShare(kind)
        let sealed = preparing + (1 - preparing) * FixedChoices.messagesSealingShare
        func clamped(_ value: Double) -> Double { value.isFinite ? min(max(value, 0), 1) : 0 }
        return switch step {
        case .preparing(let done): preparing * clamped(done)
        case .sealing: preparing
        case .uploading(let done): sealed + (1 - sealed) * clamped(done)
        case .done: 1
        }
    }
}
