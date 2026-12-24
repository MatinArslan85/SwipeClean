import Foundation

/// User's decision when swiping or tapping quick action controls on a photo card.
enum SwipeDecision: String, Codable, Sendable {
    case keep
    case delete
    case bookmark
}

/// History record pushed onto the Undo stack so the previous card can be restored instantly.
struct SwipeRecord: Identifiable, Equatable, Sendable {
    let id: UUID
    let item: PhotoAssetItem
    let decision: SwipeDecision
    let previousIndex: Int
    let timestamp: Date

    init(
        id: UUID = UUID(),
        item: PhotoAssetItem,
        decision: SwipeDecision,
        previousIndex: Int,
        timestamp: Date = Date()
    ) {
        self.id = id
        self.item = item
        self.decision = decision
        self.previousIndex = previousIndex
        self.timestamp = timestamp
    }
}
