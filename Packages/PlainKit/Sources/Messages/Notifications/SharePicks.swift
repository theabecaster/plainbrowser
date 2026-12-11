import Foundation

/// Who a share goes to: the picks of Send in Plain's grid and of the Share extension's, in the
/// order they were tapped. A pick stays picked while a search hides it, so Send names every pick,
/// shown or not; several picks are separate sends, never a group (docs/decisions.md, "Send in
/// Plain: a grid of people").
public struct SharePicks<ID: Hashable & Sendable>: Equatable, Sendable {
    public private(set) var ids: [ID]

    public init(_ ids: [ID] = []) {
        var seen = Set<ID>()
        self.ids = ids.filter { seen.insert($0).inserted }
    }

    public var isEmpty: Bool { ids.isEmpty }
    public var count: Int { ids.count }

    public func contains(_ id: ID) -> Bool { ids.contains(id) }

    /// A tap: picks it, or unpicks it when it was picked. Answers whether it is picked now.
    @discardableResult
    public mutating func toggle(_ id: ID) -> Bool {
        if let index = ids.firstIndex(of: id) {
            ids.remove(at: index)
            return false
        }
        ids.append(id)
        return true
    }

    /// Keeps only the picks still listed (a chat that left the list is unpicked with it).
    public mutating func keep(_ listed: some Sequence<ID>) {
        let listed = Set(listed)
        ids.removeAll { !listed.contains($0) }
    }

    /// The picked items, in pick order, from a list that holds them.
    public func picked<Item: Identifiable>(in items: [Item]) -> [Item] where Item.ID == ID {
        let byID = Dictionary(items.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return ids.compactMap { byID[$0] }
    }
}
