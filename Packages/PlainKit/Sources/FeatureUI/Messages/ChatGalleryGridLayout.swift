#if os(iOS)
import DesignSystem
import UIKit

/// Supplies per-section layout specs and lightweight change keys to `ChatGalleryGridLayout`.
@MainActor
protocol ChatGalleryGridLayoutDelegate: AnyObject {
    /// Cheap O(1) identity and version for `section`, used to detect which sections changed
    /// without re-measuring untouched sections.
    func gridLayout(_ layout: ChatGalleryGridLayout, sectionKeyFor section: Int) -> ChatGalleryGridLayout.SectionKey?
    /// Computes the layout specification for `section` at `width`.
    func gridLayout(_ layout: ChatGalleryGridLayout, specForSection section: Int, width: CGFloat) -> ChatGalleryGridLayout.Spec
}

/// Custom collection view layout for Info's Media tab: O(changed sections) `prepare()`,
/// binary-searched visible section lookup, and O(1) index math for square media tiles so
/// landings on a large gallery never re-solve untouched sections.
@MainActor
final class ChatGalleryGridLayout: UICollectionViewLayout {
    static let cardDecorationKind = "ChatGalleryGridLayout.card"
    static let separatorDecorationKind = "ChatGalleryGridLayout.separator"

    nonisolated struct SectionKey: Equatable {
        var id: AnyHashable
        var version: AnyHashable
    }

    nonisolated enum Spec: Equatable {
        case rows(heights: [CGFloat], card: Bool, separators: Bool, insets: NSDirectionalEdgeInsets)
        case fixed(height: CGFloat, insets: NSDirectionalEdgeInsets)
        case grid(count: Int, side: CGFloat, columns: Int, gap: CGFloat, headerHeight: CGFloat?, bottomInset: CGFloat)
        case empty
    }

    nonisolated struct UpdateHint: Equatable, Sendable {
        /// Section indices removed (in pre-update numbering).
        var removed: IndexSet = []
        /// Section indices inserted (in post-update numbering).
        var inserted: IndexSet = []
        /// Section indices whose items changed (in post-update numbering).
        var changed: IndexSet = []
    }

    private struct SectionEntry {
        var key: SectionKey?
        var spec: Spec
        var originY: CGFloat
        var height: CGFloat
        var rowOffsets: [CGFloat]
        var rowsTotalHeight: CGFloat
    }

    weak var delegate: (any ChatGalleryGridLayoutDelegate)?

    private var sections: [SectionEntry] = []
    private var dirtySections = Set<Int>()
    private var needsFullRecompute = true
    private var needsDataSourceSync = false
    private var hasPrepared = false
    private var preparedWidth: CGFloat = 0
    private var preparedCategory: UIContentSizeCategory = .unspecified
    private var preparedDisplayScale: CGFloat = 0
    private var preparedLayoutDirection: UITraitEnvironmentLayoutDirection = .leftToRight
    private var contentHeight: CGFloat = 0
    /// True after a data-source invalidation until `prepare()` runs, so `prepare()` records
    /// `syncedInCurrentBatch` only for batch updates and not for standalone initial layouts.
    private var inDataSourceUpdate = false
    /// Set when `prepare()` already synced `sections` for the current batch update so a
    /// subsequent `prepare(forCollectionViewUpdates:)` only re-measures explicitly reloaded sections.
    private var syncedInCurrentBatch = false
    private var measuredInCurrentBatch = Set<Int>()
    /// Optional section-level delta hint supplied before a diffable section apply so
    /// `recomputeIncremental` splices and visits only changed/inserted sections.
    private var pendingUpdateHint: UpdateHint?

    #if DEBUG
    /// Cumulative count of sections whose `Spec` was recomputed during `prepare()` or updates.
    private(set) var sectionsMeasuredForTest = 0
    /// Cumulative count of `sectionKeyFor` delegate calls made by the layout.
    private(set) var sectionsVisitedForTest = 0
    #endif

