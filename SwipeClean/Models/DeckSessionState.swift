import Foundation

/// Generic history entry recorded by `DeckSessionState`.
struct DeckDecisionRecord<Item: Identifiable & Equatable>: Equatable {
    let item: Item
    let decision: SwipeDecision
    let previousIndex: Int
}

/// Deterministic, PhotoKit-free state machine powering swipe deck progression,
/// Undo rewind history, and the temporary Trash Queue.
struct DeckSessionState<Item: Identifiable & Equatable>: Equatable {
    private(set) var items: [Item]
    private(set) var currentIndex: Int
    private(set) var history: [DeckDecisionRecord<Item>]
    private(set) var trashQueue: [Item]
    private(set) var itemSizes: [Item.ID: Int64]

    init(
        items: [Item] = [],
        itemSizes: [Item.ID: Int64] = [:],
        currentIndex: Int = 0,
        history: [DeckDecisionRecord<Item>] = [],
        trashQueue: [Item] = []
    ) {
        self.items = items
        self.itemSizes = itemSizes
        self.currentIndex = max(0, min(currentIndex, items.count))
        self.history = history
        self.trashQueue = trashQueue
    }

    // MARK: - Derived State

    var totalCount: Int {
        items.count
    }

    var reviewedCount: Int {
        min(currentIndex, items.count)
    }

    var currentItem: Item? {
        guard currentIndex >= 0, currentIndex < items.count else { return nil }
        return items[currentIndex]
    }

    var nextItem: Item? {
        let next = currentIndex + 1
        guard next >= 0, next < items.count else { return nil }
        return items[next]
    }

    var progress: Double {
        guard totalCount > 0 else { return 0 }
        return min(1.0, max(0.0, Double(reviewedCount) / Double(totalCount)))
    }

    var canUndo: Bool {
        !history.isEmpty
    }

    var isFinished: Bool {
        !items.isEmpty && currentIndex >= items.count
    }

    var queuedCount: Int {
        trashQueue.count
    }

    var queuedBytes: Int64 {
        trashQueue.reduce(Int64(0)) { partial, item in
            partial + max(0, itemSizes[item.id] ?? 0)
        }
    }

    func size(for id: Item.ID) -> Int64? {
        itemSizes[id]
    }

    // MARK: - Mutations

    @discardableResult
    mutating func commit(_ decision: SwipeDecision) -> Item? {
        guard let item = currentItem else { return nil }
        let record = DeckDecisionRecord(
            item: item,
            decision: decision,
            previousIndex: currentIndex
        )
        history.append(record)

        if decision == .delete && !trashQueue.contains(where: { $0.id == item.id }) {
            trashQueue.append(item)
        }

        currentIndex += 1
        return item
    }

    @discardableResult
    mutating func undo() -> DeckDecisionRecord<Item>? {
        guard let last = history.popLast() else { return nil }
        currentIndex = max(0, min(last.previousIndex, items.count))

        if last.decision == .delete {
            trashQueue.removeAll { $0.id == last.item.id }
        }

        return last
    }

    @discardableResult
    mutating func restoreFromTrash(id: Item.ID) -> Bool {
        let initialCount = trashQueue.count
        trashQueue.removeAll { $0.id == id }
        return trashQueue.count != initialCount
    }

    mutating func removeDeleted(ids: Set<Item.ID>) {
        guard !ids.isEmpty else { return }
        trashQueue.removeAll { ids.contains($0.id) }
        history.removeAll { ids.contains($0.item.id) }
        for id in ids {
            itemSizes.removeValue(forKey: id)
        }
    }

    mutating func updateSize(_ bytes: Int64, for id: Item.ID) {
        itemSizes[id] = max(0, bytes)
    }
}
