import Foundation

/// Who a share goes to, in the order they were tapped. A pick stays picked while a search hides it,
/// so Send names every pick, shown or not.
public struct SharePicks<ID: Hashable & Sendable>: Equatable, Sendable {
    public private(set) var ids: [ID]

    public init(_ ids: [ID] = []) {
        var seen = Set<ID>()
        self.ids = ids.filter { seen.insert($0).inserted }
    }

    public var isEmpty: Bool { ids.isEmpty }
    public var count: Int { ids.count }

    public func contains(_ id: ID) -> Bool { ids.contains(id) }

    /// Answers whether it is picked now.
    @discardableResult
    public mutating func toggle(_ id: ID) -> Bool {
        if let index = ids.firstIndex(of: id) {
            ids.remove(at: index)
            return false
        }
        ids.append(id)
        return true
    }

    /// Keeps only the picks still listed.
    public mutating func keep(_ listed: some Sequence<ID>) {
        let listed = Set(listed)
        ids.removeAll { !listed.contains($0) }
    }

    public func picked<Item: Identifiable>(in items: [Item]) -> [Item] where Item.ID == ID {
        let byID = Dictionary(items.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return ids.compactMap { byID[$0] }
    }
}