    override init() {
        super.init()
        register(ChatGalleryCardDecorationView.self, forDecorationViewOfKind: Self.cardDecorationKind)
        register(ChatGallerySeparatorDecorationView.self, forDecorationViewOfKind: Self.separatorDecorationKind)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    /// Drops cached section layouts so the next `prepare()` performs a full recompute (used on
    /// Dynamic Type trait changes and tab layout swaps).
    func invalidateCaches() {
        needsFullRecompute = true
        needsDataSourceSync = false
        dirtySections.removeAll(keepingCapacity: true)
        inDataSourceUpdate = false
        syncedInCurrentBatch = false
        measuredInCurrentBatch.removeAll(keepingCapacity: true)
        pendingUpdateHint = nil
        sections.removeAll(keepingCapacity: true)
        contentHeight = 0
        hasPrepared = false
    }

    /// Supplies section-level delta indices before a diffable section apply so
    /// `recomputeIncremental` splices `sections` and visits only changed/inserted sections.
    func setUpdateHint(_ hint: UpdateHint) {
        guard let existing = pendingUpdateHint else {
            pendingUpdateHint = hint
            return
        }
        guard hint.removed.isEmpty else {
            pendingUpdateHint = nil
            return
        }
        if hint.inserted.isEmpty {
            var merged = existing
            merged.changed.formUnion(hint.changed)
            pendingUpdateHint = merged
            return
        }
        let sortedNewInserts = Array(hint.inserted)
        func shift(_ index: Int) -> Int {
            var adjusted = index
            for insertAt in sortedNewInserts {
                if insertAt <= adjusted {
                    adjusted += 1
                } else {
                    break
                }
            }
            return adjusted
        }
        var shiftedInserted = IndexSet()
        for idx in existing.inserted { shiftedInserted.insert(shift(idx)) }
        shiftedInserted.formUnion(hint.inserted)
        var shiftedChanged = IndexSet()
        for idx in existing.changed { shiftedChanged.insert(shift(idx)) }
        shiftedChanged.formUnion(hint.changed)
        pendingUpdateHint = UpdateHint(
            removed: existing.removed,
            inserted: shiftedInserted,
            changed: shiftedChanged
        )
    }

    /// Clears any unconsumed update hint so the next `prepare()` falls back to the full path.
    func clearUpdateHint() {
        pendingUpdateHint = nil
    }

    // MARK: Invalidation

    override func shouldInvalidateLayout(forBoundsChange newBounds: CGRect) -> Bool {
        guard let collectionView else { return false }
        let newWidth = effectiveWidth(for: collectionView, boundsWidth: newBounds.width)
        let currentWidth = effectiveWidth(for: collectionView, boundsWidth: collectionView.bounds.width)
        return abs(newWidth - currentWidth) > 0.001 || (hasPrepared && abs(newWidth - preparedWidth) > 0.001)
    }

    override func invalidationContext(forBoundsChange newBounds: CGRect) -> UICollectionViewLayoutInvalidationContext {
        let context = super.invalidationContext(forBoundsChange: newBounds)
        if let collectionView {
            let newWidth = effectiveWidth(for: collectionView, boundsWidth: newBounds.width)
            let currentWidth = effectiveWidth(for: collectionView, boundsWidth: collectionView.bounds.width)
            if abs(newWidth - currentWidth) > 0.001 || (hasPrepared && abs(newWidth - preparedWidth) > 0.001) {
                needsFullRecompute = true
            }
        }
        return context
    }

    override func invalidateLayout(with context: UICollectionViewLayoutInvalidationContext) {
        super.invalidateLayout(with: context)
        if context.invalidateDataSourceCounts {
            if hasPrepared {
                needsDataSourceSync = true
            } else {
                needsFullRecompute = true
            }
            inDataSourceUpdate = true
            syncedInCurrentBatch = false
            measuredInCurrentBatch.removeAll(keepingCapacity: true)
            return
        }
        if context.invalidateEverything {
            if hasPrepared {
                needsDataSourceSync = true
            } else {
                needsFullRecompute = true
            }
            return
        }
        if let items = context.invalidatedItemIndexPaths {
            for indexPath in items where !indexPath.isEmpty {
                dirtySections.insert(indexPath.section)
            }
        }
        if let supplementaries = context.invalidatedSupplementaryIndexPaths {
            for indexPaths in supplementaries.values {
                for indexPath in indexPaths where !indexPath.isEmpty {
                    dirtySections.insert(indexPath.section)
                }
            }
        }
        if let decorations = context.invalidatedDecorationIndexPaths {
            for indexPaths in decorations.values {
                for indexPath in indexPaths where !indexPath.isEmpty {
                    dirtySections.insert(indexPath.section)
                }
            }
        }
    }

    // MARK: Preparation and updates

    override func prepare() {
        super.prepare()
        guard let collectionView else { return }
        let width = effectiveWidth(for: collectionView, boundsWidth: collectionView.bounds.width)
        let traits = collectionView.traitCollection
        let category = traits.preferredContentSizeCategory
        let scale = traits.displayScale
        let direction = traits.layoutDirection
        let sectionCount = collectionView.numberOfSections

        let geometryChanged = !hasPrepared
            || abs(width - preparedWidth) > 0.001
            || category != preparedCategory
            || scale != preparedDisplayScale
            || direction != preparedLayoutDirection

        if needsFullRecompute || geometryChanged {
            recomputeAll(sectionCount: sectionCount, width: width, category: category, scale: scale, direction: direction)
            return
        }

        if !needsDataSourceSync && dirtySections.isEmpty && sectionCount == sections.count {
            return
        }

        recomputeIncremental(sectionCount: sectionCount, width: width)
    }

    override func prepare(forCollectionViewUpdates updateItems: [UICollectionViewUpdateItem]) {
        super.prepare(forCollectionViewUpdates: updateItems)
        guard !updateItems.isEmpty else { return }

        if syncedInCurrentBatch {
            // `prepare()` already synced `sections` to the post-update data source. Re-measure any
            // explicitly reloaded section that was not already measured in this batch.
            guard let collectionView, let delegate else { return }
            let width = effectiveWidth(for: collectionView, boundsWidth: collectionView.bounds.width)
            var reloaded = Set<Int>()
            for update in updateItems where update.updateAction == .reload {
                if let path = update.indexPathAfterUpdate ?? update.indexPathBeforeUpdate, !path.isEmpty {
                    let section = path.section
                    if sections.indices.contains(section), !measuredInCurrentBatch.contains(section) {
                        reloaded.insert(section)
                    }
                }
            }
            guard !reloaded.isEmpty else { return }
            var firstChanged: Int?
            for section in reloaded.sorted() {
                let key = sectionKey(for: section, delegate: delegate)
                let spec = delegate.gridLayout(self, specForSection: section, width: width)
                sections[section] = Self.makeEntry(key: key, spec: spec, originY: sections[section].originY)
                measuredInCurrentBatch.insert(section)
                #if DEBUG
                sectionsMeasuredForTest += 1
                #endif
                firstChanged = min(firstChanged ?? section, section)
            }
            if let firstChanged {
                recomputeOrigins(from: firstChanged)
            }
            return
        }

        // `prepare(forCollectionViewUpdates:)` ran before `prepare()`: sync sections by key in the
        // upcoming `prepare()`, and mark explicitly reloaded sections dirty so they re-measure even
        // when their section key is unchanged.
        needsDataSourceSync = true
        for update in updateItems where update.updateAction == .reload {
            if let path = update.indexPathAfterUpdate ?? update.indexPathBeforeUpdate, !path.isEmpty,
               !measuredInCurrentBatch.contains(path.section) {
                dirtySections.insert(path.section)
            }
        }
    }

    override func finalizeCollectionViewUpdates() {
        super.finalizeCollectionViewUpdates()
        inDataSourceUpdate = false
        syncedInCurrentBatch = false
        measuredInCurrentBatch.removeAll(keepingCapacity: true)
    }

    // MARK: Attributes

    override var collectionViewContentSize: CGSize {
        CGSize(width: preparedWidth, height: contentHeight)
    }

    override func layoutAttributesForElements(in rect: CGRect) -> [UICollectionViewLayoutAttributes]? {
        guard !sections.isEmpty, preparedWidth > 0, !rect.isNull, !rect.isEmpty else { return [] }
        let start = firstSectionIndex(intersectingMinY: rect.minY)
        guard start < sections.count else { return [] }

        let isRTL = preparedLayoutDirection == .rightToLeft
        let hairline = currentHairlineHeight()
        var result: [UICollectionViewLayoutAttributes] = []

        for section in start..<sections.count {
            let entry = sections[section]
            if entry.originY >= rect.maxY { break }
            if entry.height <= 0 { continue }

            switch entry.spec {
            case .empty:
                continue

            case .fixed(let height, let insets):
                let x = isRTL ? insets.trailing : insets.leading
                let itemWidth = max(0, preparedWidth - insets.leading - insets.trailing)
                let frame = CGRect(x: x, y: entry.originY + insets.top, width: itemWidth, height: height)
                if frame.intersects(rect) {
                    let attrs = UICollectionViewLayoutAttributes(forCellWith: IndexPath(item: 0, section: section))
                    attrs.frame = frame
                    result.append(attrs)
                }

            case .rows(let heights, let card, let separators, let insets):
                guard !heights.isEmpty else { continue }
                let cardX = isRTL ? insets.trailing : insets.leading
                let cardWidth = max(0, preparedWidth - insets.leading - insets.trailing)
                let cardTop = entry.originY + insets.top
                if card {
                    let cardFrame = CGRect(x: cardX, y: cardTop, width: cardWidth, height: entry.rowsTotalHeight)
                    if cardFrame.intersects(rect) {
                        let attrs = UICollectionViewLayoutAttributes(
                            forDecorationViewOfKind: Self.cardDecorationKind,
                            with: IndexPath(item: 0, section: section)
                        )
                        attrs.frame = cardFrame
                        attrs.zIndex = -1
                        result.append(attrs)
                    }
                }
                let sepLead = Spacing.l
                let sepWidth = max(0, cardWidth - sepLead)
                let sepX = isRTL ? cardX : cardX + sepLead
                for item in 0..<heights.count {
                    let rowY = cardTop + entry.rowOffsets[item]
                    let rowHeight = heights[item]
                    let rowFrame = CGRect(x: cardX, y: rowY, width: cardWidth, height: rowHeight)
                    if rowFrame.intersects(rect) {
                        let attrs = UICollectionViewLayoutAttributes(forCellWith: IndexPath(item: item, section: section))
                        attrs.frame = rowFrame
                        result.append(attrs)
                    }
                    if separators, item < heights.count - 1, sepWidth > 0 {
                        let sepFrame = CGRect(x: sepX, y: rowY + rowHeight - hairline, width: sepWidth, height: hairline)
                        if sepFrame.intersects(rect) {
                            let attrs = UICollectionViewLayoutAttributes(
                                forDecorationViewOfKind: Self.separatorDecorationKind,
                                with: IndexPath(item: item, section: section)
                            )
                            attrs.frame = sepFrame
                            attrs.zIndex = 1
                            result.append(attrs)
                        }
                    }
                }

            case .grid(let count, let side, let columns, let gap, let headerHeight, _):
                guard count > 0, columns > 0 else { continue }
                let header = max(0, headerHeight ?? 0)
                if header > 0 {
                    let headerFrame = CGRect(x: 0, y: entry.originY, width: preparedWidth, height: header)
                    if headerFrame.intersects(rect) {
                        let attrs = UICollectionViewLayoutAttributes(
                            forSupplementaryViewOfKind: UICollectionView.elementKindSectionHeader,
                            with: IndexPath(item: 0, section: section)
                        )
                        attrs.frame = headerFrame
                        result.append(attrs)
                    }
                }
                let gridTop = entry.originY + header
                let rowStride = side + gap
                guard rowStride > 0, rect.maxY > gridTop else { continue }
                let totalRows = (count + columns - 1) / columns
                let firstRow = max(0, Int(floor((rect.minY - gridTop) / rowStride)))
                let lastRow = min(totalRows - 1, Int(floor((rect.maxY - gridTop) / rowStride)))
                guard firstRow <= lastRow else { continue }
                let horizontalGap = Self.horizontalGap(width: preparedWidth, side: side, columns: columns, minGap: gap)
                let colStride = side + horizontalGap
                for row in firstRow...lastRow {
                    let y = gridTop + CGFloat(row) * rowStride
                    guard y < rect.maxY, y + side > rect.minY else { continue }
                    let startItem = row * columns
                    let endItem = min(count, startItem + columns)
                    for item in startItem..<endItem {
                        let col = item - startItem
                        let visualCol = isRTL ? (columns - 1 - col) : col
                        let frame = CGRect(x: CGFloat(visualCol) * colStride, y: y, width: side, height: side)
                        if frame.intersects(rect) {
                            let attrs = UICollectionViewLayoutAttributes(forCellWith: IndexPath(item: item, section: section))
                            attrs.frame = frame
                            result.append(attrs)
                        }
                    }
                }
            }
        }
        return result
    }

    override func layoutAttributesForItem(at indexPath: IndexPath) -> UICollectionViewLayoutAttributes? {
        guard indexPath.count >= 2, sections.indices.contains(indexPath.section) else { return nil }
        let entry = sections[indexPath.section]
        let isRTL = preparedLayoutDirection == .rightToLeft

        switch entry.spec {
        case .empty:
            return nil

        case .fixed(let height, let insets):
            guard indexPath.item == 0 else { return nil }
            let x = isRTL ? insets.trailing : insets.leading
            let itemWidth = max(0, preparedWidth - insets.leading - insets.trailing)
            let attrs = UICollectionViewLayoutAttributes(forCellWith: indexPath)
            attrs.frame = CGRect(x: x, y: entry.originY + insets.top, width: itemWidth, height: height)
            return attrs

        case .rows(let heights, _, _, let insets):
            guard heights.indices.contains(indexPath.item) else { return nil }
            let x = isRTL ? insets.trailing : insets.leading
            let rowWidth = max(0, preparedWidth - insets.leading - insets.trailing)
            let attrs = UICollectionViewLayoutAttributes(forCellWith: indexPath)
            attrs.frame = CGRect(
                x: x,
                y: entry.originY + insets.top + entry.rowOffsets[indexPath.item],
                width: rowWidth,
                height: heights[indexPath.item]
            )
            return attrs

        case .grid(let count, let side, let columns, let gap, let headerHeight, _):
            guard indexPath.item >= 0, indexPath.item < count, columns > 0 else { return nil }
            let row = indexPath.item / columns
            let col = indexPath.item % columns
            let visualCol = isRTL ? (columns - 1 - col) : col
            let horizontalGap = Self.horizontalGap(width: preparedWidth, side: side, columns: columns, minGap: gap)
            let x = CGFloat(visualCol) * (side + horizontalGap)
            let y = entry.originY + max(0, headerHeight ?? 0) + CGFloat(row) * (side + gap)
            let attrs = UICollectionViewLayoutAttributes(forCellWith: indexPath)
            attrs.frame = CGRect(x: x, y: y, width: side, height: side)
            return attrs
        }
    }

    override func layoutAttributesForSupplementaryView(
        ofKind elementKind: String, at indexPath: IndexPath
    ) -> UICollectionViewLayoutAttributes? {
        guard elementKind == UICollectionView.elementKindSectionHeader,
              !indexPath.isEmpty,
              (indexPath.count < 2 || indexPath.item == 0),
              sections.indices.contains(indexPath.section) else { return nil }
        let entry = sections[indexPath.section]
        guard case .grid(let count, _, _, _, let headerHeight?, _) = entry.spec,
              count > 0, headerHeight > 0 else { return nil }
        let attrs = UICollectionViewLayoutAttributes(forSupplementaryViewOfKind: elementKind, with: indexPath)
        attrs.frame = CGRect(x: 0, y: entry.originY, width: preparedWidth, height: headerHeight)
        return attrs
    }

    override func layoutAttributesForDecorationView(
        ofKind elementKind: String, at indexPath: IndexPath
    ) -> UICollectionViewLayoutAttributes? {
        guard indexPath.count >= 2, sections.indices.contains(indexPath.section) else { return nil }
        let entry = sections[indexPath.section]
        guard case .rows(let heights, let card, let separators, let insets) = entry.spec, !heights.isEmpty else {
            return nil
        }
        let isRTL = preparedLayoutDirection == .rightToLeft
        let cardX = isRTL ? insets.trailing : insets.leading
        let cardWidth = max(0, preparedWidth - insets.leading - insets.trailing)
        let cardTop = entry.originY + insets.top

        if elementKind == Self.cardDecorationKind {
            guard card, indexPath.item == 0 else { return nil }
            let attrs = UICollectionViewLayoutAttributes(forDecorationViewOfKind: elementKind, with: indexPath)
            attrs.frame = CGRect(x: cardX, y: cardTop, width: cardWidth, height: entry.rowsTotalHeight)
            attrs.zIndex = -1
            return attrs
        }
        if elementKind == Self.separatorDecorationKind {
            guard separators, indexPath.item >= 0, indexPath.item < heights.count - 1 else { return nil }
            let sepLead = Spacing.l
            let sepWidth = max(0, cardWidth - sepLead)
            guard sepWidth > 0 else { return nil }
            let sepX = isRTL ? cardX : cardX + sepLead
            let hairline = currentHairlineHeight()
            let rowBottom = cardTop + entry.rowOffsets[indexPath.item] + heights[indexPath.item]
            let attrs = UICollectionViewLayoutAttributes(forDecorationViewOfKind: elementKind, with: indexPath)
            attrs.frame = CGRect(x: sepX, y: rowBottom - hairline, width: sepWidth, height: hairline)
            attrs.zIndex = 1
            return attrs
        }
        return nil
    }

    // MARK: Internals

    private func sectionKey(for section: Int, delegate: any ChatGalleryGridLayoutDelegate) -> SectionKey? {
        #if DEBUG
        sectionsVisitedForTest += 1
        #endif
        return delegate.gridLayout(self, sectionKeyFor: section)
    }

    private func recomputeAll(
        sectionCount: Int,
        width: CGFloat,
        category: UIContentSizeCategory,
        scale: CGFloat,
        direction: UITraitEnvironmentLayoutDirection
    ) {
        preparedWidth = width
        preparedCategory = category
        preparedDisplayScale = scale
        preparedLayoutDirection = direction
        hasPrepared = true
        needsFullRecompute = false
        needsDataSourceSync = false
        dirtySections.removeAll(keepingCapacity: true)
        pendingUpdateHint = nil
        let inBatch = inDataSourceUpdate || syncedInCurrentBatch
        if inDataSourceUpdate {
            syncedInCurrentBatch = true
            inDataSourceUpdate = false
        }
        measuredInCurrentBatch.removeAll(keepingCapacity: true)

        guard let delegate, sectionCount > 0 else {
            sections = []
            contentHeight = 0
            return
        }

        var next: [SectionEntry] = []
        next.reserveCapacity(sectionCount)
        var y: CGFloat = 0
        for section in 0..<sectionCount {
            let key = sectionKey(for: section, delegate: delegate)
            let spec = delegate.gridLayout(self, specForSection: section, width: width)
            let entry = Self.makeEntry(key: key, spec: spec, originY: y)
            next.append(entry)
            y += entry.height
            if inBatch {
                measuredInCurrentBatch.insert(section)
            }
            #if DEBUG
            sectionsMeasuredForTest += 1
            #endif
        }
        sections = next
        contentHeight = y
    }

    private func recomputeIncremental(sectionCount: Int, width: CGFloat) {
        let wasDataSourceSync = needsDataSourceSync || sectionCount != sections.count
        let dirty = dirtySections
        let hint = pendingUpdateHint
        pendingUpdateHint = nil

        needsDataSourceSync = false
        dirtySections.removeAll(keepingCapacity: true)
        let inBatch = inDataSourceUpdate || syncedInCurrentBatch
        if inDataSourceUpdate {
            syncedInCurrentBatch = true
            inDataSourceUpdate = false
        }

        guard let delegate, sectionCount > 0 else {
            sections = []
            contentHeight = 0
            return
        }

        if !wasDataSourceSync {
            var firstChanged: Int?
            for section in dirty.sorted() where sections.indices.contains(section) {
                let key = sectionKey(for: section, delegate: delegate)
                let spec = delegate.gridLayout(self, specForSection: section, width: width)
                let oldHeight = sections[section].height
                sections[section] = Self.makeEntry(key: key, spec: spec, originY: sections[section].originY)
                if inBatch {
                    measuredInCurrentBatch.insert(section)
                }
                #if DEBUG
                sectionsMeasuredForTest += 1
                #endif
                if sections[section].height != oldHeight {
                    firstChanged = min(firstChanged ?? section, section)
                }
            }
            if let firstChanged {
                recomputeOrigins(from: firstChanged)
            }
            return
        }

        if let hint, applyHintedSync(hint, sectionCount: sectionCount, width: width, dirty: dirty, inBatch: inBatch, delegate: delegate) {
            return
        }

        var oldByID: [AnyHashable: (index: Int, entry: SectionEntry)] = [:]
        oldByID.reserveCapacity(sections.count)
        for (index, entry) in sections.enumerated() {
            if let key = entry.key {
                oldByID[key.id] = (index, entry)
            }
        }

        let oldCount = sections.count
        var next: [SectionEntry] = []
        next.reserveCapacity(sectionCount)
        var firstChanged: Int?

        for section in 0..<sectionCount {
            let newKey = sectionKey(for: section, delegate: delegate)
            let isDirty = dirty.contains(section)
            if !isDirty, let newKey, let existing = oldByID[newKey.id], existing.entry.key == newKey {
                next.append(existing.entry)
                if existing.index != section {
                    firstChanged = min(firstChanged ?? section, section)
                }
            } else {
                let spec = delegate.gridLayout(self, specForSection: section, width: width)
                let prevOrigin = sections.indices.contains(section) ? sections[section].originY : 0
                let entry = Self.makeEntry(key: newKey, spec: spec, originY: prevOrigin)
                next.append(entry)
                if inBatch {
                    measuredInCurrentBatch.insert(section)
                }
                #if DEBUG
                sectionsMeasuredForTest += 1
                #endif
                firstChanged = min(firstChanged ?? section, section)
            }
        }

        sections = next
        if let firstChanged {
            recomputeOrigins(from: firstChanged)
        } else if sectionCount != oldCount {
            contentHeight = sections.last.map { $0.originY + $0.height } ?? 0
        }
    }

    private func applyHintedSync(
        _ hint: UpdateHint,
        sectionCount: Int,
        width: CGFloat,
        dirty: Set<Int>,
        inBatch: Bool,
        delegate: any ChatGalleryGridLayoutDelegate
    ) -> Bool {
        let oldCount = sections.count
        if let maxRemoved = hint.removed.last, maxRemoved >= oldCount {
            return false
        }
        let remainingCount = oldCount - hint.removed.count
        guard remainingCount + hint.inserted.count == sectionCount else {
            return false
        }
        if let maxInserted = hint.inserted.last, maxInserted >= sectionCount {
            return false
        }
        if let maxChanged = hint.changed.last, maxChanged >= sectionCount {
            return false
        }

        if !hint.removed.isEmpty {
            for index in hint.removed.reversed() {
                sections.remove(at: index)
            }
        }
        if !hint.inserted.isEmpty {
            let placeholder = SectionEntry(key: nil, spec: .empty, originY: 0, height: 0, rowOffsets: [], rowsTotalHeight: 0)
            for index in hint.inserted {
                sections.insert(placeholder, at: index)
            }
        }

        var toMeasure = hint.inserted
        toMeasure.formUnion(hint.changed)
        for index in dirty where index >= 0 && index < sectionCount {
            toMeasure.insert(index)
        }

        for section in toMeasure {
            let key = sectionKey(for: section, delegate: delegate)
            let spec = delegate.gridLayout(self, specForSection: section, width: width)
            sections[section] = Self.makeEntry(key: key, spec: spec, originY: sections[section].originY)
            if inBatch {
                measuredInCurrentBatch.insert(section)
            }
            #if DEBUG
            sectionsMeasuredForTest += 1
            #endif
        }

        var firstHinted: Int?
        if let firstRemoved = hint.removed.first {
            firstHinted = min(firstHinted ?? firstRemoved, firstRemoved)
        }
        if let firstInserted = hint.inserted.first {
            firstHinted = min(firstHinted ?? firstInserted, firstInserted)
        }
        if let firstMeasured = toMeasure.first {
            firstHinted = min(firstHinted ?? firstMeasured, firstMeasured)
        }
        if let firstHinted {
            recomputeOrigins(from: firstHinted)
        } else if sectionCount != oldCount {
            contentHeight = sections.last.map { $0.originY + $0.height } ?? 0
        }
        return true
    }

    private func recomputeOrigins(from startIndex: Int) {
        guard !sections.isEmpty else {
            contentHeight = 0
            return
        }
        let start = max(0, min(startIndex, sections.count))
        var y: CGFloat = start > 0 ? sections[start - 1].originY + sections[start - 1].height : 0
        for index in start..<sections.count {
            sections[index].originY = y
            y += sections[index].height
        }
        contentHeight = y
    }

    private func firstSectionIndex(intersectingMinY minY: CGFloat) -> Int {
        var lo = 0
        var hi = sections.count
        while lo < hi {
            let mid = lo + (hi - lo) / 2
            if sections[mid].originY + sections[mid].height <= minY {
                lo = mid + 1
            } else {
                hi = mid
            }
        }
        return lo
    }

    private func effectiveWidth(for collectionView: UICollectionView, boundsWidth: CGFloat) -> CGFloat {
        max(0, boundsWidth - collectionView.adjustedContentInset.left - collectionView.adjustedContentInset.right)
    }

    private func currentHairlineHeight() -> CGFloat {
        let scale = preparedDisplayScale > 0 ? preparedDisplayScale : (collectionView?.traitCollection.displayScale ?? 0)
        return 1 / max(1, scale)
    }

    private static func horizontalGap(width: CGFloat, side: CGFloat, columns: Int, minGap: CGFloat) -> CGFloat {
        guard columns > 1 else { return 0 }
        return max(minGap, (width - CGFloat(columns) * side) / CGFloat(columns - 1))
    }

    private static func makeEntry(key: SectionKey?, spec: Spec, originY: CGFloat) -> SectionEntry {
        switch spec {
        case .empty:
            return SectionEntry(key: key, spec: spec, originY: originY, height: 0, rowOffsets: [], rowsTotalHeight: 0)
        case .fixed(let itemHeight, let insets):
            let height = insets.top + max(0, itemHeight) + insets.bottom
            return SectionEntry(key: key, spec: spec, originY: originY, height: height, rowOffsets: [], rowsTotalHeight: 0)
        case .rows(let heights, _, _, let insets):
            guard !heights.isEmpty else {
                return SectionEntry(key: key, spec: spec, originY: originY, height: 0, rowOffsets: [], rowsTotalHeight: 0)
            }
            var offsets: [CGFloat] = []
            offsets.reserveCapacity(heights.count)
            var sum: CGFloat = 0
            for h in heights {
                offsets.append(sum)
                sum += max(0, h)
            }
            let total = insets.top + sum + insets.bottom
            return SectionEntry(key: key, spec: spec, originY: originY, height: total, rowOffsets: offsets, rowsTotalHeight: sum)
        case .grid(let count, let side, let columns, let gap, let headerHeight, let bottomInset):
            guard count > 0, columns > 0 else {
                return SectionEntry(key: key, spec: spec, originY: originY, height: 0, rowOffsets: [], rowsTotalHeight: 0)
            }
            let header = max(0, headerHeight ?? 0)
            let rows = (count + columns - 1) / columns
            let gridHeight = CGFloat(rows) * side + CGFloat(max(0, rows - 1)) * gap
            let total = header + gridHeight + bottomInset
            return SectionEntry(key: key, spec: spec, originY: originY, height: total, rowOffsets: [], rowsTotalHeight: 0)
        }
    }
}

/// Inset-grouped card background behind `.rows` sections with `card == true`.
@MainActor
private final class ChatGalleryCardDecorationView: UICollectionReusableView {
    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = Palette.paperCard
        layer.cornerRadius = Radius.large
        layer.cornerCurve = .continuous
        layer.masksToBounds = true
        isUserInteractionEnabled = false
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }
}

/// Hairline separator between rows inside a `.rows` card section.
@MainActor
private final class ChatGallerySeparatorDecorationView: UICollectionReusableView {
    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = Palette.paperHairline
        isUserInteractionEnabled = false
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }
}
#endif
