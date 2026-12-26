/// Toasts that wait while a sheet or the switcher is up (docs/state-rules.md, "Toasts"): failures
/// first, then in the order they came. One about the same thing takes the older one's place, and
/// news too old to matter is dropped.
nonisolated public struct WaitingToasts<Element> {
    private struct Item {
        var element: Element
        var id: String?
        var isFailure: Bool
        var since: ContinuousClock.Instant
    }

    private var items: [Item] = []

    public init() {}

    public var isEmpty: Bool { items.isEmpty }

    public mutating func add(_ element: Element, id: String? = nil, isFailure: Bool = false, at now: ContinuousClock.Instant = .now) {
        if let id { remove(id) }
        items.append(Item(element: element, id: id, isFailure: isFailure, since: now))
    }

    public mutating func remove(_ id: String) { items.removeAll { $0.id == id } }

    public mutating func next(at now: ContinuousClock.Instant = .now) -> Element? {
        items.removeAll { !$0.isFailure && now - $0.since > FixedChoices.toastStaleAfter }
        guard !items.isEmpty else { return nil }
        return items.remove(at: items.firstIndex { $0.isFailure } ?? 0).element
    }
}
